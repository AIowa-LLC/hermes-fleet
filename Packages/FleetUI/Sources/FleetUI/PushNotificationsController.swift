import Foundation
import Observation
import UIKit
import FleetCore
import FleetSecurity

/// Builds the push registration client for one gateway, or nil when the
/// gateway cannot take one (no endpoint yet). The composition root wires it to
/// the dashboard client with the same credentials Live Ops uses.
public typealias FleetPushGatewayFactory = @Sendable (_ gateway: FleetGateway) -> (any PushGatewayRegistering)?

/// Push notifications from Hermes gateways, through a push relay.
///
/// Off until the user turns it on in Settings. When on, and the app has a
/// device token and a relay URL, every gateway is told where to send its
/// sealed notifications (`PushRegistrar` holds the rules). The gateway only
/// ever holds the relay's send capability and this install's public key; the
/// private key stays in the keychain.
///
/// Notification permission is shared with the in-app approval notifications:
/// turning push on asks once, from this explicit user action, never at launch.
@MainActor
@Observable
public final class PushNotificationsController {
    /// What Settings shows above the per-gateway rows.
    public enum Phase: Equatable, Sendable {
        case off
        /// Waiting for iOS to hand over a device token.
        case waitingForToken
        /// Notifications are off for the app in iOS Settings.
        case permissionDenied
        /// iOS refused a device token (push not enabled for this build).
        case tokenFailed
        /// No relay URL is set in this build or in Settings.
        case needsRelay
        case registering
        case ready
    }

    public static let enabledKey = "fleet.push.enabled"
    public static let relayOverrideKey = "fleet.push.relayURL"
    static let publicKeyKey = "fleet.push.publicKey"

    /// The app's current controller, for the app delegate's token callbacks.
    public private(set) static weak var current: PushNotificationsController?
    /// A token that arrived before a controller existed.
    private static var pendingToken: Data?

    public private(set) var isEnabled: Bool
    public private(set) var phase: Phase = .off
    public private(set) var statuses: [GatewayID: PushGatewayStatus] = [:]
    /// The relay URL typed in Settings ("" means the build's default).
    public private(set) var relayOverrideText: String
    public let defaultRelayURL: URL?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let registrar: PushRegistrar
    @ObservationIgnored private let pushKey: FleetPushKey
    @ObservationIgnored private let gatewayFactory: FleetPushGatewayFactory
    @ObservationIgnored private let notifier: any FleetLocalNotifier
    @ObservationIgnored private let bundleID: String
    @ObservationIgnored private let environment: PushEnvironment
    @ObservationIgnored private let deviceLabel: String
    @ObservationIgnored private let showsDetails: @MainActor () -> Bool
    @ObservationIgnored private let publishDetails: @MainActor (Bool) -> Void
    @ObservationIgnored private let registerForRemote: @MainActor () -> Void
    @ObservationIgnored private let unregisterForRemote: @MainActor () -> Void
    @ObservationIgnored private var gateways: () -> [FleetGateway] = { [] }
    @ObservationIgnored private var deviceToken: Data?
    @ObservationIgnored private var syncTask: Task<Void, Never>?
    @ObservationIgnored private var syncAgain = false

    public init(
        defaults: UserDefaults = .standard,
        defaultRelayURL: URL?,
        registrar: PushRegistrar,
        pushKey: FleetPushKey,
        gatewayFactory: @escaping FleetPushGatewayFactory,
        notifier: any FleetLocalNotifier,
        bundleID: String,
        environment: PushEnvironment,
        deviceLabel: String,
        showsDetails: @escaping @MainActor () -> Bool = { false },
        publishDetails: @escaping @MainActor (Bool) -> Void = { _ in },
        registerForRemote: @escaping @MainActor () -> Void = { UIApplication.shared.registerForRemoteNotifications() },
        unregisterForRemote: @escaping @MainActor () -> Void = { UIApplication.shared.unregisterForRemoteNotifications() }
    ) {
        self.defaults = defaults
        self.defaultRelayURL = defaultRelayURL
        self.registrar = registrar
        self.pushKey = pushKey
        self.gatewayFactory = gatewayFactory
        self.notifier = notifier
        self.bundleID = bundleID
        self.environment = environment
        self.deviceLabel = Self.cleanLabel(deviceLabel)
        self.showsDetails = showsDetails
        self.publishDetails = publishDetails
        self.registerForRemote = registerForRemote
        self.unregisterForRemote = unregisterForRemote
        self.isEnabled = defaults.bool(forKey: Self.enabledKey)
        self.relayOverrideText = defaults.string(forKey: Self.relayOverrideKey) ?? ""
    }

