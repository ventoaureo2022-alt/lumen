import SwiftUI
import Combine
import UIKit
import WebKit

// MARK: - Lumen Native Navigation Tabs

enum LumenTab: String, CaseIterable, Identifiable {
    case home
    case shorts
    case subscriptions
    case profile

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "Inicio"
        case .shorts: return "Shorts"
        case .subscriptions: return "Suscripciones"
        case .profile: return "Perfil"
        }
    }

    var icon: String {
        switch self {
        case .home: return "house"
        case .shorts: return "play.square.stack"
        case .subscriptions: return "rectangle.stack.badge.play"
        case .profile: return "person.crop.circle"
        }
    }

    var activeIcon: String {
        switch self {
        case .home: return "house.fill"
        case .shorts: return "play.square.stack.fill"
        case .subscriptions: return "rectangle.stack.badge.play.fill"
        case .profile: return "person.crop.circle.fill"
        }
    }

    var destinationPath: String {
        switch self {
        case .home: return "/"
        case .shorts: return "/shorts"
        case .subscriptions: return "/feed/subscriptions"
        case .profile: return "/feed/library"
        }
    }
}

// MARK: - Weak WKScriptMessageHandler Proxy (Prevents WKWebView Retain Cycles)

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    init(_ delegate: WKScriptMessageHandler) { self.delegate = delegate }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

// MARK: - Lumen Web & App State Model

