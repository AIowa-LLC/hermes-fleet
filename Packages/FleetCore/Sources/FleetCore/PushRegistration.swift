import Foundation

// Real push notifications: the app side of registration.
//
// Delivery path (see integrations/hermes-push-relay and
// integrations/hermes-liveops): gateway plugin -> relay -> APNs -> phone.
// For every paired gateway the app
//   1. picks a fresh random `relay_key_id` (one per gateway, never shared),
//   2. registers its APNs device token with the relay and receives a
//      `relay_device_id` and a send capability,
//   3. hands the relay URL, `relay_device_id`, capability, its push public key
//      and the key id to that gateway's Fleet Live Reporting plugin.
// The plugin then seals each notification to the phone's key and sends it
// through the relay. FleetCore owns the vocabulary, the seams and the
// registration rules (`PushRegistrar`); FleetNetworking implements the two
// HTTP seams and FleetSecurity keeps the records in the Keychain.

/// The APNs environment a registration targets. Debug and development-signed
/// builds talk to the sandbox; TestFlight and App Store builds to production.
public enum PushEnvironment: String, Sendable, Codable, Equatable {
    case sandbox
    case production
}

/// What the relay returned for a registration.
public struct PushRelayRegistration: Sendable, Equatable {
    public let relayDeviceID: String
    public let expiresAt: Date
    /// Present only when the relay issued a new capability (HTTP 201).
    public let sendCapability: String?

    public init(relayDeviceID: String, expiresAt: Date, sendCapability: String?) {
        self.relayDeviceID = relayDeviceID
        self.expiresAt = expiresAt
        self.sendCapability = sendCapability
    }
}

/// Relay failures. None carry request data or secrets.
public enum PushRelayError: Error, Sendable, Equatable {
    /// The relay URL is not an acceptable https origin.
    case invalidRelayURL
    /// The relay refused the capability it was shown.
    case unauthorized
    /// The relay asked the client to slow down.
    case rateLimited
    /// The relay rejected the request (status code only).
    case rejected(status: Int)
    /// The relay answered with something that is not its contract.
    case malformedResponse
    /// The relay could not be reached.
    case unreachable
}

/// The relay's registration API (`POST /v1/register`, `DELETE /v1/register/{id}`).
public protocol PushRelayRegistering: Sendable {
    /// Register or refresh. Passing the current `capability` refreshes the TTL
    /// without issuing a new one; passing nil issues (or rotates) a capability.
    func register(
        relayURL: URL,
        deviceToken: String,
        environment: PushEnvironment,
        bundleID: String,
        relayKeyID: String,
        capability: String?
    ) async throws -> PushRelayRegistration

    /// Delete a registration. Idempotent.
    func unregister(relayURL: URL, relayDeviceID: String, capability: String) async throws
}

/// The registration a gateway's Fleet Live Reporting plugin stores.
public struct PushGatewayRegistrationRequest: Sendable, Equatable {
    public let relayURL: URL
    public let relayDeviceID: String
    public let sendCapability: String
    /// The phone's push public key, raw X25519, base64url without padding.
    public let devicePublicKey: String
    /// The relay key id this gateway's relay registration uses.
    public let keyID: String
    /// A short device label shown in the plugin's registration list.
    public let label: String

    public init(relayURL: URL, relayDeviceID: String, sendCapability: String,
                devicePublicKey: String, keyID: String, label: String) {
        self.relayURL = relayURL
        self.relayDeviceID = relayDeviceID
        self.sendCapability = sendCapability
        self.devicePublicKey = devicePublicKey
        self.keyID = keyID
        self.label = label
    }
}

