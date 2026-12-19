import Foundation
import UserNotifications
import FleetCore
import FleetSecurity
import FleetClientKit

/// Rewrites a relay notification with the real text ("deploy-bot on Studio
/// needs approval") when it can open the sealed payload, and leaves the
/// relay's generic text otherwise.
///
/// It opens the payload only when all of these hold:
/// - the build turned the shared groups on (the push key lives in the shared
///   keychain group, which an extension can read only then);
/// - the app last said details may show (approval notification details on and
///   App Lock off), an empty marker file in the App Group;
/// - the payload has not expired.
/// It links only FleetCore, FleetSecurity and FleetClientKit (no networking).
final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        // The work is local and quick (one Keychain read, one HPKE open), so it
        // runs synchronously and hands the content back once.
        contentHandler(Self.content(for: request))
    }

    static func content(for request: UNNotificationRequest) -> UNNotificationContent {
        guard let content = request.content.mutableCopy() as? UNMutableNotificationContent else {
            return request.content
        }
        let configuration = FleetSharedConfiguration(bundle: .main)
        guard configuration.sharedGroupsEnabled else { return content }
        let container = FleetSharedContainer.resolve(configuration: configuration)
        guard container.backing == .appGroup, PushDetailsMarker(container: container).isAllowed else {
            return content
        }
        let key = FleetPushKey(keychain: FleetSharedKeychain(accessGroup: configuration.keychainAccessGroup))
        guard let payload = key.open(userInfo: request.content.userInfo),
              !payload.isExpired(at: Date()),
              let text = payload.notificationText(showsDetails: true) else {
            return content
        }
        content.title = text.title
        content.body = text.body
        if let session = payload.sessionID, !session.isEmpty {
            content.threadIdentifier = session
        }
        return content
    }
}
