import Foundation
import CryptoKit
import FleetCore

/// The sealed content of a Hermes Fleet push (schema v1), as the gateway's
/// Fleet Live Reporting plugin builds it (integrations/hermes-liveops,
/// "Sealed payload (schema v1)"). The relay and Apple see only a generic alert;
/// everything here is opened on the phone with the push private key.
///
/// A notification is a hint, never authoritative state: the app resolves every
/// request through its gateway before anything is decided.
public struct PushPayload: Sendable, Equatable, Decodable {
    public enum Kind: String, Sendable, Equatable, Decodable {
        case approval, clarify, done, cron, withdraw
    }

    public let version: Int
    public let kind: Kind
    public let gatewayLabel: String?
    public let bot: String?
    public let sessionID: String?
    public let requestRef: String?
    public let redactedPreview: String?
    public let commandDigest: String?
    public let risk: String?
    public let requestID: String?
    public let outcome: String?
    /// `withdraw` only: the identifier of the delivered notification to remove.
    public let collapseID: String?
    public let createdAt: Date?
    public let expiresAt: Date?

    enum CodingKeys: String, CodingKey {
        case version = "v"
        case kind
        case gatewayLabel = "gateway_label"
        case bot
        case sessionID = "session_id"
        case requestRef = "request_ref"
        case redactedPreview = "redacted_preview"
        case commandDigest = "command_digest"
        case risk
        case requestID = "request_id"
        case outcome
        case collapseID = "collapse_id"
        case createdAt = "created_at"
        case expiresAt = "expires_at"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        kind = try container.decode(Kind.self, forKey: .kind)
        gatewayLabel = try container.decodeIfPresent(String.self, forKey: .gatewayLabel)
        bot = try container.decodeIfPresent(String.self, forKey: .bot)
        sessionID = try container.decodeIfPresent(String.self, forKey: .sessionID)
        requestRef = try container.decodeIfPresent(String.self, forKey: .requestRef)
        redactedPreview = try container.decodeIfPresent(String.self, forKey: .redactedPreview)
        commandDigest = try container.decodeIfPresent(String.self, forKey: .commandDigest)
        risk = try container.decodeIfPresent(String.self, forKey: .risk)
        requestID = try container.decodeIfPresent(String.self, forKey: .requestID)
        outcome = try container.decodeIfPresent(String.self, forKey: .outcome)
        collapseID = try container.decodeIfPresent(String.self, forKey: .collapseID)
        createdAt = try container.decodeIfPresent(Double.self, forKey: .createdAt).map(Date.init(timeIntervalSince1970:))
        expiresAt = try container.decodeIfPresent(Double.self, forKey: .expiresAt).map(Date.init(timeIntervalSince1970:))
    }

    /// True once the payload's own expiry has passed.
    public func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= now
    }

    /// The text a notification shows for this payload. Nil means "keep the
    /// relay's generic copy" (a withdrawal, or nothing useful to add).
    /// `showsDetails` false keeps names and the command preview out (App Lock,
    /// or the user's "Show request details" setting off).
    public func notificationText(showsDetails: Bool) -> (title: String, body: String)? {
        let who = Self.clean(bot)
        let gateway = Self.clean(gatewayLabel)
        let source: String? = switch (who, gateway) {
        case let (who?, gateway?): "\(who) on \(gateway)"
        case let (who?, nil): who
        case let (nil, gateway?): gateway
        case (nil, nil): nil
        }
        guard showsDetails, let source else { return nil }
        let preview = Self.clean(redactedPreview)
        switch kind {
        case .approval:
            let title = risk == "high" ? "\(source) needs approval (high risk)" : "\(source) needs approval"
            return (title, preview ?? "Open Hermes Fleet to review.")
        case .clarify:
            return ("\(source) has a question", preview ?? "Open Hermes Fleet to answer.")
        case .done:
            return outcome == "failed"
                ? ("\(source) stopped with an error", "Open Hermes Fleet to see what happened.")
                : ("\(source) finished", "Open Hermes Fleet to see the result.")
        case .cron:
            return outcome == "failed"
                ? ("A scheduled job on \(gateway ?? source) failed", "Open Hermes Fleet to see what happened.")
                : ("A scheduled job on \(gateway ?? source) finished", "Open Hermes Fleet to see the result.")
        case .withdraw:
            return nil
        }
    }

    /// Single line, printable, bounded: a payload is opened from a sealed blob,
    /// but its fields are still another computer's text.
    private static func clean(_ value: String?) -> String? {
        guard let value else { return nil }
        let printable = String(String.UnicodeScalarView(value.unicodeScalars.map { scalar in
            CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar) ? " " : scalar
        })).trimmingCharacters(in: .whitespaces)
        guard !printable.isEmpty else { return nil }
        return printable.count > 240 ? String(printable.prefix(240)) + "…" : printable
    }
}

