import Foundation

/// Where the Mac app should live. An app opened from Downloads, the Desktop,
/// a disk image or a temporary copy macOS made of a quarantined app
/// ("App Translocation") is offered a move to /Applications, and updates of
/// such a copy go there too.
enum InstallLocation {
    static let applicationsApp = "/Applications/VideoLibrary.app"

    /// The path the app should be moved to, or nil when it should stay put
    /// (already in an Applications folder, or somewhere chosen on purpose,
    /// such as a development build).
    static func preferredDestination(appPath: String, home: String, isTranslocated: Bool) -> String? {
        if isTranslocated { return applicationsApp }
        let path = (appPath as NSString).standardizingPath
        let home = (home as NSString).standardizingPath
        let inApplications = ["/Applications/", home + "/Applications/"].contains { path.hasPrefix($0) }
        if inApplications { return nil }
        let temporary = [home + "/Downloads/", home + "/Desktop/", "/Volumes/"]
        return temporary.contains { path.hasPrefix($0) } ? applicationsApp : nil
    }

    /// Whether the copy at `appPath` can be removed after moving (a disk
    /// image is read-only and is ejected by the user instead).
    static func canRemoveOriginal(at appPath: String) -> Bool {
        !(appPath as NSString).standardizingPath.hasPrefix("/Volumes/")
    }

    /// `text` as one shell word: single-quoted, with any single quote closed,
    /// escaped and reopened.
    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
