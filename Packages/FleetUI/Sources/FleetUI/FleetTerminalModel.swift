import Foundation
import Observation
import FleetCore

/// What the terminal needs, wired by the composition root. Nil on
/// `AppEnvironment` means the Terminal row does not show.
public struct FleetTerminalServices {
    public let connector: any TerminalConnecting
    public let identity: any TerminalIdentityStoring
    public let knownHosts: any TerminalKnownHostStoring
    public let hostSettings: TerminalHostSettingsStore

    public init(
        connector: any TerminalConnecting,
        identity: any TerminalIdentityStoring,
        knownHosts: any TerminalKnownHostStoring,
        hostSettings: TerminalHostSettingsStore
    ) {
        self.connector = connector
        self.identity = identity
        self.knownHosts = knownHosts
        self.hostSettings = hostSettings
    }
}

/// The last host, port and user name used for each gateway's terminal.
/// App-private preferences; no secrets (the key lives in the Keychain).
@MainActor
public final class TerminalHostSettingsStore {
    /// UserDefaults key for the saved terminal hosts — not a secret.
    public static let storageKey = "fleet.terminal.hosts.v1" // gitleaks:allow
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func settings(for gatewayID: GatewayID) -> TerminalHostSettings? {
        load()[gatewayID.rawValue]
    }

    public func save(_ settings: TerminalHostSettings, for gatewayID: GatewayID) {
        var all = load()
        all[gatewayID.rawValue] = settings
        store(all)
    }

    public func remove(for gatewayID: GatewayID) {
        var all = load()
        guard all.removeValue(forKey: gatewayID.rawValue) != nil else { return }
        store(all)
    }

