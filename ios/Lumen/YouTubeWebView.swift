import SwiftUI
import Combine
import UIKit
import WebKit

final class LumenWebModel: ObservableObject {
    @Published var canGoBack = false
    @Published var toastMessage: String?
    @Published var sleepRemainingSeconds: Int = 0
    @Published var showSettingsSheet = false

    @AppStorage("adBlockEnabled") var adBlockEnabled = true
    @AppStorage("backgroundAudioEnabled") var backgroundAudioEnabled = true
    @AppStorage("autoPiPEnabled") var autoPiPEnabled = true
    @AppStorage("sponsorBlockEnabled") var sponsorBlockEnabled = true
    @AppStorage("playbackRate") var playbackRate = 1.0
    @AppStorage("preferredVideoQuality") var preferredQualityRaw = VideoQuality.p720.rawValue

    var preferredQuality: VideoQuality {
        get { VideoQuality(rawValue: preferredQualityRaw) ?? .p720 }
        set {
            preferredQualityRaw = newValue.rawValue
            nativePlayer.selectQuality(newValue)
            objectWillChange.send()
        }
    }

    let nativePlayer = NativePlayerController()
    weak var webView: WKWebView?

    private var sleepTimer: Timer?
    private var toastTask: DispatchWorkItem?
    private var playerCancellable: AnyCancellable?

