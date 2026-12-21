import Foundation
import Security
import os

/// Moves the app's private Keychain items out of the shared keychain group.
///
/// With the shared groups switched on, the app's `keychain-access-groups`
/// entitlement used to list only the shared group. A Keychain item added
/// without an explicit `kSecAttrAccessGroup` lands in the first group of that
/// list, so gateway credentials, tokens, TLS pins and the other app-private
/// items were saved where the notification extension can also read them.
/// The app entitlement now lists the app's own group first, so new items stay
/// private. This migration moves items that an earlier build already saved
/// in the shared group.
///
/// Each item is copied into the app's own group first and the shared copy is
/// deleted only after that copy exists, so a failure never loses a secret.
/// A failed run leaves the marker unset and retries on the next launch.
/// Nothing that identifies an account, gateway or host is logged; only the
/// number of moved items and Keychain status codes.
public struct KeychainPrivateGroupMigration {
    public enum Outcome: Equatable, Sendable {
        /// Already done on this install, or no shared group in this build.
        case skipped
        /// Every listed service was checked; `count` items were moved.
        case moved(count: Int)
        /// A Keychain call failed; the marker is NOT set and the move retries next launch.
        case failed(status: Int32)
    }

    /// App-private services. The shared push key
    /// (`FleetSharedKeychain.serviceName`) is deliberately absent: it is the
    /// one item the notification extension is meant to read.
    public static let defaultServices: [String] = [
        KeychainCredentialStore.serviceName,
        KeychainTokenStore.serviceName,
        KeychainPinStore.serviceName,
        KeychainOwnerEnrollmentIdentityStore.serviceName,
        KeychainPushRegistrationStore.serviceName,
        KeychainOAuthTokenStore.serviceName,
        KeychainTerminalIdentityStore.serviceName,
        KeychainTerminalKnownHostStore.serviceName,
    ]

    /// `UserDefaults` key recording that the move finished on this install.
    public static let markerFlagName = "com.aiowa.hermesfleet.keychain-private-group.v1"

    private static let log = Logger(subsystem: "com.aiowa.hermesfleet", category: "keychain-private-group")

    private let keychain: any KeychainSession
    private let defaults: UserDefaults
    private let services: [String]

    public init(
        keychain: any KeychainSession = LiveKeychainSession(),
        defaults: UserDefaults = .standard,
        services: [String] = KeychainPrivateGroupMigration.defaultServices
    ) {
        self.keychain = keychain
        self.defaults = defaults
        self.services = services
    }

    /// Runs the move once per install. Call at launch, before any store reads.
    ///
    /// - Parameters:
    ///   - sharedGroup: the resolved shared keychain group, or nil when this
    ///     build has the shared groups off (then there is nothing to move).
    ///   - privateGroup: the app's own keychain group (team prefix plus the
    ///     app's bundle identifier), or nil when it can't be worked out.
    @discardableResult
    public func runIfNeeded(sharedGroup: String?, privateGroup: String?) -> Outcome {
        guard let sharedGroup, let privateGroup,
              !sharedGroup.isEmpty, !privateGroup.isEmpty, sharedGroup != privateGroup else {
            return .skipped
        }
        if defaults.bool(forKey: Self.markerFlagName) {
            return .skipped
        }
        var moved = 0
        for service in services {
            switch move(service: service, from: sharedGroup, to: privateGroup) {
            case .success(let count):
                moved += count
            case .failure(let failure):
                Self.log.error("keychain private group: move failed status=\(failure.status, privacy: .public)")
                return .failed(status: failure.status)
            }
        }
        defaults.set(true, forKey: Self.markerFlagName)
        if moved > 0 {
            Self.log.info("keychain private group: moved \(moved, privacy: .public) item(s) out of the shared group")
        }
        return .moved(count: moved)
    }

    private struct MoveFailure: Error { let status: Int32 }

    private func move(service: String, from sharedGroup: String, to privateGroup: String) -> Result<Int, MoveFailure> {
        // List attributes only (never secret data) for items in the shared group.
        let listQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccessGroup as String: sharedGroup,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var listResult: CFTypeRef?
        let listStatus = keychain.copyMatching(listQuery as CFDictionary, &listResult)
        switch listStatus {
        case errSecSuccess:
            break
        case errSecItemNotFound:
            return .success(0)
        default:
            return .failure(MoveFailure(status: listStatus))
        }
        let rows = (listResult as? [[String: Any]]) ?? []
        var moved = 0
        for row in rows {
            guard let account = row[kSecAttrAccount as String] as? String else { continue }
            let accessible: Any = row[kSecAttrAccessible as String] ?? (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as Any)

            let shared: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrAccessGroup as String: sharedGroup,
            ]
            var readQuery = shared
            readQuery[kSecReturnData as String] = true
            readQuery[kSecMatchLimit as String] = kSecMatchLimitOne
            var dataResult: CFTypeRef?
            let readStatus = keychain.copyMatching(readQuery as CFDictionary, &dataResult)
            if readStatus == errSecItemNotFound { continue }
            guard readStatus == errSecSuccess, let data = dataResult as? Data else {
                return .failure(MoveFailure(status: readStatus == errSecSuccess ? errSecDecode : readStatus))
            }

            let addQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecAttrAccessGroup as String: privateGroup,
                kSecAttrAccessible as String: accessible,
                kSecAttrSynchronizable as String: false,
                kSecValueData as String: data,
            ]
            let addStatus = keychain.add(addQuery as CFDictionary)
            // A copy from an earlier, interrupted run is already in place.
            guard addStatus == errSecSuccess || addStatus == errSecDuplicateItem else {
                return .failure(MoveFailure(status: addStatus))
            }

            let deleteStatus = keychain.delete(shared as CFDictionary)
            guard deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound else {
                return .failure(MoveFailure(status: deleteStatus))
            }
            moved += 1
        }
        return .success(moved)
    }
}
