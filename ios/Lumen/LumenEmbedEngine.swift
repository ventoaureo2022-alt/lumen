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
        isUserInteractionEnabled = false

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
    var onQualityChanged: ((String, [String], Int) -> Void)?
    var onPiPStateChanged: ((String, Bool) -> Void)?
    var onError: ((Int, String) -> Void)?

    private var isContentBlockerReady = false
    private var isPlayerBootstrapped = false
    private var isFallbackWatchMode = false
    private var triedStandardHostForVideo: String = ""
    private var activeVideoId: String = ""
    private var pendingLoadRequest: (videoId: String, startSeconds: Double, quality: LumenQuality, rate: Double)?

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
        wv.isUserInteractionEnabled = false

        self.webView = wv
        self.surfaceView = LumenEmbedSurfaceView(webView: wv)

        super.init()

        ucc.add(WeakEmbedMessageHandler(self), name: "lumenEmbedBridge")
        wv.navigationDelegate = self
        installContentBlocker()
    }

    deinit {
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

        guard isContentBlockerReady else {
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
            webView.load(req)
        }
    }

    /// Clean fallback when an uploader explicitly disabled embedding (YouTube Error 101 / 150).
    /// Loads inside the same isolated ad-blocked WebView with pointer-events: none & full-bleed <video>.
    func loadEmbedRestrictedFallback(videoId: String, startSeconds: Double) {
        let cleanId = LumenEmbedConfig.sanitizeVideoId(videoId)
        guard !cleanId.isEmpty else { return }
        isPlayerBootstrapped = false
        isFallbackWatchMode = true
        activeVideoId = cleanId
        let t = max(0, Int(startSeconds.rounded(.down)))
        var urlStr = "https://m.youtube.com/watch?v=\(cleanId)"
        if t > 0 { urlStr += "&t=\(t)s" }
        if let url = URL(string: urlStr) {
            webView.load(URLRequest(url: url))
        }
    }

    func playVideo() {
        if isFallbackWatchMode {
            evaluate("document.querySelector('video')?.play().catch(()=>{});")
        } else {
            evaluate("window.__lumenPlay && window.__lumenPlay();")
        }
    }

    func pauseVideo() {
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

    func recoverFromBuffering(at seconds: Double) {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        if isFallbackWatchMode {
            evaluate("var v=document.querySelector('video'); if(v){v.currentTime=\(String(format: "%.2f", clamped)); v.play().catch(()=>{});}")
        } else {
            evaluate("window.__lumenRecoverBuffering && window.__lumenRecoverBuffering(\(String(format: "%.2f", clamped)));")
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

    func stopAndClear() {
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

            case "qualityChange":
                let quality = (body["quality"] as? String) ?? ""
                let avail = (body["availableQualities"] as? [String]) ?? []
                let height = (body["videoHeight"] as? Int) ?? 0
                self.onQualityChanged?(quality, avail, height)

            case "videoDimensions":
                let height = (body["height"] as? Int) ?? 0
                if height > 0 {
                    self.onQualityChanged?("", [], height)
                }

            case "pipState":
                let mode = (body["mode"] as? String) ?? "inline"
                let paused = (body["paused"] as? Bool) ?? false
                self.onPiPStateChanged?(mode, paused)

            case "error":
                let code = (body["code"] as? Int) ?? -1
                let vid = (body["videoId"] as? String) ?? self.activeVideoId
                self.onError?(code, vid)

            case "playabilityBlocked":
                let status = (body["status"] as? String) ?? ""
                if status == "LOGIN_REQUIRED" && self.triedStandardHostForVideo != self.activeVideoId && !self.activeVideoId.isEmpty {
                    self.triedStandardHostForVideo = self.activeVideoId
                    self.isPlayerBootstrapped = false
                    if let req = LumenEmbedConfig.makeEmbedRequest(
                        videoId: self.activeVideoId,
                        startSeconds: 0,
                        muted: false,
                        useStandardHostFallback: true
                    ) {
                        self.webView.load(req)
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

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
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
}
