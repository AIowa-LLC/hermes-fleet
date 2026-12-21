import XCTest
import Security
@testable import FleetSecurity

/// In-memory Keychain keyed by (service, account, access group), with the
/// query shapes the private-group migration uses.
private final class GroupedKeychainFake: KeychainSession, @unchecked Sendable {
    struct Key: Hashable { let service: String; let account: String; let group: String }
    private let lock = NSLock()
    private(set) var items: [Key: Data] = [:]
    var failAddStatus: OSStatus?
    private(set) var calls = 0

    func seed(service: String, account: String, group: String, data: Data) {
        lock.withLock { items[Key(service: service, account: account, group: group)] = data }
    }

    func data(service: String, account: String, group: String) -> Data? {
        lock.withLock { items[Key(service: service, account: account, group: group)] }
    }

    func add(_ query: CFDictionary) -> OSStatus {
        lock.withLock {
            calls += 1
            if let failAddStatus { return failAddStatus }
            guard let dict = query as? [String: Any],
                  let service = dict[kSecAttrService as String] as? String,
                  let account = dict[kSecAttrAccount as String] as? String,
                  let group = dict[kSecAttrAccessGroup as String] as? String,
                  let data = dict[kSecValueData as String] as? Data else { return errSecParam }
            let key = Key(service: service, account: account, group: group)
            if items[key] != nil { return errSecDuplicateItem }
            items[key] = data
            return errSecSuccess
        }
    }

    func update(_ query: CFDictionary, _ attributesToUpdate: CFDictionary) -> OSStatus {
        lock.withLock { calls += 1; return errSecUnimplemented }
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        lock.withLock {
            calls += 1
            guard let dict = query as? [String: Any],
                  let service = dict[kSecAttrService as String] as? String,
                  let account = dict[kSecAttrAccount as String] as? String,
                  let group = dict[kSecAttrAccessGroup as String] as? String else { return errSecParam }
            let key = Key(service: service, account: account, group: group)
            guard items.removeValue(forKey: key) != nil else { return errSecItemNotFound }
            return errSecSuccess
        }
    }

    func copyMatching(_ query: CFDictionary, _ result: inout CFTypeRef?) -> OSStatus {
        lock.withLock {
            calls += 1
            guard let dict = query as? [String: Any],
                  let service = dict[kSecAttrService as String] as? String,
                  let group = dict[kSecAttrAccessGroup as String] as? String else { return errSecParam }
            if let account = dict[kSecAttrAccount as String] as? String {
                guard let data = items[Key(service: service, account: account, group: group)] else {
                    return errSecItemNotFound
                }
                result = data as CFTypeRef
                return errSecSuccess
            }
            let rows: [[String: Any]] = items.keys
                .filter { $0.service == service && $0.group == group }
                .map { [kSecAttrService as String: $0.service, kSecAttrAccount as String: $0.account] }
            guard !rows.isEmpty else { return errSecItemNotFound }
            result = rows as CFArray
            return errSecSuccess
        }
    }
}

final class KeychainPrivateGroupMigrationTests: XCTestCase {
    private let shared = "SYNTHETIC1.com.aiowa.hermesfleet.shared"
    private let mine = "SYNTHETIC1.com.aiowa.hermesfleet"
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "keychain-private-group-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testMovesPrivateItemsOutOfTheSharedGroupAndLeavesThePushKey() {
        let keychain = GroupedKeychainFake()
        let credential = KeychainCredentialStore.serviceName
        let pins = KeychainPinStore.serviceName
        keychain.seed(service: credential, account: "gw-a", group: shared, data: Data("secret-a".utf8))
        keychain.seed(service: credential, account: "gw-b", group: shared, data: Data("secret-b".utf8))
        keychain.seed(service: pins, account: "gw-a", group: shared, data: Data("pin".utf8))
        keychain.seed(service: FleetSharedKeychain.serviceName, account: "push", group: shared, data: Data("key".utf8))

        let outcome = KeychainPrivateGroupMigration(keychain: keychain, defaults: defaults)
            .runIfNeeded(sharedGroup: shared, privateGroup: mine)

