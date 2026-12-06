import BackgroundTasks
import UIKit

/// Long work the user started (downloads, a Mac sync) that should keep going
/// after they leave the app. iOS 26's continued processing task shows it as a
/// system progress card (Lock Screen, notifications, a pill in the status bar)
/// with a Stop button, and gives the app background time while it runs.
///
/// One request covers a whole batch: `begin` when work starts, `update` as it
/// goes, `end` when nothing is left. Identifiers are `<bundle id>.<kind>.<uuid>`,
/// matching the wildcards in Info.plist's BGTaskSchedulerPermittedIdentifiers;
/// with any other bundle ID (most sideloads) iOS refuses, and it's skipped.
@MainActor
final class ContinuedWork {
    private let kind: String
    private var task: BGContinuedProcessingTask?
    private var identifier: String?
    /// Set once a request was tried in this batch, so a refusal isn't retried
    /// on every progress update. Cleared by `end`.
    private var triedThisBatch = false
    private var lastTitle = ""
    private var lastSubtitle = ""
    private var lastFraction: Double?
    /// Called when the user taps Stop or iOS ends the time.
    var onExpire: () -> Void = {}

    init(kind: String) {
        self.kind = kind
    }

    var isRunning: Bool { identifier != nil }

    /// "<bundle id>.<kind>.<uuid>", if Info.plist permits it. iOS only runs
    /// identifiers that start with the app's real bundle ID, and Info.plist
    /// can't change after the app is signed, so this works only when the app
    /// kept the bundle ID it was built with (TrollStore, or a sideload that
    /// kept it). Otherwise downloads rely on `BackgroundTransfer`.
    private var identifierIfPermitted: String? {
        guard let bundle = Bundle.main.bundleIdentifier else { return nil }
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        guard permitted.contains("\(bundle).\(kind).*") else { return nil }
        return "\(bundle).\(kind).\(UUID().uuidString)"
    }
    private static var loggedUnavailable = false

    /// Asks iOS for continued processing. Only works while the app is in the
    /// foreground (the work must be user-initiated); does nothing otherwise.
    func begin(title: String, subtitle: String) {
        lastTitle = title
        lastSubtitle = subtitle
        guard identifier == nil, !triedThisBatch, UIApplication.shared.applicationState == .active else { return }
        triedThisBatch = true
        guard let id = identifierIfPermitted else {
            if !Self.loggedUnavailable {
                Self.loggedUnavailable = true
                DebugLog.write("Continued processing unavailable (re-signed as \(Bundle.main.bundleIdentifier ?? "?")); using background transfers", category: "background")
            }
            return
        }
        identifier = id
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: id, using: .main) { [weak self] launched in
            MainActor.assumeIsolated {
                guard let processing = launched as? BGContinuedProcessingTask, let self, self.identifier == id else {
                    launched.setTaskCompleted(success: true)   // already finished before iOS started it
                    return
                }
                self.attach(processing)
            }
        }
        guard registered else {
            DebugLog.write("Continued processing: couldn't register \(kind)", category: "background")
            identifier = nil
            return
        }
        let request = BGContinuedProcessingTaskRequest(identifier: id, title: title, subtitle: subtitle)
        request.strategy = .fail   // run now or not at all
        do {
            try BGTaskScheduler.shared.submit(request)
            DebugLog.write("Continued processing started: \(kind)", category: "background")
        } catch {
            DebugLog.write("Continued processing refused for \(kind): \(error.localizedDescription)", category: "background")
            identifier = nil
        }
    }

    private func attach(_ processing: BGContinuedProcessingTask) {
        task = processing
        processing.progress.totalUnitCount = 1000
        processing.expirationHandler = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                DebugLog.write("Continued processing ended by iOS or Stop: \(self.kind)", category: "background")
                self.task = nil
                self.identifier = nil
                self.onExpire()
            }
        }
        apply()
    }

    /// `fraction` nil keeps the bar where it is.
    func update(fraction: Double?, title: String, subtitle: String) {
        if let fraction { lastFraction = fraction }
        guard title != lastTitle || subtitle != lastSubtitle || fraction != nil else { return }
        lastTitle = title
        lastSubtitle = subtitle
        apply()
    }

    private func apply() {
        guard let task else { return }
        task.updateTitle(lastTitle, subtitle: lastSubtitle)
        if let lastFraction {
            task.progress.completedUnitCount = Int64((min(1, max(0, lastFraction)) * 1000).rounded())
        }
    }

    func end(success: Bool) {
        if let task {
            task.progress.completedUnitCount = task.progress.totalUnitCount
            task.setTaskCompleted(success: success)
        }
        task = nil
        identifier = nil
        lastFraction = nil
        triedThisBatch = false
    }
}
