import Foundation
import Security
import CryptoKit
import FleetCore

/// Keychain-backed device SSH key for the terminal.
///
/// One Ed25519 key per device, created on first use. Stored as a
/// GenericPassword in its own service namespace with
/// `WhenUnlockedThisDeviceOnly` and no iCloud sync, so it never leaves this
/// iPhone and is not in backups. Errors carry numeric statuses only.
public struct KeychainTerminalIdentityStore: TerminalIdentityStoring {
    public static let serviceName = FleetAppIdentity.keychainNamespace + ".terminal"
    static let account = "device-key"

    private let keychain: any KeychainSession

    public init() {
        self.keychain = LiveKeychainSession()
    }

    public init(keychain: any KeychainSession) {
        self.keychain = keychain
    }

    public func loadOrCreatePrivateKey() throws -> Data {
        if let existing = try loadPrivateKey() { return existing }
        let fresh = Curve25519.Signing.PrivateKey().rawRepresentation
        var query = Self.attributes
        query[kSecValueData as String] = fresh
        let status = keychain.add(query as CFDictionary)
        switch status {
        case errSecSuccess:
            return fresh
        case errSecDuplicateItem:
            // Another caller created it first: use theirs, never replace it.
            guard let existing = try loadPrivateKey() else { throw PinStoreError.itemNotFound }
            return existing
        default:
            throw PinStoreError.unexpectedStatus(Int(status))
        }
    }

    public func publicKey() throws -> Data? {
        guard let raw = try loadPrivateKey() else { return nil }
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else {
            throw PinStoreError.malformedData
        }
        return key.publicKey.rawRepresentation
    }

    public func deleteKey() throws {
        let status = keychain.delete(Self.attributes as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw PinStoreError.unexpectedStatus(Int(status))
        }
    }

    private func loadPrivateKey() throws -> Data? {
        var query = Self.attributes
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = keychain.copyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, data.count == 32 else { throw PinStoreError.malformedData }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw PinStoreError.unexpectedStatus(Int(status))
        }
    }

    static var attributes: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
    }
}

/// Keychain-backed list of SSH host keys the user accepted, one item per
/// `host:port`. A remembered key is only ever replaced by `forget` followed
/// by a new first-use accept.
public struct KeychainTerminalKnownHostStore: TerminalKnownHostStoring {
    public static let serviceName = FleetAppIdentity.keychainNamespace + ".terminalhosts"

    private let keychain: any KeychainSession

    public init() {
        self.keychain = LiveKeychainSession()
    }

    public init(keychain: any KeychainSession) {
        self.keychain = keychain
    }

    public func fingerprint(for hostIdentity: String) throws -> String? {
        var query = Self.attributes(account: hostIdentity)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = keychain.copyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let value = String(data: data, encoding: .utf8),
                  value.hasPrefix("SHA256:") else {
                throw PinStoreError.malformedData
            }
            return value
        case errSecItemNotFound:
            return nil
        default:
            throw PinStoreError.unexpectedStatus(Int(status))
        }
    }

    /// Add only: a host that already has a remembered key keeps it.
    public func remember(_ fingerprint: String, for hostIdentity: String) throws {
        var query = Self.attributes(account: hostIdentity)
        query[kSecValueData as String] = Data(fingerprint.utf8)
        let status = keychain.add(query as CFDictionary)
        guard status == errSecSuccess else {
            throw PinStoreError.unexpectedStatus(Int(status))
        }
    }

    public func forget(_ hostIdentity: String) throws {
        let status = keychain.delete(Self.attributes(account: hostIdentity) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw PinStoreError.unexpectedStatus(Int(status))
        }
    }

    static func attributes(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
        ]
    }
}

/// In-memory terminal stores for previews, the simulator fleet and tests.
public final class InMemoryTerminalIdentityStore: TerminalIdentityStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var key: Data?

    public init() {}

    public func loadOrCreatePrivateKey() throws -> Data {
        lock.withLock {
            if let key { return key }
            let fresh = Curve25519.Signing.PrivateKey().rawRepresentation
            key = fresh
            return fresh
        }
    }

    public func publicKey() throws -> Data? {
        try lock.withLock {
            guard let key else { return nil }
            return try Curve25519.Signing.PrivateKey(rawRepresentation: key).publicKey.rawRepresentation
        }
    }

    public func deleteKey() throws {
        lock.withLock { key = nil }
    }
}

public final class InMemoryTerminalKnownHostStore: TerminalKnownHostStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var hosts: [String: String] = [:]

    public init() {}

    public func fingerprint(for hostIdentity: String) throws -> String? {
        lock.withLock { hosts[hostIdentity] }
    }

    public func remember(_ fingerprint: String, for hostIdentity: String) throws {
        try lock.withLock {
            guard hosts[hostIdentity] == nil else { throw PinStoreError.unexpectedStatus(Int(errSecDuplicateItem)) }
            hosts[hostIdentity] = fingerprint
        }
    }

    public func forget(_ hostIdentity: String) throws {
        lock.withLock { _ = hosts.removeValue(forKey: hostIdentity) }
    }
}
