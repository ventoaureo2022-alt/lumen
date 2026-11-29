import Foundation
import UIKit
import WebKit

// MARK: - Weak WKScriptMessageHandler Proxy (Prevents Retain Cycles)

private final class WeakEmbedMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    init(_ delegate: WKScriptMessageHandler) { self.delegate = delegate }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - Immortal Surface Container (Reparented Across Mini / Expanded / Fullscreen / PiP — Zero Recreation)

final class LumenEmbedSurfaceView: UIView {
    let webView: WKWebView

    init(webView: WKWebView) {
        self.webView = webView
        super.init(frame: CGRect(x: 0, y: 0, width: 375, height: 211))
        backgroundColor = .black
        clipsToBounds = true
        isUserInteractionEnabled = true

        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.frame = bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(webView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 1, bounds.height > 1 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        webView.frame = bounds
        CATransaction.commit()
    }
}

// MARK: - Isolated Hybrid Video Engine (LumenEmbedEngine)

final class LumenEmbedEngine: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private static let contentRuleListIdentifier = "LumenEmbedAdBlockerV5"
    private static let mobileSafariUA =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.4 Mobile/15E148 Safari/604.1"

    let surfaceView: LumenEmbedSurfaceView
    let webView: WKWebView

    // Single-source-of-truth callbacks to LumenPlaybackEngine
    var onReady: ((String) -> Void)?
    var onStateChanged: ((LumenEmbedState, String) -> Void)?
    var onTelemetry: ((Double, Double, Double, LumenEmbedState, String, [String], String, String, String) -> Void)?
    /// Kept for source compatibility; the switch publishes onQualityReport instead (no duplicates).
    var onQualityChanged: ((String, [String], Int) -> Void)?
    var onQualityReport: ((LumenQualityReport) -> Void)?
    var onPiPStateChanged: ((String, Bool) -> Void)?
    var onPiPFailed: ((String) -> Void)?
    /// In-page gesture shield events: (action, value) — delivered on the main thread.
    var onGesture: ((String, Double) -> Void)?
    var onError: ((Int, String) -> Void)?
    var onEmbedBlocked: ((String, String) -> Void)?
    var onWebContentTerminated: (() -> Void)?
    var onBlackFrame: ((String) -> Void)?
    var onDebugLog: ((String) -> Void)?

    private var isContentBlockerReady = false
    private var isPlayerBootstrapped = false
    private var isFallbackWatchMode = false
    private var triedStandardHostForVideo: String = ""
    private var activeVideoId: String = ""
    private var pendingLoadRequest: (videoId: String, startSeconds: Double, quality: LumenQuality, rate: Double)?
    private var shouldAutoplay = true
    private var autoplayRetryTask: DispatchWorkItem?

    /// True from a navigation start until it finishes/fails: no JS command is valid meanwhile.
    private(set) var isPageLoadInFlight: Bool = false
    /// Last confirmed playback position, so recovery reloads never restart at 0.
    private(set) var lastKnownSeconds: Double = 0

    var isReadyForCommands: Bool { isPlayerBootstrapped && !isPageLoadInFlight && !activeVideoId.isEmpty }

    override init() {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .default()

        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(
            source: LumenEmbedConfig.buildEmbedBridgeScript(initialQuality: .p720, initialRate: 1.0, initialMuted: false),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        config.userContentController = ucc

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 375, height: 211), configuration: config)
        wv.customUserAgent = Self.mobileSafariUA
        wv.isOpaque = true
        wv.backgroundColor = .black
        wv.scrollView.backgroundColor = .black
        wv.scrollView.isScrollEnabled = false
        wv.scrollView.bounces = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.isUserInteractionEnabled = true
        wv.allowsBackForwardNavigationGestures = false
        if #available(iOS 16.4, *) { wv.isInspectable = true }

        self.webView = wv
        self.surfaceView = LumenEmbedSurfaceView(webView: wv)

        super.init()

