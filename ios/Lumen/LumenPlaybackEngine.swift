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

    private static let autoQualityBadge = "Auto"
    private static let foregroundGraceInterval: TimeInterval = 2.5

    // Core UI-facing reactive state (strictly decoupled from view lifecycle)
    @Published var mode: LumenPlayerMode = .hidden
    @Published var isPlaying: Bool = false
    @Published var isLoading: Bool = false
    @Published var isBuffering: Bool = false
    @Published var isPiPActive: Bool = false
    @Published var isAspectFill: Bool = false

    @Published var currentVideoId: String?
    @Published var currentTitle: String = ""
    @Published var currentAuthor: String = ""
    @Published var currentChannelId: String = ""
    @Published var currentChannelHandle: String = ""
    @Published var currentChannelAvatar: String = ""
    /// Creator-defined chapter markers (timeline segments). Empty when YouTube refused or the
    /// video has no chapters; the scrubber simply shows no segment strip in that case.
    @Published var chapters: [LumenChapter] = []

    @Published var selectedQuality: LumenQuality = .p720
    @Published var activeQualityBadge: String = LumenPlaybackEngine.autoQualityBadge
    @Published var availableQualities: [LumenQuality] = LumenQuality.allCases

    // Native playback notice for embed errors (nil = no notice) + blocked video for "Open in Safari"
    @Published var playbackNotice: String? = nil
    @Published var embedBlockedVideoId: String? = nil
    /// Autoplay was rejected by WebKit: show a big native play button instead of a dead black frame.
    @Published var needsUserPlayTap: Bool = false
    /// The in-page gesture shield has delivered at least one gesture for the current video.
    /// While false the native HUD stays pinned (the app must never become unusable without gestures).
    @Published var pageGesturesAlive: Bool = false

    // Isolated high-frequency clock (only scrubber & mini progress bar observe this)
    let clock = LumenPlaybackClock()

    // Owned immortal video engine (lives strictly outside SwiftUI)
    private var embedEngineStorage: LumenEmbedEngine?

    /// Created on first use. Spinning a WKWebView and compiling the content blocker at launch
    /// is the most expensive thing Lumen does, and nothing plays until the user opens a video.
    private var embedEngine: LumenEmbedEngine {
        if let existing = embedEngineStorage { return existing }
        let created = LumenEmbedEngine()
        embedEngineStorage = created
        LumenDiag.log("embed engine created lazily")
        wireEmbedCallbacks(on: created)
        return created
    }

    private let watchdogEvaluator = LumenWatchdogEvaluator()

    // Configuration flags
    var autoPiPEnabled: Bool = true
    var sponsorBlockEnabled: Bool = true
    var playbackRate: Double = 1.0
    private(set) var shouldBePlaying: Bool = false

    // Watchdog state
    private var embedState: LumenEmbedState = .unstarted
    private var watchdogTimer: Timer?
    private var bufferingSince: Date?
    private var lastProgressAt: Date = Date()
    private var lastConfirmedTime: Double = 0
    private var recoveryAttempts: Int = 0
    private var isRestoringFromPiP: Bool = false
    private var pipForegroundReturnUntil: Date = .distantPast
    private var sponsorSegments: [LumenSponsorSegment] = []
    private var skippedSponsorKeys: Set<String> = []
    private var sponsorTask: Task<Void, Never>?
    private var chapterTask: Task<Void, Never>?
    private var advanceTask: Task<Void, Never>?
    private var metadataTask: Task<Void, Never>?
    private var nowPlayingArtwork: MPMediaItemArtwork?
    private var lastNowPlayingSync: Date = .distantPast
    private var lastHistoryRecordTime: Double = -10

    // v5.1 lifecycle, resume chain, background grace & surface claim bookkeeping
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var isInBackground = false
    private var foregroundGraceUntil: Date = .distantPast
    private var resumeTargetSecond: Double = 0
    private var isAutoResuming = false
    private var resumeProbeDepth = 0
    private var lastHardReloadAt: Date = .distantPast
    private var bootRecoveryCount = 0
    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
    private var backgroundAudioKeepAliveTimer: Timer?
    private var surfaceClaimSeq: UInt64 = 0
    private var surfaceClaimByOwner: [ObjectIdentifier: UInt64] = [:]
    private var needsRepaintAfterAttach = false
    private var blackFrameRecoveries = 0
    /// "button" when the HUD icon started it, "gesture" when the in-page swipe did,
    /// "background" when the app left the foreground (iOS automatic PiP territory).
    private var piPRequestSource: String = "gesture"
    /// No recovery heuristic may act while WebKit re-attaches the inline video layer after a PiP move.
    private var pipTransitionUntil: Date = .distantPast
    private var lastAutoPiPAttemptAt: Date = .distantPast
    private var isSpeedBoostHeld: Bool = false
    /// Last presentation mode reported by the page (dedupes repeated pipState events).
    private var lastPiPEventMode: String = ""
    private var lastQualityMissKey: String = ""

    // Bootstrap & autoplay supervision: never leave the user staring at an endless black spinner.
    private var bootstrapDeadline: DispatchWorkItem?
    private var autoplayProbe: DispatchWorkItem?
    private var bootstrappedCurrentVideo = false

    // Delegate closures wired by LumenWebModel
    var onToast: ((String) -> Void)?
    var onWebPlayerVisibilityChange: ((Bool) -> Void)?
    var onPlaybackStateChanged: ((Bool) -> Void)?
    var onPiPClosedPauseWebView: (() -> Void)?
    var onRequestVideoDetailRoute: ((String) -> Void)?
    /// HUD toggle/ripple requests are published values, never stored view closures: a captured
    /// SwiftUI view copy can outlive its state storage and crash when touched from WebKit.
    @Published var hudToggleNonce: Int = 0
    @Published var seekRippleRequest: String?
    var isVisible: Bool { mode != .hidden }
    var isMini: Bool { mode == .mini }
    var isExpanded: Bool { mode == .expanded }
    var isFullscreen: Bool { mode == .fullscreen }
    var showsExpandedSurface: Bool { mode == .expanded || mode == .fullscreen }
    /// Title of the chapter the current position sits inside, or "" when the video has no chapters.
    var currentChapterTitle: String {
        guard !chapters.isEmpty else { return "" }
        let t = max(clock.currentTime, 0)
        var current = chapters.first?.title ?? ""
        for ch in chapters where t >= ch.start { current = ch.title }
        return current
    }

    private init() {
        LumenAudioSession.shared.configureIfNeeded()
        // callbacks are wired lazily with the engine
        setupRemoteCommands()
        installLifecycleObservers()
    }

    deinit {
        // Remove the NotificationCenter observers first (no self capture in the removal itself).
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
        watchdogTimer?.invalidate()
        sponsorTask?.cancel()
        chapterTask?.cancel()
        advanceTask?.cancel()
        metadataTask?.cancel()
        backgroundAudioKeepAliveTimer?.invalidate()
        // Never touch UIApplication from a nonisolated deinit synchronously.
        let pendingTask = backgroundTaskId
        backgroundTaskId = .invalid
        if pendingTask != .invalid {
            DispatchQueue.main.async {
                UIApplication.shared.endBackgroundTask(pendingTask)
            }
        }
    }

    // MARK: - Immortal Surface Attachment (Owner Claims + Async Re-affirmation, Zero Destruction)

    /// Claims ownership of the immortal surface from `makeUIView` / `updateUIView`.
    func attachSurface(to container: UIView) {
        surfaceClaimSeq &+= 1
        surfaceClaimByOwner[ObjectIdentifier(container)] = surfaceClaimSeq
        pruneSurfaceClaims(keeping: container)
        moveSurface(into: container)
    }

    /// Called when a host container lands in a UIWindow: the only safe moment to reparent.
    func surfaceClaimDidMoveToWindow(_ container: UIView) {
        guard container.window != nil else { return }
        surfaceClaimSeq &+= 1
        surfaceClaimByOwner[ObjectIdentifier(container)] = surfaceClaimSeq
        pruneSurfaceClaims(keeping: container)
        moveSurface(into: container)
    }

    /// Called when a host container leaves the UIWindow. The surface is deliberately NOT detached:
    /// detaching it mid-fullscreen-transition is exactly what left a 0x0 WKWebView (black frame).
    /// The next claim reparents it, and a stale container can never steal it back (claim sequence).
    func releaseSurfaceClaim(_ container: UIView) {
        guard surfaceClaimByOwner.removeValue(forKey: ObjectIdentifier(container)) != nil else { return }
        LumenDiag.log("surface claim released win=\(container.window != nil)")
    }

    private func pruneSurfaceClaims(keeping container: UIView) {
        guard surfaceClaimByOwner.count > 6 else { return }
        let keep = ObjectIdentifier(container)
        surfaceClaimByOwner = surfaceClaimByOwner.filter { $0.key == keep }
    }

    private func moveSurface(into container: UIView) {
        let surface = embedEngine.surfaceView
        let owner = ObjectIdentifier(container)
        let claim = surfaceClaimByOwner[owner]
        let didReparent = surface.superview !== container

        if didReparent {
            surface.removeFromSuperview()
            surface.translatesAutoresizingMaskIntoConstraints = true
            surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.insertSubview(surface, at: 0)
        }

        applySurfaceFrame(surface, in: container)

        if didReparent && !needsRepaintAfterAttach {
            needsRepaintAfterAttach = true
            embedEngine.repaintAfterReparent()
        }

        LumenDiag.log("surface→host \(Int(surface.frame.width))x\(Int(surface.frame.height)) win=\(container.window != nil)")

        // Re-affirm on the next runloop: a still-animating fullscreen transition (or a stale host
        // asked for layout again) can otherwise win the race. Only the current claim may act.
        DispatchQueue.main.async { [weak self, weak container] in
            guard let self = self, let container = container else { return }
            guard let claim = claim, self.surfaceClaimByOwner[owner] == claim else { return }
            guard container.window != nil else { return }
            let current = self.embedEngine.surfaceView
            let before = current.frame
            self.applySurfaceFrame(current, in: container)
            if current.frame != before {
                LumenDiag.log("surface re-affirmed \(Int(current.frame.width))x\(Int(current.frame.height))")
            }
        }
    }

    /// Never assigns a 0x0 (or 1x1) frame: falls back to the last valid surface bounds.
    private func applySurfaceFrame(_ surface: UIView, in container: UIView) {
        let target = container.bounds.width > 1 ? container.bounds : surface.bounds
        guard target.width > 1, target.height > 1 else { return }
        guard surface.superview !== container || surface.frame != target else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surface.frame = target
        CATransaction.commit()
    }

    // MARK: - App Lifecycle (NotificationCenter; no scenePhase in the engine layer)

    private func installLifecycleObservers() {
        guard lifecycleObservers.isEmpty else { return }
        let nc = NotificationCenter.default
        lifecycleObservers.append(nc.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleWillResignActive()
        })
        lifecycleObservers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleDidEnterBackground()
        })
        lifecycleObservers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.handleWillEnterForeground()
        })
    }

    /// Remembers the exact second the user was watching before iOS freezes the app.
    func handleWillResignActive() {
        snapshotPositionForBackground()
        saveCurrentHistory(force: true)
        if isSpeedBoostHeld { holdSpeedBoost(false) }
        // Deliberately NO PiP request here: willResignActive also fires for Control Center, the app
        // switcher peek and incoming calls, and a floating window there would be the exact accidental
        // PiP the user rejected. Only a real background transition (below) asks for it.
    }

    private func snapshotPositionForBackground() {
        let pos = max(clock.currentTime, lastConfirmedTime)
        if pos.isFinite && pos > 0 { resumeTargetSecond = pos }
    }

    /// Enters background and hands the video to iOS AUTOMATIC PiP. A scripted PiP request is rejected
    /// by WebKit without an in-page gesture (`fullscreenPermitted` checks the document user gesture),
    /// and a Home swipe never grants one, so the system is the only honest route: when it moves the
    /// video into the floating window the real `webkitPresentationMode` arrives via `onPiPStateChanged`.
    /// Audio session + grace task keep the network alive while that decision is made.
    func handleDidEnterBackground() {
        guard !isInBackground else { return }
        isInBackground = true
        isAutoResuming = false
        resumeProbeDepth = 0
        if isSpeedBoostHeld { holdSpeedBoost(false) }
        snapshotPositionForBackground()
        saveCurrentHistory(force: true)
        beginGracefulBackgroundTask()
        guard isVisible, shouldBePlaying, currentVideoId != nil, !isPiPActive else { return }
        let bgAudio = (UserDefaults.standard.object(forKey: "backgroundAudioEnabled") as? Bool) ?? true
        if !autoPiPEnabled && !bgAudio {
            embedEngine.pauseImmediate()
            isPlaying = false
            isBuffering = false
            bufferingSince = nil
            updateNowPlaying(forcePaused: true)
            onPlaybackStateChanged?(false)
            LumenDiag.log("bg paused (bgAudio off, autoPiP off)")
            return
        }
        LumenAudioSession.shared.ensureActive()
        attemptAutomaticPiP()
        startBackgroundAudioKeepAlive()
    }

    /// Real background audio without PiP: iOS suspends a web <video> unless audio is actively playing,
    /// so while the app is backgrounded we keep nudging the element to play and hold the audio session
    /// active. PiP is the stronger path; this is the fallback for when PiP is off or refused.
    private func startBackgroundAudioKeepAlive() {
        stopBackgroundAudioKeepAlive()
        let bgAudio = (UserDefaults.standard.object(forKey: "backgroundAudioEnabled") as? Bool) ?? true
        guard bgAudio, shouldBePlaying, currentVideoId != nil, !isPiPActive else { return }
        LumenAudioSession.shared.ensureActive()
        LumenDiag.log("bg audio keep-alive started")
        backgroundAudioKeepAliveTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            guard self.isInBackground, self.shouldBePlaying, self.currentVideoId != nil, !self.isPiPActive else {
                self.stopBackgroundAudioKeepAlive()
                return
            }
            LumenAudioSession.shared.ensureActive()
            self.embedEngine.playVideo()
        }
    }

    private func stopBackgroundAudioKeepAlive() {
        backgroundAudioKeepAliveTimer?.invalidate()
        backgroundAudioKeepAliveTimer = nil
    }

    /// Leaving the app is the Premium gesture for PiP on iPhone; this is the only place that asks for
    /// it. Returns silently when the system refuses (no toast over the Home animation, no fake state):
    /// `readPresentationMode` is the source of truth and every verdict goes to Diagnostics.
    private func attemptAutomaticPiP() {
        guard autoPiPEnabled, isVisible, currentVideoId != nil, shouldBePlaying, !isPiPActive else { return }
        guard Date().timeIntervalSince(lastAutoPiPAttemptAt) > 2.0 else { return }
        lastAutoPiPAttemptAt = Date()
        piPRequestSource = "background"
        LumenAudioSession.shared.ensureActive()
        embedEngine.tryBackgroundPiP { [weak self] verdict in
            guard let self = self else { return }
            LumenDiag.log("autoPiP \(verdict)")
            if verdict.contains("mode=picture-in-picture") {
                self.isPiPActive = true
                self.isRestoringFromPiP = false
                self.pipForegroundReturnUntil = .distantPast
                self.pipTransitionUntil = Date().addingTimeInterval(2.6)
                if self.mode != .fullscreen { self.mode = .pip }
                return
            }
            let bgAudio = (UserDefaults.standard.object(forKey: "backgroundAudioEnabled") as? Bool) ?? true
            if self.isInBackground && !self.isPiPActive && !bgAudio {
                self.embedEngine.pauseImmediate()
                self.isPlaying = false
                self.isBuffering = false
                self.bufferingSince = nil
                self.updateNowPlaying(forcePaused: true)
                self.onPlaybackStateChanged?(false)
                LumenDiag.log("bg paused (bgAudio off, autoPiP refused)")
            }
        }
    }

    func handleWillEnterForeground() {
        isInBackground = false
        endGracefulBackgroundTask()
        stopBackgroundAudioKeepAlive()
        LumenAudioSession.shared.ensureActive()
        pipTransitionUntil = Date().addingTimeInterval(2.6)
        foregroundGraceUntil = Date().addingTimeInterval(Self.foregroundGraceInterval)
        lastProgressAt = Date()
        bufferingSince = nil
        recoveryAttempts = 0
        if isPiPActive {
            isRestoringFromPiP = true
            pipForegroundReturnUntil = Date().addingTimeInterval(1.8)
            return
        }
        guard shouldBePlaying, currentVideoId != nil, !isAutoResuming else { return }
        isAutoResuming = true
        resumeProbeDepth = 0
        scheduleForegroundProbe()
    }

    /// Starts the non-destructive resume chain a beat after `willEnterForeground`, never inside a
    /// PiP transition window: asking the page to resume while WebKit re-attaches the inline layer is
    /// what turned "coming back from the floating window" into a visible pause.
    private func scheduleForegroundProbe() {
        resumeProbeDepth = 0
        let delay = max(0.4, pipTransitionUntil.timeIntervalSinceNow + 0.2)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.runForegroundProbe()
        }
    }

    /// Asks the page to resume at the snapshotted second, never reloading while a page load is in
    /// flight (re-arms the grace window and retries up to 8 times before one hard reload).
    private func runForegroundProbe() {
        guard isAutoResuming, !isInBackground, shouldBePlaying, currentVideoId != nil else {
            isAutoResuming = false
            return
        }
        guard Date() >= pipTransitionUntil else {
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.25, pipTransitionUntil.timeIntervalSinceNow + 0.1)) { [weak self] in
                self?.runForegroundProbe()
            }
            return
        }

        if embedEngine.isPageLoadInFlight || !embedEngine.isReadyForCommands {
            foregroundGraceUntil = Date().addingTimeInterval(Self.foregroundGraceInterval)
            if resumeProbeDepth < 8 {
                resumeProbeDepth += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.runForegroundProbe()
                }
            } else {
                isAutoResuming = false
                hardReloadCurrentVideo(after: 0.5)
            }
            return
        }

        let target = max(resumeTargetSecond, lastConfirmedTime)
        embedEngine.recoverFromBuffering(at: target) { [weak self] outcome in
            guard let self = self else { return }
            LumenDiag.log("foreground probe → \(outcome)")
            switch outcome {
            case "already-playing", "resumed", "reloaded-seek":
                self.isAutoResuming = false
                self.resumeProbeDepth = 0
                self.lastProgressAt = Date()
                self.bufferingSince = nil
                self.recoveryAttempts = 0
                self.foregroundGraceUntil = Date().addingTimeInterval(Self.foregroundGraceInterval)
            default:
                if self.resumeProbeDepth < 8 {
                    self.resumeProbeDepth += 1
                    self.foregroundGraceUntil = Date().addingTimeInterval(Self.foregroundGraceInterval)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                        self?.runForegroundProbe()
                    }
                } else {
                    self.isAutoResuming = false
                    self.hardReloadCurrentVideo(after: 0.5)
                }
            }
        }
    }

    /// Single controlled host reload at the last confirmed second (8 s cooldown, foreground only).
    private func hardReloadCurrentVideo(after delay: TimeInterval) {
        guard let vid = currentVideoId else { return }
        let now = Date()
        guard !isInBackground, now >= pipTransitionUntil,
              now.timeIntervalSince(lastHardReloadAt) >= 8.0 else {
            LumenDiag.log("hardReload skipped (PiP transition, cooldown or background)")
            return
        }
        lastHardReloadAt = now
        isAutoResuming = false
        resumeProbeDepth = 0
        let target = max(resumeTargetSecond, lastConfirmedTime)
        foregroundGraceUntil = now.addingTimeInterval(Self.foregroundGraceInterval)
        lastProgressAt = now
        bufferingSince = nil
        recoveryAttempts = 0
        LumenDiag.log("hardReload \(vid) @\(Int(target))s in \(String(format: "%.1f", delay))s")
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, delay)) { [weak self] in
            guard let self = self, !self.isInBackground, self.currentVideoId == vid else { return }
            self.bootstrappedCurrentVideo = false
            self.scheduleBootstrapDeadline()
            self.embedEngine.loadVideo(
                videoId: vid,
                startSeconds: target,
                preferredQuality: self.selectedQuality,
                playbackRate: self.playbackRate,
                forceReloadHost: true
            )
        }
    }

    /// Requests a short grace window so the WebView can finish its in-flight buffer request
    /// instead of being suspended mid-network. This never starts PiP.
    private func beginGracefulBackgroundTask() {
        guard backgroundTaskId == .invalid else { return }
        let taskId = UIApplication.shared.beginBackgroundTask(withName: "LumenPlaybackGrace") { [weak self] in
            self?.endGracefulBackgroundTask()
        }
        backgroundTaskId = taskId
        if taskId == .invalid {
            LumenDiag.log("background task unavailable")
        } else {
            LumenDiag.log("background task #\(taskId.rawValue) started")
        }
    }

    private func endGracefulBackgroundTask() {
        guard backgroundTaskId != .invalid else { return }
        let taskId = backgroundTaskId
        backgroundTaskId = .invalid
        UIApplication.shared.endBackgroundTask(taskId)
        LumenDiag.log("background task ended")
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
        preferredQuality: LumenQuality? = nil,
        force: Bool = false
    ) {
        let cleanId = LumenEmbedConfig.sanitizeVideoId(videoId)
        guard !cleanId.isEmpty else { return }

        if let autoPiP = autoPiP { self.autoPiPEnabled = autoPiP }
        if let sponsorBlock = sponsorBlock { self.sponsorBlockEnabled = sponsorBlock }
        if let playbackRate = playbackRate { self.playbackRate = playbackRate }
        if let preferredQuality = preferredQuality { self.selectedQuality = preferredQuality }

        // If already playing the exact same video, simply expand without interrupting playback!
        if !force, currentVideoId == cleanId && mode != .hidden {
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
        startWatchdogTimer()
        currentTitle = title.isEmpty ? "Cargando..." : title
        currentAuthor = author.isEmpty ? "Lumen" : author
        currentChannelId = channelId
        currentChannelHandle = ""
        currentChannelAvatar = ""

        activeQualityBadge = Self.autoQualityBadge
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
        skippedSponsorKeys.removeAll()
        sponsorSegments.removeAll()
        chapters.removeAll()
        sponsorTask?.cancel()
        chapterTask?.cancel()
        advanceTask?.cancel()
        metadataTask?.cancel()
        nowPlayingArtwork = nil
        playbackNotice = nil
        embedBlockedVideoId = nil
        bootRecoveryCount = 0
        isAutoResuming = false
        resumeProbeDepth = 0
        resumeTargetSecond = resumeSec
        blackFrameRecoveries = 0
        needsRepaintAfterAttach = false
        foregroundGraceUntil = Date().addingTimeInterval(Self.foregroundGraceInterval)
        // A new page means a new shield: the first gesture must prove itself again.
        pageGesturesAlive = false

        clock.currentTime = resumeSec
        clock.duration = 0
        clock.bufferedFraction = 0

        if mode != .fullscreen && mode != .pip {
            mode = .expanded
        }
        onWebPlayerVisibilityChange?(true)

        embedEngine.loadVideo(
            videoId: cleanId,
            startSeconds: resumeSec,
            preferredQuality: selectedQuality,
            playbackRate: self.playbackRate
        )
        LumenDiag.log("open \(cleanId) @\(Int(resumeSec))s")

        // Supervision: fail loudly after 14 s without a bootstrapped player, and offer a native
        // "tap to play" if WebKit silently rejects autoplay.
        bootstrappedCurrentVideo = false
        needsUserPlayTap = false
        scheduleBootstrapDeadline()

        if resumeSec >= 5.0 {
            onToast?("Reanudando en \(Self.formatCompactTime(resumeSec))")
        }

        // Parallel non-blocking SponsorBlock + Lock-Screen artwork + oEmbed metadata + chapters fetch
        fetchSponsorSegments(videoId: cleanId)
        fetchChapters(videoId: cleanId)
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
        if isPlaying || (shouldBePlaying && (isLoading || isBuffering)) {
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
        needsUserPlayTap = false
        lastProgressAt = Date()
        bufferingSince = Date()
        recoveryAttempts = 0
        embedEngine.playVideo()
        scheduleAutoplayProbe()
        updateNowPlaying(forcePaused: false)
        onPlaybackStateChanged?(true)
    }

    // MARK: - Bootstrap & Autoplay Supervision (no endless black spinner)

    /// The page posts `ready` only once per document, so any real playback evidence (a state change
    /// or a duration) also means the player is bootstrapped. Without this, switching videos inside
    /// the same page let the 14 s guard kill a perfectly good playback.
    private func markPlayerBootstrapped() {
        if !bootstrappedCurrentVideo {
            bootstrappedCurrentVideo = true
            LumenDiag.log("player bootstrapped")
        }
        bootstrapDeadline?.cancel()
        bootstrapDeadline = nil
    }

    private func scheduleBootstrapDeadline() {
        bootstrapDeadline?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            guard !self.bootstrappedCurrentVideo, self.currentVideoId != nil,
                  self.playbackNotice == nil else { return }
            LumenDiag.log("bootstrap timeout after 14s")
            self.failPlayback("No se pudo cargar el reproductor. Comprueba tu conexión y reintenta.")
        }
        bootstrapDeadline = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 14.0, execute: task)
    }

    private func scheduleAutoplayProbe() {
        autoplayProbe?.cancel()
        let first = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            guard self.shouldBePlaying, !self.isPlaying, self.playbackNotice == nil else { return }
            LumenDiag.log("autoplay probe → playVideo()")
            self.embedEngine.playVideo()
            let second = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                guard self.shouldBePlaying, !self.isPlaying, self.playbackNotice == nil else { return }
                LumenDiag.log("autoplay blocked → tap to play")
                self.needsUserPlayTap = true
            }
            self.autoplayProbe = second
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: second)
        }
        autoplayProbe = first
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: first)
    }

    private func cancelPlaybackSupervision() {
        bootstrapDeadline?.cancel()
        bootstrapDeadline = nil
        autoplayProbe?.cancel()
        autoplayProbe = nil
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let upper = clock.duration > 0 ? clock.duration : Double.greatestFiniteMagnitude
        let clamped = max(0, min(seconds, upper))
        clock.currentTime = clamped
        lastConfirmedTime = clamped
        resumeTargetSecond = clamped
        lastProgressAt = Date()
        embedEngine.seekTo(clamped, allowSeekAhead: true)
        saveCurrentHistory(force: false)
        updateNowPlaying(forcePaused: !isPlaying)
    }

    func skip(by delta: Double) {
        let target = max(0, clock.currentTime + delta)
        seek(to: target)
    }

    // MARK: - Real Quality Switching (1080p / 720p / 480p / 360p — Instant, Zero Freeze)

    /// The picker only records the *requested* token; the badge reports verified reality until then.
    func selectQuality(_ quality: LumenQuality) {
        selectedQuality = quality
        activeQualityBadge = Self.autoQualityBadge
        lastProgressAt = Date()
        embedEngine.setQuality(quality)
        onToast?("Calidad solicitada: \(quality.shortBadge)")
    }

    func updateConfig(
        sponsorBlock: Bool,
        playbackRate: Double,
        autoPiP: Bool,
        preferredQuality: LumenQuality
    ) {
        let sponsorWasEnabled = self.sponsorBlockEnabled
        self.sponsorBlockEnabled = sponsorBlock
        self.autoPiPEnabled = autoPiP
        if sponsorBlock && !sponsorWasEnabled, let vid = currentVideoId {
            fetchSponsorSegments(videoId: vid)
        }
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
        LumenAppDelegate.applyOrientation(.portrait)   // ask for rotation BEFORE swapping layers
        isAspectFill = false
        embedEngine.setAspectFill(false)
        mode = .expanded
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
        isRestoringFromPiP = false
        pipForegroundReturnUntil = .distantPast
        bufferingSince = nil
        playbackNotice = nil
        embedBlockedVideoId = nil
        isInBackground = false
        foregroundGraceUntil = .distantPast
        isAutoResuming = false
        resumeProbeDepth = 0
        resumeTargetSecond = 0
        bootRecoveryCount = 0
        blackFrameRecoveries = 0
        pageGesturesAlive = false
        skippedSponsorKeys.removeAll()
        sponsorSegments.removeAll()
        chapters.removeAll()
        chapterTask?.cancel()
        sponsorTask?.cancel()
        advanceTask?.cancel()
        metadataTask?.cancel()
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        lastPiPEventMode = ""
        stopBackgroundAudioKeepAlive()
        cancelPlaybackSupervision()
        needsUserPlayTap = false
        bootstrappedCurrentVideo = false
        surfaceClaimByOwner.removeAll()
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

    // MARK: - Embed Failure Recovery (Native Notice + Safari Handoff)

    /// Public hand-off URL for videos YouTube refuses to embed.
    var safariURL: URL? {
        guard let id = embedBlockedVideoId ?? currentVideoId else { return nil }
        return URL(string: "https://www.youtube.com/watch?v=\(id)")
    }

    /// Terminal playback failure: silence the page, surface a native notice and persist the position.
    private func failPlayback(_ reason: String) {
        shouldBePlaying = false
        isPlaying = false
        isLoading = false
        isBuffering = false
        needsUserPlayTap = false
        bufferingSince = nil
        cancelPlaybackSupervision()
        playbackNotice = reason
        embedBlockedVideoId = currentVideoId
        LumenDiag.log("failPlayback \(reason)")
        embedEngine.pauseImmediate()
        saveCurrentHistory(force: true)
        updateNowPlaying(forcePaused: true)
        onPlaybackStateChanged?(false)
    }

    func retryBlockedVideo() {
        guard let id = currentVideoId else { return }
        let pos = max(clock.currentTime, 0)
        openVideo(
            videoId: id,
            title: currentTitle,
            author: currentAuthor,
            channelId: currentChannelId,
            startAt: pos,
            force: true
        )
    }

    // MARK: - Compact Picture-in-Picture & Instant 'X' Close Audio Cutoff

    /// Requests PiP and verifies it. `fromPageGesture == true` means the page already called
    /// `webkitSetPresentationMode` inside a real touchend: re-requesting from native would be a
    /// duplicate presentation-mode change, which WebKit aborts with a native exception (app crash).
    func startCompactPiP(fromPageGesture: Bool = false) {
        guard isVisible, currentVideoId != nil else { return }
        if isPiPActive {
            // Same button toggles PiP off again: let onPiPStateChanged drive handlePiPExited
            // so transition guards, orientation restore and dedupe state stay consistent.
            isRestoringFromPiP = true
            pipForegroundReturnUntil = Date().addingTimeInterval(1.8)
            embedEngine.exitPictureInPicture()
            LumenDiag.log("PiP exit requested from HUD")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self = self, self.isPiPActive else { return }
                self.handlePiPExited(isRestoring: true, videoPaused: !self.isPlaying)
            }
            return
        }
        piPRequestSource = fromPageGesture ? "gesture" : "button"
        LumenAudioSession.shared.ensureActive()
        isRestoringFromPiP = false
        // NO programmatic `webkitSetPresentationMode` from native: without user activation WebKit
        // aborts it with an Objective-C exception, which is exactly the crash on the PiP button.
        // The page already requested it inside a real touchend (or is about to).
        verifyPiPEntry(attempt: 0)
        embedEngine.piPDiagnostics { diag in
            LumenDiag.log("pip diag \(diag)")
        }
    }

    /// Verifies the real `webkitPresentationMode` instead of trusting the JS call result.
    private func verifyPiPEntry(attempt: Int) {
        embedEngine.readPresentationMode(after: 0.35) { [weak self] mode in
            guard let self = self else { return }
            if mode == "picture-in-picture" {
                self.isPiPActive = true
                self.isRestoringFromPiP = false
                if self.mode != .fullscreen { self.mode = .pip }
                LumenDiag.log("PiP entered mode=\(mode ?? "-")")
                return
            }
            if attempt < 2 {
                self.verifyPiPEntry(attempt: attempt + 1)
                return
            }
            self.failPiPEntry()
        }
    }

    private func failPiPEntry() {
        guard !isPiPActive else { return }
        isRestoringFromPiP = false
        LumenDiag.log("PiP rejected from \(piPRequestSource)")
        if piPRequestSource == "background" {
            // Never interrupt the user with a toast while the app is going to the background.
            return
        }
        if piPRequestSource == "button", mode != .mini, mode != .hidden {
            // The HUD button must never be a dead tap: land on the guaranteed in-app mini player.
            onToast?("PiP no disponible · mini reproductor activo")
            minimizeToMini()
        } else {
            onToast?("PiP nativo no disponible · usa el mini reproductor")
        }
    }

    private func resetFullscreenIfNeededForExpanded() {
        if mode == .fullscreen {
            LumenAppDelegate.applyOrientation(.portrait)
            if isAspectFill {
                isAspectFill = false
                embedEngine.setAspectFill(false)
            }
        }
    }

    /// Explicit handler for PiP exit. `isRestoring` means the user brought the app back; otherwise the
    /// system tore the PiP window down and audio must keep playing. Only the 'X' close stops playback.
    func handlePiPExited(isRestoring: Bool, videoPaused: Bool = false) {
        isPiPActive = false
        isRestoringFromPiP = false
        pipForegroundReturnUntil = .distantPast
        lastPiPEventMode = ""
        pipTransitionUntil = Date().addingTimeInterval(2.6)

        if isRestoring {
            resetFullscreenIfNeededForExpanded()
            mode = .expanded
            onWebPlayerVisibilityChange?(true)
            foregroundGraceUntil = Date().addingTimeInterval(Self.foregroundGraceInterval)
            lastProgressAt = Date()
            bufferingSince = nil
            recoveryAttempts = 0
            if videoPaused {
                // Either the user paused in PiP before restoring or tapped 'X' shortly after returning:
                // never force-resume a paused video, and keep native state in sync.
                if shouldBePlaying {
                    shouldBePlaying = false
                    isPlaying = false
                    isBuffering = false
                    saveCurrentHistory(force: true)
                    updateNowPlaying(forcePaused: true)
                    onPlaybackStateChanged?(false)
                }
            } else if shouldBePlaying {
                // Nothing is forced in the same runloop as the transition. The old code called playVideo()
                // (and navigated the browse page) while WebKit was still re-attaching the inline layer,
                // which is exactly the pause-resume the user saw when coming back from the floating window.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self = self, !self.isInBackground, !self.isPiPActive,
                          self.shouldBePlaying else { return }
                    let target = max(self.clock.currentTime, self.lastConfirmedTime)
                    self.embedEngine.recoverFromBuffering(at: target) { outcome in
                        LumenDiag.log("postPiP resume \(outcome)")
                    }
                }
            }
            // The browse page is synced a bit later so its navigation cannot compete with the inline
            // video layer re-attach (that competition was a visible hitch on the way back).
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self = self, !self.isInBackground, !self.isPiPActive else { return }
                if let vid = self.currentVideoId {
                    self.onRequestVideoDetailRoute?(vid)
                }
            }
            LumenDiag.log("PiP exited restoring paused=\(videoPaused)")
        } else if !videoPaused {
            // System teardown of the PiP window: keep audio and playback state untouched.
            resetFullscreenIfNeededForExpanded()
            mode = .expanded
            LumenDiag.log("PiP exited by system (video still playing)")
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
            if mode == .pip || mode == .fullscreen {
                resetFullscreenIfNeededForExpanded()
                mode = .expanded
            }
            LumenDiag.log("PiP closed by user (X)")
        }
    }

    // MARK: - In-Page Gesture Layer (Gesture Shield → Native Actions)

    /// Translates the JS gesture shield into native actions. Always called on the main thread
    /// (the WKScriptMessageHandler hop already dispatches there).
    private func handlePageGesture(_ action: String, _ value: Double) {
        guard isVisible else { return }
        if !pageGesturesAlive {
            // Publish on the next runloop: mutating @Published in the middle of a SwiftUI pass is
            // undefined behaviour and was the last remaining crash surface on a video tap.
            DispatchQueue.main.async { [weak self] in
                guard let self = self, !self.pageGesturesAlive else { return }
                self.pageGesturesAlive = true
                LumenDiag.log("page gestures alive")
            }
        }
        switch action {
        case "tap":
            // Never mutate SwiftUI-observed state synchronously from a WebKit callback.
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.hudToggleNonce &+= 1
            }
        case "doubleTapLeft":
            skip(by: -10)
            DispatchQueue.main.async { [weak self] in self?.seekRippleRequest = "-10s" }
        case "doubleTapRight":
            skip(by: 10)
            DispatchQueue.main.async { [weak self] in self?.seekRippleRequest = "+10s" }
        case "swipeUp":
            enterFullscreen()
        case "swipeDown":
            handleSwipeDownGesture()
        case "speedBoost":
            holdSpeedBoost(value > 1.5)
        default:
            break
        }
    }

    /// Long press = 2x while the finger stays down (YouTube Premium map). It is a held state, never a
    /// setting: releasing the finger, or leaving the app, always restores the user's chosen rate.
    private func holdSpeedBoost(_ active: Bool) {
        guard currentVideoId != nil, isSpeedBoostHeld != active else { return }
        isSpeedBoostHeld = active
        embedEngine.setPlaybackRate(active ? 2.0 : playbackRate)
        let label = active ? "2x" : "off"
        LumenDiag.log("speedBoost \(label) base=\(playbackRate)")
    }

    /// Swipe down = PiP. The page already called `webkitSetPresentationMode` inside a real touchend,
    /// which is the only place WebKit grants user activation. Native only verifies the result and
    /// falls back to the in-app mini player if PiP was refused, so the swipe is never a dead gesture.
    private func handleSwipeDownGesture() {
        // In fullscreen a downward swipe means "leave fullscreen" (predictable), not "start PiP".
        if mode == .fullscreen {
            exitFullscreen()
            return
        }
        startCompactPiP(fromPageGesture: true)
        // Give WebKit + our verification chain (~1.05 s) time to confirm PiP before falling back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
            guard let self = self else { return }
            if !self.isPiPActive && self.mode != .mini && self.mode != .hidden && self.mode != .pip {
                self.minimizeToMini()
            }
        }
    }

    // MARK: - Wiring Bidirectional LumenEmbedEngine Callbacks

    private func wireEmbedCallbacks(on engine: LumenEmbedEngine) {
        engine.onReady = { [weak self] vid in
            guard let self = self else { return }
            guard self.mode != .hidden, let activeId = self.currentVideoId else { return }
            guard vid.isEmpty || vid == activeId else { return }
            self.isLoading = false
            self.lastProgressAt = Date()
            self.markPlayerBootstrapped()
            self.scheduleAutoplayProbe()
        }

        engine.onStateChanged = { [weak self] state, vid in
            guard let self = self else { return }
            guard self.mode != .hidden, let activeId = self.currentVideoId else { return }
            guard vid.isEmpty || vid == activeId else { return }
            self.embedState = state
            switch state {
            case .playing:
                self.shouldBePlaying = true
                self.isLoading = false
                self.isBuffering = false
                self.isPlaying = true
                self.needsUserPlayTap = false
                self.markPlayerBootstrapped()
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
                let now = Date()
                if !self.isLoading && now >= self.pipTransitionUntil && now >= self.foregroundGraceUntil {
                    self.shouldBePlaying = false
                }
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
                self.advanceQueue()

            case .unstarted, .cued:
                break
            }
        }

        engine.onTelemetry = { [weak self] currentTime, duration, buffered, state, qualityToken, availTokens, title, author, vid in
            guard let self = self else { return }
            guard self.mode != .hidden, let activeId = self.currentVideoId else { return }
            guard vid.isEmpty || vid == activeId else { return }

            self.embedState = state
            self.needsRepaintAfterAttach = false
            if duration.isFinite && duration > 0 {
                self.markPlayerBootstrapped()
                self.clock.duration = duration
            }
            let ignoreInitialZero = currentTime < 0.5
                && self.resumeTargetSecond >= 1.0
                && (self.isLoading || state == .unstarted || state == .cued || state == .buffering)
            if currentTime.isFinite && currentTime >= 0 && !ignoreInitialZero {
                if abs(currentTime - self.lastConfirmedTime) >= 0.15 {
                    self.lastProgressAt = Date()
                    self.bufferingSince = nil
                    self.recoveryAttempts = 0
                    self.blackFrameRecoveries = 0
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
                    let key = "\(Int((seg.start * 10).rounded())):\(Int((seg.end * 10).rounded())):\(seg.category)"
                    if !self.skippedSponsorKeys.contains(key),
                       currentTime >= seg.start && currentTime < seg.end - 0.5 {
                        self.skippedSponsorKeys.insert(key)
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

        engine.onQualityReport = { [weak self] report in
            guard let self = self, self.mode != .hidden, self.currentVideoId != nil else { return }
            self.applyQualityReport(report)
        }

        engine.onPiPStateChanged = { [weak self] pipMode, videoPaused in
            guard let self = self else { return }
            if pipMode == "picture-in-picture" {
                let alreadyInPiP = self.isPiPActive && self.lastPiPEventMode == pipMode
                self.lastPiPEventMode = pipMode
                guard !alreadyInPiP else { return }
                self.isPiPActive = true
                self.isRestoringFromPiP = false
                self.pipForegroundReturnUntil = .distantPast
                self.pipTransitionUntil = Date().addingTimeInterval(2.6)
                self.foregroundGraceUntil = Date().addingTimeInterval(2.6)
                if self.mode != .fullscreen {
                    self.mode = .pip
                }
                // YouTube's embed pauses the video the moment it enters the floating window; that is
                // the "PiP pausa el video" the user saw. Resume several times so any late re-pause is
                // caught and the floating window never stays frozen (which looked like a stutter).
                for delay in [0.25, 0.9, 1.7] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self = self, self.isPiPActive, self.shouldBePlaying,
                              self.currentVideoId != nil else { return }
                        self.embedEngine.playVideo()
                        LumenDiag.log("pip auto-resume \(delay)")
                    }
                }
            } else {
                self.lastPiPEventMode = pipMode
                if self.isPiPActive {
                    let restoring = self.isRestoringFromPiP && Date() <= self.pipForegroundReturnUntil
                    self.handlePiPExited(isRestoring: restoring, videoPaused: videoPaused)
                }
            }
        }

        engine.onError = { [weak self] code, vid in
            guard let self = self else { return }
            guard vid.isEmpty || self.currentVideoId == vid else { return }
            let id = vid.isEmpty ? (self.currentVideoId ?? "") : vid
            guard !id.isEmpty else { return }
            LumenDiag.log("embed error \(code) for \(id)")
            if code == 101 || code == 150 {
                self.embedEngine.loadEmbedRestrictedFallback(videoId: id, startSeconds: self.lastConfirmedTime)
            } else if code == 5, self.bootRecoveryCount < 1 {
                self.bootRecoveryCount += 1
                self.foregroundGraceUntil = Date().addingTimeInterval(6.0)
                self.bootstrappedCurrentVideo = false
                self.scheduleBootstrapDeadline()
                self.embedEngine.loadVideo(
                    videoId: id,
                    startSeconds: max(self.lastConfirmedTime, 0),
                    preferredQuality: self.selectedQuality,
                    playbackRate: self.playbackRate,
                    forceReloadHost: true
                )
            } else {
                self.failPlayback("No se pudo reproducir el video (codigo \(code))")
            }
        }

        engine.onEmbedBlocked = { [weak self] blockedId, reason in
            guard let self = self else { return }
            guard self.currentVideoId == blockedId else { return }
            self.failPlayback(reason)
        }

        engine.onWebContentTerminated = { [weak self] in
            self?.hardReloadCurrentVideo(after: 0.4)
        }

        engine.onBlackFrame = { [weak self] msg in
            guard let self = self else { return }
            LumenDiag.log("blackFrame \(msg)")
            guard self.blackFrameRecoveries < 2, !self.isInBackground, !self.isPiPActive,
                  Date() >= self.pipTransitionUntil else { return }
            self.blackFrameRecoveries += 1
            self.embedEngine.repaintAfterReparent()
            let target = max(self.clock.currentTime, self.lastConfirmedTime)
            self.embedEngine.nudgePlayback(at: target) { outcome in
                LumenDiag.log("blackFrame nudge → \(outcome)")
            }
        }

        engine.onPiPFailed = { [weak self] reason in
            guard let self = self else { return }
            LumenDiag.log("pip failed reason=\(reason)")
            self.failPiPEntry()
        }

        engine.onGesture = { [weak self] action, value in
            self?.handlePageGesture(action, value)
        }

        engine.onDebugLog = { msg in
            LumenDiag.log("embed \(msg)")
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

    /// Applies the *verified* quality report: the real video height wins over the requested token,
    /// and "Auto" is shown whenever neither the height nor the reported token can be mapped.
    private func applyQualityReport(_ report: LumenQualityReport) {
        if report.videoHeight > 0, let mapped = LumenQuality.fromVideoHeight(report.videoHeight) {
            if activeQualityBadge != mapped.shortBadge { activeQualityBadge = mapped.shortBadge }
        } else if let mapped = LumenQuality.fromYTToken(report.reportedToken) {
            if activeQualityBadge != mapped.shortBadge { activeQualityBadge = mapped.shortBadge }
        } else if activeQualityBadge != Self.autoQualityBadge {
            activeQualityBadge = Self.autoQualityBadge
        }

        // Availability list only: the shared mapper stays the single source of truth for badges.
        applyReportedQuality(token: "", availableTokens: report.availableTokens, videoHeight: 0)

        if !report.isHonoured && !report.requestedToken.isEmpty {
            // Log only when the observed pair changes: telemetry repeats it every couple of seconds
            // and used to flood Diagnostics (hiding the real signal).
            let key = "\(report.requestedToken)|\(report.reportedToken)|\(report.videoHeight)"
            if key != lastQualityMissKey {
                lastQualityMissKey = key
                LumenDiag.log("quality not honoured req=\(report.requestedToken) real=\(report.reportedToken) h=\(report.videoHeight) kind=\(report.streamKind)")
            }
        } else {
            lastQualityMissKey = ""
        }
    }

    // MARK: - 2.5-Second Buffering / Stall Watchdog

    private func startWatchdogTimer() {
        guard watchdogTimer == nil else { return }
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.runWatchdogTick()
        }
    }

    private func runWatchdogTick() {
        guard isVisible, let vid = currentVideoId else { return }
        let now = Date()
        // Stand down while WebKit re-attaches the inline layer after a PiP move: the element is not
        // stalled there, it is switching renderers, and "recovering" it is the stutter itself.
        guard now >= pipTransitionUntil, !isPiPActive else { return }
        guard watchdogEvaluator.shouldTriggerRecovery(
            shouldBePlaying: shouldBePlaying,
            embedState: embedState,
            lastProgressAt: lastProgressAt,
            bufferingSince: bufferingSince,
            isInBackground: isInBackground,
            foregroundGraceUntil: foregroundGraceUntil,
            isPlayerReady: embedEngine.isReadyForCommands && !isAutoResuming,
            now: now
        ) else { return }

        recoveryAttempts += 1
        bufferingSince = now
        lastProgressAt = now
        LumenDiag.log("watchdog #\(recoveryAttempts) state=\(embedState.rawValue)")

        if recoveryAttempts <= 2 {
            // A stall is already detected here, so nudge (seek + play) instead of "resume if paused":
            // a frozen "playing" state must never be reported as fine ("already-playing").
            embedEngine.nudgePlayback(at: lastConfirmedTime) { [weak self] outcome in
                guard let self = self else { return }
                LumenDiag.log("watchdog nudge → \(outcome)")
                if outcome == "unreachable" || outcome == "no-bridge" {
                    self.recoveryAttempts = 0
                    self.foregroundGraceUntil = Date().addingTimeInterval(6.0)
                    self.hardReloadCurrentVideo(after: 0.5)
                }
            }
        } else if recoveryAttempts == 3 {
            // Soft reload at exact saved second without tearing down views
            foregroundGraceUntil = now.addingTimeInterval(5.0)
            bootstrappedCurrentVideo = false
            scheduleBootstrapDeadline()
            embedEngine.loadVideo(
                videoId: vid,
                startSeconds: lastConfirmedTime,
                preferredQuality: selectedQuality,
                playbackRate: playbackRate,
                forceReloadHost: true
            )
        } else {
            failPlayback("No se pudo recuperar la reproduccion. Pulsa reintentar.")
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
            position: max(clock.currentTime, lastConfirmedTime),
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

    private func fetchChapters(videoId: String) {
        chapterTask?.cancel()
        chapterTask = Task { [weak self] in
            let chaps = await LumenChapterClient.fetchChapters(videoId: videoId)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self = self, self.currentVideoId == videoId else { return }
                self.chapters = chaps
                if !chaps.isEmpty {
                    LumenDiag.log("chapters loaded \(chaps.count)")
                }
            }
        }
    }

    /// Plays the queue's next item, otherwise autoplays the related video for the one that ended.
    /// Works in PiP too: the embed keeps its player (`loadVideoById`) so the floating window stays.
    private func advanceQueue() {
        advanceTask?.cancel()
        if let next = LumenLocalStore.shared.dequeueNext() {
            LumenDiag.log("queue next \(next.videoId)")
            onToast?("Siguiente de la cola")
            openVideo(videoId: next.videoId, title: next.title, author: next.channelName, channelId: next.channelId)
            return
        }
        guard let endedId = currentVideoId else { return }
        advanceTask = Task { [weak self] in
            guard let next = await LumenNextVideoClient.fetchNext(videoId: endedId) else { return }
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self = self,
                      self.currentVideoId == endedId,
                      self.mode != .hidden,
                      (!self.isInBackground || self.isPiPActive) else { return }
                LumenDiag.log("autoplay next \(next.videoId)")
                self.onToast?("Reproduciendo el siguiente")
                self.openVideo(videoId: next.videoId, title: next.title)
            }
        }
    }

    private func fetchArtworkAndMetadata(videoId: String) {
        metadataTask?.cancel()
        metadataTask = Task { [weak self] in
            // 1. Fetch thumbnail for Lock Screen Now Playing
            if let thumbURL = URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg"),
               let (data, _) = try? await URLSession.shared.data(from: thumbURL),
               !Task.isCancelled,
               let img = UIImage(data: data) {
                let artwork = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
                await MainActor.run { [weak self] in
                    guard let self = self, self.currentVideoId == videoId else { return }
                    self.nowPlayingArtwork = artwork
                    self.updateNowPlaying(forcePaused: !self.isPlaying)
                }
            }

            guard !Task.isCancelled else { return }

            // 2. Fetch fast oEmbed title & author (works 100% without Google login!)
            if let oembedURL = URL(string: "https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=\(videoId)&format=json"),
               let (data, _) = try? await URLSession.shared.data(from: oembedURL),
               !Task.isCancelled,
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
        MPNowPlayingInfoCenter.default().playbackState = forcePaused ? .paused : .playing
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
