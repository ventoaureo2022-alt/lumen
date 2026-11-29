#if canImport(UIKit)
import Foundation
import AVFoundation
import AVKit
import MediaPlayer
import Combine

/// The single source of truth for playback. Owns one immortal AVPlayer (the video layer
/// is never reparented/recreated), native PiP, background audio, lock screen controls,
/// stall recovery and automatic re-extraction when googlevideo URLs expire.
@MainActor
final class LumenPlayerEngine: ObservableObject {

    // MARK: published state

    @Published private(set) var phase: LumenPlayerPhase = .idle
    @Published private(set) var plan: LumenPlaybackPlan?
    @Published private(set) var video: LumenVideo?
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var bufferedFraction: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = false
    @Published private(set) var speed: Double = 1
    @Published private(set) var isPiPActive = false
    @Published private(set) var canUsePiP = false
    @Published private(set) var qualityLabel = "auto"
    @Published private(set) var routeLabel = "-"
    @Published private(set) var errorText: String?
    @Published private(set) var aspectRatio: Double = 16.0 / 9.0
    @Published private(set) var isLive = false
    @Published private(set) var hasCaptions = false
    @Published private(set) var isEnded = false

    // MARK: collaborators

    let player = AVPlayer()
    private let store: LumenStore
    private let diag: LumenDiag
    private let server: LumenPlaylistServer
    private let builder: LumenItemBuilder

    private(set) var videoLayer: AVPlayerLayer?
    private(set) var pipController: LumenPiPController?

    // MARK: callbacks

    var onFinished: (@MainActor (LumenVideo) -> Void)?
    var onNextRequested: (@MainActor () -> Void)?
    var onPreviousRequested: (@MainActor () -> Void)?

    // MARK: private state

    private var loadTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?
    private var watchdog: Timer?
    private var lastAdvanceAt = Date()
    private var lastSampledTime: Double = 0
    private var lastPersistedTime: Double = 0
    private var retryCount = 0
    private var wantsPlayback = false
    private var pendingStart: Double = 0

    // MARK: init

    init(store: LumenStore, diag: LumenDiag = .shared) {
        self.store = store
        self.diag = diag
        let playlistServer = LumenPlaylistServer(diag: diag)
        self.server = playlistServer
        self.builder = LumenItemBuilder(diag: diag, http: .shared, server: playlistServer)

        player.automaticallyWaitsToMinimizeStalling = true
        player.actionAtItemEnd = .pause
        configureNowPlaying()
        observeAudioSession()
        installTimeObserver()
        installWatchdog()
        diag.log("player", "motor creado (PiP soportado: \(AVPictureInPictureController.isPictureInPictureSupported()))")
    }

    // MARK: loading

    func load(_ video: LumenVideo, startAt: Double? = nil, autoplay: Bool = true, resetRetries: Bool = true) {
        loadTask?.cancel()
        persistProgress(force: true)
        self.video = video
        self.plan = nil
        self.errorText = nil
        self.isEnded = false
        if resetRetries { self.retryCount = 0 }
        self.wantsPlayback = autoplay
        self.isLive = video.isLive
        self.duration = video.durationSeconds ?? 0
        self.currentTime = 0
        self.bufferedFraction = 0
        self.phase = .resolving
        self.routeLabel = "resolviendo"
        self.hasCaptions = false
        activateAudioSession()
        let resumeAt = startAt ?? store.resumePosition(for: video.id) ?? 0
        pendingStart = resumeAt
        diag.log("player", "cargando \(video.id) '\(video.title.prefix(50))' desde \(String(format: "%.1f", resumeAt))s")
        startResolution(video: video, startAt: resumeAt, autoplay: autoplay)
    }

    func load(videoId: String, title: String, channelName: String? = nil, channelId: String? = nil, isShort: Bool = false) {
        let item = LumenVideo(id: videoId, title: title, channelId: channelId, channelName: channelName, isShort: isShort, source: "link")
        load(item)
    }