    /// Become the delegate's controller, read gateways from `gateways`, and,
    /// when push is on, ask iOS for the token again (it can change).
    public func start(gateways: @escaping () -> [FleetGateway]) {
        Self.current = self
        self.gateways = gateways
        publishDetailsFlag()
        if let pending = Self.pendingToken {
            Self.pendingToken = nil
            deviceToken = pending
        }
        guard isEnabled else { phase = .off; return }
        Task { await resume() }
    }

    /// The relay URL in use: the Settings override when valid, else the build's.
    public var relayURL: URL? {
        let trimmed = relayOverrideText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return PushRelayURL.parse(trimmed) }
        return defaultRelayURL
    }

    /// Whether Settings shows push at all. A build with no relay built in
    /// hides it, so users never meet a switch that can't finish setting up;
    /// it stays for an install that already turned push on or saved a relay,
    /// so that install can still see and turn it off.
    public var isOffered: Bool {
        Self.isOffered(defaultRelayURL: defaultRelayURL, relayOverrideText: relayOverrideText, isEnabled: isEnabled)
    }

    nonisolated static func isOffered(defaultRelayURL: URL?, relayOverrideText: String, isEnabled: Bool) -> Bool {
        defaultRelayURL != nil
            || isEnabled
            || !relayOverrideText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// True when a typed override does not parse as an https URL.
    public var relayOverrideIsInvalid: Bool {
        let trimmed = relayOverrideText.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && PushRelayURL.parse(trimmed) == nil
    }

    // MARK: Settings actions

    /// Turn push on or off. On asks for notification permission when iOS has
    /// not asked yet; returns false when permission is off.
    @discardableResult
    public func setEnabled(_ enabled: Bool) async -> Bool {
        guard enabled else {
            isEnabled = false
            defaults.set(false, forKey: Self.enabledKey)
            phase = .off
            statuses = [:]
            syncTask?.cancel()
            unregisterForRemote()
            await registrar.removeAll(clients: currentClients())
            return true
        }
        if await notifier.authorizationStatus() == .notDetermined {
            _ = await notifier.requestAuthorization()
        }
        guard await notifier.authorizationStatus() == .authorized else {
            phase = .permissionDenied
            return false
        }
        isEnabled = true
        defaults.set(true, forKey: Self.enabledKey)
        phase = deviceToken == nil ? .waitingForToken : .registering
        registerForRemote()
        if deviceToken != nil { scheduleSync() }
        return true
    }

    /// Save a relay URL typed in Settings ("" goes back to the build default).
    public func setRelayOverride(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        relayOverrideText = trimmed
        if trimmed.isEmpty {
            defaults.removeObject(forKey: Self.relayOverrideKey)
        } else {
            defaults.set(trimmed, forKey: Self.relayOverrideKey)
        }
        scheduleSync()
    }

    /// Register again with every gateway (foreground, gateways changed).
    public func refresh() {
        publishDetailsFlag()
        guard isEnabled else { return }
        Task { await resume() }
    }

    /// Tell the notification service extension whether it may show details
    /// (approval notification details on, App Lock off). Called whenever the
    /// app's scene phase changes, so a change in Settings is seen before the
    /// next notification.
    public func publishDetailsFlag() {
        publishDetails(isEnabled && showsDetails())
    }

    // MARK: App delegate

    public static func didRegister(deviceToken: Data) {
        guard let current else { pendingToken = deviceToken; return }
        current.receive(deviceToken: deviceToken)
    }

    public static func didFailToRegister() {
        current?.tokenFailed()
    }

    /// A background push: a withdrawal removes the alert it replaces.
    /// Returns true when the payload opened.
    public static func handleBackgroundPush(_ userInfo: [AnyHashable: Any]) async -> Bool {
        guard let current else { return false }
        return await current.handle(userInfo: userInfo)
    }

    // MARK: Internals

    private func resume() async {
        guard isEnabled else { return }
        guard await notifier.authorizationStatus() == .authorized else {
            phase = .permissionDenied
            return
        }
        if deviceToken == nil { phase = .waitingForToken }
        registerForRemote()
        if deviceToken != nil { scheduleSync() }
    }

    private func receive(deviceToken token: Data) {
        deviceToken = token
        guard isEnabled else { return }
        scheduleSync()
    }

    private func tokenFailed() {
        guard isEnabled, deviceToken == nil else { return }
        phase = .tokenFailed
    }

    private func handle(userInfo: [AnyHashable: Any]) async -> Bool {
        guard let payload = pushKey.open(userInfo: userInfo) else { return false }
        if payload.kind == .withdraw, let collapseID = payload.collapseID, !collapseID.isEmpty {
            await notifier.withdraw(ids: [collapseID])
        }
        return true
    }

    private func currentClients() -> [GatewayID: any PushGatewayRegistering] {
        var clients: [GatewayID: any PushGatewayRegistering] = [:]
        for gateway in gateways() {
            if let client = gatewayFactory(gateway) { clients[gateway.id] = client }
        }
        return clients
    }

    /// One sync at a time; a request during a sync runs once more after it.
    private func scheduleSync() {
        guard isEnabled else { return }
        if syncTask != nil { syncAgain = true; return }
        syncTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                self.syncAgain = false
                await self.syncOnce()
                if !self.syncAgain { break }
            }
            self?.syncTask = nil
        }
    }

    private func syncOnce() async {
        guard isEnabled, let token = deviceToken else { return }
        guard let relayURL else { phase = .needsRelay; return }
        let publicKey: String
        do {
            publicKey = FleetPushKey.publicKeyString(try pushKey.privateKey())
        } catch {
            phase = .tokenFailed
            return
        }
        // A new install key (the shared keychain group was turned on) means
        // every gateway holds the old public key: register from scratch.
        if let previous = defaults.string(forKey: Self.publicKeyKey), previous != publicKey {
            await registrar.removeAll(clients: currentClients())
        }
        defaults.set(publicKey, forKey: Self.publicKeyKey)

        phase = .registering
        let device = PushDeviceContext(
            relayURL: relayURL,
            deviceToken: token.map { String(format: "%02x", $0) }.joined(),
            environment: environment,
            bundleID: bundleID,
            devicePublicKey: publicKey,
            label: deviceLabel)
        let clients = currentClients()
        let targets = clients.map { PushGatewayTarget(id: $0.key, client: $0.value) }
            .sorted { $0.id.rawValue < $1.id.rawValue }
        let result = await registrar.sync(device: device, targets: targets)
        guard isEnabled else { return }
        statuses = result
        phase = .ready
    }

    /// A label the plugin accepts: printable, at most 64 characters.
    static func cleanLabel(_ text: String) -> String {
        let printable = String(text.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
            .map(Character.init))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let label = String(printable.prefix(64))
        return label.isEmpty ? "iPhone" : label
    }
}

/// Which APNs environment this build's provisioning profile signs for.
public enum PushAPNsEnvironment {
    /// Reads `aps-environment` from the embedded provisioning profile:
    /// development means the sandbox. App Store and TestFlight builds carry
    /// no embedded profile and use production.
    public static func current(bundle: Bundle = .main) -> PushEnvironment {
        guard let url = bundle.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return .production }
        return environment(fromProfile: data)
    }

    public static func environment(fromProfile data: Data) -> PushEnvironment {
        guard let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>", range: start.upperBound..<text.endIndex),
              let plistData = String(text[start.lowerBound..<end.upperBound]).data(using: .isoLatin1),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let aps = entitlements["aps-environment"] as? String else { return .production }
        return aps == "development" ? .sandbox : .production
    }
}
