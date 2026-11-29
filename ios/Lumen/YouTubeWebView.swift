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
        case .profile: return "Biblioteca"
        }
    }

    var icon: String {
        switch self {
        case .home: return "house"
        case .shorts: return "play.square.stack"
        case .subscriptions: return "rectangle.stack.badge.play"
        case .profile: return "clock.arrow.circlepath"
        }
    }

    var activeIcon: String {
        switch self {
        case .home: return "house.fill"
        case .shorts: return "play.square.stack.fill"
        case .subscriptions: return "rectangle.stack.badge.play.fill"
        case .profile: return "clock.arrow.circlepath"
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

// MARK: - Lumen Browse & Navigation Coordinator (Strictly Decoupled from Playback Engine)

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
    @Published var isSignedIn = false
    @Published var showAccountSheet = false

    @AppStorage("adBlockEnabled") var adBlockEnabled = true
    @AppStorage("backgroundAudioEnabled") var backgroundAudioEnabled = true
    @AppStorage("autoPiPEnabled") var autoPiPEnabled = true
    /// One-time gesture hint: the PiP trigger is a long-press, which is not discoverable by itself.
    @AppStorage("didShowGestureHint") var didShowGestureHint = false
    @AppStorage("sponsorBlockEnabled") var sponsorBlockEnabled = true
    @AppStorage("playbackRate") var playbackRate = 1.0
    @AppStorage("preferredVideoQuality") var preferredQualityRaw = LumenQuality.p720.rawValue

    var preferredQuality: LumenQuality {
        get { LumenQuality(rawValue: preferredQualityRaw) ?? .p720 }
        set {
            preferredQualityRaw = newValue.rawValue
            engine.selectQuality(newValue)
            pushPreferredQualityToWebView(newValue)
            objectWillChange.send()
        }
    }

    let engine = LumenPlaybackEngine.shared
    let localStore = LumenLocalStore.shared
    weak var webView: WKWebView?

    private var sleepTimer: Timer?
    private var toastTask: DispatchWorkItem?
    private var suggestTask: Task<Void, Never>?
    private var engineCancellable: AnyCancellable?
    private var lastSafeBottom: CGFloat = -1
    private var lastDockInset: CGFloat = -1

    /// True when a native local tab (Suscripciones / Biblioteca) is displayed instead of browse WebView.
    /// Both are ALWAYS native: they work without any Google session (local history + local RSS feed),
    /// while the web pages need a session Google often blocks inside apps.
    var showsNativeLocalTab: Bool {
        guard !engine.showsExpandedSurface, isRootTabRoute else { return false }
        return activeTab == .profile || activeTab == .subscriptions
    }

    init() {
        let initialQuality = LumenQuality(rawValue: preferredQualityRaw) ?? .p720
        engine.selectedQuality = initialQuality
        engine.updateConfig(
            sponsorBlock: sponsorBlockEnabled,
            playbackRate: playbackRate,
            autoPiP: autoPiPEnabled,
            preferredQuality: initialQuality
        )

        // Subscribe ONLY to structural mode transitions (ZERO high-frequency clock redraws!)
        engineCancellable = engine.$mode
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }

        engine.onToast = { [weak self] msg in
            self?.showToast(msg)
        }
        engine.onWebPlayerVisibilityChange = { [weak self] expandedActive in
            self?.syncWebAudioGuard(expandedActive: expandedActive)
        }
        engine.onPlaybackStateChanged = { [weak self] playing in
            guard let self = self else { return }
            self.syncWebAudioGuard(expandedActive: self.engine.showsExpandedSurface)
            if playing, !self.didShowGestureHint {
                self.didShowGestureHint = true
                self.showToast("Mantén pulsado = 2x | desliza abajo = PiP")
            }
        }
        engine.onPiPClosedPauseWebView = { [weak self] in
            self?.pauseAllWebMedia()
        }
        engine.onRequestVideoDetailRoute = { [weak self] videoId in
            self?.ensureWatchDetailPageLoaded(for: videoId)
        }

        // Pick up a Google session that survived a previous launch (cookies are persistent).
        refreshSignInState()
    }

    deinit {
        sleepTimer?.invalidate()
        toastTask?.cancel()
        suggestTask?.cancel()
        engineCancellable?.cancel()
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
        let audioBlocking = engine.isVisible || engine.isPlaying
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

    func pushPreferredQualityToWebView(_ quality: LumenQuality) {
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

    private func jsonEscaped(_ value: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [value]),
           let arrStr = String(data: data, encoding: .utf8),
           arrStr.count >= 2 {
            return String(arrStr.dropFirst().dropLast())
        }
        return "\"\""
    }

    // MARK: - Open Video From Local History / RSS Subscriptions (Full Video Detail + Instant 720p Playback)

    func openLocalVideo(
        videoId: String,
        title: String,
        channelName: String,
        channelId: String,
        startAt: Double? = nil
    ) {
        isShortsRoute = false
        isRootTabRoute = false
        engine.openVideo(
            videoId: videoId,
            title: title,
            author: channelName,
            channelId: channelId,
            startAt: startAt,
            autoPiP: autoPiPEnabled,
            sponsorBlock: sponsorBlockEnabled,
            playbackRate: playbackRate,
            preferredQuality: preferredQuality
        )
        ensureWatchDetailPageLoaded(for: videoId)
    }

    // MARK: - Video Detail Synchronization (Restoring from Mini / PiP ALWAYS Opens Full Video Detail)

    func ensureWatchDetailPageLoaded(for videoId: String) {
        isShortsRoute = false
        isRootTabRoute = false
        syncWebAudioGuard(expandedActive: true)

        let targetURLString = "https://m.youtube.com/watch?v=\(videoId)"
        if let currentURL = webView?.url,
           let comps = URLComponents(url: currentURL, resolvingAgainstBaseURL: false),
           comps.path == "/watch",
           comps.queryItems?.first(where: { $0.name == "v" })?.value == videoId {
            webView?.evaluateJavaScript("window.scrollTo({ top: 0, behavior: 'instant' });", completionHandler: nil)
            return
        }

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
        guard let vid = engine.currentVideoId else { return }
        ensureWatchDetailPageLoaded(for: vid)
        engine.restoreFromMini(syncDetailRoute: false)
    }

    func minimizeToBrowse() {
        engine.minimizeToMini()
        isShortsRoute = false

        let currentPath = webView?.url?.path ?? ""

        if activeTab == .subscriptions || activeTab == .profile {
            isRootTabRoute = true
            // A video opened from a native tab leaves the hidden web view on /watch: step back.
            if currentPath == "/watch", let wv = webView {
                if wv.canGoBack { wv.goBack() } else if let url = URL(string: "https://m.youtube.com") { wv.load(URLRequest(url: url)) }
            }
            syncWebAudioGuard(expandedActive: false)
            return
        }

        if currentPath == "/watch", let wv = webView {
            // Return to wherever the video was opened from (results, channel, home...).
            if wv.canGoBack {
                wv.goBack()
            } else if let url = URL(string: "https://m.youtube.com") {
                wv.load(URLRequest(url: url))
            }
            activeTab = .home
            isRootTabRoute = true
        } else if currentPath.isEmpty || currentPath == "/" {
            activeTab = .home
            isRootTabRoute = true
        }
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
        } else if engine.showsExpandedSurface {
            engine.minimizeToMini()
        }

        // Biblioteca y Suscripciones son SIEMPRE nativas locales: funcionan sin cuenta (el RSS de
        // cada canal suscrito se carga sin login). La página web de YouTube exige una sesión que
        // Google suele bloquear dentro de apps, así que nunca es el camino principal.
        if tab == .profile || tab == .subscriptions {
            if tab == .subscriptions { localStore.refreshSubscriptionFeed() }
            pauseAllWebMedia()
            return
        }

        let targetPath = tab.destinationPath
        let startPath = webView?.url?.path ?? ""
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

        // Safety net: if the page did not end up on the requested root route (signed-in
        // YouTube can be slower to re-render the pivot bar), force the navigation once.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            guard let self = self, let wv = self.webView, self.activeTab == tab else { return }
            let rawPath = wv.url?.path ?? ""
            let currentPath = rawPath.isEmpty ? "/" : rawPath
            // The route already changed by itself (pivot click, search, video opened): leave it.
            guard rawPath == startPath else { return }
            guard currentPath != targetPath else { return }
            if targetPath != "/", currentPath.hasPrefix(targetPath) { return }
            wv.evaluateJavaScript("location.assign('https://m.youtube.com\(targetPath)')", completionHandler: nil)
        }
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
        activeTab = .home
        isRootTabRoute = false
        isShortsRoute = false
        if engine.showsExpandedSurface {
            engine.minimizeToMini()
        }
        if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
           let url = URL(string: "https://m.youtube.com/results?search_query=\(encoded)") {
            webView?.load(URLRequest(url: url))
        }
    }

    func handleRouteChanged(tab: String, isShorts: Bool, isWatch: Bool, path: String) {
        isShortsRoute = isShorts
        if isWatch {
            isRootTabRoute = false
        } else if activeTab == .home || activeTab == .shorts {
            if let mapped = LumenTab(rawValue: tab) {
                activeTab = mapped
                isRootTabRoute = true
            } else {
                isRootTabRoute = false
            }
        }
        lastSafeBottom = -1
    }

    func handleWatchVideo(_ videoId: String) {
        isShortsRoute = false
        isRootTabRoute = false
        engine.openVideo(
            videoId: videoId,
            autoPiP: autoPiPEnabled,
            sponsorBlock: sponsorBlockEnabled,
            playbackRate: playbackRate,
            preferredQuality: preferredQuality
        )
        syncWebAudioGuard(expandedActive: true)
    }

    func handleLeaveWatch() {
        if engine.mode == .expanded {
            engine.minimizeToMini()
        }
        syncWebAudioGuard(expandedActive: engine.showsExpandedSurface)
    }

    func handleEnterShorts() {
        isShortsRoute = true
        if engine.isVisible {
            engine.close()
        }
        syncWebAudioGuard(expandedActive: false)
    }

    func syncConfig() {
        engine.updateConfig(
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
        if activeTab == .subscriptions {
            localStore.refreshSubscriptionFeed()
            if webView?.url != nil { webView?.reload() }
        } else {
            webView?.reload()
        }
        refreshSignInState()
    }

    // MARK: - Google / YouTube Account State (Shared Cookie Jar)

    /// Reads the shared cookie jar to know whether a Google session exists. `SAPISID` alone is not
    /// enough: YouTube marks a real login with `LOGIN_INFO`, and modern Google sessions can be
    /// HttpOnly (only `__Secure-*PSID` visible), so every known marker is accepted.
    func refreshSignInState() {
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
            let markers: Set<String> = [
                "SAPISID", "SID", "HSID", "SSID", "APISID",
                "LOGIN_INFO", "__Secure-1PSID", "__Secure-3PSID",
                "__Secure-1PAPISID", "__Secure-3PAPISID"
            ]
            let signed = cookies.contains { cookie in
                let host = cookie.domain.lowercased()
                let isGoogleHost = host.contains("google.com") || host.contains("youtube.com")
                return isGoogleHost && markers.contains(cookie.name)
            }
            // Honest diagnostic: exactly which session markers exist and on which domain, so a
            // "sigue todo igual" report can be diagnosed from the copied Diagnóstico instead of guessed.
            let found = cookies.filter { cookie in
                let host = cookie.domain.lowercased()
                return (host.contains("google.com") || host.contains("youtube.com")) && markers.contains(cookie.name)
            }.map { "\($0.name)@\($0.domain)" }
            let ytMarker = found.contains { $0.hasSuffix("youtube.com") }
            LumenDiag.log("signin \(signed ? "yes" : "no") ytSession=\(ytMarker ? "yes" : "no") cookies=[\(found.prefix(10).joined(separator: ","))]")
            DispatchQueue.main.async {
                guard let self = self else { return }
                if self.isSignedIn != signed { self.isSignedIn = signed }
            }
        }
    }

    /// Second, independent signal: ask the YouTube page itself (ytcfg LOGGED_IN / LOGIN_INFO).
    /// A cookie jar can lag behind a fresh login; the page never does.
    func refreshSignInStateFromPage() {
        guard let webView = webView else { return }
        let js = """
        (function(){
          try {
            if (window.ytcfg && typeof ytcfg.get === 'function') {
              if (ytcfg.get('LOGGED_IN') === true) return '1';
            }
          } catch (e) {}
          try { return (document.cookie || '').indexOf('LOGIN_INFO') >= 0 ? '1' : '0'; } catch (e) {}
          return '0';
        })()
        """
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self = self, let text = result as? String else { return }
            DispatchQueue.main.async {
                if text == "1" {
                    if !self.isSignedIn { self.isSignedIn = true }
                } else {
                    self.refreshSignInState()
                }
            }
        }
    }

    func openAccountSheet() { showAccountSheet = true }

    /// Called by the account sheet once Google set the session cookies.
    func handleSignedIn() {
        refreshSignInState()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.loadPersonalizedHome()
        }
    }

    func loadPersonalizedHome() {
        showToast(isSignedInTitle())
        guard let url = URL(string: "https://m.youtube.com") else { return }
        webView?.load(URLRequest(url: url))
        activeTab = .home
        isRootTabRoute = true
        isShortsRoute = false
    }

    func signOutOfGoogle() {
        let store = WKWebsiteDataStore.default()
        store.fetchDataRecords(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes()) { records in
            let targets = records.filter { rec in
                let n = rec.displayName.lowercased()
                return n.contains("google") || n.contains("youtube") || n.contains("ytimg")
            }
            store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), for: targets) {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.isSignedIn = false
                    self.showToast("Sesión de Google cerrada")
                    if let url = URL(string: "https://m.youtube.com") {
                        self.webView?.load(URLRequest(url: url))
                    }
                }
            }
        }
    }

    private func isSignedInTitle() -> String { "Sesión iniciada" }

    func goBack() {
        if isSearchActive {
            isSearchActive = false
            searchSuggestions = []
            return
        }
        if engine.isFullscreen {
            engine.exitFullscreen()
            return
        }
        if engine.isExpanded {
            minimizeToBrowse()
            return
        }
        if activeTab == .subscriptions || activeTab == .profile {
            selectTab(.home)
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
                self.engine.pause()
                self.pauseAllWebMedia()
                self.showToast("Temporizador finalizado — vídeo pausado")
            }
        }
    }

    func clearCacheAndReload() {
        let types: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
        WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast) {
            DispatchQueue.main.async {
                self.showToast("Caché limpiada (historial y suscripciones conservados)")
                self.webView?.reload()
            }
        }
    }
}

