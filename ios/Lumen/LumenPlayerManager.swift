import SwiftUI
import UIKit
import AVKit
import AVFoundation
import MediaPlayer

// MARK: - Single Predictable Player State Machine

enum PlayerState: Equatable {
    case hidden
    case mini
    case expanded
    case fullscreen
    case pip
}

// MARK: - Isolated High-Frequency Playback Clock (Zero Full-App SwiftUI Redraws!)

final class LumenPlaybackClock: ObservableObject {
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
}

// MARK: - LumenPlayerManager (Zero-Deadlock Quality Switching, Non-Blocking Startup, Single AVPlayer)

final class LumenPlayerManager: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published private(set) var state: PlayerState = .hidden
    @Published private(set) var isLoading = false
    @Published private(set) var isBuffering = false
    @Published private(set) var isPlaying = false
    @Published private(set) var isCompactPiPAnchor = false
    @Published private(set) var isAspectFill = false
    @Published private(set) var currentVideoId: String?
    @Published private(set) var currentTitle: String = ""
    @Published private(set) var currentAuthor: String = ""
    @Published var selectedQuality: VideoQuality = .p720
    @Published private(set) var activeQualityBadge: String = "720p"
    @Published private(set) var availableQualities: [VideoQuality] = [.p1080, .p720, .p480, .p360, .auto]

    /// High-frequency clock isolated from ContentView / WebView / Dock so UI runs at locked 120Hz!
    let clock = LumenPlaybackClock()

    var isVisible: Bool { state != .hidden }
    var isMini: Bool { state == .mini }
    var isExpanded: Bool { state == .expanded }
    var isFullscreen: Bool { state == .fullscreen }
    var isPiP: Bool { state == .pip }
    var showsExpandedSurface: Bool { state == .expanded || state == .fullscreen || state == .pip }
    var isPiPSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    let player = AVPlayer()
    private(set) var pipController: AVPictureInPictureController?
    weak var playerLayerView: LumenPlayerLayerView?

    private var generation: UInt64 = 0
    private var qualityDebounceWork: DispatchWorkItem?
    private var transitionGuardWork: DispatchWorkItem?
    private var stallWatchdogWork: DispatchWorkItem?
    private var stallRecoveryAttempts = 0
    private var stallReferenceTimeSeconds: Double = 0

    private let fallbackLoader = FallbackHLSResourceLoader()
    private var currentResolvedStream: ResolvedYouTubeStream?
    private var loadedQuality: VideoQuality?
    private var didRefreshStreamOnFailure = false
    private var didHandleReadyForItem = false
    private var actualVideoSize: CGSize = .zero

    private var resolveTask: Task<Void, Never>?
    private var sponsorTask: Task<Void, Never>?
    private var loadItemTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var trackSizeTask: Task<Void, Never>?

    private var timeObserver: Any?
    private var rateObserver: NSKeyValueObservation?
    private var statusObserver: NSKeyValueObservation?
    private var presentationSizeObserver: NSKeyValueObservation?
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?

    private var sponsorSegments: [SponsorSegment] = []
    private var skippedSponsorIDs: Set<String> = []
    private var sponsorBlockEnabled = true
    private var preferredRate: Float = 1.0
    private var autoPiPEnabled = true
    private var isPausedByUser = false
    private var wasPlayingBeforeTransition = false
    private var pipRestoredToUI = false
    private var lastValidTimeSeconds: Double = 0
    private var lastReportedHistorySecond: Double = -10
    private var currentArtwork: MPMediaItemArtwork?

    var onToast: ((String) -> Void)?
    var onWebPlayerVisibilityChange: ((Bool) -> Void)?
    var onPlaybackStateChanged: ((Bool) -> Void)?
    var onHistoryPing: ((String, Double, Double, Bool) -> Void)?
    var onPiPClosedPauseWebView: (() -> Void)?
    var onRequestVideoDetailRoute: ((String) -> Void)?

    override init() {
        super.init()
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.automaticallyWaitsToMinimizeStalling = true
        player.preventsDisplaySleepDuringVideoPlayback = true
        setupObservers()
        setupRemoteCommands()
    }

    deinit {
        qualityDebounceWork?.cancel()
        transitionGuardWork?.cancel()
        stallWatchdogWork?.cancel()
        resolveTask?.cancel()
        sponsorTask?.cancel()
        loadItemTask?.cancel()
        prefetchTask?.cancel()
        artworkTask?.cancel()
        trackSizeTask?.cancel()
        if let obs = timeObserver { player.removeTimeObserver(obs) }
        rateObserver?.invalidate()
        statusObserver?.invalidate()
        presentationSizeObserver?.invalidate()
        if let obs = interruptionObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = routeChangeObserver { NotificationCenter.default.removeObserver(obs) }
    }

    // MARK: - Layer & PiP Binding

    func attachPlayerLayerView(_ view: LumenPlayerLayerView) {
        let targetGravity: AVLayerVideoGravity = (state == .fullscreen && isAspectFill) ? .resizeAspectFill : .resizeAspect
        if view.playerLayer.videoGravity != targetGravity {
            view.playerLayer.videoGravity = targetGravity
        }
        if playerLayerView === view && pipController != nil {
            if pipController?.canStartPictureInPictureAutomaticallyFromInline != autoPiPEnabled {
                pipController?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
            }
            return
        }
        playerLayerView = view
        view.playerLayer.player = player

        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if pipController?.playerLayer !== view.playerLayer {
            let pip = AVPictureInPictureController(playerLayer: view.playerLayer)
            pip?.delegate = self
            pip?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled
            pip?.requiresLinearPlayback = false
            pipController = pip
        }
    }

    // MARK: - State Transitions

    func openVideo(
        videoId: String,
        autoPiP: Bool,
        sponsorBlock: Bool,
        playbackRate: Double,
        preferredQuality: VideoQuality
    ) {
        if currentVideoId == videoId && isVisible {
            if state == .mini {
                expandFromMini(triggerRouteSync: false)
            } else {
                onWebPlayerVisibilityChange?(true)
            }
            return
        }

        cancelPendingWorkAndMedia()
        let token = nextGeneration()

        currentVideoId = videoId
        currentResolvedStream = nil
        loadedQuality = nil
        didRefreshStreamOnFailure = false
        sponsorSegments = []
        skippedSponsorIDs = []
        lastReportedHistorySecond = -10
        clock.currentTime = 0
        clock.duration = 0
        lastValidTimeSeconds = 0
        actualVideoSize = .zero
        isPausedByUser = false
        isAspectFill = false
        isCompactPiPAnchor = false
        sponsorBlockEnabled = sponsorBlock
        preferredRate = Float(playbackRate)
        autoPiPEnabled = autoPiP
        selectedQuality = preferredQuality
        activeQualityBadge = preferredQuality.shortBadge

        LocalHLSServer.shared.startIfNeeded()
        AudioSessionManager.shared.ensureActive()

        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
            state = .expanded
            isLoading = true
        }
        onWebPlayerVisibilityChange?(true)

        // Fire-and-forget SponsorBlock fetch so it NEVER delays video playback by even 1ms!
        if sponsorBlock {
            sponsorTask = Task { [weak self] in
                let segments = await SponsorBlockClient.fetchSegments(videoId: videoId)
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self = self, self.currentVideoId == videoId else { return }
                    self.sponsorSegments = segments
                }
            }
        }

        resolveTask = Task { [weak self] in
            let resolved = await YouTubeNativeExtractor.resolveStream(videoId: videoId)
            guard !Task.isCancelled else { return }

            await MainActor.run { [weak self] in
                guard let self = self, self.generation == token else { return }
                guard let resolved = resolved else {
                    self.isLoading = false
                    self.state = .hidden
                    self.currentVideoId = nil
                    self.onWebPlayerVisibilityChange?(false)
                    return
                }

                self.currentResolvedStream = resolved
                self.currentTitle = resolved.title
                self.currentAuthor = resolved.author
                self.availableQualities = resolved.availableQualities
                self.loadNowPlayingArtwork(from: resolved.thumbnailURL)

                self.loadPlayerItemAsync(
                    from: resolved,
                    quality: self.selectedQuality,
                    seekTo: nil,
                    shouldPlay: true,
                    showQualityToast: false
                )
            }
        }
    }

    func selectQuality(_ quality: VideoQuality) {
        selectedQuality = quality
        activeQualityBadge = quality.shortBadge

        guard let stream = currentResolvedStream, isVisible else { return }
        if loadedQuality == quality && player.currentItem?.status == .readyToPlay && player.timeControlStatus == .playing {
            onToast?("Calidad: \(activeQualityBadge)")
            return
        }

        let liveSec = CMTimeGetSeconds(player.currentTime())
        if liveSec.isFinite && liveSec > 0.2 {
            lastValidTimeSeconds = liveSec
        }
        let resumeSec = lastValidTimeSeconds
        let shouldPlay = !isPausedByUser

        qualityDebounceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isVisible, self.currentResolvedStream?.videoId == stream.videoId else { return }
            self.didRefreshStreamOnFailure = false
            self.isBuffering = true
            let resumeTime: CMTime? = resumeSec > 0.25 ? CMTime(seconds: resumeSec, preferredTimescale: 600) : nil
            self.loadPlayerItemAsync(
                from: stream,
                quality: quality,
                seekTo: resumeTime,
                shouldPlay: shouldPlay,
                showQualityToast: true
            )
        }
        qualityDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(80), execute: work)
    }

    func minimizeToMini() {
        guard isVisible, state != .mini else { return }
        if state == .fullscreen {
            isAspectFill = false
            LumenAppDelegate.applyOrientation(.portrait)
        }
        preservePlaybackAcrossTransition()
        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
            state = .mini
        }
        onWebPlayerVisibilityChange?(false)
    }

    func expandFromMini(triggerRouteSync: Bool = true) {
        guard isVisible else { return }
        preservePlaybackAcrossTransition()
        if triggerRouteSync, let vid = currentVideoId {
            onRequestVideoDetailRoute?(vid)
        }
        withAnimation(.interactiveSpring(response: 0.30, dampingFraction: 0.88)) {
            state = .expanded
        }
        onWebPlayerVisibilityChange?(true)
    }

    func enterFullscreen() {
        guard isVisible, state != .fullscreen else { return }
        preservePlaybackAcrossTransition()
        withAnimation(.interactiveSpring(response: 0.30, dampingFraction: 0.88)) {
            state = .fullscreen
        }
        LumenAppDelegate.applyOrientation(.landscape)
        syncLayerLayoutAfterTransition()
    }

    func exitFullscreen() {
        guard state == .fullscreen else { return }
        preservePlaybackAcrossTransition()
        isAspectFill = false
        if let vid = currentVideoId {
            onRequestVideoDetailRoute?(vid)
        }
        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
            state = .expanded
        }
        LumenAppDelegate.applyOrientation(.portrait)
        syncLayerLayoutAfterTransition()
    }

    func toggleFullscreen() {
        if state == .fullscreen { exitFullscreen() } else { enterFullscreen() }
    }

    func toggleAspectFill() {
        guard state == .fullscreen else { return }
        isAspectFill.toggle()
        playerLayerView?.playerLayer.videoGravity = isAspectFill ? .resizeAspectFill : .resizeAspect
        onToast?(isAspectFill ? "Pantalla panorámica completa" : "Ajuste original 16:9")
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
        wasPlayingBeforeTransition = !isPausedByUser && (player.timeControlStatus == .playing || player.rate > 0)
        if state == .fullscreen {
            isAspectFill = false
            state = .expanded
            LumenAppDelegate.applyOrientation(.portrait)
        }
        pipRestoredToUI = false
        isCompactPiPAnchor = true
        if let layerView = playerLayerView {
            layerView.playerLayer.videoGravity = .resizeAspect
            layerView.frame.size = CGSize(width: 160, height: 90)
            layerView.bounds = CGRect(x: 0, y: 0, width: 160, height: 90)
            layerView.playerLayer.frame = layerView.bounds
            layerView.layoutIfNeeded()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.pipController?.startPictureInPicture()
        }
    }

    // MARK: - Transport Controls

    func togglePlayPause() {
        wasPlayingBeforeTransition = false
        if player.timeControlStatus == .playing {
            pause()
        } else {
            isPausedByUser = false
            AudioSessionManager.shared.ensureActive()
            player.playImmediately(atRate: preferredRate)
        }
    }

    func seek(to seconds: Double) {
        guard isVisible else { return }
        let clamped = max(0, clock.duration > 0 ? min(seconds, clock.duration) : seconds)
        clock.currentTime = clamped
        lastValidTimeSeconds = clamped
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.currentItem?.cancelPendingSeeks()
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        if !isPausedByUser && player.timeControlStatus != .playing {
            player.playImmediately(atRate: preferredRate)
        }
    }

    func seekBy(_ delta: Double) {
        let now = CMTimeGetSeconds(player.currentTime())
        seek(to: (now.isFinite ? now : clock.currentTime) + delta)
    }

    func pause() {
        isPausedByUser = true
        wasPlayingBeforeTransition = false
        cancelStallWatchdog()
        player.pause()
        player.rate = 0
        updateNowPlayingPlaybackState()
    }

    func updateConfig(sponsorBlock: Bool, playbackRate: Double, autoPiP: Bool, preferredQuality: VideoQuality) {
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
            let sec = CMTimeGetSeconds(player.currentTime())
            if sec.isFinite && sec > 1.0 { onHistoryPing?(vid, sec, clock.duration, false) }
        }
        if state == .fullscreen {
            LumenAppDelegate.applyOrientation(.portrait)
        }
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
        cancelPendingWorkAndMedia()
        _ = nextGeneration()

        wasPlayingBeforeTransition = false
        isPausedByUser = false
        isCompactPiPAnchor = false
        isAspectFill = false
        player.pause()
        player.rate = 0
        player.replaceCurrentItem(with: nil)
        fallbackLoader.clear()
        currentResolvedStream = nil
        loadedQuality = nil
        currentArtwork = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

        withAnimation(.easeOut(duration: 0.16)) {
            state = .hidden
            isLoading = false
            isBuffering = false
            isPlaying = false
        }
        clock.currentTime = 0
        clock.duration = 0
        lastValidTimeSeconds = 0
        actualVideoSize = .zero
        currentVideoId = nil
        onWebPlayerVisibilityChange?(false)
    }

    // MARK: - Private Asset Loading & Self-Healing Quality Switching

    private func nextGeneration() -> UInt64 {
        generation &+= 1
        stallRecoveryAttempts = 0
        cancelStallWatchdog()
        return generation
    }

    private func cancelPendingWorkAndMedia() {
        qualityDebounceWork?.cancel()
        qualityDebounceWork = nil
        transitionGuardWork?.cancel()
        transitionGuardWork = nil
        cancelStallWatchdog()
        resolveTask?.cancel()
        resolveTask = nil
        sponsorTask?.cancel()
        sponsorTask = nil
        loadItemTask?.cancel()
        loadItemTask = nil
        prefetchTask?.cancel()
        prefetchTask = nil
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

    private func loadPlayerItemAsync(
        from resolved: ResolvedYouTubeStream,
        quality: VideoQuality,
        seekTo: CMTime?,
        shouldPlay: Bool,
        showQualityToast: Bool,
        forceDirectFallback: Bool = false
    ) {
        loadItemTask?.cancel()
        prefetchTask?.cancel()
        trackSizeTask?.cancel()
        statusObserver?.invalidate()
        statusObserver = nil
        presentationSizeObserver?.invalidate()
        presentationSizeObserver = nil

        let token = nextGeneration()
        if let item = player.currentItem {
            item.cancelPendingSeeks()
            (item.asset as? AVURLAsset)?.cancelLoading()
        }

        loadItemTask = Task { [weak self] in
            guard let self = self else { return }
            let headers = ["User-Agent": resolved.userAgent]
            var asset: AVURLAsset?
            var resolvedBadge = quality.shortBadge

            let serverOK = await LocalHLSServer.shared.ensureReadyAsync()

            // Path 1: Native HLS Master filtered strictly to target resolution
            if !forceDirectFallback, let hls = resolved.hlsMaster {
                let built = hls.buildFilteredPlaylist(for: quality)
                resolvedBadge = built.resolvedBadge
                if serverOK, let loopbackURL = LocalHLSServer.shared.registerPlaylist(built.playlist) {
                    asset = AVURLAsset(url: loopbackURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                } else {
                    self.fallbackLoader.updatePlaylist(built.playlist)
                    let customURL = URL(string: "lumen-hls://master/\(resolved.videoId)/\(quality.rawValue).m3u8")!
                    let customAsset = AVURLAsset(url: customURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                    self.fallbackLoader.attach(to: customAsset)
                    asset = customAsset
                }
            }

            // Path 2: Adaptive fMP4 HD (1080p / 720p / 480p / 360p H.264/HEVC + AAC) synthesized to HLS v7
            if asset == nil && !forceDirectFallback,
               let adaptiveVid = resolved.bestAdaptiveVideo(for: quality),
               let adaptiveAud = resolved.adaptiveAudio {
                if let masterURL = await AdaptiveHLSSynthesizer.synthesizeLoopbackMasterURL(
                    videoId: resolved.videoId,
                    video: adaptiveVid,
                    audio: adaptiveAud,
                    userAgent: resolved.userAgent,
                    session: YouTubeNativeExtractor.session
                ) {
                    resolvedBadge = "\(adaptiveVid.height)p"
                    asset = AVURLAsset(url: masterURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                }
            }

            // Path 3: Direct MP4 / HLS fallback
            if asset == nil {
                if let mp4 = resolved.bestMP4URL(for: quality) {
                    resolvedBadge = mp4.badge
                    asset = AVURLAsset(url: mp4.url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                } else if let fb = resolved.fallbackURL {
                    asset = AVURLAsset(url: fb, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
                }
            }

            guard !Task.isCancelled else { return }

            guard let finalAsset = asset else {
                // Self-healing: if URLs expired or failed to synthesize, re-resolve fresh stream once!
                await MainActor.run { [weak self] in
                    guard let self = self, self.generation == token else { return }
                    self.recoverByRefreshingStream(quality: quality, seekTo: seekTo, shouldPlay: shouldPlay)
                }
                return
            }

            let finalBadge = resolvedBadge

            await MainActor.run { [weak self] in
                guard let self = self, self.generation == token else {
                    finalAsset.cancelLoading()
                    return
                }
                self.isLoading = false
                self.loadedQuality = quality
                self.installAsset(
                    finalAsset,
                    token: token,
                    resolved: resolved,
                    quality: quality,
                    resolvedBadge: finalBadge,
                    seekTo: seekTo,
                    shouldPlay: shouldPlay
                )
                if showQualityToast {
                    self.onToast?("Calidad: \(finalBadge)")
                }
                self.prefetchTask = AdaptiveHLSSynthesizer.prefetchQualities(
                    for: resolved,
                    excluding: quality,
                    session: YouTubeNativeExtractor.session
                )
            }
        }
    }

    private func recoverByRefreshingStream(quality: VideoQuality, seekTo: CMTime?, shouldPlay: Bool) {
        guard !didRefreshStreamOnFailure, let vid = currentVideoId else {
            isLoading = false
            isBuffering = false
            return
        }
        didRefreshStreamOnFailure = true
        let token = generation
        resolveTask?.cancel()
        resolveTask = Task { [weak self] in
            let fresh = await YouTubeNativeExtractor.resolveStream(videoId: vid)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self = self, self.generation == token, let fresh = fresh else { return }
                self.currentResolvedStream = fresh
                self.availableQualities = fresh.availableQualities
                self.loadPlayerItemAsync(
                    from: fresh,
                    quality: quality,
                    seekTo: seekTo,
                    shouldPlay: shouldPlay,
                    showQualityToast: false
                )
            }
        }
    }

    private func installAsset(
        _ asset: AVURLAsset,
        token: UInt64,
        resolved: ResolvedYouTubeStream,
        quality: VideoQuality,
        resolvedBadge: String,
        seekTo: CMTime?,
        shouldPlay: Bool
    ) {
        statusObserver?.invalidate()
        statusObserver = nil
        presentationSizeObserver?.invalidate()
        presentationSizeObserver = nil

        activeQualityBadge = resolvedBadge
        actualVideoSize = .zero

        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 12.0
        // NOTE: Do NOT set preferredMaximumResolution on already-filtered single-variant playlists,
        // otherwise vertical/ultrawide videos can be rejected by AVPlayer!

        let titleMeta = AVMutableMetadataItem()
        titleMeta.identifier = .commonIdentifierTitle
        titleMeta.value = resolved.title as NSString
        let artistMeta = AVMutableMetadataItem()
        artistMeta.identifier = .commonIdentifierArtist
        artistMeta.value = resolved.author as NSString
        item.externalMetadata = [titleMeta, artistMeta]

        // Queue start time directly on AVPlayerItem BEFORE attaching to AVPlayer:
        // AVPlayer jumps directly to the target segment without downloading segment 0 or deadlocking at rate=0!
        if let target = seekTo, CMTimeGetSeconds(target) > 0.25 {
            let tol = CMTime(seconds: 0.2, preferredTimescale: 600)
            item.seek(to: target, toleranceBefore: tol, toleranceAfter: tol, completionHandler: nil)
        }

        didHandleReadyForItem = false
        statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self = self, self.generation == token else { return }
                if observedItem.status == .failed {
                    self.recoverByRefreshingStream(quality: self.selectedQuality, seekTo: seekTo, shouldPlay: shouldPlay)
                } else if observedItem.status == .readyToPlay && !self.didHandleReadyForItem {
                    self.didHandleReadyForItem = true
                    if observedItem.duration.seconds.isFinite && observedItem.duration.seconds > 0 {
                        self.clock.duration = observedItem.duration.seconds
                    }
                    self.syncRealResolutionBadge(from: observedItem, loadTrackFallback: true)
                    self.updateNowPlayingPlaybackState()

                    // Verify seek landed near target; issue corrective seek only if stream started at 0:00
                    if let target = seekTo, CMTimeGetSeconds(target) > 0.5 {
                        let curSec = CMTimeGetSeconds(observedItem.currentTime())
                        if !curSec.isFinite || abs(curSec - CMTimeGetSeconds(target)) > 1.5 {
                            let tol = CMTime(seconds: 0.2, preferredTimescale: 600)
                            self.player.seek(to: target, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
                                DispatchQueue.main.async {
                                    guard let self = self, self.generation == token, shouldPlay, !self.isPausedByUser else { return }
                                    AudioSessionManager.shared.ensureActive()
                                    self.player.playImmediately(atRate: self.preferredRate)
                                }
                            }
                            return
                        }
                    }

                    if shouldPlay && !self.isPausedByUser && self.player.timeControlStatus != .playing {
                        AudioSessionManager.shared.ensureActive()
                        self.player.playImmediately(atRate: self.preferredRate)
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

        // Attach to the single reused AVPlayer and immediately engage playback (NEVER deadlock paused at rate=0!)
        player.replaceCurrentItem(with: item)
        if #available(iOS 16.0, *) { player.defaultRate = preferredRate }
        pipController?.canStartPictureInPictureAutomaticallyFromInline = autoPiPEnabled

        if shouldPlay && !isPausedByUser {
            AudioSessionManager.shared.ensureActive()
            player.playImmediately(atRate: preferredRate)
        }
        armStallWatchdog()
    }

    private func preservePlaybackAcrossTransition() {
        let shouldKeepPlaying = !isPausedByUser && (player.timeControlStatus == .playing || player.rate > 0 || wasPlayingBeforeTransition)
        wasPlayingBeforeTransition = shouldKeepPlaying
        transitionGuardWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isVisible, !self.isPausedByUser, shouldKeepPlaying else { return }
            if self.player.timeControlStatus != .playing {
                AudioSessionManager.shared.ensureActive()
                self.player.playImmediately(atRate: self.preferredRate)
            }
        }
        transitionGuardWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(200), execute: work)
    }

    private func syncLayerLayoutAfterTransition() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self = self else { return }
            self.playerLayerView?.playerLayer.videoGravity = (self.state == .fullscreen && self.isAspectFill) ? .resizeAspectFill : .resizeAspect
            self.playerLayerView?.setNeedsLayout()
            self.playerLayerView?.layoutIfNeeded()
        }
    }

    // MARK: - Observers & Stall Recovery

    private func setupObservers() {
        rateObserver = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                let status = p.timeControlStatus
                let playing = (status == .playing)
                let waiting = (status == .waitingToPlayAtSpecifiedRate)

                if self.isBuffering != waiting { self.isBuffering = waiting }
                if self.isPlaying != playing {
                    self.isPlaying = playing
                    self.onPlaybackStateChanged?(playing)
                    self.updateNowPlayingPlaybackState()
                }

                if playing {
                    self.stallRecoveryAttempts = 0
                    self.cancelStallWatchdog()
                } else if waiting && self.isVisible && !self.isLoading && !self.isPausedByUser {
                    self.armStallWatchdog()
                } else if status == .paused && self.isPausedByUser {
                    self.cancelStallWatchdog()
                }
            }
        }

        // 0.35s clock tick updates ONLY isolated `clock` (ZERO re-renders of ContentView/WebView/Dock!)
        let interval = CMTime(seconds: 0.35, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self = self else { return }
            let sec = CMTimeGetSeconds(time)
            guard sec.isFinite && sec >= 0 else { return }

            self.clock.currentTime = sec
            if sec > 0.2 { self.lastValidTimeSeconds = sec }
            if let dur = self.player.currentItem?.duration.seconds, dur.isFinite, dur > 0 {
                if abs(self.clock.duration - dur) > 0.5 { self.clock.duration = dur }
            }

            if self.isPlaying && abs(sec - self.stallReferenceTimeSeconds) >= 0.35 {
                self.stallRecoveryAttempts = 0
                self.cancelStallWatchdog()
            }

            if self.actualVideoSize.height <= 60 {
                self.syncRealResolutionBadge(from: self.player.currentItem, loadTrackFallback: false)
            }

            if self.sponsorBlockEnabled && !self.sponsorSegments.isEmpty {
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

            if let vid = self.currentVideoId, self.isPlaying {
                let validDur = self.clock.duration > 0 ? self.clock.duration : 0
                if (self.lastReportedHistorySecond < 0 && sec >= 1.5) || (sec - self.lastReportedHistorySecond >= 12.0) {
                    let isInitial = self.lastReportedHistorySecond < 0
                    self.lastReportedHistorySecond = sec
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
                AudioSessionManager.shared.ensureActive()
                self.player.playImmediately(atRate: self.preferredRate)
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

    private func armStallWatchdog() {
        stallWatchdogWork?.cancel()
        let token = generation
        stallReferenceTimeSeconds = max(clock.currentTime, lastValidTimeSeconds)

        let work = DispatchWorkItem { [weak self] in
            guard let self = self,
                  self.generation == token,
                  self.isVisible,
                  !self.isLoading,
                  !self.isPausedByUser,
                  self.player.timeControlStatus != .playing else { return }

            let nowSec = CMTimeGetSeconds(self.player.currentTime())
            let liveSec = (nowSec.isFinite && nowSec > 0) ? nowSec : self.lastValidTimeSeconds
            if abs(liveSec - self.stallReferenceTimeSeconds) >= 0.35 {
                self.stallRecoveryAttempts = 0
                return
            }

            self.stallRecoveryAttempts += 1
            let targetTime = CMTime(seconds: max(0, liveSec), preferredTimescale: 600)

            if self.stallRecoveryAttempts == 1, let item = self.player.currentItem, item.status == .readyToPlay {
                item.cancelPendingSeeks()
                AudioSessionManager.shared.ensureActive()
                let tol = CMTime(seconds: 0.2, preferredTimescale: 600)
                self.player.seek(to: targetTime, toleranceBefore: tol, toleranceAfter: tol) { [weak self] _ in
                    DispatchQueue.main.async {
                        guard let self = self, self.generation == token, !self.isPausedByUser else { return }
                        self.player.playImmediately(atRate: self.preferredRate)
                    }
                }
                self.armStallWatchdog()
            } else if self.stallRecoveryAttempts == 2 {
                self.recoverByRefreshingStream(quality: self.selectedQuality, seekTo: targetTime, shouldPlay: true)
            }
        }
        stallWatchdogWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
    }

    private func cancelStallWatchdog() {
        stallWatchdogWork?.cancel()
        stallWatchdogWork = nil
    }

    private func syncRealResolutionBadge(from item: AVPlayerItem?, loadTrackFallback: Bool) {
        guard let item = item else { return }
        let size = item.presentationSize
        if size.height > 60 {
            actualVideoSize = size
            let realBadge = VideoQuality.badge(forDecodedHeight: Int(size.height.rounded()))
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
                    let realBadge = VideoQuality.badge(forDecodedHeight: Int(trackSize.height.rounded()))
                    if self.activeQualityBadge != realBadge { self.activeQualityBadge = realBadge }
                }
            }
        }
    }

    // MARK: - Lock Screen & Remote Commands

    private func setupRemoteCommands() {
        let cmd = MPRemoteCommandCenter.shared()
        cmd.playCommand.isEnabled = true
        cmd.playCommand.addTarget { [weak self] _ in
            guard let self = self, self.isVisible else { return .noActionableNowPlayingItem }
            self.isPausedByUser = false
            AudioSessionManager.shared.ensureActive()
            self.player.playImmediately(atRate: self.preferredRate)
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

    private func updateNowPlayingPlaybackState() {
        guard isVisible else { return }
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = currentTitle
        info[MPMediaItemPropertyArtist] = currentAuthor
        if let art = currentArtwork { info[MPMediaItemPropertyArtwork] = art }
        let elapsed = CMTimeGetSeconds(player.currentTime())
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
                    self?.updateNowPlayingPlaybackState()
                }
            } catch {}
        }
    }

    // MARK: - AVPictureInPictureControllerDelegate

    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            self.pipRestoredToUI = false
            self.state = .pip
        }
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            self.state = .pip
            self.isCompactPiPAnchor = false
        }
    }

    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        DispatchQueue.main.async {
            self.pipRestoredToUI = false
            self.isCompactPiPAnchor = false
            if self.state == .pip { self.state = .expanded }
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
            self.preservePlaybackAcrossTransition()

            if let vid = self.currentVideoId {
                self.onRequestVideoDetailRoute?(vid)
            }
            self.state = .expanded
            self.onWebPlayerVisibilityChange?(true)

            DispatchQueue.main.async {
                self.playerLayerView?.superview?.layoutIfNeeded()
                self.playerLayerView?.layoutIfNeeded()
                completionHandler(true)
            }
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            let restored = self.pipRestoredToUI
            self.pipRestoredToUI = false
            self.isCompactPiPAnchor = false

            if !restored {
                self.pause()
                self.onPiPClosedPauseWebView?()
                if self.state == .pip {
                    self.state = .expanded
                }
            } else {
                LocalHLSServer.shared.startIfNeeded()
                self.playerLayerView?.superview?.layoutIfNeeded()
                self.playerLayerView?.layoutIfNeeded()
                self.preservePlaybackAcrossTransition()
            }
        }
    }
}
