#if canImport(UIKit)
import UIKit

/// Coordinates the app's requests for system pickers with UIKit's own
/// presentations.
///
/// SwiftUI flips a dialog's `isPresented` binding to false as soon as the
/// dismissal starts, while UIKit is still animating the dialog away. A system
/// picker requested in that window (the composer's Add dialog handing off to
/// the Photos picker or the Files importer) is dropped without an error, so
/// the picker never opens and its binding stays true. The gate lets a caller
/// wait until the presentation chain is at rest, and then check that the
/// picker it asked for really reached the screen.
@MainActor
enum SystemPresentationGate {
    /// How long to wait for a transition before giving up and presenting
    /// anyway. Dialog dismissals take well under half a second.
    static let defaultTimeout: Duration = .seconds(2)

    /// Returns once nothing in a foreground window is being presented or
    /// dismissed, and no alert or action sheet is still on screen, or once
    /// `timeout` passes. The result is how long it waited.
    @discardableResult
    static func waitUntilIdle(timeout: Duration = defaultTimeout) async -> Duration {
        let clock = ContinuousClock()
        let start = clock.now
        let deadline = start.advanced(by: timeout)
        // One hop first: the dismissal that triggered this call may not have
        // reached UIKit yet when SwiftUI reports the binding change.
        await Task.yield()
        while clock.now < deadline, isTransitioning() {
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { break }
        }
        return start.duration(to: clock.now)
    }

    /// The top of each foreground window's presentation chain, to compare
    /// against after asking for a new presentation.
    static func topPresentations() -> [ObjectIdentifier] {
        windows().compactMap { window in
            topController(from: window.rootViewController).map(ObjectIdentifier.init)
        }
    }

    /// Waits until some foreground window's chain has a new controller on
    /// top of the ones recorded in `before`. False when nothing new was
    /// presented within `timeout`, which means the request was dropped.
    static func waitForNewPresentation(
        since before: [ObjectIdentifier],
        timeout: Duration = defaultTimeout
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        let known = Set(before)
        while clock.now < deadline {
            for window in windows() {
                if let top = topController(from: window.rootViewController),
                   !known.contains(ObjectIdentifier(top)),
                   !top.isBeingDismissed {
                    return true
                }
            }
            // Newer iOS releases can host a system picker outside the app's
            // normal-level window chain. A picker controller anywhere on
            // screen counts as shown, so a live picker is never torn down
            // and requested again.
            if systemPickerOnScreen() { return true }
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return false }
        }
        return false
    }

    /// True when a document or photo picker controller is presented in any
    /// foreground window of the app, whatever its level.
    static func systemPickerOnScreen() -> Bool {
        windows(anyLevel: true).contains { window in
            var current = window.rootViewController
            while let controller = current {
                if isSystemPicker(controller) && !controller.isBeingDismissed { return true }
                current = controller.presentedViewController
            }
            return false
        }
    }

    private static func isSystemPicker(_ controller: UIViewController) -> Bool {
        if controller is UIDocumentPickerViewController { return true }
        let name = NSStringFromClass(type(of: controller))
        return name.contains("PHPicker") || name.contains("DocumentPicker")
            || name.contains("DocumentBrowser")
    }

    #if DEBUG && targetEnvironment(simulator)
    /// Class names of each foreground window's presentation chain, for the
    /// simulator-only Add hand-off trace. Holds no user content.
    static func describeWindows() -> String {
        let chains = windows(anyLevel: true).map { window -> String in
            var names: [String] = []
            var current = window.rootViewController
            while let controller = current, names.count < 6 {
                names.append(NSStringFromClass(type(of: controller)))
                current = controller.presentedViewController
            }
            let level = Int(window.windowLevel.rawValue)
            return "\(NSStringFromClass(type(of: window)))@\(level):" + names.joined(separator: ">")
        }
        return "w=\(chains.count) " + chains.joined(separator: " | ")
    }
    #endif

    /// True while a presentation in a foreground window is mid-transition, or
    /// while an alert-style controller (a confirmation dialog) is still up.
    static func isTransitioning() -> Bool {
        windows().contains { isTransitioning(from: $0.rootViewController) }
    }

    /// The app's own content windows in every scene that is on screen. The
    /// key window alone is not enough: a system picker that just closed can
    /// leave another window key while the dialog is still animating away.
    private static func windows(anyLevel: Bool = false) -> [UIWindow] {
        UIApplication.shared.connectedScenes.flatMap { scene -> [UIWindow] in
            guard let windowScene = scene as? UIWindowScene,
                  windowScene.activationState == .foregroundActive
                    || windowScene.activationState == .foregroundInactive
            else { return [] }
            return windowScene.windows.filter { !$0.isHidden && (anyLevel || $0.windowLevel == .normal) }
        }
    }

    private static func topController(from root: UIViewController?) -> UIViewController? {
        var current = root
        while let presented = current?.presentedViewController {
            current = presented
        }
        return current
    }

    private static func isTransitioning(from root: UIViewController?) -> Bool {
        var current = root
        while let controller = current {
            if controller.isBeingPresented || controller.isBeingDismissed
                || controller.transitionCoordinator != nil {
                return true
            }
            guard let presented = controller.presentedViewController else { return false }
            if presented is UIAlertController { return true }
            current = presented
        }
        return false
    }
}
#endif
