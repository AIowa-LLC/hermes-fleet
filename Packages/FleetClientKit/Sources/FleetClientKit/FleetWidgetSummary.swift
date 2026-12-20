import Foundation
import FleetCore

/// What the Home Screen and Lock Screen widgets show, worked out from the
/// redacted `ExtensionSnapshot` the app publishes. Pure, so it is tested here
/// and the widget target stays a thin view layer.
public enum FleetWidgetSummary {
    /// A snapshot older than this is shown with "Updated …" so nobody reads
    /// last night's counts as live.
    public static let staleAfter: TimeInterval = 60 * 60
    /// Gateways listed on the medium widget.
    public static let maximumRows = 3

    public struct Totals: Sendable, Equatable {
        public var running: Int
        public var needsAttention: Int
        public var online: Int
        public var gatewayCount: Int

        public init(running: Int, needsAttention: Int, online: Int, gatewayCount: Int) {
            self.running = running
            self.needsAttention = needsAttention
            self.online = online
            self.gatewayCount = gatewayCount
        }
    }

    public enum Headline: Sendable, Equatable {
        /// No snapshot yet (fresh install, shared data off, or before the
        /// first unlock after a reboot).
        case openApp
        /// No gateways added.
        case noGateways
        case needsYou(Int)
        case working(Int)
        case quiet

        public var text: String {
            switch self {
            case .openApp: "Open Hermes Fleet to see your fleet"
            case .noGateways: "Add a gateway in Hermes Fleet"
            case .needsYou(let count): count == 1 ? "1 bot needs you" : "\(count) bots need you"
            case .working(let count): count == 1 ? "1 bot working" : "\(count) bots working"
            case .quiet: "All quiet"
            }
        }

        /// Short form for the round Lock Screen widget.
        public var shortText: String {
            switch self {
            case .openApp, .noGateways: "–"
            case .needsYou(let count), .working(let count): "\(count)"
            case .quiet: "0"
            }
        }
    }

    public static func totals(_ snapshot: ExtensionSnapshot) -> Totals {
        snapshot.gateways.reduce(Totals(running: 0, needsAttention: 0, online: 0, gatewayCount: 0)) { sum, gateway in
            Totals(
                running: sum.running + gateway.runningCount,
                needsAttention: sum.needsAttention + gateway.needsAttentionCount,
                online: sum.online + gateway.onlineCount,
                gatewayCount: sum.gatewayCount + 1)
        }
    }

    public static func headline(_ snapshot: ExtensionSnapshot?) -> Headline {
        guard let snapshot else { return .openApp }
        guard !snapshot.gateways.isEmpty else { return .noGateways }
        let totals = totals(snapshot)
        if totals.needsAttention > 0 { return .needsYou(totals.needsAttention) }
        if totals.running > 0 { return .working(totals.running) }
        return .quiet
    }

    public static func isStale(_ snapshot: ExtensionSnapshot, now: Date) -> Bool {
        now.timeIntervalSince(snapshot.generatedAt) > staleAfter
    }

    /// Gateways that need the user first, then the busiest, then by name.
    public static func rows(_ snapshot: ExtensionSnapshot, limit: Int = maximumRows) -> [ExtensionSnapshot.Gateway] {
        Array(snapshot.gateways.sorted { left, right in
            if left.needsAttentionCount != right.needsAttentionCount {
                return left.needsAttentionCount > right.needsAttentionCount
            }
            if left.runningCount != right.runningCount {
                return left.runningCount > right.runningCount
            }
            return left.displayLabel.localizedCaseInsensitiveCompare(right.displayLabel) == .orderedAscending
        }.prefix(max(0, limit)))
    }

    /// One gateway's line: "2 need you · 1 working" or "3 online".
    public static func detail(_ gateway: ExtensionSnapshot.Gateway) -> String {
        var parts: [String] = []
        if gateway.needsAttentionCount > 0 {
            parts.append(gateway.needsAttentionCount == 1 ? "1 needs you" : "\(gateway.needsAttentionCount) need you")
        }
        if gateway.runningCount > 0 { parts.append("\(gateway.runningCount) working") }
        if parts.isEmpty {
            parts.append(gateway.onlineCount == 0 ? "Offline" : "\(gateway.onlineCount) online")
        }
        return parts.joined(separator: " · ")
    }
}

extension ExtensionSnapshotBuilder {
    /// Coarse counts for one gateway's bots. Working, thinking and using a
    /// tool count as running; a bot waiting on an approval needs attention;
    /// anything the gateway reports a live state for is online. `unknown`
    /// (no signal yet) is never counted as online.
    public static func counts(for activities: [BotActivity]) -> (running: Int, needsAttention: Int, online: Int) {
        var running = 0, needsAttention = 0, online = 0
        for activity in activities {
            switch activity {
            case .working, .thinking, .usingTool:
                running += 1
                online += 1
            case .needsAttention:
                needsAttention += 1
                online += 1
            case .waiting, .idle:
                online += 1
            case .offline, .unknown:
                break
            }
        }
        return (running, needsAttention, online)
    }

    /// One input per gateway, in the order given. `handle` returns the
    /// app-assigned opaque handle; a gateway without one is left out.
    public static func inputs(
        gateways: [FleetGateway],
        bots: [FleetBot],
        handle: (GatewayID) -> String?,
        observedAt: Date
    ) -> [GatewayInput] {
        let byGateway = Dictionary(grouping: bots, by: \.route.gatewayID)
        return gateways.compactMap { gateway in
            guard let handle = handle(gateway.id) else { return nil }
            let counts = counts(for: (byGateway[gateway.id] ?? []).map(\.activity))
            return GatewayInput(
                handle: handle,
                displayName: gateway.displayName,
                runningCount: counts.running,
                needsAttentionCount: counts.needsAttention,
                onlineCount: counts.online,
                observedAt: observedAt)
        }
    }
}