    private func load() -> [String: TerminalHostSettings] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([String: TerminalHostSettings].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func store(_ all: [String: TerminalHostSettings]) {
        if all.isEmpty {
            defaults.removeObject(forKey: Self.storageKey)
        } else if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

/// One terminal screen: the host form, the host-key question, the live
/// shell and how it ended. Terminal bytes pass straight through to the
/// screen and are never stored or logged.
@MainActor
@Observable
final class FleetTerminalModel {
    enum Phase: Equatable {
        case setup
        case connecting
        /// The server's key is new: ask before trusting it.
        case confirmingHostKey(fingerprint: String)
        case connected
        case ended(String)
    }

    var phase: Phase = .setup
    var host: String
    var port: String
    var username: String
    private(set) var formError: String?
    private(set) var deviceKeyLine: String?
    private(set) var deviceKeyFingerprint: String?
    /// True when the last attempt stopped because the host key changed.
    private(set) var hostKeyChanged = false

    private let services: FleetTerminalServices
    private let gatewayID: GatewayID
    @ObservationIgnored private var session: (any TerminalSession)?
    @ObservationIgnored private var pump: Task<Void, Never>?
    @ObservationIgnored private var hostKeyAnswer: CheckedContinuation<Bool, Never>?
    @ObservationIgnored private var sink: ((Data) -> Void)?
    @ObservationIgnored private var pending: [Data] = []
    @ObservationIgnored private var columns = 80
    @ObservationIgnored private var rows = 24

    init(services: FleetTerminalServices, gatewayID: GatewayID, suggestedHost: String) {
        self.services = services
        self.gatewayID = gatewayID
        if let saved = services.hostSettings.settings(for: gatewayID) {
            host = saved.host
            port = String(saved.port)
            username = saved.username
        } else {
            host = suggestedHost
            port = String(TerminalHostRules.defaultPort)
            username = ""
        }
    }

    var isLive: Bool {
        switch phase {
        case .connecting, .confirmingHostKey, .connected: true
        case .setup, .ended: false
        }
    }

    /// Show the device key (creating it on first use) so it can be added to
    /// the host's `authorized_keys`.
    func loadDeviceKey() {
        do {
            _ = try services.identity.loadOrCreatePrivateKey()
            guard let raw = try services.identity.publicKey() else { return }
            deviceKeyLine = TerminalDeviceKey.authorizedKeysLine(ed25519PublicKey: raw)
            deviceKeyFingerprint = TerminalDeviceKey.fingerprint(ed25519PublicKey: raw)
        } catch {
            deviceKeyLine = nil
            deviceKeyFingerprint = nil
            formError = Self.message(for: .identityUnavailable, hostKeyChanged: false)
        }
    }

    func connect() async {
        guard !isLive else { return }
        formError = nil
        hostKeyChanged = false
        let settings: TerminalHostSettings
        do {
            settings = try TerminalHostRules.validated(host: host, port: Int(port) ?? -1, username: username)
        } catch {
            formError = Self.message(for: error as? TerminalHostError ?? .invalidHost)
            return
        }
        services.hostSettings.save(settings, for: gatewayID)
        let key: Data
        do {
            key = try services.identity.loadOrCreatePrivateKey()
        } catch {
            phase = .ended(Self.message(for: .identityUnavailable, hostKeyChanged: false))
            return
        }

        phase = .connecting
        let identity = settings.hostKeyIdentity
        do {
            let live = try await services.connector.connect(
                TerminalConnectRequest(settings: settings, columns: columns, rows: rows),
                privateKey: key,
                checkHostKey: { [weak self] fingerprint in
                    await self?.decideHostKey(fingerprint, identity: identity) ?? false
                }
            )
            guard phase == .connecting else {
                // The screen was closed while connecting.
                live.close()
                return
            }
            session = live
            phase = .connected
            pump = Task { [weak self] in
                for await event in live.events {
                    self?.handle(event)
                }
            }
        } catch {
            guard phase != .setup else { return }
            let reason = error as? TerminalConnectionError ?? .unreachable
            phase = .ended(Self.message(for: reason, hostKeyChanged: hostKeyChanged))
        }
    }

    func answerHostKey(trust: Bool) {
        let answer = hostKeyAnswer
        hostKeyAnswer = nil
        answer?.resume(returning: trust)
    }

    /// Forget the remembered key for the current host so the next connect
    /// asks again. Only offered after a changed-key stop.
    func forgetHostKey() {
        guard let settings = try? TerminalHostRules.validated(host: host, port: Int(port) ?? -1, username: username) else {
            return
        }
        try? services.knownHosts.forget(settings.hostKeyIdentity)
        hostKeyChanged = false
        phase = .setup
    }

    func attach(_ sink: @escaping (Data) -> Void) {
        self.sink = sink
        let queued = pending
        pending.removeAll()
        queued.forEach(sink)
    }

    func detach() {
        sink = nil
    }

    func send(_ bytes: Data) {
        session?.send(bytes)
    }

    func resize(columns: Int, rows: Int) {
        let size = TerminalHostRules.clampedSize(columns: columns, rows: rows)
        guard size.columns != self.columns || size.rows != self.rows else { return }
        self.columns = size.columns
        self.rows = size.rows
        session?.resize(columns: size.columns, rows: size.rows)
    }

    /// Close the shell and go back to the form.
    func disconnect() {
        answerHostKey(trust: false)
        pump?.cancel()
        pump = nil
        session?.close()
        session = nil
        pending.removeAll()
        phase = .setup
    }

    func returnToSetup() {
        guard !isLive else { return }
        phase = .setup
    }

    private func handle(_ event: TerminalSessionEvent) {
        switch event {
        case .output(let bytes):
            if let sink { sink(bytes) } else { pending.append(bytes) }
        case .closed(let status):
            session = nil
            pump = nil
            if phase == .connected {
                phase = .ended(Self.endedMessage(exitStatus: status))
            }
        }
    }

    private func decideHostKey(_ fingerprint: String, identity: String) async -> Bool {
        let remembered = try? services.knownHosts.fingerprint(for: identity)
        switch TerminalHostKeyRules.decide(presented: fingerprint, remembered: remembered) {
        case .trusted:
            return true
        case .changed:
            hostKeyChanged = true
            return false
        case .firstUse:
            guard phase == .connecting else { return false }
            phase = .confirmingHostKey(fingerprint: fingerprint)
            let trusted = await withCheckedContinuation { continuation in
                hostKeyAnswer = continuation
            }
            guard case .confirmingHostKey = phase else { return false }
            if trusted {
                try? services.knownHosts.remember(fingerprint, for: identity)
                phase = .connecting
            }
            return trusted
        }
    }

    // MARK: Copy

    static func message(for error: TerminalHostError) -> String {
        switch error {
        case .missingHost: "Enter the host name or address of the machine."
        case .invalidHost: "Enter just a host name or address, without ssh:// or a user name."
        case .invalidPort: "The port must be a number from 1 to 65535."
        case .missingUsername: "Enter the user name to sign in as."
        case .invalidUsername: "The user name can only use letters, numbers, dots, dashes and underscores."
        }
    }

    static func message(for error: TerminalConnectionError, hostKeyChanged: Bool) -> String {
        switch error {
        case .hostKeyRejected where hostKeyChanged, .hostKeyChanged:
            "This server's key is different from the one you trusted before, so Fleet didn't connect. If you rebuilt or replaced the server, forget the saved key and connect again."
        case .hostKeyRejected:
            "You didn't trust the server's key, so Fleet didn't connect."
        case .authenticationFailed:
            "The server didn't accept this iPhone's key. Add the key shown here to ~/.ssh/authorized_keys for that user, then connect again."
        case .unreachable:
            "Fleet couldn't reach that host. Check the name and port, and that SSH is turned on."
        case .timedOut:
            "The host didn't answer in time."
        case .shellRefused:
            "The server didn't open a shell for this user."
        case .identityUnavailable:
            "Fleet couldn't read this iPhone's SSH key."
        }
    }

    static func endedMessage(exitStatus: Int?) -> String {
        guard let exitStatus else { return "The session ended." }
        return exitStatus == 0 ? "The session ended." : "The session ended with exit status \(exitStatus)."
    }
}