// MARK: - WKWebView Wrapper (Browse Feed / Search / Shorts / Watch Detail Below Player)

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

        let ruleId = "LumenBrowseAdBlockerV7"
        let coordinator = context.coordinator
        let loadHome: (WKContentRuleList?) -> Void = { ruleList in
            DispatchQueue.main.async {
                coordinator.ruleList = ruleList
                if let ruleList = ruleList, self.model.adBlockEnabled {
                    webView.configuration.userContentController.add(ruleList)
                    coordinator.ruleListApplied = true
                }
                if let url = URL(string: "https://m.youtube.com") {
                    webView.load(URLRequest(url: url))
                }
            }
        }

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

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // Native blocker toggle: really add / remove the compiled rule list (applies from the next load).
        let coordinator = context.coordinator
        guard let ruleList = coordinator.ruleList else { return }
        let ucc = uiView.configuration.userContentController
        if model.adBlockEnabled && !coordinator.ruleListApplied {
            ucc.add(ruleList)
            coordinator.ruleListApplied = true
        } else if !model.adBlockEnabled && coordinator.ruleListApplied {
            ucc.remove(ruleList)
            coordinator.ruleListApplied = false
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        let model: LumenWebModel
        var ruleList: WKContentRuleList?
        var ruleListApplied = false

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

                case "videoMetadata":
                    if let vid = body["videoId"] as? String {
                        self.model.engine.updateVideoMetadata(
                            videoId: vid,
                            title: body["title"] as? String,
                            channelName: body["channelName"] as? String,
                            channelId: body["channelId"] as? String,
                            channelHandle: body["channelHandle"] as? String,
                            avatarURL: body["avatarURL"] as? String
                        )
                    }

                case "localSubscribe":
                    let channelId = (body["channelId"] as? String) ?? ""
                    let channelName = (body["channelName"] as? String) ?? ""
                    let handle = (body["channelHandle"] as? String) ?? ""
                    let avatar = (body["avatarURL"] as? String) ?? ""
                    if !channelName.isEmpty {
                        let added = self.model.localStore.toggleSubscription(
                            channelId: channelId,
                            channelName: channelName,
                            channelHandle: handle,
                            avatarURLString: avatar
                        )
                        self.model.showToast(added ? "Suscrito a \(channelName) en Lumen" : "Suscripción eliminada")
                    }

                case "leaveWatch":
                    self.model.handleLeaveWatch()

                case "enterShorts":
                    self.model.handleEnterShorts()

                case "openSettings":
                    self.model.showSettingsSheet = true

                case "seek":
                    if let sec = body["seconds"] as? Double {
                        self.model.engine.seek(to: sec)
                    } else if let secInt = body["seconds"] as? Int {
                        self.model.engine.seek(to: Double(secInt))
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
                self.model.syncWebAudioGuard(expandedActive: self.model.engine.showsExpandedSurface)
                self.model.refreshSignInState()
                self.model.refreshSignInStateFromPage()
            }
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            DispatchQueue.main.async {
                if webView.url != nil {
                    webView.reload()
                } else if let url = URL(string: "https://m.youtube.com") {
                    webView.load(URLRequest(url: url))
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