final class LumenWebModel: ObservableObject {
    @Published var activeTab: LumenTab = .home
    @Published var isShortsRoute = false
    @Published var isRootTabRoute = true
    @Published var canGoBack = false
    @Published var toastMessage: String?
    @Published var sleepRemainingSeconds: Int = 0
    @Published var showSettingsSheet = false
    @Published var isSearchActive = false
    @Published var searchQuery = ""
    @Published var searchSuggestions: [String] = []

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
            playerManager.selectQuality(newValue)
            pushPreferredQualityToWebView(newValue)
            objectWillChange.send()
        }
    }

    let playerManager = LumenPlayerManager()
    weak var webView: WKWebView?

    private var sleepTimer: Timer?
    private var toastTask: DispatchWorkItem?
    private var suggestTask: Task<Void, Never>?
    private var playerCancellable: AnyCancellable?
    private var lastSafeBottom: CGFloat = -1
    private var lastDockInset: CGFloat = -1

    init() {
        let initialQuality = VideoQuality(rawValue: preferredQualityRaw) ?? .p720
        playerManager.selectedQuality = initialQuality
        playerManager.updateConfig(
            sponsorBlock: sponsorBlockEnabled,
            playbackRate: playbackRate,
            autoPiP: autoPiPEnabled,
            preferredQuality: initialQuality
        )

        // Subscribe ONLY to structural PlayerState changes — NEVER to high-frequency playback ticks!
        playerCancellable = playerManager.$state
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
        playerManager.onToast = { [weak self] msg in
            self?.showToast(msg)
        }
        playerManager.onWebPlayerVisibilityChange = { [weak self] expandedActive in
            self?.syncWebAudioGuard(expandedActive: expandedActive)
        }
        playerManager.onPlaybackStateChanged = { [weak self] _ in
            guard let self = self else { return }
            self.syncWebAudioGuard(expandedActive: self.playerManager.showsExpandedSurface)
        }
        playerManager.onHistoryPing = { [weak self] videoId, currentTime, duration, isInitial in
            self?.reportHistoryToWebView(
                videoId: videoId,
                currentTime: currentTime,
                duration: duration,
                isInitial: isInitial
            )
        }
        playerManager.onPiPClosedPauseWebView = { [weak self] in
            self?.pauseAllWebMedia()
        }
        playerManager.onRequestVideoDetailRoute = { [weak self] videoId in
            self?.ensureWatchDetailPageLoaded(for: videoId)
        }
    }

    deinit {
        sleepTimer?.invalidate()
        toastTask?.cancel()
        suggestTask?.cancel()
        playerCancellable?.cancel()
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

    func syncWebAudioGuard(expandedActive: Bool) {
        let audioBlocking = playerManager.isVisible || playerManager.isPlaying
        DispatchQueue.main.async {
            let js = "window.__lumenSetNativePlayerActive && window.__lumenSetNativePlayerActive(\(expandedActive ? "true" : "false"), \(audioBlocking ? "true" : "false"));"
            self.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func syncLayoutMetrics(safeBottom: CGFloat, dockInset: CGFloat) {
        let sb = safeBottom.rounded()
        let di = dockInset.rounded()
        guard abs(sb - lastSafeBottom) >= 1 || abs(di - lastDockInset) >= 1 else { return }
        lastSafeBottom = sb
        lastDockInset = di
        let js = "window.__lumenUpdateMetrics && window.__lumenUpdateMetrics(\(Int(sb)), \(Int(di)));"
        DispatchQueue.main.async {
            self.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func pushPreferredQualityToWebView(_ quality: VideoQuality) {
        let js = "window.__lumenSetPreferredQuality && window.__lumenSetPreferredQuality(\(jsonEscaped(quality.rawValue)));"
        DispatchQueue.main.async {
            self.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    func pauseAllWebMedia() {
        DispatchQueue.main.async {
            self.webView?.evaluateJavaScript(
                "window.__lumenPauseAllMedia ? window.__lumenPauseAllMedia() : document.querySelectorAll('video,audio').forEach(m=>m.pause());",
                completionHandler: nil
            )
        }
    }

    private func reportHistoryToWebView(videoId: String, currentTime: Double, duration: Double, isInitial: Bool) {
        let safeTitle = jsonEscaped(playerManager.currentTitle)
        let safeAuthor = jsonEscaped(playerManager.currentAuthor)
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

    // MARK: - Video Detail Synchronization (Guarantees Restoring from Mini/PiP/Fullscreen Opens Full Video Detail)

    func ensureWatchDetailPageLoaded(for videoId: String) {
        isShortsRoute = false
        isRootTabRoute = false
        syncWebAudioGuard(expandedActive: true)

        let targetURLString = "https://m.youtube.com/watch?v=\(videoId)"
        if let currentURL = webView?.url,
           let comps = URLComponents(url: currentURL, resolvingAgainstBaseURL: false),
           comps.path == "/watch",
           comps.queryItems?.first(where: { $0.name == "v" })?.value == videoId {
            // Already on exact watch detail route — ensure scroll is cleanly at top of metadata
            webView?.evaluateJavaScript("window.scrollTo({ top: 0, behavior: 'instant' });", completionHandler: nil)
            return
        }

        // Navigate WebView directly to the full video detail page (title, channel, subscribe, comments, related)
        let js = """
        (function() {
          var vid = \(jsonEscaped(videoId));
          var targetPath = '/watch?v=' + encodeURIComponent(vid);
          if (location.pathname === '/watch' && new URLSearchParams(location.search).get('v') === vid) {
            window.scrollTo(0, 0);
            return;
          }
          var existingLink = document.querySelector('a[href*="/watch?v=' + vid + '"]');
          if (existingLink) {
            existingLink.click();
            return;
          }
          location.assign('https://m.youtube.com' + targetPath);
        })();
        """
        DispatchQueue.main.async {
            if let wv = self.webView {
                wv.evaluateJavaScript(js) { _, error in
                    if error != nil, let url = URL(string: targetURLString) {
                        wv.load(URLRequest(url: url))
                    }
                }
            }
        }
    }

    func expandCurrentVideoDetail() {
        guard let vid = playerManager.currentVideoId else { return }
        ensureWatchDetailPageLoaded(for: vid)
        playerManager.expandFromMini(triggerRouteSync: false)
    }

    func minimizeToBrowse() {
        playerManager.minimizeToMini()
        isShortsRoute = false

        let js = """
        (function() {
          if (location.pathname === '/watch') {
            var homeLink = document.querySelector('ytm-pivot-bar-item-renderer a[href="/"]');
            if (homeLink) { homeLink.click(); return; }
            location.assign('https://m.youtube.com/');
          }
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
        activeTab = .home
        isRootTabRoute = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.14) {
            self.syncWebAudioGuard(expandedActive: false)
        }
    }

    // MARK: - Navigation & Native Search

    func selectTab(_ tab: LumenTab) {
        isSearchActive = false
        searchSuggestions = []
        activeTab = tab
        isShortsRoute = (tab == .shorts)
        isRootTabRoute = true

        if tab == .shorts {
            handleEnterShorts()
        } else if playerManager.showsExpandedSurface {
            playerManager.minimizeToMini()
        }

        let targetPath = tab.destinationPath
        let js = """
        (function() {
          var target = \(jsonEscaped(targetPath));
          if (location.pathname === target && !location.search) {
            window.scrollTo({ top: 0, behavior: 'smooth' });
            return;
          }
          var a = document.querySelector('ytm-pivot-bar-item-renderer a[href="' + target + '"]');
          if (a) { a.click(); return; }
          location.assign('https://m.youtube.com' + target);
        })();
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func updateSearchSuggestions(for query: String) {
        suggestTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchSuggestions = []
            return
        }
        suggestTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled,
                  let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "https://suggestqueries.google.com/complete/search?client=firefox&ds=yt&hl=es&q=\(encoded)") else { return }
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                guard !Task.isCancelled,
                      let arr = try JSONSerialization.jsonObject(with: data) as? [Any],
                      arr.count >= 2,
                      let items = arr[1] as? [String] else { return }
                let topItems = Array(items.prefix(6))
                await MainActor.run { [weak self] in
                    self?.searchSuggestions = topItems
                }
            } catch {}
        }
    }

    func submitSearch(_ rawQuery: String) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        searchQuery = trimmed
        isSearchActive = false
        searchSuggestions = []
        isRootTabRoute = false
        isShortsRoute = false
        if playerManager.showsExpandedSurface {
            playerManager.minimizeToMini()
        }
        if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: "https://m.youtube.com/results?search_query=\(encoded)") {
            webView?.load(URLRequest(url: url))
        }
    }

    func handleRouteChanged(tab: String, isShorts: Bool, isWatch: Bool, path: String) {
        isShortsRoute = isShorts
        if let mapped = LumenTab(rawValue: tab) {
            activeTab = mapped
            isRootTabRoute = !isWatch
        } else {
            isRootTabRoute = false
        }
        lastSafeBottom = -1
    }

    func handleWatchVideo(_ videoId: String) {
        isShortsRoute = false
        isRootTabRoute = false
        playerManager.openVideo(
            videoId: videoId,
            autoPiP: autoPiPEnabled,
            sponsorBlock: sponsorBlockEnabled,
            playbackRate: playbackRate,
            preferredQuality: preferredQuality
        )
        syncWebAudioGuard(expandedActive: true)
    }

    func handleLeaveWatch() {
        // Never interrupt fullscreen or PiP on background WebView navigation events
        if playerManager.state == .expanded {
            playerManager.minimizeToMini()
        }
        syncWebAudioGuard(expandedActive: playerManager.showsExpandedSurface)
    }

    func handleEnterShorts() {
        isShortsRoute = true
        if playerManager.isVisible {
            playerManager.close()
        }
        syncWebAudioGuard(expandedActive: false)
    }

    func syncConfig() {
        playerManager.updateConfig(
            sponsorBlock: sponsorBlockEnabled,
            playbackRate: playbackRate,
            autoPiP: autoPiPEnabled,
            preferredQuality: preferredQuality
        )
        let js = """
        if (window.__lumenConfig) {
          window.__lumenConfig.adBlock = \(adBlockEnabled ? "true" : "false");
          window.__lumenConfig.bgAudio = \(backgroundAudioEnabled ? "true" : "false");
          window.__lumenConfig.preferredQuality = \(jsonEscaped(preferredQuality.rawValue));
        }
        """
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    func reload() {
        webView?.reload()
    }

    func goBack() {
        if isSearchActive {
            isSearchActive = false
            searchSuggestions = []
            return
        }
        if playerManager.isFullscreen {
            playerManager.exitFullscreen()
            return
        }
        if playerManager.isExpanded {
            minimizeToBrowse()
            return
        }
        if webView?.canGoBack == true {
            webView?.goBack()
        } else {
            selectTab(.home)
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
                self.playerManager.pause()
                self.pauseAllWebMedia()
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

// MARK: - WKWebView Wrapper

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
        ucc.add(WeakScriptMessageHandler(context.coordinator), name: "lumenBridge")
        ucc.addUserScript(WKUserScript(
            source: AdBlockEngine.buildInjectionScript(
                adBlockEnabled: model.adBlockEnabled,
                backgroundAudioEnabled: model.backgroundAudioEnabled,
                preferredQuality: model.preferredQuality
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

        let ruleId = "LumenYouTubeAdBlockerV6"
        let loadHome: (WKContentRuleList?) -> Void = { ruleList in
            DispatchQueue.main.async {
                if let ruleList = ruleList, self.model.adBlockEnabled {
                    webView.configuration.userContentController.add(ruleList)
                }
                if let url = URL(string: "https://m.youtube.com") {
                    webView.load(URLRequest(url: url))
                }
            }
        }

        // Instant cached lookup (<2ms) on warm launches; compile only on first run!
        WKContentRuleListStore.default().lookUpContentRuleList(forIdentifier: ruleId) { cachedList, _ in
            if let cachedList = cachedList {
                loadHome(cachedList)
            } else {
                WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: ruleId,
                    encodedContentRuleList: AdBlockEngine.contentBlockerJSON
                ) { compiledList, _ in
                    loadHome(compiledList)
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
                case "routeChanged":
                    let tab = body["tab"] as? String ?? ""
                    let isShorts = body["isShorts"] as? Bool ?? false
                    let isWatch = body["isWatch"] as? Bool ?? false
                    let path = body["path"] as? String ?? ""
                    self.model.handleRouteChanged(tab: tab, isShorts: isShorts, isWatch: isWatch, path: path)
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
                        self.model.playerManager.seek(to: sec)
                    } else if let secInt = body["seconds"] as? Int {
                        self.model.playerManager.seek(to: Double(secInt))
                    }
                case "webActualQuality":
                    if let label = body["label"] as? String {
                        self.model.playerManager.syncWebFallbackBadge(label)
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
                self.model.syncWebAudioGuard(expandedActive: self.model.playerManager.showsExpandedSurface)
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
