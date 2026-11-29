import SwiftUI
import UIKit
import AVKit
import AVFoundation
import MediaPlayer

// MARK: - Audio Session Manager (.playback + .moviePlayback for Lock Screen & PiP)

final class LumenAudioSession {
    static let shared = LumenAudioSession()
    private var configured = false

    private init() {}

    func configureIfNeeded() {
        let session = AVAudioSession.sharedInstance()
        if !configured || session.category != .playback {
            do {
                try session.setCategory(.playback, mode: .moviePlayback, options: [])
                configured = true
            } catch {
                // Retry on next playback activation
            }
        }
        ensureActive()
    }

    func ensureActive() {
        let session = AVAudioSession.sharedInstance()
        if !configured || session.category != .playback {
            try? session.setCategory(.playback, mode: .moviePlayback, options: [])
            configured = true
        }
        try? session.setActive(true, options: [])
    }
}

// MARK: - Single Predictable Player Mode State Machine

enum LumenPlayerMode: String, Equatable {
    case hidden
    case mini
    case expanded
    case fullscreen
    case pip
}

// MARK: - Isolated High-Frequency Clock (Prevents ContentView / WebView / Dock Redraws at 120Hz)

final class LumenPlaybackClock: ObservableObject {
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
}

// MARK: - Single Persistent Hardware Video Surface View (Reparented Without Destroying AVPlayerLayer)

final class LumenVideoSurfaceView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }

    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = false
        playerLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - Indestructible Persistent Singleton Engine (Completely Outside SwiftUI View Hierarchy)

