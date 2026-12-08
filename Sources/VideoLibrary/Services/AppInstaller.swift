import AppKit
import Foundation

/// Puts a copy of VideoLibrary in place and relaunches it. Used by updates
/// and by "Move to Applications". Never asks the user to do anything by
/// hand: when the folder isn't writable, macOS's own administrator prompt
/// does the swap. The installed copy never keeps the quarantine flag, so an
/// app that isn't notarized isn't blocked by Gatekeeper when it reopens.
enum AppInstaller {
    enum InstallError: LocalizedError {
        case copyFailed(String)
        case cancelled
        var errorDescription: String? {
            switch self {
            case .copyFailed(let why): "VideoLibrary couldn't be put in place: \(why)"
            case .cancelled: "The administrator password was needed to put VideoLibrary in place."
            }
        }
    }

    /// The running app's bundle as it really is on disk: macOS runs a
    /// quarantined app from a random read-only copy ("App Translocation").
    static var runningApp: (url: URL, original: URL, isTranslocated: Bool) {
        let url = Bundle.main.bundleURL
        guard url.path.contains("/AppTranslocation/"), let original = translocationOriginal(of: url) else {
            return (url, url, false)
        }
        return (url, original, true)
    }

    /// Where the app should be moved to, if anywhere (see `InstallLocation`).
    static var preferredDestination: URL? {
        let app = runningApp
        return InstallLocation.preferredDestination(
            appPath: app.original.path, home: NSHomeDirectory(), isTranslocated: app.isTranslocated
        ).map { URL(fileURLWithPath: $0) }
    }

    /// Security.framework's SecTranslocateCreateOriginalPathForURL (no
    /// public header; Sparkle and LetsMove use it the same way).
    private static func translocationOriginal(of url: URL) -> URL? {
        typealias Function = @convention(c) (CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?) -> Unmanaged<CFURL>?
        guard let handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY),
              let symbol = dlsym(handle, "SecTranslocateCreateOriginalPathForURL") else { return nil }
        let function = unsafeBitCast(symbol, to: Function.self)
        return function(url as CFURL, nil)?.takeRetainedValue() as URL?
    }

    /// Replaces (or creates) `target` with a copy of the app at `source`,
    /// without quarantine. Tries directly first, then with the
    /// administrator prompt.
    @MainActor
    static func install(_ source: URL, at target: URL) async throws {
        do {
            try await Task.detached { try replaceDirectly(target, with: source) }.value
        } catch {
            DebugLog.write("Install: direct copy to \(target.path) failed (\(error.localizedDescription)); asking for administrator rights")
            try replaceAsAdministrator(target, with: source)
        }
    }

    private static func replaceDirectly(_ target: URL, with source: URL) throws {
        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        // Copy next to the target (same volume), then swap: the old copy goes
        // to the Trash and comes back if the new one can't be moved in.
        let staged = parent.appendingPathComponent(".VideoLibrary-\(UUID().uuidString).app")
        try run("/usr/bin/ditto", [source.path, staged.path])
        _ = try? run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", staged.path])
        var trashed: NSURL?
        do {
            if fm.fileExists(atPath: target.path) { try fm.trashItem(at: target, resultingItemURL: &trashed) }
            try fm.moveItem(at: staged, to: target)
        } catch {
            if let trashed = trashed as URL?, !fm.fileExists(atPath: target.path) {
                try? fm.moveItem(at: trashed, to: target)
            }
            try? fm.removeItem(at: staged)
            throw error
        }
        if let trashed = trashed as URL? { try? fm.removeItem(at: trashed) }
    }

    @MainActor
    private static func replaceAsAdministrator(_ target: URL, with source: URL) throws {
        let q = InstallLocation.shellQuoted
        let old = target.deletingLastPathComponent().appendingPathComponent(".VideoLibrary-old.app").path
        let command = [
            "/bin/rm -rf \(q(old))",
            "/bin/mkdir -p \(q(target.deletingLastPathComponent().path))",
            "if [ -e \(q(target.path)) ]; then /bin/mv \(q(target.path)) \(q(old)); fi",
            "if /usr/bin/ditto \(q(source.path)) \(q(target.path)); then /bin/rm -rf \(q(old)); else /bin/rm -rf \(q(target.path)); /bin/mv \(q(old)) \(q(target.path)); exit 1; fi",
            "/usr/bin/xattr -dr com.apple.quarantine \(q(target.path)) 2>/dev/null",
            // Owned by the user, not root, so later updates need no password.
            "/usr/sbin/chown -R \(getuid()):staff \(q(target.path))",
            "exit 0",
        ].joined(separator: "; ")
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let script = NSAppleScript(source: "do shell script \"\(escaped)\" with prompt \"VideoLibrary wants to install itself in \(target.deletingLastPathComponent().lastPathComponent).\" with administrator privileges")
        var error: NSDictionary?
        script?.executeAndReturnError(&error)
        if let error {
            // -128: the user cancelled the password prompt.
            if (error[NSAppleScript.errorNumber] as? Int) == -128 { throw InstallError.cancelled }
            throw InstallError.copyFailed(error[NSAppleScript.errorMessage] as? String ?? "unknown error")
        }
    }

    /// Removes the copy the app was launched from after it moved elsewhere
    /// (not on a disk image, which the user ejects).
    static func removeOldCopy(at url: URL) {
        guard InstallLocation.canRemoveOriginal(at: url.path) else { return }
        try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }

    /// Quits and opens `appURL` once this process has exited.
    @MainActor
    static func relaunch(_ appURL: URL) {
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = "while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$1\""
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "sh", appURL.path]
        try? process.run()
        NSApp.terminate(nil)
    }

    @discardableResult
    static func run(_ tool: String, _ arguments: [String]) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw InstallError.copyFailed("\((tool as NSString).lastPathComponent) failed (\(process.terminationStatus))")
        }
        return process.terminationStatus
    }

    // MARK: - Move to Applications

    private static let declinedKey = "moveToApplicationsDeclined"

    /// At launch: an app opened from Downloads, the Desktop, a disk image or
    /// a translocated copy offers (once) to move itself to Applications.
    @MainActor
    static func offerMoveIfNeeded() {
        guard let destination = preferredDestination,
              !UserDefaults.standard.bool(forKey: declinedKey) else { return }
        let app = runningApp
        let alert = NSAlert()
        alert.messageText = "Move VideoLibrary to Applications?"
        alert.informativeText = "VideoLibrary is running from \(app.isTranslocated ? "a temporary copy macOS made" : app.original.deletingLastPathComponent().path.replacingOccurrences(of: NSHomeDirectory(), with: "~")). In Applications it can update itself, and the copy here is removed."
        alert.addButton(withTitle: "Move to Applications")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else {
            UserDefaults.standard.set(true, forKey: declinedKey)
            return
        }
        Task {
            do {
                try await install(app.url, at: destination)
                if app.original.standardizedFileURL != destination.standardizedFileURL { removeOldCopy(at: app.original) }
                DebugLog.write("Moved VideoLibrary to \(destination.path)")
                relaunch(destination)
            } catch {
                let failed = NSAlert()
                failed.messageText = "Couldn't Move VideoLibrary"
                failed.informativeText = error.localizedDescription
                failed.runModal()
            }
        }
    }
}
