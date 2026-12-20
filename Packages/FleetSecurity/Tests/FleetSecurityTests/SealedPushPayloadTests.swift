import XCTest
import CryptoKit
import Security
import FleetCore
@testable import FleetSecurity

/// Push payload opening, checked against the sender's shared vector
/// (integrations/hermes-liveops/tests/fixtures/push_hpke_vectors.json, "push_v1").
final class SealedPushPayloadTests: XCTestCase {
    private static let vectorPrivateKey = "8057991eef8f1f1af18f4a9491d16a1ce333f695d4db8e38da75975c4478e0fb"
    private static let vectorPublicKey = "4310ee97d88cc1f088a5576c77ab0cf5c3ac797f3d95139c6c84b5429c59662a"
    private static let vectorSealed =
        "GvoI097AR6ZDiFFj8RgEdvp921TGqAKeoz-VeWvyrEr6Up7i9-AJ5eFr0D2Nvu5SaG-XCs3WH4tCK4gA" +
        "Zb1yJhpEs3u6Hb9YDWQ0F8Wp2BWMd2yBaWY428PdfMoPEHXKdMS8JuC8HyYh6QTwgrJ2Z8O-yEfcIsxh" +
        "e-OmwS2OwS2QFRa0OLTq4W1TvgOkzjfVyWyclEZBEfcnAgZ7dvd77Xp4Es9JANq6k-xjtrpOkU-i1jdn" +
        "Y6bM5HOUVOkxV2gfTCHAsQv1RdTf-rVThruECOmSrwMqNv4i91XA2_qU4w1659bQQo1LN6y2_17R3KRS" +
        "Kvytgud2dYoorCmO0Xdz0vs0zPZCUhH9KzogqbQRJyZV5Eo3td56JSOOrH-Vhk8IzRd1PJUNQSbWKIEG" +
        "3VgO9Tk1mV3hYsluM8x2UHasRSmEyG4cOl-feqL03O8Jtfv6IGBep7nRxHq9htzTBG-wONtL9F-s2F3t" +
        "RngnDQLtpEKnIgEgWtBSHZ3THwJg1fFxhf081Y4auWstE1eNAVaymczg_WTk3A0h9B6EhhmklvhnwlGA" +
        "ixsXqGN4FbOGJZz6qf-FLMaLkWrFMTJyRjgEOvlCh8bLP-X3SgxKV3Ltl05dXgqR6tDlVw"