        ucc.add(WeakEmbedMessageHandler(self), name: "lumenEmbedBridge")
        wv.navigationDelegate = self
        installContentBlocker()
    }

    deinit {
        autoplayRetryTask?.cancel()
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "lumenEmbedBridge")
    }

    // MARK: - Content Blocker Compilation / Fast Cached Lookup

    private func installContentBlocker() {
        let finishSetup: (WKContentRuleList?) -> Void = { [weak self] ruleList in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let ruleList = ruleList {
                    self.webView.configuration.userContentController.add(ruleList)
                }
                self.isContentBlockerReady = true
                if let pending = self.pendingLoadRequest {
                    self.pendingLoadRequest = nil
                    self.loadVideo(
                        videoId: pending.videoId,
                        startSeconds: pending.startSeconds,
                        preferredQuality: pending.quality,
                        playbackRate: pending.rate,
                        forceReloadHost: true
                    )
                }
            }
        }

        WKContentRuleListStore.default().lookUpContentRuleList(forIdentifier: Self.contentRuleListIdentifier) { cached, _ in
            if let cached = cached {
                finishSetup(cached)
            } else {
                WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: Self.contentRuleListIdentifier,
                    encodedContentRuleList: LumenEmbedConfig.embedContentBlockerJSON
                ) { compiled, _ in
                    finishSetup(compiled)
                }
            }
        }
    }

    // MARK: - Playback Commands (Native -> Official YouTube IFrame API)

    func loadVideo(
        videoId: String,
        startSeconds: Double = 0,
        preferredQuality: LumenQuality = .p720,
        playbackRate: Double = 1.0,
        forceReloadHost: Bool = false
    ) {
        let cleanId = LumenEmbedConfig.sanitizeVideoId(videoId)
        guard !cleanId.isEmpty else { return }

        lastKnownSeconds = max(0, startSeconds)
        shouldAutoplay = true

        guard isContentBlockerReady else {
            isPageLoadInFlight = true
            pendingLoadRequest = (cleanId, startSeconds, preferredQuality, playbackRate)
            return
        }

        activeVideoId = cleanId

        // Fast path: reuse live YT.Player instance inside the immortal WKWebView (zero reload!)
        if isPlayerBootstrapped && !isFallbackWatchMode && !forceReloadHost {
            let startStr = String(format: "%.2f", max(0, startSeconds))
            let rateStr = String(format: "%.2f", min(2.0, max(0.25, playbackRate)))
            let js = "window.__lumenLoadVideo && window.__lumenLoadVideo('\(cleanId)', \(startStr), '\(preferredQuality.ytToken)', \(preferredQuality.targetHeight), \(rateStr));"
            evaluate(js)
            return
        }

        // Initial bootstrap or recovery reload via direct URLRequest with real HTTPS Referer
        isPlayerBootstrapped = false
        isFallbackWatchMode = false
        if let req = LumenEmbedConfig.makeEmbedRequest(videoId: cleanId, startSeconds: startSeconds, muted: false) {
            isPageLoadInFlight = true
            webView.load(req)
        }
    }

    /// Embed-disabled (101 / 150 / UNPLAYABLE) surface: never navigates again, never restarts a video.
    /// The playback engine surfaces a native notice with "Open in Safari" instead of a third YouTube page.
    func loadEmbedRestrictedFallback(videoId: String, startSeconds: Double) {
        let cleanId = LumenEmbedConfig.sanitizeVideoId(videoId)
        guard !cleanId.isEmpty else { return }
        isPlayerBootstrapped = false
        shouldAutoplay = false
        autoplayRetryTask?.cancel()
        activeVideoId = cleanId
        lastKnownSeconds = max(0, startSeconds)
        pauseImmediate()
        LumenDiag.log("embed blocked fallback for \(cleanId)")
        onEmbedBlocked?(cleanId, "Este vídeo solo se puede ver en YouTube")
    }

    func playVideo() {
        if isFallbackWatchMode {
            evaluate("document.querySelector('video')?.play().catch(()=>{});")
        } else {
            evaluate("window.__lumenPlay && window.__lumenPlay();")
        }
    }

    func pauseVideo() {
        shouldAutoplay = false
        autoplayRetryTask?.cancel()
        if isFallbackWatchMode {
            evaluate("document.querySelectorAll('video,audio').forEach(m=>{try{m.pause();}catch(e){}});")
        } else {
            evaluate("window.__lumenPause && window.__lumenPause();")
        }
    }

    /// Immediate dual-layer silence for PiP 'X' close & stop: pauses BOTH YT.Player and raw <video> elements.
    func pauseImmediate() {
        evaluate("""
        (function() {
          try { if (window.__lumenPause) window.__lumenPause(); } catch (e) {}
          try { document.querySelectorAll('video,audio').forEach(function(m){ m.pause(); }); } catch (e) {}
        })();
        """)
    }

    func seekTo(_ seconds: Double, allowSeekAhead: Bool = true) {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        if isFallbackWatchMode {
            evaluate("var v=document.querySelector('video'); if(v){v.currentTime=\(String(format: "%.2f", clamped));}")
        } else {
            let ahead = allowSeekAhead ? "true" : "false"
            evaluate("window.__lumenSeekTo && window.__lumenSeekTo(\(String(format: "%.2f", clamped)), \(ahead));")
        }
    }

    /// Non-destructive recovery. Returns 'already-playing' | 'resumed' | 'reloaded-seek' |
    /// 'unreachable' | 'no-bridge' | 'error'.
    func recoverFromBuffering(at seconds: Double, completion: ((String) -> Void)? = nil) {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        let sec = String(format: "%.2f", clamped)
        let cb = completion
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.recoverFromBuffering(at: clamped, completion: cb)
            }
            return
        }
        if isFallbackWatchMode {
            webView.evaluateJavaScript(
                "(function(){var v=document.querySelector('video');if(!v){return 'unreachable';}" +
                "if(v.paused){v.currentTime=\(sec);v.play().catch(function(){});return 'resumed';}" +
                "return 'already-playing';})()"
            ) { result, _ in cb?((result as? String) ?? "unknown") }
            return
        }
        webView.evaluateJavaScript(
            "window.__lumenRecoverBuffering ? window.__lumenRecoverBuffering(\(sec)) : 'no-bridge';"
        ) { result, error in
            if error != nil {
                cb?("unreachable")
                return
            }
            cb?((result as? String) ?? "unknown")
        }
    }

    /// Forces the decoder to re-engage at the given second (seek + play). Used only when a stall has
    /// already been detected, so a frozen "playing" state is actually recovered instead of being
    /// reported as fine. Returns 'nudged' | 'unreachable' | 'no-bridge' | 'error'.
    func nudgePlayback(at seconds: Double, completion: ((String) -> Void)? = nil) {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        let sec = String(format: "%.2f", clamped)
        let cb = completion
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.nudgePlayback(at: clamped, completion: cb)
            }
            return
        }
        if isFallbackWatchMode {
            webView.evaluateJavaScript(
                "(function(){var v=document.querySelector('video');if(!v){return 'unreachable';}" +
                "try{v.currentTime=\(sec);}catch(e){}v.play().catch(function(){});return 'nudged';})()"
            ) { result, _ in cb?((result as? String) ?? "unknown") }
            return
        }
        webView.evaluateJavaScript(
            "window.__lumenNudgePlayback ? window.__lumenNudgePlayback(\(sec)) : 'no-bridge';"
        ) { result, error in
            if error != nil {
                cb?("unreachable")
                return
            }
            cb?((result as? String) ?? "unknown")
        }
    }

    func setQuality(_ quality: LumenQuality) {
        evaluate("window.__lumenSetQuality && window.__lumenSetQuality('\(quality.ytToken)', \(quality.targetHeight));")
    }

    func setPlaybackRate(_ rate: Double) {
        let clamped = min(2.0, max(0.25, rate))
        if isFallbackWatchMode {
            evaluate("var v=document.querySelector('video'); if(v){v.playbackRate=\(String(format: "%.2f", clamped));}")
        } else {
            evaluate("window.__lumenSetPlaybackRate && window.__lumenSetPlaybackRate(\(String(format: "%.2f", clamped)));")
        }
    }

    func setAspectFill(_ fill: Bool) {
        if isFallbackWatchMode {
            evaluate("document.documentElement.classList.toggle('lumen-aspect-fill', \(fill ? "true" : "false"));")
        } else {
            evaluate("window.__lumenSetAspectFill && window.__lumenSetAspectFill(\(fill ? "true" : "false"));")
        }
    }

    func enterPictureInPicture() {
        if isFallbackWatchMode {
            evaluate("var v=document.querySelector('video'); if(v && v.webkitSetPresentationMode){v.webkitSetPresentationMode('picture-in-picture');}")
        } else {
            evaluate("window.__lumenEnterPiP && window.__lumenEnterPiP();")
        }
    }

    func exitPictureInPicture() {
        if isFallbackWatchMode {
            evaluate("var v=document.querySelector('video'); if(v && v.webkitSetPresentationMode){v.webkitSetPresentationMode('inline');}")
        } else {
            evaluate("window.__lumenExitPiP && window.__lumenExitPiP();")
        }
    }

    /// Asks the page for PiP at the exact moment the app leaves the foreground. WebKit honours this
    /// only together with iOS automatic PiP; the verdict (and the real presentation mode) is what
    /// gets logged, so a refusal is visible instead of being guessed.
    func tryBackgroundPiP(completion: ((String) -> Void)? = nil) {
        if isFallbackWatchMode {
            evaluate("var v=document.querySelector('video'); if(v && v.webkitSetPresentationMode){v.webkitSetPresentationMode('picture-in-picture');}")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                self?.readPresentationMode(after: 0) { mode in
                    completion?("mode=\(mode ?? "-")")
                }
            }
            return
        }
        webView.evaluateJavaScript(
            "window.__lumenTryBackgroundPiP ? window.__lumenTryBackgroundPiP() : 'no-bridge';"
        ) { [weak self] result, _ in
            let verdict = (result as? String) ?? "unknown"
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                self?.readPresentationMode(after: 0) { mode in
                    completion?("\(verdict) mode=\(mode ?? "-")")
                }
            }
        }
    }

    /// Reads the real presentation mode of the main <video>. nil when there is no video element.
    func readPresentationMode(after delay: TimeInterval, completion: @escaping (String?) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self else {
                completion(nil)
                return
            }
            self.webView.evaluateJavaScript(
                "(function(){var v=document.querySelector('video');return v?(v.webkitPresentationMode||'inline'):null;})()"
            ) { result, _ in completion(result as? String) }
        }
    }

    /// Installs/updates the invisible PiP hotspot inside the page. `rect` is in surfaceView (point) coordinates.
    func installPiPHotspot(_ rect: CGRect) {
        let left = Int(rect.minX.rounded())
        let top = Int(rect.minY.rounded())
        let w = Int(max(24, rect.width).rounded())
        let h = Int(max(24, rect.height).rounded())
        evaluate("window.__lumenInstallPiPHotspot && window.__lumenInstallPiPHotspot(\(left), \(top), \(w), \(h));")
    }

    func setPiPArmed(_ armed: Bool) {
        evaluate("window.__lumenSetPiPArmed && window.__lumenSetPiPArmed(\(armed ? "true" : "false"));")
    }

    func removePiPHotspot() {
        evaluate("window.__lumenRemovePiPHotspot && window.__lumenRemovePiPHotspot();")
    }

    /// Forces a layout + tiny seek so WebKit re-attaches the video layer after a UIView reparent.
    func repaintAfterReparent() {
        webView.setNeedsLayout()
        webView.layoutIfNeeded()
        evaluate("""
        (function(){try{var v=document.querySelector('video');
          if(!v||v.paused||v.readyState<2)return;
          var t=v.currentTime,d=isFinite(v.duration)?v.duration:0;
          if(d>0&&t<d-0.05){v.currentTime=t+0.001;}}catch(e){}})();
        """)
    }

    func piPDiagnostics(completion: ((String) -> Void)? = nil) {
        let cb = completion
        webView.evaluateJavaScript("window.__lumenPiPDiagnostics ? window.__lumenPiPDiagnostics() : 'no-bridge';") { result, _ in
            cb?((result as? String) ?? "unknown")
        }
    }

    func stopAndClear() {
        shouldAutoplay = false
        autoplayRetryTask?.cancel()
        removePiPHotspot()
        pauseImmediate()
        activeVideoId = ""
    }

    private func evaluate(_ js: String) {
        if Thread.isMainThread {
            webView.evaluateJavaScript(js, completionHandler: nil)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.webView.evaluateJavaScript(js, completionHandler: nil)
            }
        }
    }

    // MARK: - Autoplay Retry (Recoveries may land before the player accepts playVideo)

    private func scheduleAutoplayRetry() {
        autoplayRetryTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            guard let self = self, self.shouldAutoplay else { return }
            self.evaluate("window.__lumenPlay && window.__lumenPlay();")
        }
        autoplayRetryTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: task)
    }

    // MARK: - Standard-Host Retry & Human Readable Block Reasons

    private func retryOnStandardHost(startSeconds: Double) -> Bool {
        guard !activeVideoId.isEmpty, triedStandardHostForVideo != activeVideoId else { return false }
        triedStandardHostForVideo = activeVideoId
        isPlayerBootstrapped = false
        isPageLoadInFlight = true
        guard let req = LumenEmbedConfig.makeEmbedRequest(
            videoId: activeVideoId,
            startSeconds: startSeconds,
            muted: false,
            useStandardHostFallback: true
        ) else { return false }
        webView.load(req)
        LumenDiag.log("retry standard host \(activeVideoId) @\(Int(startSeconds))s")
        return true
    }

    private static func humanReason(status: String, reason: String) -> String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        switch status {
        case "LOGIN_REQUIRED": return "YouTube pide iniciar sesión para este vídeo"
        case "UNPLAYABLE":     return "El propietario no permite la reproducción incrustada"
        default:               return "Este vídeo no está disponible para incrustar"
        }
    }

    // MARK: - WKScriptMessageHandler (Single Source of Truth from IFrame Bridge)

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "lumenEmbedBridge",
              let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            switch type {
            case "ready":
                self.isPlayerBootstrapped = true
                let vid = (body["videoId"] as? String) ?? self.activeVideoId
                self.onReady?(vid)
                self.scheduleAutoplayRetry()

            case "stateChange":
                let raw = (body["state"] as? Int) ?? -1
                let state = LumenEmbedState(rawValue: raw) ?? .unstarted
                let vid = (body["videoId"] as? String) ?? self.activeVideoId
                self.onStateChanged?(state, vid)

            case "timeUpdate":
                let currentTime = Self.doubleValue(body["currentTime"])
                let duration = Self.doubleValue(body["duration"])
                let buffered = Self.doubleValue(body["bufferedFraction"])
                let stateRaw = (body["state"] as? Int) ?? -1
                let state = LumenEmbedState(rawValue: stateRaw) ?? .unstarted
                let quality = (body["quality"] as? String) ?? ""
                let avail = (body["availableQualities"] as? [String]) ?? []
                let title = (body["title"] as? String) ?? ""
                let author = (body["author"] as? String) ?? ""
                let vid = (body["videoId"] as? String) ?? self.activeVideoId
                self.onTelemetry?(currentTime, duration, buffered, state, quality, avail, title, author, vid)
                if currentTime > 0 { self.lastKnownSeconds = currentTime }
                self.isPageLoadInFlight = false

            case "qualityChange":
                let quality = (body["quality"] as? String) ?? ""
                let requested = (body["requestedQuality"] as? String) ?? ""
                let avail = (body["availableQualities"] as? [String]) ?? []
                let height = (body["videoHeight"] as? Int) ?? 0
                let streamKind = (body["streamKind"] as? String) ?? ""
                let honoured = (body["honoured"] as? Bool) ?? false
                self.onQualityReport?(LumenQualityReport(
                    requestedToken: requested,
                    reportedToken: quality,
                    availableTokens: avail,
                    videoHeight: height,
                    streamKind: streamKind,
                    isHonoured: honoured
                ))

            case "videoDimensions":
                let height = (body["height"] as? Int) ?? 0
                if height > 0 {
                    self.onQualityReport?(LumenQualityReport(
                        requestedToken: "",
                        reportedToken: "",
                        availableTokens: [],
                        videoHeight: height,
                        streamKind: "",
                        isHonoured: false
                    ))
                }

            case "pipState":
                let mode = (body["mode"] as? String) ?? "inline"
                let paused = (body["paused"] as? Bool) ?? false
                self.onPiPStateChanged?(mode, paused)

            case "pipFailed":
                let reason = (body["reason"] as? String) ?? "unknown"
                LumenDiag.log("pipFailed \(reason)")
                self.onPiPFailed?(reason)

            case "gesture":
                let action = (body["action"] as? String) ?? ""
                let value = Self.doubleValue(body["value"])
                if !action.isEmpty { self.onGesture?(action, value) }

            case "blackFrame":
                let msg = (body["msg"] as? String) ?? ""
                self.onBlackFrame?(msg)

            case "debug":
                let msg = (body["msg"] as? String) ?? ""
                self.onDebugLog?(msg)

            case "error":
                let code = (body["code"] as? Int) ?? -1
                let vid = (body["videoId"] as? String) ?? self.activeVideoId
                if (code == 152 || code == 153),
                   self.retryOnStandardHost(startSeconds: self.lastKnownSeconds) {
                    LumenDiag.log("embed error \(code) → standard host retry")
                } else {
                    LumenDiag.log("embed error \(code) for \(vid)")
                    self.onError?(code, vid)
                }

            case "playabilityBlocked":
                let status = (body["status"] as? String) ?? ""
                let reason = (body["reason"] as? String) ?? ""
                if !self.activeVideoId.isEmpty {
                    let retried = self.retryOnStandardHost(startSeconds: self.lastKnownSeconds)
                    if !retried {
                        let human = Self.humanReason(status: status, reason: reason)
                        LumenDiag.log("playabilityBlocked \(status) for \(self.activeVideoId)")
                        self.onEmbedBlocked?(self.activeVideoId, human)
                    }
                }

            default:
                break
            }
        }
    }

    private static func doubleValue(_ any: Any?) -> Double {
        if let d = any as? Double { return d }
        if let i = any as? Int { return Double(i) }
        if let n = any as? NSNumber { return n.doubleValue }
        return 0
    }

    // MARK: - WKNavigationDelegate (Keep Navigation Locked to Official Embed Origins)

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let host = (url.host ?? "").lowercased()
        if url.scheme == "about" ||
           host.contains("youtube-nocookie.com") ||
           host.contains("youtube.com") ||
           host.contains("ytimg.com") ||
           host.contains("googlevideo.com") ||
           host.contains("google.com") {
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isPlayerBootstrapped = false
        isPageLoadInFlight = true
        LumenDiag.log("didStartProvisional \(webView.url?.absoluteString ?? "-")")
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        LumenDiag.log("didCommit \(webView.url?.absoluteString ?? "-")")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isPageLoadInFlight = false
        LumenDiag.log("didFinish \(webView.url?.absoluteString ?? "-")")
        guard isFallbackWatchMode else { return }
        // In fallback mode for embed-disabled videos, kick off telemetry polling & playback
        let fallbackJS = """
        (function() {
          if (window.__lumenFallbackPoller) return;
          window.__lumenFallbackPoller = setInterval(function() {
            var v = document.querySelector('video');
            if (!v) return;
            var st = v.paused ? 2 : (v.readyState < 3 ? 3 : 1);
            try {
              window.webkit.messageHandlers.lumenEmbedBridge.postMessage({
                type: 'timeUpdate',
                currentTime: isFinite(v.currentTime) ? v.currentTime : 0,
                duration: isFinite(v.duration) ? v.duration : 0,
                bufferedFraction: 0,
                state: st,
                quality: v.videoHeight >= 900 ? 'hd1080' : (v.videoHeight >= 600 ? 'hd720' : (v.videoHeight >= 420 ? 'large' : 'medium')),
                availableQualities: ['hd1080', 'hd720', 'large', 'medium'],
                title: document.title.replace(/ - YouTube$/i, ''),
                author: '',
                videoId: '\(activeVideoId)'
              });
            } catch (e) {}
          }, 300);
          var v = document.querySelector('video');
          if (v) v.play().catch(function(){});
        })();
        """
        evaluate(fallbackJS)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isPageLoadInFlight = false
        LumenDiag.log("didFail \(error.localizedDescription)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isPageLoadInFlight = false
        LumenDiag.log("didFailProvisional \(error.localizedDescription)")
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isPlayerBootstrapped = false
        isPageLoadInFlight = false
        LumenDiag.log("WebContent terminated")
        onWebContentTerminated?()
    }
}