        XCTAssertEqual(outcome, .moved(count: 3))
        XCTAssertEqual(keychain.data(service: credential, account: "gw-a", group: mine), Data("secret-a".utf8))
        XCTAssertEqual(keychain.data(service: credential, account: "gw-b", group: mine), Data("secret-b".utf8))
        XCTAssertEqual(keychain.data(service: pins, account: "gw-a", group: mine), Data("pin".utf8))
        XCTAssertNil(keychain.data(service: credential, account: "gw-a", group: shared))
        XCTAssertNil(keychain.data(service: pins, account: "gw-a", group: shared))
        XCTAssertEqual(keychain.data(service: FleetSharedKeychain.serviceName, account: "push", group: shared),
                       Data("key".utf8), "the push key is the one item the extension is meant to read")
        XCTAssertFalse(KeychainPrivateGroupMigration.defaultServices.contains(FleetSharedKeychain.serviceName))
        XCTAssertTrue(defaults.bool(forKey: KeychainPrivateGroupMigration.markerFlagName))
    }

    func testFailedCopyKeepsTheSharedItemAndRetriesNextLaunch() {
        let keychain = GroupedKeychainFake()
        let credential = KeychainCredentialStore.serviceName
        keychain.seed(service: credential, account: "gw-a", group: shared, data: Data("secret".utf8))
        keychain.failAddStatus = errSecMissingEntitlement

        let migration = KeychainPrivateGroupMigration(keychain: keychain, defaults: defaults)
        XCTAssertEqual(migration.runIfNeeded(sharedGroup: shared, privateGroup: mine),
                       .failed(status: errSecMissingEntitlement))
        XCTAssertEqual(keychain.data(service: credential, account: "gw-a", group: shared), Data("secret".utf8),
                       "a failed copy must never lose the secret")
        XCTAssertFalse(defaults.bool(forKey: KeychainPrivateGroupMigration.markerFlagName))

        keychain.failAddStatus = nil
        XCTAssertEqual(migration.runIfNeeded(sharedGroup: shared, privateGroup: mine), .moved(count: 1))
        XCTAssertEqual(keychain.data(service: credential, account: "gw-a", group: mine), Data("secret".utf8))
        XCTAssertNil(keychain.data(service: credential, account: "gw-a", group: shared))
    }

    func testCopyLeftByAnInterruptedRunStillClearsTheSharedItem() {
        let keychain = GroupedKeychainFake()
        let tokens = KeychainTokenStore.serviceName
        keychain.seed(service: tokens, account: "gw-a", group: shared, data: Data("token".utf8))
        keychain.seed(service: tokens, account: "gw-a", group: mine, data: Data("token".utf8))

        let outcome = KeychainPrivateGroupMigration(keychain: keychain, defaults: defaults)
            .runIfNeeded(sharedGroup: shared, privateGroup: mine)

        XCTAssertEqual(outcome, .moved(count: 1))
        XCTAssertNil(keychain.data(service: tokens, account: "gw-a", group: shared))
        XCTAssertEqual(keychain.data(service: tokens, account: "gw-a", group: mine), Data("token".utf8))
    }

    func testDoesNothingWithoutBothGroupsOrOnceDone() {
        let keychain = GroupedKeychainFake()
        let migration = KeychainPrivateGroupMigration(keychain: keychain, defaults: defaults)

        XCTAssertEqual(migration.runIfNeeded(sharedGroup: nil, privateGroup: mine), .skipped)
        XCTAssertEqual(migration.runIfNeeded(sharedGroup: shared, privateGroup: nil), .skipped)
        XCTAssertEqual(migration.runIfNeeded(sharedGroup: shared, privateGroup: shared), .skipped)
        XCTAssertEqual(keychain.calls, 0)

        XCTAssertEqual(migration.runIfNeeded(sharedGroup: shared, privateGroup: mine), .moved(count: 0))
        let callsAfterFirstRun = keychain.calls
        keychain.seed(service: KeychainCredentialStore.serviceName, account: "gw-a", group: shared, data: Data("x".utf8))
        XCTAssertEqual(migration.runIfNeeded(sharedGroup: shared, privateGroup: mine), .skipped)
        XCTAssertEqual(keychain.calls, callsAfterFirstRun, "the marker keeps later launches off the Keychain")
    }
}
