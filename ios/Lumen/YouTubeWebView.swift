import SwiftUI
import Combine
import UIKit
import WebKit

final class LumenWebModel: ObservableObject {
    @Published var canGoBack = false
    @Published var toastMessage: String?
    @Published var sleepRemainingSeconds: Int = 0

    @AppStorage("adBlockEnabled") var adBlockEnabled = true
    @AppStorage("backgroundAudioEnabled") var backgroundAudioEnabled = true
    @AppStorage("autoPiPEnabled") var autoPiPEnabled = true
    @AppStorage("sponsorBlockEnabled") var sponsorBlockEnabled = true
    @AppStorage("playbackRate") var playbackRate = 1.0

    let nativePlayer = NativePlayerController()
    weak var webView: WKWebView?

    private var sleepTimer: Timer?
    private var toastTask: DispatchWorkItem?
    private var playerCancellable: AnyCancellable?

    init() {
        playerCancellable = nativePlayer.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.objectWillChange.send()
            }
        }
        nativePlayer.onToast = { [weak self] msg in
            self?.showToast(msg)
        }
        nativePlayer.onWebPlayerVisibilityChange = { [weak self] active in
            self?.setWebNativePlayerFlag(active)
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
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: item)
        }
    }

    func setWebNativePlayerFlag(_ active: Bool) {
        DispatchQueue.main.async {
            self.webView?.evaluateJavaScript(
                "window.__lumenSetNativePlayerActive && window.__lumenSetNativePlayerActive(\(active ? "true" : "false"));",
                completionHandler: nil
            )
        }
    }

    func handleWatchVideo(_ videoId: String) {
        nativePlayer.openVideo(
            videoId: videoId,
            autoPiP: autoPiPEnabled,
            sponsorBlock: sponsorBlockEnabled,
            playbackRate: playbackRate
        )
    }

    func handleLeaveWatch() {
        // Keep video playing seamlessly in compact mini-player while browsing Home / Back!
        if nativePlayer.isVisible {
            nativePlayer.minimizeForBrowsing()
        }
    }

    func handleEnterShorts() {
        // If user was watching a full video and swiped back accidentally onto /shorts, redirect cleanly to Home & KEEP playing!
        if nativePlayer.isVisible && !nativePlayer.isMinimized {
            minimizeToHome()
            return
        }
        // Only pause watch video when user intentionally tapped Shorts tab while already minimized
        if nativePlayer.isVisible && nativePlayer.isMinimized {
            nativePlayer.pause()
        }
    }

    func syncConfig() {
        nativePlayer.updateConfig(
            sponsorBlock: sponsorBlockEnabled,
            playbackRate: playbackRate,
            autoPiP: autoPiPEnabled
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
    }

    func goBack() {
        // When watching a video, going back minimizes it into the live mini-player and jumps straight to Home!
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
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .automatic
        webView.isOpaque = true
        webView.backgroundColor = UIColor(red: 0.031, green: 0.035, blue: 0.055, alpha: 1.0)
        webView.scrollView.backgroundColor = webView.backgroundColor

        let refresh = UIRefreshControl()
        refresh.tintColor = UIColor(red: 1.0, green: 0.37, blue: 0.23, alpha: 1.0)
        refresh.addTarget(context.coordinator, action: #selector(Coordinator.handleRefresh(_:)), for: .valueChanged)
        webView.scrollView.refreshControl = refresh

        model.webView = webView

        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "LumenYouTubeAdBlockerV3",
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
                if self.model.nativePlayer.isVisible && !self.model.nativePlayer.isMinimized {
                    self.model.setWebNativePlayerFlag(true)
                }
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
