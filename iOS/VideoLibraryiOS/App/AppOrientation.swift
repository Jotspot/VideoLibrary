import AVFoundation
import ObjectiveC
import UIKit

/// Which way the app may face (YouTube's model):
/// - The player matches the video: a landscape video turns sideways when it
///   opens and a vertical one stays upright, even with the iPhone's rotation
///   lock on. With the lock off, tilting turns a landscape video between its
///   two sideways orientations.
/// - Everything else stays upright, unless Settings › Playback › "Rotate the
///   Rest of the App" is on.
///
/// UIKit does the turning itself: the window's root (the library) supports
/// only `rootMask`, and the full-screen player (`RotatingPlayerController`)
/// supports only its video's orientations, so presenting the player turns
/// the screen as part of the opening animation and dismissing it turns it
/// back as part of the closing one. (Asking with `requestGeometryUpdate`
/// after the fact lagged and fought AVKit, which left the library sideways
/// for a moment after closing.)
///
/// SwiftUI's root `UIHostingController` can't be subclassed, so `lockRoot`
/// gives its class a `supportedInterfaceOrientations` that returns `rootMask`.
/// The app-wide mask (`AppDelegate.application(_:supportedInterfaceOrientationsFor:)`)
/// allows everything the player may need.
@MainActor
enum AppOrientation {
    static let rotateAppKey = "rotateWholeApp"

    /// The whole app's limit; each screen narrows it.
    static let appMask: UIInterfaceOrientationMask = .allButUpsideDown

    /// The library and every other screen.
    static var rootMask: UIInterfaceOrientationMask {
        UserDefaults.standard.bool(forKey: rotateAppKey) ? .allButUpsideDown : .portrait
    }

    enum Shape { case landscape, portrait }

    static func playerMask(for shape: Shape?) -> UIInterfaceOrientationMask {
        switch shape {
        case .landscape: .landscape
        case .portrait: .portrait
        case nil: .allButUpsideDown
        }
    }

    /// Sideways the way the phone is held, if it's held sideways.
    static func preferredOrientation(for shape: Shape?) -> UIInterfaceOrientation {
        switch shape {
        case .landscape:
            // Device left = interface right, and vice versa.
            UIDevice.current.orientation == .landscapeRight ? .landscapeLeft : .landscapeRight
        case .portrait:
            .portrait
        case nil:
            currentOrientation ?? .portrait
        }
    }

    /// The video's shape from its .info.json (instant), else from the file.
    static func shape(of item: VideoItem) async -> Shape? {
        if let info = item.infoJSONPath.flatMap(VideoQuality.read(infoJSONPath:)), info.width > 0, info.height > 0 {
            return info.width > info.height ? .landscape : .portrait
        }
        guard let url = item.videoURL,
              let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
              let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) else { return nil }
        let shown = size.applying(transform)
        return abs(shown.width) > abs(shown.height) ? .landscape : .portrait
    }

    // MARK: The root

    private static var lockedClasses: Set<ObjectIdentifier> = []

    /// Makes the window's root controller follow `rootMask`. Safe to call
    /// often (at launch and before each presentation).
    static func lockRoot() {
        for scene in scenes {
            guard let root = scene.keyWindow?.rootViewController ?? scene.windows.first?.rootViewController else { continue }
            let cls: AnyClass = type(of: root)
            guard !lockedClasses.contains(ObjectIdentifier(cls)) else { continue }
            lockedClasses.insert(ObjectIdentifier(cls))
            let selector = #selector(getter: UIViewController.supportedInterfaceOrientations)
            let block: @convention(block) (UIViewController) -> UInt = { _ in
                MainActor.assumeIsolated { rootMask.rawValue }
            }
            let types = method_getTypeEncoding(class_getInstanceMethod(UIViewController.self, selector)!)
            class_replaceMethod(cls, selector, imp_implementationWithBlock(block), types)
            root.setNeedsUpdateOfSupportedInterfaceOrientations()
            DebugLog.write("Rotation: library kept \(rootMask == .portrait ? "upright" : "free to turn")", category: "player")
        }
    }

    /// After the setting changes.
    static func settingChanged() {
        lockRoot()
        for scene in scenes {
            var controller = scene.keyWindow?.rootViewController
            while let current = controller {
                current.setNeedsUpdateOfSupportedInterfaceOrientations()
                controller = current.presentedViewController
            }
            // Turned off while sideways: back upright.
            if rootMask == .portrait, scene.keyWindow?.rootViewController?.presentedViewController == nil,
               scene.effectiveGeometry.interfaceOrientation.isLandscape {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                    scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
                }
            }
        }
    }

    private static var currentOrientation: UIInterfaceOrientation? {
        scenes.first?.effectiveGeometry.interfaceOrientation
    }

    private static var scenes: [UIWindowScene] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    }
}
