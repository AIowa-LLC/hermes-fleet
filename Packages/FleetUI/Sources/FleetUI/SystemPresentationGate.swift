#if canImport(UIKit)
import UIKit

/// Waits for UIKit to finish an on-screen presentation change before the app
/// asks for a new one.
///
/// SwiftUI flips a dialog's `isPresented` binding to false as soon as the
/// dismissal starts, while UIKit is still animating the dialog away. A system
/// picker requested in that window (the composer's Add dialog handing off to
/// the Photos picker or the Files importer) is dropped without an error, so
/// the picker never opens. Asking only once the window's presentation chain is
/// at rest makes the hand-off deterministic.
@MainActor
enum SystemPresentationGate {
    /// How long to wait for a transition before giving up and presenting
    /// anyway. Dialog dismissals take well under half a second.
    static let defaultTimeout: Duration = .seconds(2)

    /// Returns once nothing in the foreground window is being presented or
    /// dismissed, and no alert or action sheet is still on screen, or once
    /// `timeout` passes.
    static func waitUntilIdle(timeout: Duration = defaultTimeout) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        // One hop first: the dismissal that triggered this call may not have
        // reached UIKit yet when SwiftUI reports the binding change.
        await Task.yield()
        while clock.now < deadline, isTransitioning() {
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled { return }
        }
    }

    /// True while a presentation in a foreground window is mid-transition, or
    /// while an alert-style controller (a confirmation dialog) is still up.
    static func isTransitioning() -> Bool {
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene,
                  windowScene.activationState == .foregroundActive else { continue }
            for window in windowScene.windows where window.isKeyWindow {
                if isTransitioning(from: window.rootViewController) { return true }
            }
        }
        return false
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