final class LumenPlaybackEngine: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    static let shared = LumenPlaybackEngine()

    @Published private(set) var mode: LumenPlayerMode = .hidden
    @Published private(set) var isLoading = false
    @Published private(set) var isBuffering = false
    @Published private(set) var isPlaying = false
    @Published private(set) var isCompactPiPAnchor = false
    @Published private(set) var isAspectFill = false
    @Published private(set) var currentVideoId: String?
    @Published private(set) var currentTitle: String = ""
    @Published private(set) var currentAuthor: String = ""
    @Published var selectedQuality: LumenQuality = .p720
    @Published private(set) var activeQualityBadge: String = "720p"
    @Published private(set) var availableQualities: [LumenQuality] = [.p1080, .p720, .p480, .p360, .auto]

    /// High-frequency scrubber clock isolated from structural layout views.
    let clock = LumenPlaybackClock()

    /// Immortal AVPlayer and AVPlayerLayer surface — NEVER destroyed or reset by SwiftUI view transitions.
    let player = AVPlayer()
    let videoSurface = LumenVideoSurfaceView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
    private(set) var pipController: AVPictureInPictureController?

    var isVisible: Bool { mode != .hidden }
    var isMini: Bool { mode == .mini }
    var isExpanded: Bool { mode == .expanded }
    var isFullscreen: Bool { mode == .fullscreen }
    var isPiP: Bool { mode == .pip }
    var showsExpandedSurface: Bool { mode == .expanded || mode == .fullscreen || mode == .pip }
    var isPiPSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    // Callbacks wired by LumenWebModel
    var onToast: ((String) -> Void)?
    var onWebPlayerVisibilityChange: ((Bool) -> Void)?
    var onPlaybackStateChanged: ((Bool) -> Void)?
    var onHistoryPing: ((String, Double, Double, Bool) -> Void)?
    var onPiPClosedPauseWebView: (() -> Void)?
    var onRequestVideoDetailRoute: ((String) -> Void)?

    // Internal serial generation & recovery state
    private var generation: UInt64 = 0
    private var currentSource: LumenVideoSource?
    private var loadedQuality: LumenQuality?
    private var actualVideoSize: CGSize = .zero
    private var didHandleReadyForCurrentItem = false
    private var isAwaitingSwitchSeek = false
    private var unmuteSafetyWork: DispatchWorkItem?
    private var qualityDebounceWork: DispatchWorkItem?

    private var resolveTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var warmQualitiesTask: Task<Void, Never>?
    private var sponsorTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var trackSizeTask: Task<Void, Never>?

    // Watchdog (2.5s real progress monitor)
    private var watchdogTimer: Timer?
    private var watchdogLastTime: Double = -1
    private var watchdogStallCount = 0
    private var isInBackground = false

    // Observers
    private var timeObserver: Any?
    private var timeControlObserver: NSKeyValueObservation?
    private var statusObserver: NSKeyValueObservation?
    private var presentationSizeObserver: NSKeyValueObservation?
    private var backgroundObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var activeObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?

    // Playback preferences & runtime metadata
    private var sponsorSegments: [LumenSponsorSegment] = []
    private var skippedSponsorIDs: Set<String> = []
    private var sponsorBlockEnabled = true
    private var preferredRate: Float = 1.0
    private var autoPiPEnabled = true
    private var isPausedByUser = false
    private var pipRestoredToUI = false
    private var lastValidSeconds: Double = 0
    private var lastHistoryPingSecond: Double = -10
    private var currentArtwork: MPMediaItemArtwork?

    private override init() {
        super.init()
        LumenAudioSession.shared.configureIfNeeded()
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.automaticallyWaitsToMinimizeStalling = true
        player.preventsDisplaySleepDuringVideoPlayback = true
        videoSurface.playerLayer.player = player

        setupPiPIfSupported()
        setupPlayerObservers()
        setupLifecycleObservers()
        setupRemoteCommands()
        logCheck("ENGINE_INIT singleton=ready pipSupported=\(isPiPSupported)")
    }

    deinit {
        stopWatchdog()
        cancelAsyncWork()
        if let obs = timeObserver { player.removeTimeObserver(obs) }
        timeControlObserver?.invalidate()
        statusObserver?.invalidate()
        presentationSizeObserver?.invalidate()
        for obs in [backgroundObserver, foregroundObserver, activeObserver, interruptionObserver, routeChangeObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    // MARK: - Instrumented Diagnostic Logger

    private func logCheck(_ message: String) {
        #if DEBUG
        print("[LUMEN_PLAYER_CHECK] \(message)")
        #endif
    }

    // MARK: - Persistent Surface Reparenting (Zero AVPlayerLayer Destruction!)

    func attachSurface(to container: UIView) {
        let targetGravity: AVLayerVideoGravity = (mode == .fullscreen && isAspectFill) ? .resizeAspectFill : .resizeAspect
        if videoSurface.playerLayer.videoGravity != targetGravity {
            videoSurface.playerLayer.videoGravity = targetGravity
        }

        if videoSurface.superview !== container {
            videoSurface.removeFromSuperview()
            videoSurface.translatesAutoresizingMaskIntoConstraints = true
            videoSurface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            videoSurface.frame = container.bounds
            container.addSubview(videoSurface)
        } else if videoSurface.frame != container.bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            videoSurface.frame = container.bounds
            CATransaction.commit()
        }

        // Ensure layer is connected when visible in foreground (never leave detached after unlock/PiP!)
        if !isInBackground && videoSurface.playerLayer.player !== player {
            videoSurface.playerLayer.player = player
        }
        pipController?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
    }

    private func setupPiPIfSupported() {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let pip = AVPictureInPictureController(playerLayer: videoSurface.playerLayer)
        pip?.delegate = self
        pip?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
        pip?.requiresLinearPlayback = false
        pipController = pip
    }

    // MARK: - Public Playback Commands

    func openVideo(
        videoId: String,
        autoPiP: Bool,
        sponsorBlock: Bool,
        playbackRate: Double,
        preferredQuality: LumenQuality
    ) {
        if currentVideoId == videoId && isVisible {
            if mode == .mini {
                restoreFromMini(syncDetailRoute: false)
            } else {
                onWebPlayerVisibilityChange?(true)
                ensureActivePlaybackIfNotPaused()
            }
            return
        }

        cancelAsyncWork()
        let token = bumpGeneration()

        currentVideoId = videoId
        currentSource = nil
        loadedQuality = nil
        sponsorSegments = []
        skippedSponsorIDs = []
        lastHistoryPingSecond = -10
        clock.currentTime = 0
        clock.duration = 0
        lastValidSeconds = 0
        actualVideoSize = .zero
        isPausedByUser = false
        isAspectFill = false
        isCompactPiPAnchor = false
        sponsorBlockEnabled = sponsorBlock
        preferredRate = Float(playbackRate)
        autoPiPEnabled = autoPiP
        selectedQuality = preferredQuality
        activeQualityBadge = preferredQuality.shortBadge

        LumenAudioSession.shared.ensureActive()
        reattachLayerIfForeground()

        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
            mode = .expanded
            isLoading = true
        }
        onWebPlayerVisibilityChange?(true)
        logCheck("OPEN_VIDEO videoId=\(videoId) quality=\(preferredQuality.rawValue)")

        // Non-blocking SponsorBlock fetch (never delays playback startup)
        if sponsorBlock {
            sponsorTask = Task { [weak self] in
                let segments = await LumenSponsorBlockClient.fetchSegments(videoId: videoId)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self = self, self.currentVideoId == videoId else { return }
                    self.sponsorSegments = segments
                }
            }
        }

        resolveTask = Task { [weak self] in
            let source = await LumenStreamResolver.resolve(videoId: videoId, preferVRFirst: false)
            guard !Task.isCancelled else { return }

            await MainActor.run { [weak self] in
                guard let self = self, self.generation == token else { return }
                guard let source = source else {
                    self.isLoading = false
                    self.mode = .hidden
                    self.currentVideoId = nil
                    self.onWebPlayerVisibilityChange?(false)
                    self.onToast?("No se pudo cargar el vídeo")
                    return
                }

                self.currentSource = source
                self.currentTitle = source.title
                self.currentAuthor = source.author
                self.availableQualities = source.availableQualities
                self.loadNowPlayingArtwork(from: source.thumbnailURL)
                self.logCheck("STREAM_RESOLVED videoId=\(videoId) client=\(source.clientLabel) qualities=\(source.availableQualities.map(\.shortBadge).joined(separator: ","))")

                self.loadQualityItem(
                    from: source,
                    quality: self.selectedQuality,
                    resumeAtSeconds: 0,
                    shouldPlay: true,
                    showToast: false
                )
            }
        }
    }

    func selectQuality(_ quality: LumenQuality) {
        selectedQuality = quality
        activeQualityBadge = quality.shortBadge

        guard let source = currentSource, isVisible else { return }
        if loadedQuality == quality && player.currentItem?.status == .readyToPlay && player.timeControlStatus == .playing {
            onToast?("Calidad: \(activeQualityBadge)")
            return
        }

        let liveSec = currentLivePlaybackSeconds()
        if liveSec > 0.2 { lastValidSeconds = liveSec }
        let targetSec = lastValidSeconds
        let shouldPlay = !isPausedByUser

        qualityDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isVisible, self.currentSource?.videoId == source.videoId else { return }
            self.isBuffering = true
            self.logCheck("QUALITY_SWITCH_REQUEST target=\(quality.rawValue) at=\(String(format: "%.2f", targetSec))s")
            self.loadQualityItem(
                from: source,
                quality: quality,
                resumeAtSeconds: targetSec,
                shouldPlay: shouldPlay,
                showToast: true
            )
        }
        qualityDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60), execute: work)
    }

    // MARK: - Mode Transitions (Zero AVPlayer Teardown, Zero Playback Interruption)

    func minimizeToMini() {
        guard isVisible, mode != .mini else { return }
        if mode == .fullscreen {
            isAspectFill = false
            LumenAppDelegate.applyOrientation(.portrait)
        }
        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
            mode = .mini
        }
        onWebPlayerVisibilityChange?(false)
        ensureActivePlaybackIfNotPaused()
        logCheck("MODE_MINI t=\(String(format: "%.2f", currentLivePlaybackSeconds()))s playing=\(!isPausedByUser)")
    }

    func restoreFromMini(syncDetailRoute: Bool = true) {
        guard isVisible else { return }
        reattachLayerIfForeground()
        if syncDetailRoute, let vid = currentVideoId {
            onRequestVideoDetailRoute?(vid)
        }
        withAnimation(.interactiveSpring(response: 0.30, dampingFraction: 0.88)) {
            mode = .expanded
        }
        onWebPlayerVisibilityChange?(true)
        ensureActivePlaybackIfNotPaused()
        logCheck("MODE_EXPANDED_RESTORE t=\(String(format: "%.2f", currentLivePlaybackSeconds()))s")
    }

    func enterFullscreen() {
        guard isVisible, mode != .fullscreen else { return }
        reattachLayerIfForeground()
        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
            mode = .fullscreen
        }
        LumenAppDelegate.applyOrientation(.landscape)
        ensureActivePlaybackIfNotPaused()
        logCheck("MODE_FULLSCREEN_ENTER t=\(String(format: "%.2f", currentLivePlaybackSeconds()))s")
    }

    func exitFullscreen() {
        guard mode == .fullscreen else { return }
        isAspectFill = false
        videoSurface.playerLayer.videoGravity = .resizeAspect
        if let vid = currentVideoId {
            onRequestVideoDetailRoute?(vid)
        }
        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
            mode = .expanded
        }
        LumenAppDelegate.applyOrientation(.portrait)
        ensureActivePlaybackIfNotPaused()
        logCheck("MODE_FULLSCREEN_EXIT t=\(String(format: "%.2f", currentLivePlaybackSeconds()))s")
    }

    func toggleFullscreen() {
        if mode == .fullscreen { exitFullscreen() } else { enterFullscreen() }
    }

    func toggleAspectFill() {
        guard mode == .fullscreen else { return }
        isAspectFill.toggle()
        videoSurface.playerLayer.videoGravity = isAspectFill ? .resizeAspectFill : .resizeAspect
        onToast?(isAspectFill ? "Pantalla completa 6.9\"" : "Ajuste original 16:9")
    }

    func startPictureInPicture() {
        guard let pip = pipController, pip.isPictureInPicturePossible else {
            onToast?("PiP no disponible todavía")
            return
        }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
            return
        }
        if mode == .fullscreen {
            isAspectFill = false
            mode = .expanded
            LumenAppDelegate.applyOrientation(.portrait)
        }
        pipRestoredToUI = false
        isCompactPiPAnchor = true
        reattachLayerIfForeground()
        videoSurface.playerLayer.videoGravity = .resizeAspect

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { [weak self] in
            self?.pipController?.startPictureInPicture()
        }
    }

    // MARK: - Transport Controls (Zero Freeze After Pause!)

    func togglePlayPause() {
        if player.timeControlStatus == .playing && !isPausedByUser {
            pause()
        } else {
            resume()
        }
    }

    func resume() {
        guard isVisible else { return }
        isPausedByUser = false
        LumenAudioSession.shared.ensureActive()
        reattachLayerIfForeground()

        // If item failed or dropped while paused for a long time, re-resolve seamlessly at exact second!
        if player.currentItem == nil || player.currentItem?.status == .failed {
            logCheck("RESUME_RECOVER_FAILED_ITEM at=\(String(format: "%.2f", lastValidSeconds))s")
            reExtractAndRecover(atSeconds: lastValidSeconds, preferVRFirst: false)
            return
        }

        player.playImmediately(atRate: preferredRate)
        startWatchdog()
        updateNowPlayingInfo()
        logCheck("RESUME t=\(String(format: "%.2f", currentLivePlaybackSeconds()))s")
    }

    func pause() {
        isPausedByUser = true
        stopWatchdog()
        player.pause()
        player.rate = 0
        updateNowPlayingInfo()
        logCheck("PAUSE t=\(String(format: "%.2f", currentLivePlaybackSeconds()))s")
    }

    func seek(to seconds: Double) {
        guard isVisible else { return }
        let clamped = max(0, clock.duration > 0 ? min(seconds, clock.duration) : seconds)
        clock.currentTime = clamped
        lastValidSeconds = clamped
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.currentItem?.cancelPendingSeeks()
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self, self.isVisible, !self.isPausedByUser else { return }
                LumenAudioSession.shared.ensureActive()
                self.player.playImmediately(atRate: self.preferredRate)
                self.startWatchdog()
            }
        }
    }

    func seekBy(_ delta: Double) {
        let base = currentLivePlaybackSeconds()
        seek(to: (base > 0 ? base : clock.currentTime) + delta)
    }

    func updateConfig(sponsorBlock: Bool, playbackRate: Double, autoPiP: Bool, preferredQuality: LumenQuality) {
        sponsorBlockEnabled = sponsorBlock
        preferredRate = Float(playbackRate)
        autoPiPEnabled = autoPiP
        if selectedQuality != preferredQuality { selectedQuality = preferredQuality }
        if #available(iOS 16.0, *) { player.defaultRate = Float(playbackRate) }
        if player.timeControlStatus == .playing { player.rate = Float(playbackRate) }
        pipController?.canStartPictureInPictureAutomaticallyFromInline = autoPiP
    }

    func syncWebFallbackBadge(_ label: String) {
        guard !isVisible else { return }
        if activeQualityBadge != label { activeQualityBadge = label }
    }

    func close() {
        if let vid = currentVideoId {
            let sec = currentLivePlaybackSeconds()
            if sec > 1.0 { onHistoryPing?(vid, sec, clock.duration, false) }
        }
        if mode == .fullscreen {
            LumenAppDelegate.applyOrientation(.portrait)
        }
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }

        stopWatchdog()
        cancelAsyncWork()
        _ = bumpGeneration()

        isPausedByUser = false
        isCompactPiPAnchor = false
        isAspectFill = false
        player.isMuted = false
        player.pause()
        player.rate = 0
        player.replaceCurrentItem(with: nil)
        currentSource = nil
        loadedQuality = nil
        currentArtwork = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        withAnimation(.easeOut(duration: 0.16)) {
            mode = .hidden
            isLoading = false
            isBuffering = false
            isPlaying = false
        }
        clock.currentTime = 0
        clock.duration = 0
        lastValidSeconds = 0
        actualVideoSize = .zero
        currentVideoId = nil
        onWebPlayerVisibilityChange?(false)
        logCheck("CLOSE_PLAYER")
    }

    // MARK: - Internal Item Loading & In-Memory Quality Switching

    private func bumpGeneration() -> UInt64 {
        generation &+= 1
        watchdogStallCount = 0
        watchdogLastTime = -1
        return generation
    }

    private func cancelAsyncWork() {
        qualityDebounceWork?.cancel()
        qualityDebounceWork = nil
        unmuteSafetyWork?.cancel()
        unmuteSafetyWork = nil
        resolveTask?.cancel()
        resolveTask = nil
        loadTask?.cancel()
        loadTask = nil
        warmQualitiesTask?.cancel()
        warmQualitiesTask = nil
        sponsorTask?.cancel()
        sponsorTask = nil
        trackSizeTask?.cancel()
        trackSizeTask = nil
        statusObserver?.invalidate()
        statusObserver = nil
        presentationSizeObserver?.invalidate()
        presentationSizeObserver = nil

        if let item = player.currentItem {
            item.cancelPendingSeeks()
            (item.asset as? AVURLAsset)?.cancelLoading()
        }
    }

    private func loadQualityItem(
        from source: LumenVideoSource,
        quality: LumenQuality,
        resumeAtSeconds: Double,
        shouldPlay: Bool,
        showToast: Bool,
        forceAdaptivePath: Bool = false,
        forceDirectFallback: Bool = false
    ) {
        loadTask?.cancel()
        trackSizeTask?.cancel()
        unmuteSafetyWork?.cancel()
        statusObserver?.invalidate()
        statusObserver = nil
        presentationSizeObserver?.invalidate()
        presentationSizeObserver = nil

        let token = bumpGeneration()

        loadTask = Task { [weak self] in
            guard let self = self else { return }
            let prepared = await source.prepareStream(
                for: quality,
                forceAdaptivePath: forceAdaptivePath,
                forceDirectFallback: forceDirectFallback
            )
            guard !Task.isCancelled else { return }

            guard let prepared = prepared else {
                await MainActor.run { [weak self] in
                    guard let self = self, self.generation == token else { return }
                    self.reExtractAndRecover(atSeconds: resumeAtSeconds, preferVRFirst: true)
                }
                return
            }

            let asset = prepared.makeAsset()

            await MainActor.run { [weak self] in
                guard let self = self, self.generation == token else {
                    asset.cancelLoading()
                    return
                }
                self.isLoading = false
                self.loadedQuality = quality
                self.installPreparedItem(
                    asset: asset,
                    prepared: prepared,
                    source: source,
                    token: token,
                    resumeAtSeconds: resumeAtSeconds,
                    shouldPlay: shouldPlay
                )
                if showToast {
                    self.onToast?("Calidad: \(prepared.badge)")
                }
                if self.warmQualitiesTask == nil {
                    self.warmQualitiesTask = source.warmAllQualitiesInBackground(excluding: quality)
                }
            }
        }
    }

    private func installPreparedItem(
        asset: AVURLAsset,
        prepared: LumenPreparedStream,
        source: LumenVideoSource,
        token: UInt64,
        resumeAtSeconds: Double,
        shouldPlay: Bool
    ) {
        statusObserver?.invalidate()
        statusObserver = nil
        presentationSizeObserver?.invalidate()
        presentationSizeObserver = nil
        unmuteSafetyWork?.cancel()

        activeQualityBadge = prepared.badge
        actualVideoSize = .zero
        didHandleReadyForCurrentItem = false

        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 12.0

        let titleMeta = AVMutableMetadataItem()
        titleMeta.identifier = .commonIdentifierTitle
        titleMeta.value = source.title as NSString
        let artistMeta = AVMutableMetadataItem()
        artistMeta.identifier = .commonIdentifierArtist
        artistMeta.value = source.author as NSString
        item.externalMetadata = [titleMeta, artistMeta]

        let needsSwitchSeek = resumeAtSeconds > 0.35
        isAwaitingSwitchSeek = needsSwitchSeek

        if needsSwitchSeek {
            // Mute briefly until exact seek completes after .readyToPlay so user never hears 0:00 blip
            player.isMuted = true
            let safety = DispatchWorkItem { [weak self] in
                self?.player.isMuted = false
            }
            unmuteSafetyWork = safety
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: safety)
        } else {
            player.isMuted = false
        }

        statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self = self, self.generation == token else { return }

                if observedItem.status == .failed {
                    self.player.isMuted = false
                    self.logCheck("ITEM_FAILED error=\(observedItem.error?.localizedDescription ?? "unknown")")
                    self.handleWatchdogRecovery(forceReExtract: true)
                    return
                }

                if observedItem.status == .readyToPlay && !self.didHandleReadyForCurrentItem {
                    self.didHandleReadyForCurrentItem = true
                    if observedItem.duration.seconds.isFinite && observedItem.duration.seconds > 0 {
                        self.clock.duration = observedItem.duration.seconds
                    }
                    self.syncRealResolutionBadge(from: observedItem, loadTrackFallback: true)
                    self.updateNowPlayingInfo()

                    if needsSwitchSeek {
                        let target = CMTime(seconds: resumeAtSeconds, preferredTimescale: 600)
                        let tol = CMTime(seconds: 0.20, preferredTimescale: 600)
                        self.player.seek(to: target, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
                            DispatchQueue.main.async {
                                guard let self = self, self.generation == token else { return }
                                self.isAwaitingSwitchSeek = false
                                self.unmuteSafetyWork?.cancel()
                                self.player.isMuted = false
                                self.isBuffering = false
                                if shouldPlay && !self.isPausedByUser {
                                    LumenAudioSession.shared.ensureActive()
                                    self.player.playImmediately(atRate: self.preferredRate)
                                    self.startWatchdog()
                                }
                                self.logCheck("QUALITY_READY badge=\(self.activeQualityBadge) at=\(String(format: "%.2f", self.currentLivePlaybackSeconds()))s")
                            }
                        }
                    } else {
                        self.isBuffering = false
                        if shouldPlay && !self.isPausedByUser {
                            LumenAudioSession.shared.ensureActive()
                            self.player.playImmediately(atRate: self.preferredRate)
                            self.startWatchdog()
                        }
                        self.logCheck("ITEM_READY badge=\(self.activeQualityBadge)")
                    }
                }
            }
        }

        presentationSizeObserver = item.observe(\.presentationSize, options: [.new]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self = self, self.generation == token else { return }
                self.syncRealResolutionBadge(from: observedItem, loadTrackFallback: false)
            }
        }

        // Replace item on the SINGLE persistent AVPlayer and start loading immediately
        if let prev = player.currentItem {
            prev.cancelPendingSeeks()
            (prev.asset as? AVURLAsset)?.cancelLoading()
        }
        reattachLayerIfForeground()
        player.replaceCurrentItem(with: item)
        if #available(iOS 16.0, *) { player.defaultRate = preferredRate }
        pipController?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled

        if shouldPlay && !isPausedByUser {
            LumenAudioSession.shared.ensureActive()
            player.playImmediately(atRate: preferredRate)
            startWatchdog()
        }
    }

    // MARK: - 2.5-Second Continuous Freeze Watchdog & Self-Healing Re-Extractor

    private func startWatchdog() {
        stopWatchdog()
        guard isVisible, !isPausedByUser else { return }
        watchdogLastTime = currentLivePlaybackSeconds()

        let timer = Timer(timeInterval: 2.5, repeats: true) { [weak self] _ in
            self?.evaluateWatchdogTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    private func stopWatchdog() {
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    private func evaluateWatchdogTick() {
        guard isVisible, !isPausedByUser, !isLoading else {
            stopWatchdog()
            return
        }

        let liveSec = currentLivePlaybackSeconds()
        let itemFailed = (player.currentItem?.status == .failed)
        let advanced = (watchdogLastTime >= 0) && (abs(liveSec - watchdogLastTime) >= 0.25)

        if !itemFailed && advanced && player.timeControlStatus == .playing {
            watchdogLastTime = liveSec
            watchdogStallCount = 0
            return
        }

        watchdogLastTime = liveSec
        handleWatchdogRecovery(forceReExtract: itemFailed)
    }

    private func handleWatchdogRecovery(forceReExtract: Bool) {
        guard isVisible, !isPausedByUser else { return }
        let liveSec = max(currentLivePlaybackSeconds(), lastValidSeconds)
        watchdogStallCount += 1
        logCheck("WATCHDOG_RECOVERY attempt=\(watchdogStallCount) forceReExtract=\(forceReExtract) t=\(String(format: "%.2f", liveSec))s")

        if !forceReExtract && watchdogStallCount == 1, let item = player.currentItem, item.status == .readyToPlay {
            // Attempt 1: Fast decoder nudge + layer re-verify without reloading stream
            reattachLayerIfForeground()
            LumenAudioSession.shared.ensureActive()
            item.cancelPendingSeeks()
            let target = CMTime(seconds: liveSec, preferredTimescale: 600)
            let tol = CMTime(seconds: 0.25, preferredTimescale: 600)
            player.seek(to: target, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self = self, self.isVisible, !self.isPausedByUser else { return }
                    self.player.playImmediately(atRate: self.preferredRate)
                }
            }
            return
        }

        if watchdogStallCount <= 2 {
            // Attempt 2: Full fresh InnerTube re-extraction (switches IOS <-> ANDROID_VR to defeat 403/expiry!)
            let preferVR = (currentSource?.clientLabel == "IOS")
            reExtractAndRecover(atSeconds: liveSec, preferVRFirst: preferVR)
        } else if watchdogStallCount == 3, let source = currentSource {
            // Attempt 3: Direct HTTPS / progressive fallback at exact second
            loadQualityItem(
                from: source,
                quality: selectedQuality,
                resumeAtSeconds: liveSec,
                shouldPlay: true,
                showToast: false,
                forceDirectFallback: true
            )
        } else {
            // Prevent runaway network loops if device is completely offline
            stopWatchdog()
            isBuffering = false
        }
    }

    private func reExtractAndRecover(atSeconds resumeSec: Double, preferVRFirst: Bool) {
        guard let vid = currentVideoId, isVisible else { return }
        resolveTask?.cancel()
        let token = bumpGeneration()
        isBuffering = true

        resolveTask = Task { [weak self] in
            let fresh = await LumenStreamResolver.resolve(videoId: vid, preferVRFirst: preferVRFirst)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self = self, self.generation == token, let fresh = fresh else {
                    self?.isBuffering = false
                    return
                }
                self.currentSource = fresh
                self.availableQualities = fresh.availableQualities
                self.logCheck("WATCHDOG_REEXTRACTED client=\(fresh.clientLabel) resumeAt=\(String(format: "%.2f", resumeSec))s")
                self.loadQualityItem(
                    from: fresh,
                    quality: self.selectedQuality,
                    resumeAtSeconds: resumeSec,
                    shouldPlay: !self.isPausedByUser,
                    showToast: false
                )
            }
        }
    }

    // MARK: - Lock Screen & Background / Foreground Lifecycle (Apple QA1668)

    private func setupLifecycleObservers() {
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleDidEnterBackground()
        }

        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleWillEnterForeground()
        }

        activeObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleWillEnterForeground()
        }
    }

    func handleDidEnterBackground() {
        isInBackground = true
        guard isVisible else { return }
        let pipRunning = pipController?.isPictureInPictureActive == true
        if !pipRunning {
            // Detach AVPlayerLayer while screen is locked so iOS keeps audio alive and NEVER freezes VideoToolbox decoder!
            videoSurface.playerLayer.player = nil
            LumenAudioSession.shared.ensureActive()
            logCheck("LOCK_SCREEN_BACKGROUND layer=detached pipActive=false t=\(String(format: "%.2f", currentLivePlaybackSeconds()))s")
        } else {
            logCheck("BACKGROUND_PIP_ACTIVE layer=kept")
        }
    }

    func handleWillEnterForeground() {
        let wasBackground = isInBackground
        isInBackground = false
        guard isVisible else { return }

        reattachLayerIfForeground()
        if wasBackground {
            logCheck("UNLOCK_FOREGROUND layer=reattached t=\(String(format: "%.2f", currentLivePlaybackSeconds()))s")
        }
        ensureActivePlaybackIfNotPaused()
    }

    private func reattachLayerIfForeground() {
        guard !isInBackground else { return }
        if videoSurface.playerLayer.player !== player {
            videoSurface.playerLayer.player = player
        }
        videoSurface.setNeedsLayout()
        videoSurface.layoutIfNeeded()
    }

    private func ensureActivePlaybackIfNotPaused() {
        guard isVisible, !isPausedByUser else { return }
        LumenAudioSession.shared.ensureActive()
        reattachLayerIfForeground()
        if player.timeControlStatus != .playing {
            player.playImmediately(atRate: preferredRate)
        }
        startWatchdog()
    }

    // MARK: - AVPlayer Observers

    private func setupPlayerObservers() {
        timeControlObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let status = p.timeControlStatus
                let playing = (status == .playing)
                let waiting = (status == .waitingToPlayAtSpecifiedRate) || self.isAwaitingSwitchSeek

                if self.isBuffering != waiting { self.isBuffering = waiting }
                if self.isPlaying != playing {
                    self.isPlaying = playing
                    self.onPlaybackStateChanged?(playing)
                    self.updateNowPlayingInfo()
                }

                if (playing || waiting) && self.isVisible && !self.isPausedByUser && self.watchdogTimer == nil {
                    self.startWatchdog()
                }
            }
        }

        // Updates ONLY isolated `clock` (zero full-app redraws at 120Hz!)
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self else { return }
            let sec = CMTimeGetSeconds(time)
            guard sec.isFinite && sec >= 0 else { return }

            if !self.isAwaitingSwitchSeek {
                self.clock.currentTime = sec
                if sec > 0.2 { self.lastValidSeconds = sec }
            }
            if let dur = self.player.currentItem?.duration.seconds, dur.isFinite, dur > 0 {
                if abs(self.clock.duration - dur) > 0.5 { self.clock.duration = dur }
            }

            if self.actualVideoSize.height <= 60 {
                self.syncRealResolutionBadge(from: self.player.currentItem, loadTrackFallback: false)
            }

            // SponsorBlock auto-skip
            if self.sponsorBlockEnabled && !self.sponsorSegments.isEmpty && !self.isAwaitingSwitchSeek {
                for seg in self.sponsorSegments {
                    if self.skippedSponsorIDs.contains(seg.id) { continue }
                    if sec >= seg.start && sec < seg.end - 0.4 {
                        self.skippedSponsorIDs.insert(seg.id)
                        let target = CMTime(seconds: seg.end, preferredTimescale: 600)
                        self.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                        self.onToast?("Sponsor saltado (+\(Int(seg.end - sec))s)")
                        break
                    }
                }
            }

            // Real-time YouTube account watch history ping
            if let vid = self.currentVideoId, self.isPlaying && !self.isAwaitingSwitchSeek {
                let validDur = self.clock.duration > 0 ? self.clock.duration : 0
                if (self.lastHistoryPingSecond < 0 && sec >= 1.5) || (sec - self.lastHistoryPingSecond >= 12.0) {
                    let isInitial = self.lastHistoryPingSecond < 0
                    self.lastHistoryPingSecond = sec
                    self.onHistoryPing?(vid, sec, validDur, isInitial)
                }
            }
        }

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let info = note.userInfo,
                  let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeVal),
                  type == .ended else { return }
            let optVal = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let opts = AVAudioSession.InterruptionOptions(rawValue: optVal)
            if opts.contains(.shouldResume) && self.isVisible && !self.isPausedByUser {
                self.ensureActivePlaybackIfNotPaused()
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let reasonVal = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonVal) else { return }
            if reason == .oldDeviceUnavailable { self.pause() }
        }
    }

    private func currentLivePlaybackSeconds() -> Double {
        let sec = CMTimeGetSeconds(player.currentTime())
        return (sec.isFinite && sec >= 0) ? sec : lastValidSeconds
    }

    private func syncRealResolutionBadge(from item: AVPlayerItem?, loadTrackFallback: Bool) {
        guard let item = item else { return }
        let size = item.presentationSize
        if size.height > 60 {
            actualVideoSize = size
            let realBadge = LumenQuality.badge(forDecodedHeight: Int(size.height.rounded()))
            if activeQualityBadge != realBadge { activeQualityBadge = realBadge }
            return
        }
        guard loadTrackFallback,
              let videoTrack = item.tracks.compactMap({ $0.assetTrack }).first(where: { $0.mediaType == .video }) else { return }
        trackSizeTask?.cancel()
        trackSizeTask = Task { [weak self] in
            if let trackSize = try? await videoTrack.load(.naturalSize), trackSize.height > 60 {
                await MainActor.run { [weak self] in
                    guard let self = self else { return }
                    self.actualVideoSize = trackSize
                    let realBadge = LumenQuality.badge(forDecodedHeight: Int(trackSize.height.rounded()))
                    if self.activeQualityBadge != realBadge { self.activeQualityBadge = realBadge }
                }
            }
        }
    }

    // MARK: - Lock Screen Now Playing & Remote Commands

    private func setupRemoteCommands() {
        let cmd = MPRemoteCommandCenter.shared()
        cmd.playCommand.isEnabled = true
        cmd.playCommand.addTarget { [weak self] _ in
            guard let self = self, self.isVisible else { return .noActionableNowPlayingItem }
            self.resume()
            return .success
        }
        cmd.pauseCommand.isEnabled = true
        cmd.pauseCommand.addTarget { [weak self] _ in
            guard let self = self, self.isVisible else { return .noActionableNowPlayingItem }
            self.pause()
            return .success
        }
        cmd.togglePlayPauseCommand.isEnabled = true
        cmd.togglePlayPauseCommand.addTarget { [weak self] _ in
            guard let self = self, self.isVisible else { return .noActionableNowPlayingItem }
            self.togglePlayPause()
            return .success
        }
        cmd.skipForwardCommand.isEnabled = true
        cmd.skipForwardCommand.preferredIntervals = [10]
        cmd.skipForwardCommand.addTarget { [weak self] _ in
            guard let self = self, self.isVisible else { return .noActionableNowPlayingItem }
            self.seekBy(10)
            return .success
        }
        cmd.skipBackwardCommand.isEnabled = true
        cmd.skipBackwardCommand.preferredIntervals = [10]
        cmd.skipBackwardCommand.addTarget { [weak self] _ in
            guard let self = self, self.isVisible else { return .noActionableNowPlayingItem }
            self.seekBy(-10)
            return .success
        }
        cmd.changePlaybackPositionCommand.isEnabled = true
        cmd.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self = self, self.isVisible,
                  let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self.seek(to: posEvent.positionTime)
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard isVisible else { return }
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = currentTitle
        info[MPMediaItemPropertyArtist] = currentAuthor
        if let art = currentArtwork { info[MPMediaItemPropertyArtwork] = art }
        let elapsed = currentLivePlaybackSeconds()
        if elapsed.isFinite { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed }
        if clock.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = clock.duration }
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(preferredRate) : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func loadNowPlayingArtwork(from url: URL?) {
        artworkTask?.cancel()
        currentArtwork = nil
        guard let url = url else { return }
        artworkTask = Task { [weak self] in
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard !Task.isCancelled, let img = UIImage(data: data) else { return }
                let artwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                await MainActor.run { [weak self] in
                    self?.currentArtwork = artwork
                    self?.updateNowPlayingInfo()
                }
            } catch {}
        }
    }

    // MARK: - AVPictureInPictureControllerDelegate (Compact PiP + Instant Pause on X + Zero-Freeze Restore)

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            self.pipRestoredToUI = false
            self.mode = .pip
            self.logCheck("PIP_WILL_START")
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            self.mode = .pip
            self.isCompactPiPAnchor = false
            self.logCheck("PIP_STARTED")
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        DispatchQueue.main.async {
            self.pipRestoredToUI = false
            self.isCompactPiPAnchor = false
            if self.mode == .pip { self.mode = .expanded }
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        DispatchQueue.main.async {
            self.pipRestoredToUI = true
            self.isCompactPiPAnchor = false
            self.isAspectFill = false
            LumenAppDelegate.applyOrientation(.portrait)

            if let vid = self.currentVideoId {
                self.onRequestVideoDetailRoute?(vid)
            }
            self.mode = .expanded
            self.onWebPlayerVisibilityChange?(true)
            self.reattachLayerIfForeground()

            DispatchQueue.main.async {
                self.videoSurface.superview?.layoutIfNeeded()
                self.videoSurface.layoutIfNeeded()
                completionHandler(true)
                self.ensureActivePlaybackIfNotPaused()
                self.logCheck("PIP_RESTORED_TO_EXPANDED t=\(String(format: "%.2f", self.currentLivePlaybackSeconds()))s")
            }
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            let restored = self.pipRestoredToUI
            self.pipRestoredToUI = false
            self.isCompactPiPAnchor = false

            if !restored {
                // User pressed 'X' on PiP -> immediately silence and pause!
                self.pause()
                self.onPiPClosedPauseWebView?()
                if self.mode == .pip { self.mode = .expanded }
                self.logCheck("PIP_CLOSED_BY_X paused=true")
            } else {
                // Re-attach layer and arm watchdog so returning after long PiP NEVER freezes!
                self.reattachLayerIfForeground()
                self.ensureActivePlaybackIfNotPaused()
            }
        }
    }
}
