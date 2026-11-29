import Foundation
import SwiftUI
import UIKit
import AVFoundation
import MediaPlayer

// MARK: - Persistent Audio Session (Background Playback + Lock Screen + Headphone Route Safety)

final class LumenAudioSession {
    static let shared = LumenAudioSession()
    private var isConfigured = false

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance()
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleRouteChange(_:)),
            name: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance()
        )
    }

    func configureIfNeeded() {
        guard !isConfigured else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
            isConfigured = true
        } catch {
            // Retry on next activation
        }
    }

    func ensureActive() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
            isConfigured = true
        } catch {}
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }

        if type == .ended {
            let optVal = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let opts = AVAudioSession.InterruptionOptions(rawValue: optVal)
            if opts.contains(.shouldResume) {
                ensureActive()
                DispatchQueue.main.async {
                    if LumenPlaybackEngine.shared.shouldBePlaying {
                        LumenPlaybackEngine.shared.resume()
                    }
                }
            }
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        guard let info = notification.userInfo,
              let reasonVal = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonVal) else { return }

        if reason == .oldDeviceUnavailable {
            DispatchQueue.main.async {
                LumenPlaybackEngine.shared.pause()
            }
        }
    }
}

// MARK: - Isolated High-Frequency Playback Clock (Zero Full-App SwiftUI Redraws!)

final class LumenPlaybackClock: ObservableObject {
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var bufferedFraction: Double = 0
}

// MARK: - Decoupled Singleton Playback Coordinator (LumenPlaybackEngine.shared)

final class LumenPlaybackEngine: ObservableObject {
    static let shared = LumenPlaybackEngine()

    // Core UI-facing reactive state (strictly decoupled from view lifecycle)
    @Published var mode: LumenPlayerMode = .hidden
    @Published var isPlaying: Bool = false
    @Published var isLoading: Bool = false
    @Published var isBuffering: Bool = false
    @Published var isPiPActive: Bool = false
    @Published var isCompactPiPAnchor: Bool = false
    @Published var isAspectFill: Bool = false

    @Published var currentVideoId: String?
    @Published var currentTitle: String = ""
    @Published var currentAuthor: String = ""
    @Published var currentChannelId: String = ""
    @Published var currentChannelHandle: String = ""
    @Published var currentChannelAvatar: String = ""

    @Published var selectedQuality: LumenQuality = .p720
    @Published var activeQualityBadge: String = "720p"
    @Published var availableQualities: [LumenQuality] = LumenQuality.allCases

    // Isolated high-frequency clock (only scrubber & mini progress bar observe this)
    let clock = LumenPlaybackClock()

    // Owned immortal video engine (lives strictly outside SwiftUI)
    private let embedEngine = LumenEmbedEngine()
    private let watchdogEvaluator = LumenWatchdogEvaluator()

    // Configuration flags
    var autoPiPEnabled: Bool = true
    var sponsorBlockEnabled: Bool = true
    var playbackRate: Double = 1.0
    private(set) var shouldBePlaying: Bool = false

    // Watchdog & PiP restoration state
    private var embedState: LumenEmbedState = .unstarted
    private var watchdogTimer: Timer?
    private var bufferingSince: Date?
    private var lastProgressAt: Date = Date()
    private var lastConfirmedTime: Double = 0
    private var recoveryAttempts: Int = 0
    private var isRestoringFromPiP: Bool = false
    private var sponsorSegments: [LumenSponsorSegment] = []
    private var skippedSponsorStarts: Set<Int> = []
    private var sponsorTask: Task<Void, Never>?
    private var nowPlayingArtwork: MPMediaItemArtwork?
    private var lastNowPlayingSync: Date = .distantPast
    private var lastHistoryRecordTime: Double = -10