/// Gateway plugin failures. None carry request data or secrets.
public enum PushGatewayRegistrationError: Error, Sendable, Equatable {
    /// The gateway has no Fleet Live Reporting plugin with push support.
    case pluginMissing
    /// The gateway refused the app's dashboard credential.
    case authFailed
    /// The plugin's push sender cannot run there (no HPKE support).
    case pushUnavailable
    /// The plugin already holds the maximum number of devices.
    case tooManyDevices
    /// The key id belongs to another registration on that gateway.
    case keyIDInUse
    /// Any other refusal (status code only).
    case rejected(status: Int)
    /// The gateway could not be reached, or answered off contract.
    case unreachable
}

/// One gateway plugin's push registration API.
public protocol PushGatewayRegistering: Sendable {
    /// Store the registration. Returns the plugin's local registration id.
    func register(_ request: PushGatewayRegistrationRequest) async throws -> String
    /// Remove a registration (the plugin also tells the relay). A registration
    /// that is already gone counts as removed.
    func unregister(registrationID: String) async throws
}

/// What the app keeps per gateway, in the Keychain.
public struct PushGatewayRecord: Codable, Sendable, Equatable {
    public var relayURL: URL
    public var relayKeyID: String
    public var relayDeviceID: String
    public var sendCapability: String
    public var deviceToken: String
    public var environment: PushEnvironment
    public var expiresAt: Date
    /// The plugin's local id once the gateway accepted the registration.
    public var gatewayRegistrationID: String?

    public init(relayURL: URL, relayKeyID: String, relayDeviceID: String, sendCapability: String,
                deviceToken: String, environment: PushEnvironment, expiresAt: Date,
                gatewayRegistrationID: String?) {
        self.relayURL = relayURL
        self.relayKeyID = relayKeyID
        self.relayDeviceID = relayDeviceID
        self.sendCapability = sendCapability
        self.deviceToken = deviceToken
        self.environment = environment
        self.expiresAt = expiresAt
        self.gatewayRegistrationID = gatewayRegistrationID
    }
}

/// Persistence for the per-gateway records, keyed by gateway id.
public protocol PushRegistrationStoring: Sendable {
    func loadRecords() async throws -> [GatewayID: PushGatewayRecord]
    func saveRecords(_ records: [GatewayID: PushGatewayRecord]) async throws
}

/// Process-local store for tests and the scripted simulator.
public actor InMemoryPushRegistrationStore: PushRegistrationStoring {
    private var records: [GatewayID: PushGatewayRecord]

    public init(records: [GatewayID: PushGatewayRecord] = [:]) {
        self.records = records
    }

    public func loadRecords() async throws -> [GatewayID: PushGatewayRecord] { records }

    public func saveRecords(_ records: [GatewayID: PushGatewayRecord]) async throws {
        self.records = records
    }
}

/// Everything a registration needs that is the same for every gateway.
public struct PushDeviceContext: Sendable, Equatable {
    public let relayURL: URL
    /// The APNs device token, lowercase hex.
    public let deviceToken: String
    public let environment: PushEnvironment
    public let bundleID: String
    /// The push public key, raw X25519, base64url without padding.
    public let devicePublicKey: String
    public let label: String

    public init(relayURL: URL, deviceToken: String, environment: PushEnvironment,
                bundleID: String, devicePublicKey: String, label: String) {
        self.relayURL = relayURL
        self.deviceToken = deviceToken
        self.environment = environment
        self.bundleID = bundleID
        self.devicePublicKey = devicePublicKey
        self.label = label
    }
}

/// One gateway the registrar should register with.
public struct PushGatewayTarget: Sendable {
    public let id: GatewayID
    public let client: any PushGatewayRegistering

    public init(id: GatewayID, client: any PushGatewayRegistering) {
        self.id = id
        self.client = client
    }
}

/// Where push stands for one gateway, as Settings shows it.
public enum PushGatewayStatus: Sendable, Equatable {
    /// Notifications from this gateway reach the phone.
    case registered
    /// The gateway needs Fleet Live Reporting (with push) installed.
    case pluginMissing
    /// Push is off, or cannot run, on that computer.
    case pushUnavailable
    /// The gateway refused the app's sign-in.
    case authFailed
    /// The gateway already has the most devices it allows.
    case tooManyDevices
    /// The relay refused or could not be reached.
    case relayFailed
    /// The gateway could not be reached; tried again later.
    case unreachable
}

