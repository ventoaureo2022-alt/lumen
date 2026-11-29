import SwiftUI
import UIKit
import WebKit

// MARK: - Google Account Sign-In Sheet (Native WebView, Shared Cookie Jar)

/// Modal sheet that hosts Google's real sign-in flow. The `WKWebView` below uses
/// `WKWebsiteDataStore.default()`, exactly like the browsing WebView, so the
/// cookies Google writes here (SAPISID / __Secure-1PSID / SID) are immediately
/// visible to m.youtube.com without any token plumbing.
struct LumenAccountView: View {
    let onSignedIn: () -> Void
    let onCancel: () -> Void

    @State private var estimatedProgress: Double = 0
    @State private var loadErrorMessage: String?
    @State private var reloadToken: Int = 0

    private let coralStart = Color(red: 1.0, green: 0.37, blue: 0.23)

    init(onSignedIn: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.onSignedIn = onSignedIn
        self.onCancel = onCancel
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                ZStack {
                    LumenSignInWebView(
                        estimatedProgress: $estimatedProgress,
                        reloadToken: reloadToken,
                        onSignedIn: { onSignedIn() },
                        onError: { loadErrorMessage = $0 }
                    )
                    .background(Color.white)

                    if let errorText = loadErrorMessage {
                        VStack(spacing: 12) {
                            Image(systemName: "wifi.exclamationmark")
                                .font(.system(size: 32, weight: .semibold))
                                .foregroundColor(coralStart)

                            Text("No se pudo cargar el inicio de sesion")
                                .font(.headline)
                                .foregroundColor(.primary)
                                .multilineTextAlignment(.center)

                            Text(errorText)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)

                            Button("Reintentar") {
                                loadErrorMessage = nil
                                reloadToken += 1
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(coralStart)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.white)
                    }
                }

                accountFooter
            }
            .navigationTitle("Cuenta de Google")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cerrar") { onCancel() }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .preferredColorScheme(.light)
    }

    private var accountFooter: some View {
        VStack(spacing: 7) {
            ProgressView(value: min(max(estimatedProgress, 0), 1))
                .progressViewStyle(.linear)
                .tint(coralStart)
                .accessibilityLabel("Progreso de carga del inicio de sesion")

            Text("Inicia sesion con tu cuenta de Google. La sesion se guarda solo en este iPhone.")
                .font(.caption2)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(Color(uiColor: .secondarySystemBackground))
    }
}

// MARK: - Sign-In WKWebView (Desktop Safari UA + Cookie Detection)

/// Google refuses the embedded mobile login far more often than desktop Safari,
/// so this WebView present itself as macOS Safari. Its cookie store is the app-wide
/// default one, which is what makes the session usable by the browsing WebView.
struct LumenSignInWebView: UIViewRepresentable {
    @Binding var estimatedProgress: Double
    let reloadToken: Int
    let onSignedIn: () -> Void
    let onError: (String?) -> Void

    private static let desktopSafariUA =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.4 Safari/605.1.15"

    private static let signInURL =
        "https://accounts.google.com/ServiceLogin?hl=es&continue=https%3A%2F%2Fm.youtube.com%2F"

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onSignedIn: onSignedIn,
            onProgress: { estimatedProgress = $0 },
            onError: onError
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // SAME store as the browsing WebView: Google's session cookies land in the
        // exact jar m.youtube.com reads, so the login needs no extra exchange step.
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.preferredContentMode = .desktop

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.customUserAgent = Self.desktopSafariUA
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.isScrollEnabled = true
        webView.isOpaque = true
        webView.backgroundColor = .white
        webView.scrollView.backgroundColor = .white
        if #available(iOS 16.4, *) {
            webView.isInspectable = true
        }

        context.coordinator.observeProgress(of: webView)
        context.coordinator.lastReloadToken = reloadToken

        if let url = URL(string: Self.signInURL) {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onProgress = { estimatedProgress = $0 }
        context.coordinator.onSignedIn = onSignedIn
        context.coordinator.onError = onError
        if reloadToken != context.coordinator.lastReloadToken {
            context.coordinator.lastReloadToken = reloadToken
            if let currentURL = uiView.url {
                uiView.load(URLRequest(url: currentURL))
            } else if let url = URL(string: Self.signInURL) {
                uiView.load(URLRequest(url: url))
            }
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var onSignedIn: () -> Void
        var onProgress: (Double) -> Void
        var onError: (String?) -> Void
        var lastReloadToken: Int = 0

        private var progressObservation: NSKeyValueObservation?
        private var didReportSignIn = false

        init(
            onSignedIn: @escaping () -> Void,
            onProgress: @escaping (Double) -> Void,
            onError: @escaping (String?) -> Void
        ) {
            self.onSignedIn = onSignedIn
            self.onProgress = onProgress
            self.onError = onError
        }

        deinit {
            progressObservation?.invalidate()
        }

        /// Feeds `estimatedProgress` into SwiftUI without touching state during a view update.
        func observeProgress(of webView: WKWebView) {
            progressObservation?.invalidate()
            progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] webView, _ in
                let value = webView.estimatedProgress
                DispatchQueue.main.async {
                    self?.onProgress(value)
                }
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            DispatchQueue.main.async {
                self.onError(nil)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleNavigationError(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleNavigationError(error)
        }

        private func handleNavigationError(_ error: Error) {
            let nsError = error as NSError
            // Normal redirects during Google OAuth cancel in-flight loads; ignore those.
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return
            }
            if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 {
                return
            }
            let message = nsError.localizedDescription
            DispatchQueue.main.async {
                self.onProgress(0)
                self.onError(message)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // Require a valid non-expired YouTube session cookie, or landing on m.youtube.com
            // with valid Google/YouTube session cookies so the sheet never closes mid-OAuth.
            let currentHost = (webView.url?.host ?? "").lowercased()
            let onYouTube = currentHost == "m.youtube.com"
                || currentHost == "youtube.com"
                || currentHost.hasSuffix(".youtube.com")

            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
                let now = Date()
                let markers: Set<String> = [
                    "SAPISID", "SID", "HSID", "SSID", "APISID", "LOGIN_INFO",
                    "__Secure-1PSID", "__Secure-3PSID", "__Secure-1PAPISID", "__Secure-3PAPISID"
                ]
                var hasYouTubeCookie = false
                var hasGoogleCookie = false
                for cookie in cookies {
                    guard markers.contains(cookie.name), !cookie.value.isEmpty else { continue }
                    if let expires = cookie.expiresDate, expires <= now { continue }
                    let host = cookie.domain.lowercased()
                    if host == "youtube.com" || host.hasSuffix(".youtube.com") {
                        hasYouTubeCookie = true
                    } else if host == "google.com" || host.hasSuffix(".google.com") {
                        hasGoogleCookie = true
                    }
                }
                let signedIn = hasYouTubeCookie || (onYouTube && hasGoogleCookie)
                guard signedIn else { return }
                DispatchQueue.main.async {
                    guard let self = self, !self.didReportSignIn else { return }
                    self.didReportSignIn = true
                    self.onSignedIn()
                }
            }
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            // Google links sometimes target a new window; keep the flow inside this sheet.
            if navigationAction.targetFrame == nil, let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }
    }
}