    // Delegate closures wired by LumenWebModel
    var onToast: ((String) -> Void)?
    var onWebPlayerVisibilityChange: ((Bool) -> Void)?
    var onPlaybackStateChanged: ((Bool) -> Void)?
    var onPiPClosedPauseWebView: (() -> Void)?
    var onRequestVideoDetailRoute: ((String) -> Void)?

    // Convenience state accessors
    var isVisible: Bool { mode != .hidden }
    var isMini: Bool { mode == .mini }
    var isExpanded: Bool { mode == .expanded }
    var isFullscreen: Bool { mode == .fullscreen }
    var showsExpandedSurface: Bool { mode == .expanded || mode == .fullscreen }

    private init() {
        LumenAudioSession.shared.configureIfNeeded()
        wireEmbedCallbacks()
        setupRemoteCommands()
        startWatchdogTimer()
    }

    deinit {
        watchdogTimer?.invalidate()
        sponsorTask?.cancel()
    }

    // MARK: - Immortal Surface Attachment (Zero Destruction on Mode Transitions!)

    func attachSurface(to container: UIView) {
        let surface = embedEngine.surfaceView
        if surface.superview !== container {
            surface.removeFromSuperview()
            surface.translatesAutoresizingMaskIntoConstraints = true
            surface.frame = container.bounds
            surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.insertSubview(surface, at: 0)
        } else if surface.frame != container.bounds && container.bounds.width > 1 {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            surface.frame = container.bounds
            CATransaction.commit()
        }
    }

    // MARK: - Open Video (Always Starts Cleanly at 720p Default / Local Resume Position)

    func openVideo(
        videoId: String,
        title: String = "",
        author: String = "",
        channelId: String = "",
        startAt: Double? = nil,
        autoPiP: Bool? = nil,
        sponsorBlock: Bool? = nil,
        playbackRate: Double? = nil,
        preferredQuality: LumenQuality? = nil
    ) {
        let cleanId = LumenEmbedConfig.sanitizeVideoId(videoId)
        guard !cleanId.isEmpty else { return }

        if let autoPiP = autoPiP { self.autoPiPEnabled = autoPiP }
        if let sponsorBlock = sponsorBlock { self.sponsorBlockEnabled = sponsorBlock }
        if let playbackRate = playbackRate { self.playbackRate = playbackRate }
        if let preferredQuality = preferredQuality { self.selectedQuality = preferredQuality }

        // If already playing the exact same video, simply expand without interrupting playback!
        if currentVideoId == cleanId && mode != .hidden {
            if mode == .mini || mode == .pip {
                restoreFromMini(syncDetailRoute: false)
            }
            return
        }

        // Persist exact position of previous video before switching
        saveCurrentHistory(force: true)

        LumenAudioSession.shared.ensureActive()

        // Resolve local auto-resume position (works 100% without Google login!)
        let resumeSec = startAt ?? LumenLocalStore.shared.resumePosition(for: cleanId) ?? 0

        currentVideoId = cleanId
        currentTitle = title.isEmpty ? "Cargando..." : title
        currentAuthor = author.isEmpty ? "Lumen" : author
        currentChannelId = channelId
        currentChannelHandle = ""
        currentChannelAvatar = ""

        activeQualityBadge = selectedQuality.shortBadge
        availableQualities = LumenQuality.allCases
        isLoading = true
        isBuffering = true
        isPlaying = false
        shouldBePlaying = true
        embedState = .unstarted
        bufferingSince = Date()
        lastProgressAt = Date()
        lastConfirmedTime = resumeSec
        recoveryAttempts = 0
        lastHistoryRecordTime = -10
        skippedSponsorStarts.removeAll()
        sponsorSegments.removeAll()
        nowPlayingArtwork = nil

        clock.currentTime = resumeSec
        clock.duration = 0
        clock.bufferedFraction = 0

        if mode != .fullscreen {
            mode = .expanded
        }
        onWebPlayerVisibilityChange?(true)

        embedEngine.loadVideo(
            videoId: cleanId,
            startSeconds: resumeSec,
            preferredQuality: selectedQuality,
            playbackRate: self.playbackRate
        )

        if resumeSec >= 5.0 {
            onToast?("Reanudando en \(Self.formatCompactTime(resumeSec))")
        }

        // Parallel non-blocking SponsorBlock + Lock-Screen artwork + oEmbed metadata fetch
        fetchSponsorSegments(videoId: cleanId)
        fetchArtworkAndMetadata(videoId: cleanId)
        updateNowPlaying(forcePaused: false)
    }

