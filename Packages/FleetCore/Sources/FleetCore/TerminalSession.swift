import Foundation
import CryptoKit

// MARK: - Terminal (SSH) seam
//
// Fleet can open an SSH terminal on the machine a gateway runs on. The
// pieces here are transport-free: the host settings and their validation,
// the host-key trust decision, the OpenSSH line for the device key, and the
// protocols the composition root wires to the real SSH client
// (FleetNetworking) and the Keychain stores (FleetSecurity). FleetUI only
// ever sees these protocols.
//
// Nothing in this file logs host names, user names, keys or terminal bytes.

/// Where to open a terminal: host, port and login name. Not a secret; kept
/// per gateway in app preferences so the sheet opens pre-filled.
public struct TerminalHostSettings: Codable, Hashable, Sendable {
    public var host: String
    public var port: Int
    public var username: String

    public init(host: String, port: Int = TerminalHostRules.defaultPort, username: String) {
        self.host = host
        self.port = port
        self.username = username
    }

    /// The identity the host key is remembered under: `host:port`, with the
    /// host lowercased so `Mini.local` and `mini.local` share one entry.
    public var hostKeyIdentity: String {
        "\(host.lowercased()):\(port)"
    }
}

public enum TerminalHostError: Error, Equatable, Sendable {
    case missingHost
    case invalidHost
    case invalidPort
    case missingUsername
    case invalidUsername
}

public enum TerminalHostRules {
    public static let defaultPort = 22
    public static let terminalType = "xterm-256color"
    /// Seconds to wait for the TCP connection and SSH handshake.
    public static let connectTimeoutSeconds: Int64 = 15

    /// The host a new terminal suggests for a gateway: the gateway
    /// endpoint's own host, since the gateway usually runs on the machine
    /// the user wants a shell on.
    public static func suggestedHost(for endpoint: URL?) -> String {
        guard let host = endpoint?.host(percentEncoded: false) else { return "" }
        return host
    }

    /// Trim and validate what the user typed. Rejects anything that is not
    /// a bare host name or address (no scheme, path, user-info or spaces),
    /// a port outside 1...65535, and user names with shell or path
    /// characters.
    public static func validated(host: String, port: Int, username: String) throws -> TerminalHostSettings {
        var trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { throw TerminalHostError.missingHost }
        if trimmedHost.hasPrefix("["), trimmedHost.hasSuffix("]") {
            trimmedHost = String(trimmedHost.dropFirst().dropLast())
        }
        guard isValidHost(trimmedHost) else { throw TerminalHostError.invalidHost }
        guard (1...65_535).contains(port) else { throw TerminalHostError.invalidPort }
        guard !trimmedUser.isEmpty else { throw TerminalHostError.missingUsername }
        guard isValidUsername(trimmedUser) else { throw TerminalHostError.invalidUsername }
        return TerminalHostSettings(host: trimmedHost, port: port, username: trimmedUser)
    }

    static func isValidHost(_ host: String) -> Bool {
        guard host.count <= 253 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-:")
        guard host.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        guard !host.hasPrefix("-"), !host.hasPrefix("."), !host.hasSuffix("-") else { return false }
        // A colon is only valid in an IPv6 literal, which needs at least two.
        if host.contains(":") {
            return host.filter { $0 == ":" }.count >= 2
        }
        return true
    }

    static func isValidUsername(_ name: String) -> Bool {
        guard name.count <= 64, !name.hasPrefix("-") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        return name.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    /// Clamp a terminal size to something every SSH server accepts.
    public static func clampedSize(columns: Int, rows: Int) -> (columns: Int, rows: Int) {
        (min(max(columns, 20), 500), min(max(rows, 5), 300))
    }
}

// MARK: - Host keys

/// What to do with the key a server presented.
public enum TerminalHostKeyTrust: Equatable, Sendable {
    /// No key is remembered for this host yet: ask the user once.
    case firstUse
    /// The remembered key matches: connect.
    case trusted
    /// The server presented a different key than the remembered one:
    /// refuse, and warn. Never replaced silently.
    case changed(remembered: String)
}

public enum TerminalHostKeyRules {
    /// The OpenSSH-style fingerprint (`SHA256:` + unpadded base64 of the
    /// SHA-256 of the key blob) for a public key in OpenSSH form
    /// (`ssh-ed25519 AAAA…`). Nil when the line is not a valid key.
    public static func fingerprint(openSSHPublicKey line: String) -> String? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])), !blob.isEmpty else {
            return nil
        }
        return fingerprint(keyBlob: blob)
    }

    public static func fingerprint(keyBlob: Data) -> String {
        let digest = Data(SHA256.hash(data: keyBlob))
        var encoded = digest.base64EncodedString()
        while encoded.hasSuffix("=") { encoded.removeLast() }
        return "SHA256:" + encoded
    }

    public static func decide(presented: String, remembered: String?) -> TerminalHostKeyTrust {
        guard let remembered else { return .firstUse }
        return remembered == presented ? .trusted : .changed(remembered: remembered)
    }
}