/// The registration rules, independent of UIKit and HTTP.
///
/// - One random relay key id per gateway; a new device token, relay URL or
///   environment starts a fresh registration (the old one is removed first,
///   best effort), because the relay identity includes all of them and the
///   plugin refuses a key id that moved to another relay device.
/// - An existing registration is refreshed at the relay once half its
///   lifetime has passed, presenting the stored capability. If the relay
///   rotates the capability, the gateway gets the new one.
/// - Records persist only after the relay accepted the registration, so a
///   gateway that is offline is retried on the next sync.
public actor PushRegistrar {
    /// The relay's registration lifetime is not part of its response; refresh
    /// once fewer than this many seconds remain.
    public static let refreshWindow: TimeInterval = 15 * 24 * 60 * 60

    private let relay: any PushRelayRegistering
    private let store: any PushRegistrationStoring
    private let makeKeyID: @Sendable () -> String?
    private let now: @Sendable () -> Date

    public init(
        relay: any PushRelayRegistering,
        store: any PushRegistrationStoring,
        makeKeyID: @escaping @Sendable () -> String?,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.relay = relay
        self.store = store
        self.makeKeyID = makeKeyID
        self.now = now
    }

    /// Register with every target and remove registrations for gateways that
    /// are no longer targets. Returns each target's status.
    public func sync(device: PushDeviceContext, targets: [PushGatewayTarget],
                     removed: [GatewayID: any PushGatewayRegistering] = [:]) async -> [GatewayID: PushGatewayStatus] {
        var records = (try? await store.loadRecords()) ?? [:]
        var statuses: [GatewayID: PushGatewayStatus] = [:]
        for target in targets {
            let (record, status) = await ensure(device: device, target: target, existing: records[target.id])
            records[target.id] = record
            statuses[target.id] = status
        }
        let targetIDs = Set(targets.map(\.id))
        for id in records.keys where !targetIDs.contains(id) {
            if let record = records[id] {
                await remove(record, client: removed[id])
            }
            records[id] = nil
        }
        try? await store.saveRecords(records)
        return statuses
    }

    /// Remove every registration (push turned off). Each gateway client, when
    /// known, removes its plugin registration; the relay registration is
    /// always deleted too.
    public func removeAll(clients: [GatewayID: any PushGatewayRegistering]) async {
        let records = (try? await store.loadRecords()) ?? [:]
        for (id, record) in records {
            await remove(record, client: clients[id])
        }
        try? await store.saveRecords([:])
    }

    /// The gateways that currently hold a registration.
    public func registeredGateways() async -> Set<GatewayID> {
        let records = (try? await store.loadRecords()) ?? [:]
        return Set(records.compactMap { $0.value.gatewayRegistrationID == nil ? nil : $0.key })
    }

    // MARK: Rules

    private func ensure(device: PushDeviceContext, target: PushGatewayTarget,
                        existing: PushGatewayRecord?) async -> (PushGatewayRecord?, PushGatewayStatus) {
        var record: PushGatewayRecord
        if let existing, existing.relayURL == device.relayURL,
           existing.deviceToken == device.deviceToken, existing.environment == device.environment {
            record = existing
            if existing.expiresAt.timeIntervalSince(now()) < Self.refreshWindow {
                do {
                    let refreshed = try await relay.register(
                        relayURL: device.relayURL, deviceToken: device.deviceToken,
                        environment: device.environment, bundleID: device.bundleID,
                        relayKeyID: existing.relayKeyID, capability: existing.sendCapability)
                    record.expiresAt = refreshed.expiresAt
                    if refreshed.relayDeviceID != existing.relayDeviceID || refreshed.sendCapability != nil {
                        // A rotated capability (or a new relay device) must
                        // reach the gateway before it can send again.
                        record.relayDeviceID = refreshed.relayDeviceID
                        if let capability = refreshed.sendCapability { record.sendCapability = capability }
                        record.gatewayRegistrationID = nil
                    }
                } catch PushRelayError.unreachable {
                    return (existing, existing.gatewayRegistrationID == nil ? .relayFailed : .registered)
                } catch {
                    // The relay no longer accepts this registration: start over.
                    return await fresh(device: device, target: target, previous: existing)
                }
            }
        } else {
            return await fresh(device: device, target: target, previous: existing)
        }
        if record.gatewayRegistrationID != nil {
            return (record, .registered)
        }
        return await registerWithGateway(device: device, target: target, record: record)
    }

    private func fresh(device: PushDeviceContext, target: PushGatewayTarget,
                       previous: PushGatewayRecord?) async -> (PushGatewayRecord?, PushGatewayStatus) {
        if let previous {
            await remove(previous, client: target.client)
        }
        guard let keyID = makeKeyID() else { return (nil, .relayFailed) }
        let registration: PushRelayRegistration
        do {
            registration = try await relay.register(
                relayURL: device.relayURL, deviceToken: device.deviceToken,
                environment: device.environment, bundleID: device.bundleID,
                relayKeyID: keyID, capability: nil)
        } catch {
            return (nil, .relayFailed)
        }
        guard let capability = registration.sendCapability else { return (nil, .relayFailed) }
        let record = PushGatewayRecord(
            relayURL: device.relayURL, relayKeyID: keyID, relayDeviceID: registration.relayDeviceID,
            sendCapability: capability, deviceToken: device.deviceToken,
            environment: device.environment, expiresAt: registration.expiresAt,
            gatewayRegistrationID: nil)
        return await registerWithGateway(device: device, target: target, record: record)
    }

    private func registerWithGateway(device: PushDeviceContext, target: PushGatewayTarget,
                                     record: PushGatewayRecord) async -> (PushGatewayRecord?, PushGatewayStatus) {
        var record = record
        do {
            record.gatewayRegistrationID = try await target.client.register(PushGatewayRegistrationRequest(
                relayURL: record.relayURL, relayDeviceID: record.relayDeviceID,
                sendCapability: record.sendCapability, devicePublicKey: device.devicePublicKey,
                keyID: record.relayKeyID, label: device.label))
            return (record, .registered)
        } catch let error as PushGatewayRegistrationError {
            switch error {
            case .pluginMissing: return (record, .pluginMissing)
            case .pushUnavailable: return (record, .pushUnavailable)
            case .authFailed: return (record, .authFailed)
            case .tooManyDevices: return (record, .tooManyDevices)
            case .unreachable, .rejected: return (record, .unreachable)
            case .keyIDInUse:
                // Should not happen with random ids; start over with a new one.
                try? await relay.unregister(relayURL: record.relayURL, relayDeviceID: record.relayDeviceID,
                                            capability: record.sendCapability)
                return (nil, .unreachable)
            }
        } catch {
            return (record, .unreachable)
        }
    }

    private func remove(_ record: PushGatewayRecord, client: (any PushGatewayRegistering)?) async {
        if let id = record.gatewayRegistrationID, let client {
            try? await client.unregister(registrationID: id)
        }
        try? await relay.unregister(relayURL: record.relayURL, relayDeviceID: record.relayDeviceID,
                                    capability: record.sendCapability)
    }
}

/// Builds the relay URL the app uses: https only, a host, no credentials,
/// query or fragment. Returns nil for anything else.
public enum PushRelayURL {
    public static func parse(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, var components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        components.scheme = "https"
        components.host = host.lowercased()
        while components.path.hasSuffix("/") { components.path.removeLast() }
        return components.url
    }
}
