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

    private let coralStart = Color(red: 1.0, green: 0.37, blue: 0.23)

    init(onSignedIn: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.onSignedIn = onSignedIn
        self.onCancel = onCancel
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                LumenSignInWebView(
                    estimatedProgress: $estimatedProgress,
                    onSignedIn: { onSignedIn() }
                )
                .background(Color.white)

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
                .accessibilityLabel("Progreso de carga del inicio de sesión")

            Text("Inicia sesión con tu cuenta de Google. La sesión se guarda solo en este iPhone.")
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
    let onSignedIn: () -> Void

    private static let desktopSafariUA =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.4 Safari/605.1.15"

    private static let signInURL =
        "https://accounts.google.com/ServiceLogin?hl=es&continue=https%3A%2F%2Fm.youtube.com%2F"

    func makeCoordinator() -> Coordinator {
        Coordinator(onSignedIn: onSignedIn, onProgress: { estimatedProgress = $0 })
    }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // SAME store as the browsing WebView: Google's session cookies land in the
        // exact jar m.youtube.com reads, so the login needs no extra exchange step.
        config.websiteDataStore = .default()
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsInlineMediaPlayback = true
        config.defaultWebpagePreferences.preferredContentMode = .mobile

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

        if let url = URL(string: Self.signInURL) {
            webView.load(URLRequest(url: url))
        }
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onProgress = { estimatedProgress = $0 }
        context.coordinator.onSignedIn = onSignedIn
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var onSignedIn: () -> Void
        var onProgress: (Double) -> Void

        private var progressObservation: NSKeyValueObservation?
        private var didReportSignIn = false

        init(onSignedIn: @escaping () -> Void, onProgress: @escaping (Double) -> Void) {
            self.onSignedIn = onSignedIn
            self.onProgress = onProgress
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

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // SAPISID / __Secure-*PSID / SID / LOGIN_INFO are only ever present after a real Google
            // login, so their existence in the shared jar means the flow succeeded.
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
                let markers: Set<String> = [
                    "SAPISID", "SID", "HSID", "SSID", "APISID", "LOGIN_INFO",
                    "__Secure-1PSID", "__Secure-3PSID", "__Secure-1PAPISID", "__Secure-3PAPISID"
                ]
                let signedIn = cookies.contains { cookie in
                    let host = cookie.domain.lowercased()
                    let isGoogleHost = host.contains("google.com") || host.contains("youtube.com")
                    return isGoogleHost && markers.contains(cookie.name)
                }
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
