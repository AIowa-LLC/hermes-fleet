import XCTest
import Security
import CryptoKit
import FleetCore
@testable import FleetSecurity

/// Hermetic keychain keyed by service + account.
private final class TerminalKeychainDouble: KeychainSession, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private(set) var lastAddQuery: [String: Any] = [:]
    /// Report "not found" on the next read, to simulate another caller
    /// creating the item between our read and our add.
    var hideNextRead = false

    private func key(_ dict: [String: Any]) -> String? {
        guard let service = dict[kSecAttrService as String] as? String,
              let account = dict[kSecAttrAccount as String] as? String else { return nil }
        return service + "|" + account
    }

    func seed(_ data: Data, service: String, account: String) {
        lock.withLock { items[service + "|" + account] = data }
    }

    func add(_ query: CFDictionary) -> OSStatus {
        lock.withLock {
            guard let dict = query as? [String: Any], let key = key(dict) else { return errSecParam }
            lastAddQuery = dict
            if items[key] != nil { return errSecDuplicateItem }
            items[key] = dict[kSecValueData as String] as? Data
            return errSecSuccess
        }
    }

    func update(_ query: CFDictionary, _ attributesToUpdate: CFDictionary) -> OSStatus {
        errSecUnimplemented
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        lock.withLock {
            guard let dict = query as? [String: Any], let key = key(dict) else { return errSecParam }
            return items.removeValue(forKey: key) == nil ? errSecItemNotFound : errSecSuccess
        }
    }

    func copyMatching(_ query: CFDictionary, _ result: inout CFTypeRef?) -> OSStatus {
        let found: Data? = lock.withLock {
            guard let dict = query as? [String: Any], let key = key(dict) else { return nil }
            if hideNextRead { hideNextRead = false; return nil }
            return items[key]
        }
        guard let found else { return errSecItemNotFound }
        result = found as CFData
        return errSecSuccess
    }
}

final class KeychainTerminalStoresTests: XCTestCase {
    func testDeviceKeyIsCreatedOnceAndItsPublicKeyMatches() throws {
        let keychain = TerminalKeychainDouble()
        let store = KeychainTerminalIdentityStore(keychain: keychain)
        XCTAssertNil(try store.publicKey())

        let first = try store.loadOrCreatePrivateKey()
        let second = try store.loadOrCreatePrivateKey()
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 32)
        let expected = try Curve25519.Signing.PrivateKey(rawRepresentation: first).publicKey.rawRepresentation
        XCTAssertEqual(try store.publicKey(), expected)
    }

    func testDeviceKeyStaysOnThisDeviceAndOutOfICloud() throws {
        let keychain = TerminalKeychainDouble()
        _ = try KeychainTerminalIdentityStore(keychain: keychain).loadOrCreatePrivateKey()
        let query = keychain.lastAddQuery
        XCTAssertEqual(query[kSecAttrService as String] as? String, KeychainTerminalIdentityStore.serviceName)
        XCTAssertEqual(query[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertEqual(query[kSecAttrSynchronizable as String] as? Bool, false)
    }

    func testARacingCreateKeepsTheKeyThatWonAndNeverReplacesIt() throws {
        let keychain = TerminalKeychainDouble()
        let winner = Curve25519.Signing.PrivateKey().rawRepresentation
        keychain.seed(winner, service: KeychainTerminalIdentityStore.serviceName, account: KeychainTerminalIdentityStore.account)
        keychain.hideNextRead = true
        XCTAssertEqual(try KeychainTerminalIdentityStore(keychain: keychain).loadOrCreatePrivateKey(), winner)
    }

    func testDeletingTheDeviceKeyMakesANewOneNextTime() throws {
        let store = KeychainTerminalIdentityStore(keychain: TerminalKeychainDouble())
        let first = try store.loadOrCreatePrivateKey()
        try store.deleteKey()
        try store.deleteKey() // already gone is fine
        XCTAssertNil(try store.publicKey())
        XCTAssertNotEqual(try store.loadOrCreatePrivateKey(), first)
    }

    func testKnownHostIsRememberedOnceAndOnlyForgetClearsIt() throws {
        let store = KeychainTerminalKnownHostStore(keychain: TerminalKeychainDouble())
        XCTAssertNil(try store.fingerprint(for: "mini.local:22"))
        try store.remember("SHA256:first", for: "mini.local:22")
        XCTAssertThrowsError(try store.remember("SHA256:second", for: "mini.local:22"))
        XCTAssertEqual(try store.fingerprint(for: "mini.local:22"), "SHA256:first")
        XCTAssertNil(try store.fingerprint(for: "mini.local:2222"))
        try store.forget("mini.local:22")
        XCTAssertNil(try store.fingerprint(for: "mini.local:22"))
    }

    func testMalformedRememberedHostKeyIsAnErrorNotATrust() {
        let keychain = TerminalKeychainDouble()
        keychain.seed(Data("not-a-fingerprint".utf8), service: KeychainTerminalKnownHostStore.serviceName, account: "mini.local:22")
        XCTAssertThrowsError(try KeychainTerminalKnownHostStore(keychain: keychain).fingerprint(for: "mini.local:22")) {
            XCTAssertEqual($0 as? PinStoreError, .malformedData)
        }
    }
}
