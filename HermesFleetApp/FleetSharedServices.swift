import Foundation
import WidgetKit
import FleetCore
import FleetClientKit
import FleetSecurity

/// F3 composition root for state shared with app extensions.
///
/// Resolves, once, from the built Info.plist (`FleetSharedConfiguration`):
/// - where the extension snapshot lives (App Group container when the build
///   enabled shared groups AND the OS grants the group; otherwise the app's own
///   Application Support directory), and
/// - which keychain access group, if any, holds the push key.
///
/// With `FLEET_SHARED_GROUPS=NO` (the default for every configuration) this is
/// inert: no App Group or shared keychain group is requested, which keeps the
/// existing signing/provisioning path valid. Gateway credentials, tokens and
/// TLS pins never use these services; they keep their app-private stores.
///
/// The snapshot WRITER is the app; extensions only read. Later lanes (push,
/// widgets, Live Activity) call `publishSnapshot` when fleet state changes.
struct FleetSharedServices: Sendable {
    let configuration: FleetSharedConfiguration
    let container: FleetSharedContainer
    let snapshotStore: ExtensionSnapshotStore
    let pushKeychain: FleetSharedKeychain

    static func live(
        bundle: Bundle = .main,
        locator: any AppGroupContainerLocating = LiveAppGroupContainerLocator()
    ) -> FleetSharedServices {
        make(configuration: FleetSharedConfiguration(bundle: bundle), locator: locator)
    }

    static func make(
        configuration: FleetSharedConfiguration,
        locator: any AppGroupContainerLocating = LiveAppGroupContainerLocator(),
        fallbackBaseURL: URL? = nil
    ) -> FleetSharedServices {
        let container = FleetSharedContainer.resolve(
            configuration: configuration, locator: locator, fallbackBaseURL: fallbackBaseURL)
        return FleetSharedServices(
            configuration: configuration,
            container: container,
            snapshotStore: ExtensionSnapshotStore(container: container),
            pushKeychain: FleetSharedKeychain(accessGroup: configuration.keychainAccessGroup)
        )
    }

    /// Build a redacted snapshot (names hidden when App Lock is on) and write it.
    @discardableResult
    func publishSnapshot(
        gateways: [ExtensionSnapshotBuilder.GatewayInput],
        appLockEnabled: Bool,
        now: Date = Date()
    ) throws -> ExtensionSnapshot {
        let snapshot = ExtensionSnapshotBuilder.make(
            gateways: gateways, appLockEnabled: appLockEnabled, now: now)
        try snapshotStore.write(snapshot)
        return snapshot
    }
}

/// App-private map from each gateway to the random handle the widgets see.
/// A `GatewayID` can embed a host and port, so it never leaves the app; the
/// snapshot carries only these handles. Kept in the app's own defaults.
struct FleetGatewayHandleRegistry: @unchecked Sendable {
    static let defaultsKey = "fleet.extension.gatewayHandles.v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The handle for `gatewayID`, made and saved the first time.
    func handle(for gatewayID: GatewayID) -> String? {
        var map = defaults.dictionary(forKey: Self.defaultsKey) as? [String: String] ?? [:]
        if let existing = map[gatewayID.rawValue], OpaqueGatewayHandle.isValid(existing) {
            return existing
        }
        guard let fresh = OpaqueGatewayHandle.generate() else { return nil }
        map[gatewayID.rawValue] = fresh
        defaults.set(map, forKey: Self.defaultsKey)
        return fresh
    }

    /// Forget handles for gateways that were removed.
    func retain(only gatewayIDs: Set<GatewayID>) {
        guard let map = defaults.dictionary(forKey: Self.defaultsKey) as? [String: String] else { return }
        let kept = map.filter { gatewayIDs.contains(GatewayID(rawValue: $0.key)) }
        if kept.count != map.count { defaults.set(kept, forKey: Self.defaultsKey) }
    }
}

/// Writes the widget snapshot when the fleet's state changes and asks
/// WidgetKit to redraw. Skips the write (and the reload) when nothing the
/// widgets show has changed.
@MainActor
final class FleetWidgetPublisher {
    private let shared: FleetSharedServices
    private let handles: FleetGatewayHandleRegistry
    private let reloadWidgets: @MainActor () -> Void
    private var lastPublished: ExtensionSnapshot?
    /// Rewrite an unchanged snapshot after this long, so the widget's
    /// "Updated …" time stays honest while the app is open.
    static let refreshAfter: TimeInterval = 15 * 60

    init(
        shared: FleetSharedServices,
        handles: FleetGatewayHandleRegistry = FleetGatewayHandleRegistry(),
        reloadWidgets: @escaping @MainActor () -> Void = { WidgetCenter.shared.reloadAllTimelines() }
    ) {
        self.shared = shared
        self.handles = handles
        self.reloadWidgets = reloadWidgets
    }

    /// Publish the current fleet. Returns true when a new snapshot was written.
    @discardableResult
    func publish(
        gateways: [FleetGateway],
        roster: FleetRosterSnapshot?,
        pendingApprovals: [GatewayID: Int] = [:],
        appLockEnabled: Bool,
        now: Date = Date()
    ) -> Bool {
        handles.retain(only: Set(gateways.map(\.id)))
        let inputs = ExtensionSnapshotBuilder.inputs(
            gateways: gateways, roster: roster, pendingApprovals: pendingApprovals,
            handle: handles.handle(for:), observedAt: now)
        let candidate = ExtensionSnapshotBuilder.make(gateways: inputs, appLockEnabled: appLockEnabled, now: now)
        if let lastPublished, Self.sameContent(lastPublished, candidate),
           now.timeIntervalSince(lastPublished.generatedAt) < Self.refreshAfter {
            return false
        }
        do {
            try shared.snapshotStore.write(candidate)
        } catch {
            return false
        }
        lastPublished = candidate
        reloadWidgets()
        return true
    }

    /// Equal apart from timestamps.
    static func sameContent(_ left: ExtensionSnapshot, _ right: ExtensionSnapshot) -> Bool {
        func stripped(_ snapshot: ExtensionSnapshot) -> ExtensionSnapshot {
            var copy = snapshot
            copy.generatedAt = .distantPast
            copy.gateways = copy.gateways.map { gateway in
                var gateway = gateway
                gateway.updatedAt = nil
                return gateway
            }
            return copy
        }
        return stripped(left) == stripped(right)
    }
}
