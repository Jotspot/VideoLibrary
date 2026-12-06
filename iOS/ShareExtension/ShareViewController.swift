import UIKit
import UniformTypeIdentifiers

/// "Download in VideoLibrary" in the share sheet's actions list (an action
/// extension, so it costs no more App IDs than the old share extension did).
/// From Safari, the YouTube app and so on, it takes the
/// shared link and hands it to the app as videolibrary://download?url=…, which
/// starts the download. If the app can't be opened from here, the link is
/// copied so Add Video picks it up.
final class ShareViewController: UIViewController {
    private let label = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        label.text = "Opening VideoLibrary…"
        label.font = .preferredFont(forTextStyle: .headline)
        label.numberOfLines = 0
        label.textAlignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        Task { await handOff() }
    }

    private func handOff() async {
        guard let link = await sharedLink() else {
            finish("There's no link in what you shared.")
            return
        }
        var components = URLComponents()
        components.scheme = "videolibrary"
        components.host = "download"
        components.queryItems = [URLQueryItem(name: "url", value: link.absoluteString)]
        guard let appURL = components.url else { return finish("That link can't be opened.") }
        if await openApp(appURL) {
            extensionContext?.completeRequest(returningItems: nil)
        } else {
            UIPasteboard.general.url = link
            finish("Open VideoLibrary and tap + — the link is copied and ready.")
        }
    }

    private func finish(_ message: String) {
        label.text = message
        Task {
            try? await Task.sleep(for: .seconds(2))
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    /// The first web link among the shared items (a URL, or text that contains one).
    private func sharedLink() async -> URL? {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL,
               url.scheme?.hasPrefix("http") == true { return url }
        }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            if let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String,
               let url = Self.firstLink(in: text) { return url }
        }
        return nil
    }

    static func firstLink(in text: String) -> URL? {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        let range = NSRange(text.startIndex..., in: text)
        return detector?.matches(in: text, range: range).compactMap(\.url).first { $0.scheme?.hasPrefix("http") == true }
    }

    /// Extensions can't call UIApplication.open directly; the app object is
    /// reachable through the responder chain.
    private func openApp(_ url: URL) async -> Bool {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                return await application.open(url)
            }
            responder = current.next
        }
        return false
    }
}
