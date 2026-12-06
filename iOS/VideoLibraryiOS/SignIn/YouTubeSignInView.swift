import SwiftUI
import WebKit

/// Sign in to YouTube with a Google account inside the app. Same rules as the
/// Mac: a throwaway, non-persistent web store; the password is never seen;
/// only YouTube's session cookies are kept, encrypted (CookieCache).
struct YouTubeSignInView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model = PhoneSignInModel()

    var body: some View {
        NavigationStack {
            ZStack {
                SignInWebView(model: model)
                if model.didCapture {
                    VStack(spacing: 12) {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(.green)
                        Text("Signed in to YouTube").font(.title2.bold())
                        Text("Your sign-in is saved, encrypted, on this iPhone. Downloads that need it will use it.")
                            .multilineTextAlignment(.center).foregroundStyle(.secondary)
                        Button("Done") { dismiss() }.buttonStyle(.borderedProminent)
                    }
                    .padding(32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.regularMaterial)
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(alignment: .leading, spacing: 6) {
                    if let error = model.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                    }
                    Text("VideoLibrary never sees your password; it saves only YouTube's sign-in cookies, encrypted on this iPhone. If Google won't let you sign in here, use “Get Sign-In from Mac” instead.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.bar)
            }
            .navigationTitle(model.currentHost ?? "Sign In")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if model.isLoading { ToolbarItem(placement: .primaryAction) { ProgressView() } }
            }
        }
        .onDisappear { model.tearDown() }
    }
}

@Observable
@MainActor
final class PhoneSignInModel: NSObject, WKNavigationDelegate {
    var isLoading = false
    var currentHost: String?
    var didCapture = false
    var errorMessage: String?

    @ObservationIgnored private weak var webView: WKWebView?
    @ObservationIgnored private let dataStore = WKWebsiteDataStore.nonPersistent()

    static let startURL = URL(string: "https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&passive=true&continue=https%3A%2F%2Fm.youtube.com%2Fsignin%3Faction_handle_signin%3Dtrue%26app%3Dm%26next%3Dhttps%253A%252F%252Fm.youtube.com%252F")!

    func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        let view = WKWebView(frame: .zero, configuration: configuration)
        // Present as Mobile Safari (which WKWebView is); Google refuses "embedded" browsers.
        view.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
        view.navigationDelegate = self
        webView = view
        view.load(URLRequest(url: Self.startURL))
        return view
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        currentHost = webView.url?.host
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        currentHost = webView.url?.host
        if let host = webView.url?.host, host.hasSuffix("youtube.com") {
            Task { await captureIfSignedIn() }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        errorMessage = error.localizedDescription
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        if (error as NSError).code != NSURLErrorCancelled { errorMessage = error.localizedDescription }
    }

    /// Only https pages on Google/YouTube sign-in hosts load; nothing opens
    /// other apps (no universal links into the YouTube app).
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = navigationAction.request.url, let host = url.host?.lowercased() else {
            return navigationAction.request.url?.scheme == "about" ? .allow : .cancel
        }
        let allowed = ["google.com", "youtube.com", "gstatic.com", "googleusercontent.com", "googleapis.com", "google.co"]
        let isAllowedHost = allowed.contains { host == $0 || host.hasSuffix("." + $0) || host.hasPrefix("accounts.google.") }
        if url.scheme == "https", isAllowedHost { return WKNavigationActionPolicy(rawValue: WKNavigationActionPolicy.allow.rawValue + 2) ?? .allow }
        if ["about", "blob", "data"].contains(url.scheme ?? "") { return .allow }
        return .cancel
    }

    private func captureIfSignedIn() async {
        guard !didCapture else { return }
        let cookies = await dataStore.httpCookieStore.allCookies()
        let relevant = cookies.filter { cookie in
            let domain = cookie.domain.lowercased()
            return domain.hasSuffix("youtube.com") || domain.hasSuffix("google.com")
        }
        let names = Set(relevant.map(\.name))
        guard names.contains("LOGIN_INFO") || names.contains("SAPISID") || names.contains("__Secure-3PSID") else { return }
        var lines = ["# Netscape HTTP Cookie File", "# Captured by VideoLibrary sign-in", ""]
        for cookie in relevant {
            // The mobile site sets cookies on m.youtube.com; yt-dlp talks to www, so widen them.
            var domain = cookie.domain
            if domain == "m.youtube.com" || domain == ".m.youtube.com" { domain = ".youtube.com" }
            lines.append([
                (cookie.isHTTPOnly ? "#HttpOnly_" : "") + domain,
                domain.hasPrefix(".") ? "TRUE" : "FALSE",
                cookie.path,
                cookie.isSecure ? "TRUE" : "FALSE",
                String(Int(cookie.expiresDate?.timeIntervalSince1970 ?? 0)),
                cookie.name,
                cookie.value
            ].joined(separator: "\t"))
        }
        do {
            try CookieCache.merge(netscapeText: lines.joined(separator: "\n") + "\n", replacingSites: ["youtube.com", "google.com"])
            UserDefaults.standard.set("This iPhone", forKey: "signInSource")
            didCapture = true
            errorMessage = nil
        } catch {
            errorMessage = "Signed in, but the sign-in couldn't be saved securely: \(error.localizedDescription)"
        }
    }

    func tearDown() {
        webView?.stopLoading()
        dataStore.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
    }
}

private struct SignInWebView: UIViewRepresentable {
    let model: PhoneSignInModel
    func makeUIView(context: Context) -> WKWebView { model.makeWebView() }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
