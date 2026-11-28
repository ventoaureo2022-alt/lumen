import SwiftUI
import UIKit
import WebKit

final class LumenWebModel: ObservableObject {
    @Published var canGoBack = false
    @Published var isLoading = true
    @Published var currentPath = "/"
    @Published var toastMessage: String?

    @AppStorage("adBlockEnabled") var adBlockEnabled = true
    @AppStorage("backgroundAudioEnabled") var backgroundAudioEnabled = true
    @AppStorage("sponsorBlockEnabled") var sponsorBlockEnabled = true
    @AppStorage("playbackRate") var playbackRate = 1.0

    @Published var sleepRemainingSeconds: Int = 0
    private var sleepTimer: Timer?

    weak var webView: WKWebView?
    private var toastTask: DispatchWorkItem?

    func showToast(_ message: String) {
        DispatchQueue.main.async {
            self.toastTask?.cancel()
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                self.toastMessage = message
            }
            let item = DispatchWorkItem {
                withAnimation(.easeOut(duration: 0.25)) {
                    self.toastMessage = nil
                }
            }
            self.toastTask = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.8, execute: item)
        }
    }

    func navigate(to urlString: String) {
        guard let url = URL(string: urlString) else { return }
        webView?.load(URLRequest(url: url))
    }

    func goBack() {
        if webView?.canGoBack == true {
            webView?.goBack()
        }
    }

    func reload() {
        webView?.reload()
    }

    func togglePiP() {
        webView?.evaluateJavaScript("window.__lumenTogglePiP && window.__lumenTogglePiP();", completionHandler: nil)
    }

    func syncScriptConfig() {
        let js = """
        if (window.__lumenConfig) {
          window.__lumenConfig.adBlock = \(adBlockEnabled ? "true" : "false");
          window.__lumenConfig.bgAudio = \(backgroundAudioEnabled ? "true" : "false");
          window.__lumenConfig.sponsorBlock = \(sponsorBlockEnabled ? "true" : "false");
          window.__lumenConfig.rate = \(String(format: "%.2f", playbackRate));
        }
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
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
                self.webView?.evaluateJavaScript("window.__lumenPauseAll && window.__lumenPauseAll();", completionHandler: nil)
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

    // Exact Mobile Safari iPhone UA so Google Sign-In works seamlessly with zero disallowed_useragent errors
    private static let safariMobileUA =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1"

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.allowsPictureInPictureMediaPlayback = true
        config.allowsAirPlayForMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.websiteDataStore = .default()

        let ucc = WKUserContentController()
        ucc.add(context.coordinator, name: "lumenBridge")

        let script = WKUserScript(
            source: AdBlockEngine.buildInjectionScript(
                adBlockEnabled: model.adBlockEnabled,
                backgroundAudioEnabled: model.backgroundAudioEnabled,
                sponsorBlockEnabled: model.sponsorBlockEnabled,
                playbackRate: model.playbackRate
            ),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        ucc.addUserScript(script)
        config.userContentController = ucc

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = Self.safariMobileUA
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .automatic
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.03, green: 0.035, blue: 0.055, alpha: 1.0)
        webView.scrollView.backgroundColor = webView.backgroundColor

        // Native pull-to-refresh
        let refresh = UIRefreshControl()
        refresh.tintColor = UIColor(red: 1.0, green: 0.37, blue: 0.23, alpha: 1.0)
        refresh.addTarget(context.coordinator, action: #selector(Coordinator.handleRefresh(_:)), for: .valueChanged)
        webView.scrollView.refreshControl = refresh

        model.webView = webView

        // Compile WebKit native content blocker rules, then load m.youtube.com
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "LumenYouTubeAdBlocker",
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

    func updateUIView(_ uiView: WKWebView, context: Context) {
        model.syncScriptConfig()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let model: LumenWebModel

        init(model: LumenWebModel) {
            self.model = model
        }

        @objc func handleRefresh(_ sender: UIRefreshControl) {
            model.webView?.reload()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                sender.endRefreshing()
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "lumenBridge",
                  let body = message.body as? [String: Any],
                  let type = body["type"] as? String else { return }
            if type == "toast", let text = body["message"] as? String {
                model.showToast(text)
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.model.isLoading = true
                self.model.canGoBack = webView.canGoBack
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.model.isLoading = false
                self.model.canGoBack = webView.canGoBack
                self.model.currentPath = webView.url?.path ?? "/"
                self.model.syncScriptConfig()
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            DispatchQueue.main.async {
                self.model.isLoading = false
                self.model.canGoBack = webView.canGoBack
            }
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            // Keep target=_blank links (such as Google OAuth popups) inside the same WebView cleanly
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }
    }
}
