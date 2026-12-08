import AppKit
import CryptoKit
import Foundation
import Observation

/// Checks GitHub for a newer release, downloads VideoLibrary.zip in the
/// background, verifies it against the release's SHA256SUMS and the bundle
/// ID and removes its quarantine; Update Now then swaps it in
/// (`AppInstaller`) and relaunches. Nothing is ever left to the user.
@Observable
@MainActor
final class UpdateService {
    static let shared = UpdateService()

    enum Mode: String, CaseIterable, Identifiable {
        /// Check in the background and show a reminder in the library.
        case remind
        /// Never check on its own (Check for Updates… still works).
        case off
        var id: String { rawValue }
        var label: String {
            switch self {
            case .remind: "Remind Me"
            case .off: "Don't Check"
            }
        }
    }

    struct Release: Equatable {
        let version: AppVersion
        let pageURL: URL
        let zipURL: URL
        let checksumsURL: URL
    }

    enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case failed(String)
        case installing(String)
    }

    static let modeKey = "updateMode"
    static let dismissedKey = "updateDismissedVersion"
    private static let lastCheckKey = "updateLastCheck"
    private static let latestAPI = URL(string: "https://api.github.com/repos/Jotspot/VideoLibrary/releases/latest")!
    private static let checkInterval: TimeInterval = 12 * 3600

    private(set) var available: Release?
    private(set) var status: Status = .idle
    private(set) var lastChecked: Date? = UserDefaults.standard.object(forKey: lastCheckKey) as? Date
    /// Bumped when the reminder is dismissed, so views re-read UserDefaults.
    private(set) var dismissedVersion: String? = UserDefaults.standard.string(forKey: dismissedKey)

    var mode: Mode { Mode(rawValue: UserDefaults.standard.string(forKey: Self.modeKey) ?? "") ?? .remind }

    var currentVersion: AppVersion? {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(AppVersion.init)
    }

    /// The library shows its reminder for this release (once per version).
    var reminder: Release? {
        guard mode == .remind, let available, dismissedVersion != available.version.description else { return nil }
        return available
    }

    var isInstalling: Bool { if case .installing = status { true } else { false } }

    @ObservationIgnored private var loopStarted = false

    // MARK: - Checking

    /// Checks now and then every 12 hours while reminders are on.
    func startAutomaticChecks() {
        guard !loopStarted else { return }
        loopStarted = true
        Task {
            // Let launch work (library load, security scan) go first.
            try? await Task.sleep(for: .seconds(5))
            while !Task.isCancelled {
                if mode == .remind,
                   Date().timeIntervalSince(lastChecked ?? .distantPast) >= Self.checkInterval || available == nil {
                    await check(userInitiated: false)
                }
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    /// Check for Updates… (menu and Settings): always checks and answers in an alert.
    func checkNow() {
        Task { await check(userInitiated: true) }
    }

    /// A quiet check (no alert), e.g. right after reminders are turned on.
    func checkInBackground() {
        Task { await check(userInitiated: false) }
    }

    func dismissReminder() {
        guard let available else { return }
        UserDefaults.standard.set(available.version.description, forKey: Self.dismissedKey)
        dismissedVersion = available.version.description
    }

    private func check(userInitiated: Bool) async {
        guard !isInstalling else { return }
        status = .checking
        do {
            let release = try await fetchLatest()
            lastChecked = Date()
            UserDefaults.standard.set(lastChecked, forKey: Self.lastCheckKey)
            if let current = currentVersion, release.version > current {
                available = release
                status = .idle
                DebugLog.write("Update: \(release.version) is available (running \(current))")
                // Get it ready now, so Update Now is just a swap and relaunch.
                Task { try? await prepare(release) }
            } else {
                available = nil
                status = .upToDate
            }
            if userInitiated { presentCheckResult() }
        } catch {
            status = .failed(error.localizedDescription)
            DebugLog.write("Update check failed: \(error.localizedDescription)")
            if userInitiated {
                alert("Couldn't Check for Updates", error.localizedDescription,
                      buttons: ["OK"])
            }
        }
    }

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable { let name: String; let browser_download_url: URL }
        let tag_name: String
        let html_url: URL
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]
    }

    private func fetchLatest() async throws -> Release {
        var request = URLRequest(url: Self.latestAPI, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("VideoLibrary-Updater", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.server }
        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        guard release.draft != true, release.prerelease != true,
              let version = AppVersion(release.tag_name),
              let zip = release.assets.first(where: { $0.name == "VideoLibrary.zip" }),
              let sums = release.assets.first(where: { $0.name == "SHA256SUMS" }) else { throw UpdateError.noDownload }
        return Release(version: version, pageURL: release.html_url,
                       zipURL: zip.browser_download_url, checksumsURL: sums.browser_download_url)
    }

    private func presentCheckResult() {
        if let available {
            let choice = alert("VideoLibrary \(available.version) Is Available",
                               "You have \(currentVersion?.description ?? "an older version"). VideoLibrary installs it and reopens in a few seconds.",
                               buttons: ["Update Now", "What's New", "Later"])
            if choice == 0 { install() } else if choice == 1 { NSWorkspace.shared.open(AppLinks.changelog) }
        } else {
            alert("VideoLibrary Is Up to Date",
                  "Version \(currentVersion?.description ?? "?") is the newest version.", buttons: ["OK"])
        }
    }

    // MARK: - Preparing (in the background) and installing

    enum UpdateError: LocalizedError {
        case server, noDownload, checksum, badBundle
        var errorDescription: String? {
            switch self {
            case .server: "GitHub didn't answer. Check your internet connection."
            case .noDownload: "The newest release has no Mac download yet."
            case .checksum: "The download didn't match the release's checksum, so it wasn't used."
            case .badBundle: "The download didn't contain VideoLibrary, so it wasn't used."
            }
        }
    }

    /// The verified, unpacked new version, ready to swap in.
    private(set) var prepared: (version: AppVersion, app: URL)?
    @ObservationIgnored private var preparing: Task<URL, Error>?

    /// `~/Library/Application Support/VideoLibrary/Updates`.
    private nonisolated static var updatesDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VideoLibrary/Updates", isDirectory: true)
    }

    /// Downloads, verifies and unpacks `release` (once), so Update Now only
    /// has to swap it in.
    private func prepare(_ release: Release) async throws -> URL {
        if let prepared, prepared.version == release.version,
           FileManager.default.fileExists(atPath: prepared.app.path) { return prepared.app }
        if let preparing { return try await preparing.value }
        let task = Task<URL, Error> { try await Self.download(release) }
        preparing = task
        defer { preparing = nil }
        let app = try await task.value
        prepared = (release.version, app)
        DebugLog.write("Update: \(release.version) is downloaded and ready")
        return app
    }

    private nonisolated static func download(_ release: Release) async throws -> URL {
        let fm = FileManager.default
        // Only one prepared version is kept.
        try? fm.removeItem(at: updatesDirectory)
        let folder = updatesDirectory.appendingPathComponent(release.version.description, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let (sumsData, sumsResponse) = try await URLSession.shared.data(from: release.checksumsURL)
        guard (sumsResponse as? HTTPURLResponse)?.statusCode == 200,
              let expected = ReleaseChecksums.sha256(for: "VideoLibrary.zip", in: String(decoding: sumsData, as: UTF8.self))
        else { throw UpdateError.noDownload }
        let (downloaded, zipResponse) = try await URLSession.shared.download(from: release.zipURL)
        guard (zipResponse as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.server }
        let zip = folder.appendingPathComponent("VideoLibrary.zip")
        try fm.moveItem(at: downloaded, to: zip)
        let data = try Data(contentsOf: zip, options: .mappedIfSafe)
        guard SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == expected else {
            try? fm.removeItem(at: folder)
            throw UpdateError.checksum
        }
        try AppInstaller.run("/usr/bin/ditto", ["-x", "-k", zip.path, folder.path])
        try? fm.removeItem(at: zip)
        let app = folder.appendingPathComponent("VideoLibrary.app")
        guard let bundle = Bundle(url: app),
              bundle.bundleIdentifier == Bundle.main.bundleIdentifier,
              (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(AppVersion.init) == release.version
        else {
            try? fm.removeItem(at: folder)
            throw UpdateError.badBundle
        }
        // Not notarized: a quarantined copy would be blocked when it opens.
        _ = try? AppInstaller.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", app.path])
        return app
    }

    /// Update Now: swap the prepared copy in and reopen. An app running from
    /// Downloads, the Desktop, a disk image or a translocated copy is
    /// installed in Applications instead (and the old copy removed).
    func install() {
        guard let release = available, !isInstalling else { return }
        Task {
            do {
                if prepared?.version != release.version { status = .installing("Downloading \(release.version)…") }
                let app = try await prepare(release)
                status = .installing("Installing…")
                let running = AppInstaller.runningApp
                let target = AppInstaller.preferredDestination ?? running.original
                try await AppInstaller.install(app, at: target)
                if target.standardizedFileURL != running.original.standardizedFileURL {
                    AppInstaller.removeOldCopy(at: running.original)
                }
                try? FileManager.default.removeItem(at: Self.updatesDirectory)
                DebugLog.write("Update: installed \(release.version) at \(target.path), relaunching")
                AppInstaller.relaunch(target)
            } catch {
                status = .failed(error.localizedDescription)
                DebugLog.write("Update failed: \(error.localizedDescription)")
                let choice = alert("Couldn't Update VideoLibrary", error.localizedDescription,
                                   buttons: ["Try Again", "Cancel"])
                if choice == 0 { install() } else { status = .idle }
            }
        }
    }

    @discardableResult
    private func alert(_ title: String, _ message: String, buttons: [String]) -> Int {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        buttons.forEach { alert.addButton(withTitle: $0) }
        NSApp.activate()
        return alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }
}