// MARK: - Device key

public enum TerminalDeviceKey {
    public static let keyType = "ssh-ed25519"
    public static let comment = "hermes-fleet"

    /// The `authorized_keys` line for a raw 32-byte Ed25519 public key:
    /// `ssh-ed25519 <base64 blob> hermes-fleet`. Nil for a key of the wrong
    /// length.
    public static func authorizedKeysLine(ed25519PublicKey raw: Data, comment: String = comment) -> String? {
        guard raw.count == 32 else { return nil }
        var blob = Data()
        appendSSHString(Data(keyType.utf8), to: &blob)
        appendSSHString(raw, to: &blob)
        let line = keyType + " " + blob.base64EncodedString()
        return comment.isEmpty ? line : line + " " + comment
    }

    /// The fingerprint of the device key, as `ssh-keygen -lf` prints it.
    public static func fingerprint(ed25519PublicKey raw: Data) -> String? {
        guard let line = authorizedKeysLine(ed25519PublicKey: raw, comment: "") else { return nil }
        return TerminalHostKeyRules.fingerprint(openSSHPublicKey: line)
    }

    private static func appendSSHString(_ bytes: Data, to data: inout Data) {
        let length = UInt32(bytes.count).bigEndian
        withUnsafeBytes(of: length) { data.append(contentsOf: $0) }
        data.append(bytes)
    }
}

// MARK: - Seams

/// The device's own SSH identity. The private key never leaves the store
/// except to sign the SSH login, and is never shown, exported or logged.
public protocol TerminalIdentityStoring: Sendable {
    /// The raw 32-byte Ed25519 private key, created on first use.
    func loadOrCreatePrivateKey() throws -> Data
    /// The raw 32-byte public key, or nil when no key exists yet.
    func publicKey() throws -> Data?
    /// Remove the key (a new one is made next time).
    func deleteKey() throws
}

/// Host keys the user has accepted, by `TerminalHostSettings.hostKeyIdentity`.
public protocol TerminalKnownHostStoring: Sendable {
    func fingerprint(for hostIdentity: String) throws -> String?
    func remember(_ fingerprint: String, for hostIdentity: String) throws
    func forget(_ hostIdentity: String) throws
}

public enum TerminalConnectionError: Error, Equatable, Sendable {
    /// The user did not accept the server's host key.
    case hostKeyRejected
    /// The server's key differs from the remembered one.
    case hostKeyChanged
    /// The server refused the device key.
    case authenticationFailed
    /// No connection could be made (DNS, refused, unreachable).
    case unreachable
    case timedOut
    /// The server refused the shell or terminal request.
    case shellRefused
    /// The device key could not be read or created.
    case identityUnavailable
}

public enum TerminalSessionEvent: Sendable, Equatable {
    case output(Data)
    /// The shell ended. `exitStatus` is nil when the server did not say.
    case closed(exitStatus: Int?)
}

/// What a connection needs besides the device key.
public struct TerminalConnectRequest: Sendable, Equatable {
    public var settings: TerminalHostSettings
    public var columns: Int
    public var rows: Int

    public init(settings: TerminalHostSettings, columns: Int, rows: Int) {
        let size = TerminalHostRules.clampedSize(columns: columns, rows: rows)
        self.settings = settings
        self.columns = size.columns
        self.rows = size.rows
    }
}

/// One live shell.
public protocol TerminalSession: AnyObject, Sendable {
    var events: AsyncStream<TerminalSessionEvent> { get }
    func send(_ bytes: Data)
    func resize(columns: Int, rows: Int)
    func close()
}

/// Opens shells. `checkHostKey` is asked about the server's key fingerprint
/// before the login is sent, and the connection only goes on when it
/// returns true.
public protocol TerminalConnecting: Sendable {
    func connect(
        _ request: TerminalConnectRequest,
        privateKey: Data,
        checkHostKey: @escaping @Sendable (String) async -> Bool
    ) async throws -> any TerminalSession
}