    init() {
        nativePlayer.selectedQuality = VideoQuality(rawValue: preferredQualityRaw) ?? .p720
        nativePlayer.activeQualityBadge = nativePlayer.selectedQuality.shortBadge

        playerCancellable = nativePlayer.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.objectWillChange.send()
            }
        }
        nativePlayer.onToast = { [weak self] msg in
            self?.showToast(msg)
        }
        nativePlayer.onWebPlayerVisibilityChange = { [weak self] expandedActive in
            self?.syncWebAudioGuard(expandedActive: expandedActive)
        }
        nativePlayer.onPlaybackStateChanged = { [weak self] _ in
            guard let self = self else { return }
            self.syncWebAudioGuard(expandedActive: self.nativePlayer.isVisible && !self.nativePlayer.isMinimized)
        }
        nativePlayer.onHistoryPing = { [weak self] videoId, currentTime, duration, isInitial in
            self?.reportHistoryToWebView(
                videoId: videoId,
                currentTime: currentTime,
                duration: duration,
                isInitial: isInitial
            )
        }
    }

    func showToast(_ message: String) {
        DispatchQueue.main.async {
            self.toastTask?.cancel()
            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                self.toastMessage = message
            }
            let item = DispatchWorkItem {
                withAnimation(.easeOut(duration: 0.22)) {
                    self.toastMessage = nil
                }
            }
            self.toastTask = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: item)
        }
    }

    /// Tells the WebView whether the expanded native player replaces `#player-container-id`
    /// AND whether ANY native playback (expanded, mini-player, or PiP) is active so Home feed
    /// autoplay previews are strictly muted/paused (zero dual audio).
    func syncWebAudioGuard(expandedActive: Bool) {
        let audioBlocking = nativePlayer.isVisible || nativePlayer.isPiPActive || nativePlayer.isPlaying
        DispatchQueue.main.async {
            let js = "window.__lumenSetNativePlayerActive && window.__lumenSetNativePlayerActive(\(expandedActive ? "true" : "false"), \(audioBlocking ? "true" : "false"));"
            self.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func reportHistoryToWebView(videoId: String, currentTime: Double, duration: Double, isInitial: Bool) {
        let safeTitle = jsonEscaped(nativePlayer.currentTitle)
        let safeAuthor = jsonEscaped(nativePlayer.currentAuthor)
        let js = """
        window.__lumenReportHistory && window.__lumenReportHistory(
          \(jsonEscaped(videoId)),
          \(String(format: "%.2f", currentTime)),
          \(String(format: "%.2f", duration)),
          \(isInitial ? "true" : "false"),
          \(safeTitle),
          \(safeAuthor)
        );
        """
        DispatchQueue.main.async {
            self.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func jsonEscaped(_ value: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [value]),
           let arrStr = String(data: data, encoding: .utf8),
           arrStr.count >= 2 {
            return String(arrStr.dropFirst().dropLast())
        }
        return "\"\""
    }

    func handleWatchVideo(_ videoId: String) {
        nativePlayer.openVideo(
            videoId: videoId,
            autoPiP: autoPiPEnabled,
            sponsorBlock: sponsorBlockEnabled,
            playbackRate: playbackRate,
            preferredQuality: preferredQuality
        )
        syncWebAudioGuard(expandedActive: true)
    }

    func handleLeaveWatch() {
        if nativePlayer.isVisible {
            nativePlayer.minimizeForBrowsing()
        }
        syncWebAudioGuard(expandedActive: false)
    }

    func handleEnterShorts() {
        if nativePlayer.isVisible && !nativePlayer.isMinimized {
            minimizeToHome()
            return
        }
        if nativePlayer.isVisible && nativePlayer.isMinimized {
            // Stop mini-player audio cleanly when user intentionally enters Shorts -> zero dual audio
            nativePlayer.pause()
            syncWebAudioGuard(expandedActive: false)
        }
    }

    func syncConfig() {
        nativePlayer.updateConfig(
            sponsorBlock: sponsorBlockEnabled,
            playbackRate: playbackRate,
            autoPiP: autoPiPEnabled,
            preferredQuality: preferredQuality
        )
        let js = """
        if (window.__lumenConfig) {
          window.__lumenConfig.adBlock = \(adBlockEnabled ? "true" : "false");
          window.__lumenConfig.bgAudio = \(backgroundAudioEnabled ? "true" : "false");
        }
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func reload() {
        webView?.reload()
    }

    func goHomeInstant() {
        let js = """
        (function() {
          var homeBtn = document.querySelector('ytm-pivot-bar-item-renderer a[href="/"], ytm-pivot-bar-item-renderer .pivot-w2w, a#home-icon, ytm-home-logo a');
          if (homeBtn) { homeBtn.click(); return; }
          if (location.pathname !== '/') { location.href = 'https://m.youtube.com/'; }
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func minimizeToHome() {
        nativePlayer.minimizeForBrowsing()
        goHomeInstant()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            self.syncWebAudioGuard(expandedActive: false)
        }
    }

    func goBack() {
        if nativePlayer.isVisible && !nativePlayer.isMinimized {
            minimizeToHome()
            return
        }
        if webView?.canGoBack == true {
            webView?.goBack()
        } else {
            goHomeInstant()
        }
    }

    func setSleepTimer(minutes: Int) {
        sleepTimer?.invalidate()
        sleepTimer = nil
        if minutes <= 0 {
            sleepRemainingSeconds = 0
            showToast("Temporizador desactivado")
            return
        }
        sleepRemainingSeconds = minutes * 60
        showToast("Temporizador: \(minutes) min")
        sleepTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] t in
            guard let self = self else { t.invalidate(); return }
            if self.sleepRemainingSeconds > 1 {
                self.sleepRemainingSeconds -= 1
            } else {
                t.invalidate()
                self.sleepTimer = nil
                self.sleepRemainingSeconds = 0
                self.nativePlayer.pause()
                self.webView?.evaluateJavaScript("document.querySelectorAll('video,audio').forEach(m=>m.pause());", completionHandler: nil)
                self.showToast("Temporizador finalizado — vídeo pausado")
            }
        }
    }

    func clearCacheAndReload() {
        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
        WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) {
            DispatchQueue.main.async {
                self.showToast("Caché limpiada")
                self.webView?.reload()
            }
        }
    }
}

struct YouTubeWebView: UIViewRepresentable {
    @ObservedObject var model: LumenWebModel

    private static let safariMobileUA =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.4 Mobile/15E148 Safari/604.1"

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.preferredContentMode = .mobile
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .default()

        let ucc = WKUserContentController()
        ucc.add(context.coordinator, name: "lumenBridge")
        ucc.addUserScript(WKUserScript(
            source: AdBlockEngine.buildInjectionScript(
                adBlockEnabled: model.adBlockEnabled,
                backgroundAudioEnabled: model.backgroundAudioEnabled
            ),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        config.userContentController = ucc

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = Self.safariMobileUA
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        // Native iOS interactive edge-swipe back/forward gesture
        webView.allowsBackForwardNavigationGestures = true
        // Strict Safe Area control: SwiftUI frames the WebView strictly below the Dynamic Island shield
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = true
        webView.backgroundColor = UIColor(red: 0.031, green: 0.035, blue: 0.055, alpha: 1.0)
        webView.scrollView.backgroundColor = webView.backgroundColor
        webView.scrollView.indicatorStyle = .white

        let refresh = UIRefreshControl()
        refresh.tintColor = UIColor(red: 1.0, green: 0.37, blue: 0.23, alpha: 1.0)
        refresh.addTarget(context.coordinator, action: #selector(Coordinator.handleRefresh(_:)), for: .valueChanged)
        webView.scrollView.refreshControl = refresh

        model.webView = webView

        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "LumenYouTubeAdBlockerV4",
            encodedContentRuleList: AdBlockEngine.contentBlockerJSON
        ) { ruleList, _ in
            DispatchQueue.main.async {
                if let ruleList = ruleList, self.model.adBlockEnabled {
                    webView.configuration.userContentController.add(ruleList)
                }
                if let url = URL(string: "https://m.youtube.com") {
                    webView.load(URLRequest(url: url))
                }
            }
        }

        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let model: LumenWebModel

        init(model: LumenWebModel) {
            self.model = model
        }

        @objc func handleRefresh(_ sender: UIRefreshControl) {
            model.webView?.reload()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                sender.endRefreshing()
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "lumenBridge",
                  let body = message.body as? [String: Any],
                  let type = body["type"] as? String else { return }

            DispatchQueue.main.async {
                switch type {
                case "watchVideo":
                    if let vid = body["videoId"] as? String {
                        self.model.handleWatchVideo(vid)
                    }
                case "leaveWatch":
                    self.model.handleLeaveWatch()
                case "enterShorts":
                    self.model.handleEnterShorts()
                case "openSettings":
                    self.model.showSettingsSheet = true
                case "seek":
                    if let sec = body["seconds"] as? Double {
                        self.model.nativePlayer.seek(to: sec)
                    } else if let secInt = body["seconds"] as? Int {
                        self.model.nativePlayer.seek(to: Double(secInt))
                    }
                case "toast":
                    if let msg = body["message"] as? String {
                        self.model.showToast(msg)
                    }
                default:
                    break
                }
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.model.canGoBack = webView.canGoBack
                self.model.syncConfig()
                let expanded = self.model.nativePlayer.isVisible && !self.model.nativePlayer.isMinimized
                self.model.syncWebAudioGuard(expandedActive: expanded)
            }
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.model.canGoBack = webView.canGoBack
            }
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }
    }
}
