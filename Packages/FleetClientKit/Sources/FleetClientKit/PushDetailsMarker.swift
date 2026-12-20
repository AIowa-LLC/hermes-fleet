import Foundation

/// Whether the notification service extension may rewrite a push with its
/// details ("deploy-bot on Studio needs approval").
///
/// The app keeps an empty marker file in the shared container while approval
/// notification details are on and App Lock is off, and removes it otherwise.
/// The file holds nothing; only its presence matters. With the shared groups
/// off the container is the app's own, which the extension cannot see, so the
/// extension keeps the relay's generic text.
public struct PushDetailsMarker: Sendable {
    public let fileURL: URL
    private let container: FleetSharedContainer

    public init(container: FleetSharedContainer) {
        self.container = container
        self.fileURL = container.url(for: .pushDetailsAllowed)
    }

    /// True while the marker is present.
    public var isAllowed: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    /// Write or remove the marker. Writing is skipped when it already exists.
    public func setAllowed(_ allowed: Bool) throws {
        if allowed {
            guard !isAllowed else { return }
            try container.prepareDirectory()
            try Data().write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } else if isAllowed {
            try FileManager.default.removeItem(at: fileURL)
        }
    }
}
