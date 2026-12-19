import Foundation
import Security
import FleetCore

/// The per-gateway push registrations (relay key id, relay device id, send
/// capability, device token) as one app-private Keychain item.
///
/// Each relay key id is a secret shared only with its gateway, and the send
/// capability lets its holder push to this phone, so both stay app-private:
/// no access group, `WhenUnlockedThisDeviceOnly`, never synchronized. They are
/// not in the shared push-key group, the extension snapshot or any log.
public struct KeychainPushRegistrationStore: PushRegistrationStoring {
    public static let serviceName = FleetAppIdentity.keychainNamespace + ".push-registrations"
    static let account = "v1"
    /// Generous for 32 gateways; refuses anything larger rather than store it.
    static let maxBytes = 64 * 1024

    private let keychain: any KeychainSession

    public init() { keychain = LiveKeychainSession() }
    public init(keychain: any KeychainSession) { self.keychain = keychain }

    public func loadRecords() async throws -> [GatewayID: PushGatewayRecord] {
        var query = Self.baseAttributes()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        switch keychain.copyMatching(query as CFDictionary, &result) {
        case errSecSuccess:
            guard let data = result as? Data, data.count <= Self.maxBytes,
                  let stored = try? JSONDecoder().decode([String: PushGatewayRecord].self, from: data) else {
                throw CredentialStoreError.malformedData
            }
            var records: [GatewayID: PushGatewayRecord] = [:]
            for (key, value) in stored { records[GatewayID(rawValue: key)] = value }
            return records
        case errSecItemNotFound:
            return [:]
        case let status:
            throw CredentialStoreError.unexpectedStatus(Int(status))
        }
    }

    public func saveRecords(_ records: [GatewayID: PushGatewayRecord]) async throws {
        let match = Self.baseAttributes()
        if records.isEmpty {
            let status = keychain.delete(match as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw CredentialStoreError.unexpectedStatus(Int(status))
            }
            return
        }
        var stored: [String: PushGatewayRecord] = [:]
        for (key, value) in records { stored[key.rawValue] = value }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(stored)
        guard data.count <= Self.maxBytes else { throw CredentialStoreError.malformedData }
        let update = keychain.update(match as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecItemNotFound {
            var add = match
            add[kSecValueData as String] = data
            let status = keychain.add(add as CFDictionary)
            guard status == errSecSuccess else { throw CredentialStoreError.unexpectedStatus(Int(status)) }
        } else if update != errSecSuccess {
            throw CredentialStoreError.unexpectedStatus(Int(update))
        }
    }

    public static func baseAttributes() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
    }
}