/// Errors opening a sealed payload. None carry payload bytes.
public enum SealedPushPayloadError: Error, Sendable, Equatable {
    case malformed
    case cannotOpen
    case unsupportedVersion
}

/// Opens `hf.ct`: HPKE base mode (RFC 9180) with
/// DHKEM(X25519, HKDF-SHA256), HKDF-SHA256 and ChaCha20-Poly1305, info
/// `hermes-fleet-push-v1`, empty AAD, wire form `base64url(enc || ct || tag)`
/// without padding. Matches the sender in integrations/hermes-liveops and its
/// shared vectors (`tests/fixtures/push_hpke_vectors.json`).
public enum SealedPushPayload {
    public static let info = Data("hermes-fleet-push-v1".utf8)
    /// Larger than any payload the relay can forward (3.5 KB APNs limit).
    static let maxSealedCharacters = 4096
    static let encapsulatedKeyLength = 32
    static let tagLength = 16

    public static func openPlaintext(_ sealed: String,
                                     privateKey: Curve25519.KeyAgreement.PrivateKey) throws -> Data {
        guard sealed.count <= maxSealedCharacters, let blob = decodeBase64URL(sealed),
              blob.count > encapsulatedKeyLength + tagLength else { throw SealedPushPayloadError.malformed }
        let encapsulated = blob.prefix(encapsulatedKeyLength)
        let ciphertext = blob.dropFirst(encapsulatedKeyLength)
        do {
            var recipient = try HPKE.Recipient(
                privateKey: privateKey, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                info: info, encapsulatedKey: Data(encapsulated))
            return try recipient.open(Data(ciphertext))
        } catch {
            throw SealedPushPayloadError.cannotOpen
        }
    }

    public static func open(_ sealed: String,
                            privateKey: Curve25519.KeyAgreement.PrivateKey) throws -> PushPayload {
        let plaintext = try openPlaintext(sealed, privateKey: privateKey)
        let payload: PushPayload
        do {
            payload = try JSONDecoder().decode(PushPayload.self, from: plaintext)
        } catch {
            throw SealedPushPayloadError.malformed
        }
        guard payload.version == 1 else { throw SealedPushPayloadError.unsupportedVersion }
        return payload
    }

    /// The sealed blob of an APNs `userInfo` (`{"hf": {"v": 1, "ct": ...}}`).
    public static func ciphertext(in userInfo: [AnyHashable: Any]) -> String? {
        guard let hf = userInfo["hf"] as? [String: Any],
              (hf["v"] as? NSNumber)?.intValue == 1,
              let ct = hf["ct"] as? String, !ct.isEmpty else { return nil }
        return ct
    }

    static func decodeBase64URL(_ text: String) -> Data? {
        guard text.utf8.allSatisfy({ byte in
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"):
                return true
            default:
                return false
            }
        }) else { return nil }
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: base64)
    }

    static func encodeBase64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// The install's push key: one X25519 key pair, created by the app and kept in
/// `FleetSharedKeychain` (`AfterFirstUnlockThisDeviceOnly`, the shared group
/// when this build has it), so a Notification Service Extension can open
/// payloads while the phone is locked. The private key never leaves the
/// Keychain; gateways receive only the public key.
public struct FleetPushKey: Sendable {
    private let keychain: FleetSharedKeychain

    public init(keychain: FleetSharedKeychain) {
        self.keychain = keychain
    }

    /// The stored key, or nil when none exists yet (extensions never create one).
    public func existingPrivateKey() throws -> Curve25519.KeyAgreement.PrivateKey? {
        guard let raw = try keychain.load(item: .pushPrivateKey) else { return nil }
        do {
            return try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
        } catch {
            throw FleetSharedKeychainError.malformedData
        }
    }

    /// The stored key, created on first use (app only).
    public func privateKey() throws -> Curve25519.KeyAgreement.PrivateKey {
        if let existing = try? existingPrivateKey() { return existing }
        let created = Curve25519.KeyAgreement.PrivateKey()
        try keychain.save(created.rawRepresentation, item: .pushPrivateKey)
        return created
    }

    /// The public key as gateways expect it: raw 32 bytes, base64url, no padding.
    public static func publicKeyString(_ key: Curve25519.KeyAgreement.PrivateKey) -> String {
        SealedPushPayload.encodeBase64URL(key.publicKey.rawRepresentation)
    }

    /// Open an APNs `userInfo` with the stored key. Nil when there is no
    /// sealed payload, no key, or it does not open.
    public func open(userInfo: [AnyHashable: Any]) -> PushPayload? {
        guard let sealed = SealedPushPayload.ciphertext(in: userInfo),
              let key = try? existingPrivateKey() else { return nil }
        return try? SealedPushPayload.open(sealed, privateKey: key)
    }
}