    func updateVideoMetadata(
        videoId: String,
        title: String?,
        channelName: String?,
        channelId: String?,
        channelHandle: String?,
        avatarURL: String?
    ) {
        guard currentVideoId == videoId else { return }
        if let t = title, !t.isEmpty { currentTitle = t }
        if let c = channelName, !c.isEmpty { currentAuthor = c }
        if let cid = channelId, !cid.isEmpty { currentChannelId = cid }
        if let h = channelHandle, !h.isEmpty { currentChannelHandle = h }
        if let av = avatarURL, !av.isEmpty { currentChannelAvatar = av }

        saveCurrentHistory(force: false)
        updateNowPlaying(forcePaused: !isPlaying)
    }

    // MARK: - Playback Controls (Single Source of Truth via LumenEmbedEngine)

    func togglePlayPause() {
        if isPlaying || shouldBePlaying {
            pause()
        } else {
            resume()
        }
    }

    func pause() {
        shouldBePlaying = false
        isPlaying = false
        isBuffering = false
        bufferingSince = nil
        embedEngine.pauseVideo()
        saveCurrentHistory(force: true)
        updateNowPlaying(forcePaused: true)
        onPlaybackStateChanged?(false)
    }

    func resume() {
        guard currentVideoId != nil else { return }
        LumenAudioSession.shared.ensureActive()
        shouldBePlaying = true
        lastProgressAt = Date()
        bufferingSince = Date()
        recoveryAttempts = 0
        embedEngine.playVideo()
        updateNowPlaying(forcePaused: false)
        onPlaybackStateChanged?(true)
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(seconds, max(clock.duration, seconds)))
        clock.currentTime = clamped
        lastConfirmedTime = clamped
        lastProgressAt = Date()
        embedEngine.seekTo(clamped, allowSeekAhead: true)
        saveCurrentHistory(force: false)
        updateNowPlaying(forcePaused: !isPlaying)
    }

    func skip(by delta: Double) {
        let target = max(0, min(clock.currentTime + delta, max(clock.duration, clock.currentTime + delta)))
        seek(to: target)
    }

    // MARK: - Real Quality Switching (1080p / 720p / 480p / 360p — Instant, Zero Freeze)

    func selectQuality(_ quality: LumenQuality) {
        selectedQuality = quality
        activeQualityBadge = quality.shortBadge
        lastProgressAt = Date()
        embedEngine.setQuality(quality)
        onToast?("Calidad: \(quality.shortBadge)")
    }

    func updateConfig(
        sponsorBlock: Bool,
        playbackRate: Double,
        autoPiP: Bool,
        preferredQuality: LumenQuality
    ) {
        self.sponsorBlockEnabled = sponsorBlock
        self.autoPiPEnabled = autoPiP
        if abs(self.playbackRate - playbackRate) > 0.01 {
            self.playbackRate = playbackRate
            embedEngine.setPlaybackRate(playbackRate)
        }
        if self.selectedQuality != preferredQuality {
            selectQuality(preferredQuality)
        }
    }

    func toggleAspectFill() {
        isAspectFill.toggle()
        embedEngine.setAspectFill(isAspectFill)
        onToast?(isAspectFill ? "Pantalla completa 6.9\" (Zoom)" : "Ajuste original 16:9")
    }

    // MARK: - Mode State Machine (Hidden / Mini / Expanded / Fullscreen / PiP)

    func minimizeToMini() {
        guard isVisible else { return }
        if mode == .fullscreen {
            LumenAppDelegate.applyOrientation(.portrait)
        }
        mode = .mini
        onWebPlayerVisibilityChange?(false)
    }

    func restoreFromMini(syncDetailRoute: Bool = true) {
        guard let vid = currentVideoId else { return }
        mode = .expanded
        onWebPlayerVisibilityChange?(true)
        if syncDetailRoute {
            onRequestVideoDetailRoute?(vid)
        }
        if shouldBePlaying && !isPlaying {
            embedEngine.playVideo()
        }
    }

    func enterFullscreen() {
        guard isVisible else { return }
        mode = .fullscreen
        onWebPlayerVisibilityChange?(true)
        LumenAppDelegate.applyOrientation(.landscape)
    }

    func exitFullscreen() {
        guard mode == .fullscreen else { return }
        mode = .expanded
        LumenAppDelegate.applyOrientation(.portrait)
        onWebPlayerVisibilityChange?(true)
    }

    func close() {
        saveCurrentHistory(force: true)
        if mode == .fullscreen {
            LumenAppDelegate.applyOrientation(.portrait)
        }
        shouldBePlaying = false
        isPlaying = false
        isLoading = false
        isBuffering = false
        isPiPActive = false
        isCompactPiPAnchor = false
        isRestoringFromPiP = false
        bufferingSince = nil
        embedEngine.stopAndClear()
        currentVideoId = nil
        mode = .hidden
        clock.currentTime = 0
        clock.duration = 0
        clock.bufferedFraction = 0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        onWebPlayerVisibilityChange?(false)
        onPlaybackStateChanged?(false)
    }

    // MARK: - Compact Picture-in-Picture & Instant 'X' Close Audio Cutoff

    func startCompactPiP() {
        guard isVisible, currentVideoId != nil else { return }
        LumenAudioSession.shared.ensureActive()
        isRestoringFromPiP = false

        // Step 1: Shrink source surface container to compact 160x90pt anchor so iOS opens minimal PiP size
        // even with Display Zoom active on iPhone 18 Pro Max!
        isCompactPiPAnchor = true

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self = self else { return }
            self.embedEngine.enterPictureInPicture()
        }
    }

    func handleWillEnterForeground() {
        LumenAudioSession.shared.ensureActive()
        if isPiPActive {
            // App was brought back to foreground while PiP is active -> user is restoring!
            isRestoringFromPiP = true
        }
        isCompactPiPAnchor = false
        if shouldBePlaying && !isPiPActive {
            lastProgressAt = Date()
            embedEngine.playVideo()
        }
    }

    func handleDidEnterBackground() {
        saveCurrentHistory(force: true)
        guard isVisible, shouldBePlaying else { return }
        LumenAudioSession.shared.ensureActive()

        if autoPiPEnabled && !isPiPActive {
            // Anchor compact 160x90 geometry and request compact PiP while keeping background audio session active
            isRestoringFromPiP = false
            isCompactPiPAnchor = true
            embedEngine.enterPictureInPicture()
        }
    }

    /// Explicit handler for PiP exit — guarantees instant silence if closed with 'X' (`isRestoring == false`).
    func handlePiPExited(isRestoring: Bool) {
        isPiPActive = false
        isCompactPiPAnchor = false
        isRestoringFromPiP = false

        if isRestoring {
            if let vid = currentVideoId {
                mode = .expanded
                onWebPlayerVisibilityChange?(true)
                onRequestVideoDetailRoute?(vid)
                if shouldBePlaying {
                    embedEngine.playVideo()
                }
            }
        } else {
            // User tapped 'X' on PiP window -> IMMEDIATELY silence audio so nothing keeps playing in background!
            shouldBePlaying = false
            isPlaying = false
            isBuffering = false
            bufferingSince = nil
            embedEngine.pauseImmediate()
            saveCurrentHistory(force: true)
            updateNowPlaying(forcePaused: true)
            onPiPClosedPauseWebView?()
            onPlaybackStateChanged?(false)
            if mode == .pip {
                mode = .expanded
            }
        }
    }

    // MARK: - Wiring Bidirectional LumenEmbedEngine Callbacks

    private func wireEmbedCallbacks() {
        embedEngine.onReady = { [weak self] _ in
            guard let self = self else { return }
            self.isLoading = false
            self.lastProgressAt = Date()
        }

        embedEngine.onStateChanged = { [weak self] state, _ in
            guard let self = self else { return }
            self.embedState = state
            switch state {
            case .playing:
                self.isLoading = false
                self.isBuffering = false
                self.isPlaying = true
                self.bufferingSince = nil
                self.recoveryAttempts = 0
                self.lastProgressAt = Date()
                self.updateNowPlaying(forcePaused: false)
                self.onPlaybackStateChanged?(true)

            case .buffering:
                self.isBuffering = true
                if self.bufferingSince == nil {
                    self.bufferingSince = Date()
                }

            case .paused:
                self.isPlaying = false
                self.isBuffering = false
                self.bufferingSince = nil
                self.saveCurrentHistory(force: true)
                self.updateNowPlaying(forcePaused: true)
                self.onPlaybackStateChanged?(false)

            case .ended:
                self.shouldBePlaying = false
                self.isPlaying = false
                self.isBuffering = false
                self.bufferingSince = nil
                self.saveCurrentHistory(force: true)
                self.updateNowPlaying(forcePaused: true)
                self.onPlaybackStateChanged?(false)

            case .unstarted, .cued:
                break
            }
        }

        embedEngine.onTelemetry = { [weak self] currentTime, duration, buffered, state, qualityToken, availTokens, title, author, vid in
            guard let self = self else { return }
            guard self.currentVideoId == nil || vid.isEmpty || vid == self.currentVideoId else { return }

            self.embedState = state
            if duration.isFinite && duration > 0 {
                self.clock.duration = duration
            }
            if currentTime.isFinite && currentTime >= 0 {
                if abs(currentTime - self.lastConfirmedTime) >= 0.15 {
                    self.lastProgressAt = Date()
                    self.bufferingSince = nil
                    self.recoveryAttempts = 0
                }
                self.lastConfirmedTime = currentTime
                self.clock.currentTime = currentTime
            }
            self.clock.bufferedFraction = min(1, max(0, buffered))

            if !title.isEmpty && (self.currentTitle.isEmpty || self.currentTitle == "Cargando...") {
                self.currentTitle = title
            }
            if !author.isEmpty && (self.currentAuthor.isEmpty || self.currentAuthor == "Lumen") {
                self.currentAuthor = author
            }

            self.applyReportedQuality(token: qualityToken, availableTokens: availTokens, videoHeight: 0)

            // Record local watch history every ~5 seconds of playback (zero OAuth dependency!)
            if state == .playing && abs(currentTime - self.lastHistoryRecordTime) >= 5.0 {
                self.lastHistoryRecordTime = currentTime
                self.saveCurrentHistory(force: false)
            }

            // Non-blocking SponsorBlock skip
            if self.sponsorBlockEnabled && state == .playing && !self.sponsorSegments.isEmpty {
                for seg in self.sponsorSegments {
                    let key = Int(seg.start)
                    if !self.skippedSponsorStarts.contains(key),
                       currentTime >= seg.start && currentTime < seg.end - 0.5 {
                        self.skippedSponsorStarts.insert(key)
                        self.seek(to: seg.end)
                        self.onToast?("Patrocinador saltado")
                        break
                    }
                }
            }

            // Throttled Now Playing elapsed-time sync
            if Date().timeIntervalSince(self.lastNowPlayingSync) >= 3.0 {
                self.updateNowPlaying(forcePaused: !self.isPlaying)
            }
        }

        embedEngine.onQualityChanged = { [weak self] token, availTokens, height in
            self?.applyReportedQuality(token: token, availableTokens: availTokens, videoHeight: height)
        }

        embedEngine.onPiPStateChanged = { [weak self] pipMode, videoPaused in
            guard let self = self else { return }
            if pipMode == "picture-in-picture" {
                self.isPiPActive = true
                self.isRestoringFromPiP = false
                if self.mode != .fullscreen {
                    self.mode = .pip
                }
            } else if self.isPiPActive {
                // Determine whether user tapped Restore (app became active & video not paused by X) or X-close
                let appIsActive = (UIApplication.shared.applicationState == .active)
                let restoring = self.isRestoringFromPiP || (appIsActive && !videoPaused)
                self.handlePiPExited(isRestoring: restoring)
            }
        }

        embedEngine.onError = { [weak self] code, vid in
            guard let self = self, self.currentVideoId == vid else { return }
            if code == 101 || code == 150 {
                // Uploader disabled third-party embed -> seamless video-only fallback inside isolated WebView
                self.embedEngine.loadEmbedRestrictedFallback(videoId: vid, startSeconds: self.lastConfirmedTime)
                self.onToast?("Modo compatible activado")
            } else if code == 153 || code == 5 {
                // Recover cleanly by re-bootstrapping host HTML at exact timestamp
                self.embedEngine.loadVideo(
                    videoId: vid,
                    startSeconds: self.lastConfirmedTime,
                    preferredQuality: self.selectedQuality,
                    playbackRate: self.playbackRate,
                    forceReloadHost: true
                )
            } else {
                self.isLoading = false
                self.isBuffering = false
                self.onToast?("No se pudo reproducir el vídeo (código \(code))")
            }
        }
    }

    private func applyReportedQuality(token: String, availableTokens: [String], videoHeight: Int) {
        if let mapped = LumenQuality.fromYTToken(token) {
            if activeQualityBadge != mapped.shortBadge {
                activeQualityBadge = mapped.shortBadge
            }
        } else if videoHeight > 0, let mapped = LumenQuality.fromVideoHeight(videoHeight) {
            if activeQualityBadge != mapped.shortBadge {
                activeQualityBadge = mapped.shortBadge
            }
        }

        if !availableTokens.isEmpty {
            var ordered: [LumenQuality] = []
            for q in LumenQuality.allCases {
                if availableTokens.contains(where: { LumenQuality.fromYTToken($0) == q }) {
                    ordered.append(q)
                }
            }
            if !ordered.isEmpty && ordered != availableQualities {
                availableQualities = ordered
            }
        }
    }

    // MARK: - 2.5-Second Buffering / Stall Watchdog

    private func startWatchdogTimer() {
        watchdogTimer?.invalidate()
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.runWatchdogTick()
        }
    }

    private func runWatchdogTick() {
        guard isVisible, let vid = currentVideoId else { return }
        let now = Date()
        guard watchdogEvaluator.shouldTriggerRecovery(
            shouldBePlaying: shouldBePlaying,
            embedState: embedState,
            lastProgressAt: lastProgressAt,
            bufferingSince: bufferingSince,
            now: now
        ) else { return }

        recoveryAttempts += 1
        bufferingSince = now
        lastProgressAt = now

        if recoveryAttempts <= 2 {
            // Instant non-destructive recovery: seekTo(lastCurrentTime, true) + playVideo()
            embedEngine.recoverFromBuffering(at: lastConfirmedTime)
        } else if recoveryAttempts == 3 {
            // Soft reload at exact saved second without tearing down views
            embedEngine.loadVideo(
                videoId: vid,
                startSeconds: lastConfirmedTime,
                preferredQuality: selectedQuality,
                playbackRate: playbackRate,
                forceReloadHost: true
            )
        }
    }

    // MARK: - Local History, SponsorBlock, Artwork & Lock Screen Now Playing

    private func saveCurrentHistory(force: Bool) {
        guard let vid = currentVideoId, !vid.isEmpty else { return }
        LumenLocalStore.shared.recordProgress(
            videoId: vid,
            title: currentTitle,
            channelName: currentAuthor,
            channelId: currentChannelId,
            position: clock.currentTime,
            duration: clock.duration,
            forcePersist: force
        )
    }

    private func fetchSponsorSegments(videoId: String) {
        sponsorTask?.cancel()
        guard sponsorBlockEnabled else { return }
        sponsorTask = Task { [weak self] in
            let segs = await LumenSponsorBlockClient.fetchSegments(videoId: videoId)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self = self, self.currentVideoId == videoId else { return }
                self.sponsorSegments = segs
            }
        }
    }

    private func fetchArtworkAndMetadata(videoId: String) {
        Task { [weak self] in
            // 1. Fetch thumbnail for Lock Screen Now Playing
            if let thumbURL = URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg"),
               let (data, _) = try? await URLSession.shared.data(from: thumbURL),
               let img = UIImage(data: data) {
                let artwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                await MainActor.run { [weak self] in
                    guard let self = self, self.currentVideoId == videoId else { return }
                    self.nowPlayingArtwork = artwork
                    self.updateNowPlaying(forcePaused: !self.isPlaying)
                }
            }

            // 2. Fetch fast oEmbed title & author (works 100% without Google login!)
            if let oembedURL = URL(string: "https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=\(videoId)&format=json"),
               let (data, _) = try? await URLSession.shared.data(from: oembedURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let title = (obj["title"] as? String) ?? ""
                let author = (obj["author_name"] as? String) ?? ""
                await MainActor.run { [weak self] in
                    guard let self = self, self.currentVideoId == videoId else { return }
                    if !title.isEmpty && (self.currentTitle.isEmpty || self.currentTitle == "Cargando...") {
                        self.currentTitle = title
                    }
                    if !author.isEmpty && (self.currentAuthor.isEmpty || self.currentAuthor == "Lumen") {
                        self.currentAuthor = author
                    }
                    self.saveCurrentHistory(force: false)
                    self.updateNowPlaying(forcePaused: !self.isPlaying)
                }
            }
        }
    }

    private func setupRemoteCommands() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            self?.resume()
            return .success
        }
        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            self?.pause()
            return .success
        }
        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.togglePlayPause()
            return .success
        }
        cc.skipForwardCommand.isEnabled = true
        cc.skipForwardCommand.preferredIntervals = [10]
        cc.skipForwardCommand.addTarget { [weak self] _ in
            self?.skip(by: 10)
            return .success
        }
        cc.skipBackwardCommand.isEnabled = true
        cc.skipBackwardCommand.preferredIntervals = [10]
        cc.skipBackwardCommand.addTarget { [weak self] _ in
            self?.skip(by: -10)
            return .success
        }
        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let posEvent = event as? MPChangePlaybackPositionCommandEvent {
                self?.seek(to: posEvent.positionTime)
                return .success
            }
            return .commandFailed
        }
    }

    private func updateNowPlaying(forcePaused: Bool) {
        guard currentVideoId != nil else { return }
        lastNowPlayingSync = Date()
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentTitle.isEmpty ? "Lumen" : currentTitle,
            MPMediaItemPropertyArtist: currentAuthor.isEmpty ? "Lumen" : currentAuthor,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: clock.currentTime,
            MPMediaItemPropertyPlaybackDuration: clock.duration,
            MPNowPlayingInfoPropertyPlaybackRate: forcePaused ? 0.0 : playbackRate
        ]
        if let artwork = nowPlayingArtwork {
            info[MPMediaItemPropertyArtwork] = artwork
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private static func formatCompactTime(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }
}