    private func vectorKey() throws -> Curve25519.KeyAgreement.PrivateKey {
        try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Self.hex(Self.vectorPrivateKey))
    }

    private static func hex(_ text: String) -> Data {
        var data = Data()
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            data.append(UInt8(text[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    func testVectorOpensToTheSenderPlaintext() throws {
        let key = try vectorKey()
        XCTAssertEqual(key.publicKey.rawRepresentation, Self.hex(Self.vectorPublicKey))
        let payload = try SealedPushPayload.open(Self.vectorSealed, privateKey: key)
        XCTAssertEqual(payload.version, 1)
        XCTAssertEqual(payload.kind, .approval)
        XCTAssertEqual(payload.bot, "default")
        XCTAssertEqual(payload.gatewayLabel, "Example Host")
        XCTAssertEqual(payload.sessionID, "session-example")
        XCTAssertEqual(payload.redactedPreview, "example command --flag")
        XCTAssertEqual(payload.risk, "normal")
        XCTAssertEqual(payload.requestID, "req-example")
        XCTAssertEqual(payload.createdAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(payload.expiresAt, Date(timeIntervalSince1970: 1_800_000_300))
        XCTAssertFalse(payload.isExpired(at: Date(timeIntervalSince1970: 1_800_000_299)))
        XCTAssertTrue(payload.isExpired(at: Date(timeIntervalSince1970: 1_800_000_300)))
    }

    func testWrongKeyOrTamperedBlobDoesNotOpen() throws {
        let other = Curve25519.KeyAgreement.PrivateKey()
        XCTAssertThrowsError(try SealedPushPayload.open(Self.vectorSealed, privateKey: other)) {
            XCTAssertEqual($0 as? SealedPushPayloadError, .cannotOpen)
        }
        var tampered = Array(Self.vectorSealed)
        let last = tampered.count - 1
        tampered[last] = tampered[last] == "A" ? "B" : "A"
        XCTAssertThrowsError(try SealedPushPayload.open(String(tampered), privateKey: try vectorKey()))
        XCTAssertThrowsError(try SealedPushPayload.open("not base64url!", privateKey: try vectorKey())) {
            XCTAssertEqual($0 as? SealedPushPayloadError, .malformed)
        }
        XCTAssertThrowsError(try SealedPushPayload.open("AAAA", privateKey: try vectorKey())) {
            XCTAssertEqual($0 as? SealedPushPayloadError, .malformed)
        }
        let oversized = String(repeating: "A", count: SealedPushPayload.maxSealedCharacters + 4)
        XCTAssertThrowsError(try SealedPushPayload.open(oversized, privateKey: try vectorKey())) {
            XCTAssertEqual($0 as? SealedPushPayloadError, .malformed)
        }
    }

    func testRoundTripWithCryptoKitSender() throws {
        let key = Curve25519.KeyAgreement.PrivateKey()
        let json = #"{"v":1,"kind":"withdraw","collapse_id":"abc123","expires_at":1800000300}"#
        let sealed = try Self.seal(Data(json.utf8), to: key.publicKey)
        let payload = try SealedPushPayload.open(sealed, privateKey: key)
        XCTAssertEqual(payload.kind, .withdraw)
        XCTAssertEqual(payload.collapseID, "abc123")
        XCTAssertNil(payload.notificationText(showsDetails: true), "a withdrawal shows nothing")

        let future = try Self.seal(Data(#"{"v":2,"kind":"approval"}"#.utf8), to: key.publicKey)
        XCTAssertThrowsError(try SealedPushPayload.open(future, privateKey: key)) {
            XCTAssertEqual($0 as? SealedPushPayloadError, .unsupportedVersion)
        }
        let unknownKind = try Self.seal(Data(#"{"v":1,"kind":"surprise"}"#.utf8), to: key.publicKey)
        XCTAssertThrowsError(try SealedPushPayload.open(unknownKind, privateKey: key)) {
            XCTAssertEqual($0 as? SealedPushPayloadError, .malformed)
        }
    }

    func testCiphertextIsReadOnlyFromVersionOneHF() {
        XCTAssertEqual(SealedPushPayload.ciphertext(in: ["hf": ["v": 1, "ct": "abc"]]), "abc")
        XCTAssertNil(SealedPushPayload.ciphertext(in: ["hf": ["v": 2, "ct": "abc"]]))
        XCTAssertNil(SealedPushPayload.ciphertext(in: ["hf": ["v": 1, "ct": ""]]))
        XCTAssertNil(SealedPushPayload.ciphertext(in: ["aps": ["alert": "x"]]))
    }

    func testNotificationTextNamesTheAgentOnlyWithDetails() throws {
        let payload = try SealedPushPayload.open(Self.vectorSealed, privateKey: try vectorKey())
        let shown = try XCTUnwrap(payload.notificationText(showsDetails: true))
        XCTAssertEqual(shown.title, "default on Example Host needs approval")
        XCTAssertEqual(shown.body, "example command --flag")
        XCTAssertNil(payload.notificationText(showsDetails: false), "hidden details keep the generic copy")
    }

    func testNotificationTextForEachKind() throws {
        func text(_ json: String) throws -> (title: String, body: String)? {
            try JSONDecoder().decode(PushPayload.self, from: Data(json.utf8)).notificationText(showsDetails: true)
        }
        XCTAssertEqual(try text(#"{"v":1,"kind":"approval","bot":"ops","gateway_label":"Studio","risk":"high"}"#)?.title,
                       "ops on Studio needs approval (high risk)")
        XCTAssertEqual(try text(#"{"v":1,"kind":"clarify","bot":"ops"}"#)?.title, "ops has a question")
        XCTAssertEqual(try text(#"{"v":1,"kind":"done","bot":"ops","outcome":"failed"}"#)?.title,
                       "ops stopped with an error")
        XCTAssertEqual(try text(#"{"v":1,"kind":"done","gateway_label":"Studio"}"#)?.title, "Studio finished")
        XCTAssertEqual(try text(#"{"v":1,"kind":"cron","bot":"ops","gateway_label":"Studio"}"#)?.title,
                       "A scheduled job on Studio finished")
        XCTAssertNil(try text(#"{"v":1,"kind":"approval"}"#), "nothing to add without a name")
        let messy = try XCTUnwrap(try text(
            #"{"v":1,"kind":"approval","bot":"o\nps","redacted_preview":"rm\u0007 -rf"}"#))
        XCTAssertEqual(messy.title, "o ps needs approval")
        XCTAssertEqual(messy.body, "rm  -rf")
    }

    func testPushKeyIsCreatedOnceAndOpensUserInfo() throws {
        let keychain = FleetSharedKeychain(accessGroup: nil, keychain: PushKeyKeychain())
        let pushKey = FleetPushKey(keychain: keychain)
        XCTAssertNil(try pushKey.existingPrivateKey())
        let created = try pushKey.privateKey()
        XCTAssertEqual(try pushKey.privateKey().rawRepresentation, created.rawRepresentation)
        let publicKey = FleetPushKey.publicKeyString(created)
        XCTAssertEqual(publicKey.count, 43)
        XCTAssertEqual(SealedPushPayload.decodeBase64URL(publicKey), created.publicKey.rawRepresentation)

        let sealed = try Self.seal(Data(#"{"v":1,"kind":"clarify","bot":"ops"}"#.utf8), to: created.publicKey)
        XCTAssertEqual(pushKey.open(userInfo: ["hf": ["v": 1, "ct": sealed]])?.kind, .clarify)
        XCTAssertNil(pushKey.open(userInfo: ["hf": ["v": 1, "ct": Self.vectorSealed]]), "not sealed for this key")
    }

    func testRegistrationStoreRoundTripsAndDeletesWhenEmpty() async throws {
        let keychain = PushKeyKeychain()
        let store = KeychainPushRegistrationStore(keychain: keychain)
        let empty = try await store.loadRecords()
        XCTAssertEqual(empty, [:])
        let record = PushGatewayRecord(
            relayURL: URL(string: "https://relay.example")!, relayKeyID: String(repeating: "k", count: 43),
            relayDeviceID: String(repeating: "d", count: 22), sendCapability: String(repeating: "c", count: 43),
            deviceToken: String(repeating: "ab", count: 32), environment: .sandbox,
            expiresAt: Date(timeIntervalSince1970: 1_900_000_000), gatewayRegistrationID: "0123456789ab")
        let id = GatewayID(rawValue: "gw-1")
        try await store.saveRecords([id: record])
        let loaded = try await store.loadRecords()
        XCTAssertEqual(loaded, [id: record])
        var changed = record
        changed.gatewayRegistrationID = nil
        try await store.saveRecords([id: changed])
        let reloaded = try await store.loadRecords()
        XCTAssertEqual(reloaded[id]?.gatewayRegistrationID, nil)
        try await store.saveRecords([:])
        XCTAssertEqual(keychain.itemCount, 0)
    }

    func testRegistrationStoreIsAppPrivateAndNeverSynchronized() {
        let attributes = KeychainPushRegistrationStore.baseAttributes()
        XCTAssertNil(attributes[kSecAttrAccessGroup as String])
        XCTAssertEqual(attributes[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String,
                       kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertEqual(KeychainPushRegistrationStore.serviceName, "com.aiowa.hermesfleet.push-registrations")
    }

    /// The sender side, as integrations/hermes-liveops/push_payload.py does it.
    private static func seal(_ plaintext: Data, to publicKey: Curve25519.KeyAgreement.PublicKey) throws -> String {
        var sender = try HPKE.Sender(recipientKey: publicKey, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                                     info: SealedPushPayload.info)
        let ciphertext = try sender.seal(plaintext)
        return SealedPushPayload.encodeBase64URL(sender.encapsulatedKey + ciphertext)
    }
}

/// Minimal in-memory keychain keyed by (service, account).
private final class PushKeyKeychain: KeychainSession, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    var itemCount: Int { lock.lock(); defer { lock.unlock() }; return items.count }

    private func key(_ query: CFDictionary) -> String? {
        guard let dict = query as? [String: Any],
              let service = dict[kSecAttrService as String] as? String,
              let account = dict[kSecAttrAccount as String] as? String else { return nil }
        return service + "/" + account
    }

    func add(_ query: CFDictionary) -> OSStatus {
        lock.lock(); defer { lock.unlock() }
        guard let key = key(query) else { return errSecParam }
        guard items[key] == nil else { return errSecDuplicateItem }
        items[key] = (query as? [String: Any])?[kSecValueData as String] as? Data ?? Data()
        return errSecSuccess
    }

    func update(_ query: CFDictionary, _ attributesToUpdate: CFDictionary) -> OSStatus {
        lock.lock(); defer { lock.unlock() }
        guard let key = key(query) else { return errSecParam }
        guard items[key] != nil else { return errSecItemNotFound }
        if let data = (attributesToUpdate as? [String: Any])?[kSecValueData as String] as? Data {
            items[key] = data
        }
        return errSecSuccess
    }

    func delete(_ query: CFDictionary) -> OSStatus {
        lock.lock(); defer { lock.unlock() }
        guard let key = key(query) else { return errSecParam }
        return items.removeValue(forKey: key) == nil ? errSecItemNotFound : errSecSuccess
    }

    func copyMatching(_ query: CFDictionary, _ result: inout CFTypeRef?) -> OSStatus {
        lock.lock(); defer { lock.unlock() }
        guard let key = key(query) else { return errSecParam }
        guard let data = items[key] else { return errSecItemNotFound }
        result = data as CFTypeRef
        return errSecSuccess
    }
}