    private func startResolution(video: LumenVideo, startAt: Double, autoplay: Bool) {
        let quality = store.settings.maxQuality
        let preferHLS = store.settings.preferHLS
        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let resolved = try await LumenInnerTube.shared.playbackPlan(videoId: video.id, quality: quality, preferHLS: preferHLS)
                if Task.isCancelled { return }
                await self.install(plan: resolved, startAt: startAt, autoplay: autoplay)
            } catch {
                if Task.isCancelled { return }
                self.handleLoadFailure(error)
            }
        }
    }

    private func install(plan: LumenPlaybackPlan, startAt: Double, autoplay: Bool) async {
        self.plan = plan
        self.isLive = plan.isLive
        self.hasCaptions = !plan.captions.isEmpty
        self.duration = plan.lengthSeconds > 0 ? plan.lengthSeconds : duration
        self.phase = .loading
        self.routeLabel = "preparando"
        do {
            let built = try await builder.build(plan: plan, quality: store.settings.maxQuality)
            if Task.isCancelled { return }
            self.routeLabel = built.route
            if let height = built.heights.last, height > 0 {
                self.qualityLabel = "\(height)p max"
            }
            let item = built.item
            configureObservers(for: item)
            player.replaceCurrentItem(with: item)
            player.defaultRate = Float(store.settings.defaultSpeed)
            speed = store.settings.defaultSpeed
            if startAt > 2 {
                seek(to: startAt, precise: true)
                diag.log("player", "reanudando en \(String(format: "%.1f", startAt))s")
            }
            lastAdvanceAt = Date()
            lastSampledTime = startAt
            lastPersistedTime = startAt
            if autoplay {
                play()
            } else {
                phase = .paused
            }
            updateNowPlaying()
        } catch {
            handleLoadFailure(error)
        }
    }

    private func handleLoadFailure(_ error: Error) {
        let message: String
        if let lumen = error as? LumenError {
            message = lumen.errorDescription ?? "error"
        } else {
            message = error.localizedDescription
        }
        errorText = message
        phase = .failed(message)
        diag.log("player", "fallo al cargar: \(message)", isError: true)
    }

    // MARK: transport

    func play() {
        wantsPlayback = true
        activateAudioSession()
        player.defaultRate = Float(speed)
        player.play()
        player.rate = Float(speed)
        if isEnded {
            isEnded = false
            player.seek(to: .zero)
            player.play()
        }
    }

    func pause() {
        wantsPlayback = false
        player.pause()
        phase = .paused
        persistProgress(force: true)
        updateNowPlaying()
    }

    func togglePlayPause() {
        if isPlaying { pause() } else { play() }
    }

    func seek(to seconds: Double, precise: Bool = false) {
        let target = max(0, min(seconds, duration > 0 ? duration - 0.2 : seconds))
        let time = CMTime(seconds: target, preferredTimescale: 600)
        if precise {
            player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            player.seek(to: time, toleranceBefore: CMTime(seconds: 0.4, preferredTimescale: 600), toleranceAfter: CMTime(seconds: 0.4, preferredTimescale: 600))
        }
        currentTime = target
        lastSampledTime = target
        updateNowPlaying()
    }

    func skip(by delta: Double) {
        let target = max(0, min(currentTime + delta, duration > 0 ? duration : currentTime + delta))
        seek(to: target)
        diag.log("player", "salto de \(Int(delta))s a \(String(format: "%.1f", target))s")
    }

    func setSpeed(_ value: Double) {
        let clamped = min(2.0, max(0.25, value))
        speed = clamped
        store.updateSettings { $0.defaultSpeed = clamped }
        player.defaultRate = Float(clamped)
        if isPlaying { player.rate = Float(clamped) }
        updateNowPlaying()
        diag.log("player", "velocidad \(clamped)x")
    }

    func seekToLiveEdge() {
        guard let item = player.currentItem,
              let range = item.seekableTimeRanges.last?.timeRangeValue else { return }
        let edge = CMTimeAdd(range.start, range.duration)
        player.seek(to: edge, toleranceBefore: .zero, toleranceAfter: .zero)
        diag.log("player", "salto al directo")
    }

    func stopAndClear() {
        persistProgress(force: true)
        loadTask?.cancel()
        player.pause()
        player.replaceCurrentItem(with: nil)
        builder.teardown()
        phase = .idle
        video = nil
        plan = nil
        currentTime = 0
        duration = 0
        isLive = false
        errorText = nil
        isEnded = false
        nowPlayingClear()
    }

    func retry() {
        guard let video else { return }
        let resume = currentTime
        retryCount += 1
        diag.bump { $0.retries += 1 }
        diag.log("player", "reintento \(retryCount) de \(video.id) en \(String(format: "%.1f", resume))s")
        load(video, startAt: resume, autoplay: wantsPlayback, resetRetries: false)
    }

    private var isFailedPhase: Bool {
        if case .failed = phase { return true }
        return false
    }

    /// Re-resolves the stream (new URLs) but keeps the position and playback state.
    func refreshStream() {
        retry()
    }

    func reloadWithQuality() {
        guard let video else { return }
        let resume = currentTime
        let autoplay = wantsPlayback
        builder.teardown()
        player.pause()
        load(video, startAt: resume, autoplay: autoplay)
    }

    func applySettings() {
        speed = store.settings.defaultSpeed
        player.defaultRate = Float(speed)
        pipController?.setAutomatic(store.settings.autoPictureInPicture)
    }

    // MARK: observers

    private func installTimeObserver() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor in
                self?.tick(with: time)
            }
        }
    }

    private func configureObservers(for item: AVPlayerItem) {
        statusObservation?.invalidate()
        statusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
            Task { @MainActor in
                self?.itemStatusChanged(item)
            }
        }
        timeControlObservation?.invalidate()
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let status = player.timeControlStatus
            Task { @MainActor in
                self?.timeControlChanged(status)
            }
        }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.playbackEnded()
            }
        }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        failureObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor in
                self?.playbackFailed(error)
            }
        }
    }

    private func adoptDuration(_ observed: Double) {
        guard observed > 0, observed.isFinite else { return }
        // A composition of two remote assets can misreport its duration (seen: doubled).
        // Trust the metadata whenever the item disagrees by more than 25%.
        if let expected = plan?.lengthSeconds, expected > 30 {
            let ratio = observed / expected
            if ratio < 0.75 || ratio > 1.25 {
                if abs(duration - expected) > 1 {
                    diag.log("player", "duracion del item \(Int(observed))s no cuadra con metadata \(Int(expected))s; se mantiene la metadata", isError: true)
                }
                duration = expected
                return
            }
        }
        if abs(duration - observed) > 0.5 { duration = observed }
    }

    private func itemStatusChanged(_ item: AVPlayerItem) {
        switch item.status {
        case .readyToPlay:
            if item.duration.isNumeric, item.duration.seconds > 0, !isLive {
                adoptDuration(item.duration.seconds)
            }
            let presentation = item.presentationSize
            if presentation.width > 0, presentation.height > 0 {
                aspectRatio = Double(presentation.width / presentation.height)
            }
            if phase == .loading { phase = wantsPlayback ? .playing : .paused }
            if wantsPlayback { play() }
            updateNowPlaying()
        case .failed:
            let message = item.error?.localizedDescription ?? "error desconocido de AVPlayer"
            diag.log("player", "item fallo: \(message)", isError: true)
            if let log = item.errorLog()?.events.last {
                diag.log("player", "errorLog: \(log.errorStatusCode) \(log.errorComment ?? "")", isError: true)
            }
            if retryCount < 2 {
                retry()
            } else {
                errorText = message
                phase = .failed(message)
            }
        default:
            break
        }
    }

    private func timeControlChanged(_ status: AVPlayer.TimeControlStatus) {
        switch status {
        case .playing:
            isPlaying = true
            isBuffering = false
            phase = .playing
            lastAdvanceAt = Date()
        case .waitingToPlayAtSpecifiedRate:
            isBuffering = true
            phase = .buffering
        case .paused:
            isPlaying = false
            isBuffering = false
            if !isEnded, !isFailedPhase {
                phase = wantsPlayback ? .buffering : .paused
            }
        @unknown default:
            break
        }
        updateNowPlaying()
    }

    private func tick(with time: CMTime) {
        guard player.currentItem != nil else { return }
        let seconds = time.seconds
        if seconds.isFinite {
            currentTime = seconds
        }
        if !isLive, let item = player.currentItem, item.duration.isNumeric, item.duration.seconds > 0 {
            adoptDuration(item.duration.seconds)
            if let range = item.loadedTimeRanges.last?.timeRangeValue {
                let loaded = CMTimeGetSeconds(CMTimeAdd(range.start, range.duration))
                bufferedFraction = max(0, min(1, loaded / duration))
            }
        } else if isLive, let item = player.currentItem, let range = item.seekableTimeRanges.last?.timeRangeValue {
            let end = CMTimeGetSeconds(CMTimeAdd(range.start, range.duration))
            let start = CMTimeGetSeconds(range.start)
            if end > start { bufferedFraction = max(0, min(1, (currentTime - start) / (end - start))) }
        }
        if abs(currentTime - lastSampledTime) > 0.25 {
            lastAdvanceAt = Date()
            lastSampledTime = currentTime
        }
        persistProgress()
        updateQualityLabel()
        if !isLive { updateNowPlaying() }
    }

    private func installWatchdog() {
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.watchdogFired()
            }
        }
    }

    private func watchdogFired() {
        guard wantsPlayback, player.currentItem != nil, !isEnded else { return }
        let stalledFor = Date().timeIntervalSince(lastAdvanceAt)
        guard stalledFor > 9 else { return }
        if isBuffering && stalledFor < 14 { return }
        lastAdvanceAt = Date()
        diag.bump { $0.stallRecoveries += 1 }
        diag.log("player", "atasco de \(Int(stalledFor))s en \(String(format: "%.1f", currentTime))s; recuperando", isError: true)
        if retryCount < 2 {
            retry()
        } else {
            player.seek(to: CMTime(seconds: currentTime + 0.2, preferredTimescale: 600))
            player.play()
        }
    }

    private func playbackEnded() {
        isEnded = true
        isPlaying = false
        phase = .ended
        persistProgress(force: true, completed: true)
        updateNowPlaying()
        guard let video else { return }
        diag.log("player", "fin de \(video.id)")
        if store.settings.autoPlayNext {
            onFinished?(video)
        }
    }

    private func playbackFailed(_ error: Error?) {
        let message = error?.localizedDescription ?? "error de reproduccion"
        diag.log("player", "reproduccion fallo: \(message)", isError: true)
        if retryCount < 2 {
            retry()
        } else {
            errorText = message
            phase = .failed(message)
        }
    }

    // MARK: progress persistence

    private func persistProgress(force: Bool = false, completed: Bool = false) {
        guard let video else { return }
        guard duration > 0 else { return }
        if isLive { return }
        if !force, abs(currentTime - lastPersistedTime) < 5 { return }
        lastPersistedTime = currentTime
        store.recordProgress(
            videoId: video.id,
            title: video.title,
            channelName: video.channelName,
            channelId: video.channelId,
            position: currentTime,
            duration: duration,
            isShort: video.isShort,
            forceCompleted: completed
        )
    }

    private func updateQualityLabel() {
        guard let item = player.currentItem, let event = item.accessLog()?.events.last else { return }
        let bitrate = event.indicatedBitrate
        guard bitrate > 0 else { return }
        let height: Int
        switch bitrate {
        case ..<400_000: height = 144
        case ..<750_000: height = 240
        case ..<1_200_000: height = 360
        case ..<2_400_000: height = 480
        case ..<4_500_000: height = 720
        case ..<9_000_000: height = 1080
        case ..<16_000_000: height = 1440
        default: height = 2160
        }
        let label = routeLabel.hasPrefix("hls") ? "HLS \(height)p" : "\(height)p"
        if label != qualityLabel { qualityLabel = label }
    }

    // MARK: audio session + remote commands

    private func activateAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true, options: [])
        } catch {
            diag.log("audio", "no se pudo activar la sesion: \(error.localizedDescription)", isError: true)
        }
    }

    func deactivateAudioSession() {
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        } catch {
            diag.log("audio", "no se pudo desactivar la sesion: \(error.localizedDescription)")
        }
    }

    private func observeAudioSession() {
        interruptionObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            Task { @MainActor in
                guard let self else { return }
                switch type {
                case .began:
                    self.player.pause()
                    self.diag.log("audio", "interrupcion: pausa")
                case .ended:
                    let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
                    if AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume), self.wantsPlayback {
                        self.play()
                        self.diag.log("audio", "interrupcion terminada: reanudando")
                    }
                @unknown default:
                    break
                }
            }
        }
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
            if reason == .oldDeviceUnavailable {
                Task { @MainActor in
                    self?.player.pause()
                    self?.diag.log("audio", "auriculares desconectados: pausa")
                }
            }
        }
    }

    private func configureNowPlaying() {
        let center = MPRemoteCommandCenter.shared()
        _ = center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.play() }
            return .success
        }
        _ = center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        _ = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        _ = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let position = positionEvent.positionTime
            Task { @MainActor in self?.seek(to: position) }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: store.settings.doubleTapSeconds)]
        _ = center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.skip(by: Double(self.store.settings.doubleTapSeconds))
            }
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: store.settings.doubleTapSeconds)]
        _ = center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.skip(by: -Double(self.store.settings.doubleTapSeconds))
            }
            return .success
        }
        _ = center.nextTrackCommand.addTarget { [weak self] _ in
            guard let self, self.onNextRequested != nil else { return .noActionableNowPlayingItem }
            Task { @MainActor in self.onNextRequested?() }
            return .success
        }
        _ = center.previousTrackCommand.addTarget { [weak self] _ in
            guard let self, self.onPreviousRequested != nil else { return .noActionableNowPlayingItem }
            Task { @MainActor in self.onPreviousRequested?() }
            return .success
        }
    }

    private func updateNowPlaying() {
        var info: [String: Any] = [:]
        if let video {
            info[MPMediaItemPropertyTitle] = video.title
            info[MPMediaItemPropertyArtist] = video.channelName ?? "Lumen"
        }
        if duration > 0, !isLive {
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        }
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? speed : 0.0
        info[MPNowPlayingInfoPropertyIsLiveStream] = isLive
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func nowPlayingClear() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: Picture in Picture

    func attach(layer: AVPlayerLayer) {
        if videoLayer === layer { return }
        videoLayer = layer
        if pipController == nil {
            pipController = LumenPiPController(playerLayer: layer, diag: diag)
            pipController?.onStart = { [weak self] in
                Task { @MainActor in
                    self?.isPiPActive = true
                    self?.diag.bump { $0.pipStarts += 1 }
                    self?.updateNowPlaying()
                }
            }
            pipController?.onStop = { [weak self] in
                Task { @MainActor in
                    self?.isPiPActive = false
                    self?.updateNowPlaying()
                }
            }
            pipController?.onFailure = { [weak self] code in
                Task { @MainActor in
                    self?.isPiPActive = false
                    self?.diag.log("pip", "error \(code) al arrancar PiP", isError: true)
                }
            }
        }
        pipController?.setAutomatic(store.settings.autoPictureInPicture)
        canUsePiP = pipController != nil
        diag.log("pip", "capa de video enganchada; PiP automatico=\(store.settings.autoPictureInPicture)")
    }

    func startPiP() {
        pipController?.start()
    }

    func stopPiP() {
        pipController?.stop()
    }

    func setAutomaticPiP(_ enabled: Bool) {
        pipController?.setAutomatic(enabled)
    }

    // MARK: teardown

    func teardown() {
        persistProgress(force: true)
        loadTask?.cancel()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        statusObservation?.invalidate()
        timeControlObservation?.invalidate()
        watchdog?.invalidate()
        watchdog = nil
        for observer in [endObserver, failureObserver, interruptionObserver, routeObserver] {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
        builder.teardown()
        server.stop()
        player.replaceCurrentItem(with: nil)
    }
}
#endif
