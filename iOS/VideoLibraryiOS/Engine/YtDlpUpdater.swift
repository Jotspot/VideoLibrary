import CryptoKit
import Foundation
import Observation

/// Settings › Download Tools: keeps yt-dlp current without a new app build.
///
/// The iPhone can't run Homebrew, so this downloads yt-dlp's official
/// pure-Python release (the `yt-dlp` zipapp, importable straight from
/// `sys.path`) and the matching `yt-dlp-ejs` wheel from PyPI. Each file is
/// checked against its published SHA-256 before it's installed. The copy in
/// the app stays as the fallback: `vl_engine.prepare` uses it if the update
/// doesn't import.
@Observable
@MainActor
final class YtDlpUpdater {
    struct Versions: Equatable {
        var python = ""
        var ytdlp = ""
        var origin = ""
        var ejs: String?
        var plugins: [String] = []
    }

    enum State: Equatable {
        case idle, checking, upToDate, available(String), installing, installed(String), failed(String)
    }

    private(set) var versions: Versions?
    private(set) var state: State = .idle
    private(set) var loadError: String?

    static var folder: URL { YtDlpEngine.updatedPackagesFolder! }
    static var ytdlpZip: URL { folder.appendingPathComponent("yt-dlp.zip") }
    static var ejsWheel: URL { folder.appendingPathComponent("yt_dlp_ejs.whl") }

    var hasUpdateInstalled: Bool { FileManager.default.fileExists(atPath: Self.ytdlpZip.path) }

    func loadVersions() async {
        do {
            let output = try await YtDlpEngine.shared.call("versions", argument: "{}")
            let value = try JSONDecoder().decode(JSONValue.self, from: Data(output.utf8))
            versions = Versions(python: value["python"]?.string ?? "",
                                ytdlp: value["yt_dlp"]?.string ?? "",
                                origin: value["origin"]?.string ?? "",
                                ejs: value["ejs"]?.string,
                                plugins: value["plugins"]?.array?.compactMap(\.string) ?? [])
            loadError = YtDlpEngine.shared.updateLoadFailed
                ? "The downloaded update didn't load, so the version built into the app is in use."
                : nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    // MARK: Checking

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
        let tag_name: String
        let assets: [Asset]
    }

    private var pendingRelease: Release?
    static let nightlyKey = "ytdlpNightly"

    func checkForUpdate() async {
        state = .checking
        do {
            // Nightly builds (yt-dlp's own yt-dlp-nightly-builds repo) get YouTube fixes days before a release.
            let repo = UserDefaults.standard.bool(forKey: Self.nightlyKey) ? "yt-dlp-nightly-builds" : "yt-dlp"
            let release = try await fetchJSON(Release.self, from: URL(string: "https://api.github.com/repos/yt-dlp/\(repo)/releases/latest")!)
            pendingRelease = release
            if let current = versions?.ytdlp, !Self.isNewer(release.tag_name, than: current) {
                state = .upToDate
            } else {
                state = .available(release.tag_name)
            }
        } catch {
            state = .failed("Couldn't check for updates: \(error.localizedDescription)")
        }
    }

    /// yt-dlp versions are dates: 2026.11.23 or 2026.11.23.1
    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        func parts(_ text: String) -> [Int] { text.split(separator: ".").map { Int($0) ?? 0 } }
        let a = parts(candidate), b = parts(current)
        for index in 0..<max(a.count, b.count) {
            let x = index < a.count ? a[index] : 0
            let y = index < b.count ? b[index] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: Installing

    func install() async {
        guard let release = pendingRelease else { return }
        state = .installing
        do {
            guard let binary = release.assets.first(where: { $0.name == "yt-dlp" }),
                  let sums = release.assets.first(where: { $0.name == "SHA2-256SUMS" }) else {
                throw UpdateError("The release is missing its files.")
            }
            let sumsText = String(decoding: try await fetchData(from: sums.browser_download_url), as: UTF8.self)
            guard let expected = Self.checksum(named: "yt-dlp", in: sumsText) else {
                throw UpdateError("The release has no checksum for yt-dlp.")
            }
            let zip = try await fetchData(from: binary.browser_download_url)
            guard Self.sha256(zip) == expected else {
                throw UpdateError("The download didn't match its published checksum, so it wasn't installed.")
            }

            // yt-dlp's YouTube support needs the matching challenge-solver scripts.
            let wheel = try await latestEJSWheel()

            let manager = FileManager.default
            try manager.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try zip.write(to: Self.ytdlpZip, options: .atomic)
            if let wheel { try wheel.write(to: Self.ejsWheel, options: .atomic) }
            state = .installed(release.tag_name)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Removes the downloaded copy; the app's own yt-dlp is used after a restart.
    func revertToBundled() {
        try? FileManager.default.removeItem(at: Self.folder)
        state = .installed("built-in version")
    }

    private struct PyPIProject: Decodable {
        struct File: Decodable {
            let packagetype: String
            let url: URL
            let digests: [String: String]
            let filename: String
        }
        let urls: [File]
    }

    private func latestEJSWheel() async throws -> Data? {
        let project = try await fetchJSON(PyPIProject.self, from: URL(string: "https://pypi.org/pypi/yt-dlp-ejs/json")!)
        guard let file = project.urls.first(where: { $0.packagetype == "bdist_wheel" && $0.filename.hasSuffix("none-any.whl") }),
              let expected = file.digests["sha256"] else { return nil }
        let data = try await fetchData(from: file.url)
        guard Self.sha256(data) == expected.lowercased() else {
            throw UpdateError("yt-dlp-ejs didn't match its published checksum, so nothing was installed.")
        }
        return data
    }

    // MARK: Helpers

    struct UpdateError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    nonisolated static func checksum(named name: String, in sums: String) -> String? {
        for line in sums.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            if fields.count == 2, fields[1] == Substring(name) || fields[1] == Substring("*" + name) {
                return fields[0].lowercased()
            }
        }
        return nil
    }

    nonisolated static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func fetchData(from url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw UpdateError("The server answered \((response as? HTTPURLResponse)?.statusCode ?? 0).")
        }
        return data
    }

    private func fetchJSON<T: Decodable>(_ type: T.Type, from url: URL) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await fetchData(from: url))
    }
}
