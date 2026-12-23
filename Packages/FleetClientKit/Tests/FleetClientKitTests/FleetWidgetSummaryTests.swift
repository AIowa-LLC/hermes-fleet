import XCTest
import FleetCore
@testable import FleetClientKit

final class FleetWidgetSummaryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func gateway(_ n: Int, _ label: String, running: Int = 0, attention: Int = 0, online: Int = 0) -> ExtensionSnapshot.Gateway {
        ExtensionSnapshot.Gateway(
            handle: String(format: "handle%017d", n), displayLabel: label,
            runningCount: running, needsAttentionCount: attention, onlineCount: online, updatedAt: now)
    }

    private func snapshot(_ gateways: [ExtensionSnapshot.Gateway], at date: Date? = nil) -> ExtensionSnapshot {
        ExtensionSnapshot(generatedAt: date ?? now, contentHidden: false, gateways: gateways)
    }

    func testHeadlinePutsBotsThatNeedYouFirst() {
        let summary = snapshot([
            gateway(1, "Workstation", running: 2, online: 3),
            gateway(2, "Laptop", attention: 1, online: 1),
        ])
        XCTAssertEqual(FleetWidgetSummary.headline(summary), .needsYou(1))
        XCTAssertEqual(FleetWidgetSummary.headline(summary).text, "1 bot needs you")
        XCTAssertEqual(
            FleetWidgetSummary.totals(summary),
            FleetWidgetSummary.Totals(running: 2, needsAttention: 1, online: 4, gatewayCount: 2))
    }

    func testHeadlineFallsBackToWorkingThenQuiet() {
        var working = gateway(1, "A", running: 3, online: 3)
        working.reachability = .online
        var idle = gateway(1, "A", online: 2)
        idle.reachability = .online
        XCTAssertEqual(FleetWidgetSummary.headline(snapshot([working])).text, "3 bots working")
        XCTAssertEqual(FleetWidgetSummary.headline(snapshot([idle])), .quiet)
    }

    func testHeadlineWarnsWhenGatewayCoverageIsUnknownOrUnreachable() {
        func row(_ reachability: ExtensionSnapshot.Reachability?) -> ExtensionSnapshot.Gateway {
            ExtensionSnapshot.Gateway(
                handle: String(format: "handle%017d", 1), displayLabel: "A",
                runningCount: 0, needsAttentionCount: 0, onlineCount: 0,
                updatedAt: now, reachability: reachability)
        }

        for state in [ExtensionSnapshot.Reachability.unknown, .unreachable, nil] {
            let headline = FleetWidgetSummary.headline(snapshot([row(state)]))
            XCTAssertEqual(headline, .coverageIncomplete)
            XCTAssertNotEqual(headline.text, "All quiet")
        }
        XCTAssertEqual(FleetWidgetSummary.headline(snapshot([row(.online)])), .quiet)
    }

    func testNoSnapshotAsksToOpenTheAppAndNoGatewaysAsksToAddOne() {
        XCTAssertEqual(FleetWidgetSummary.headline(nil), .openApp)
        XCTAssertEqual(FleetWidgetSummary.headline(snapshot([])), .noGateways)
    }

    func testOldSnapshotIsStale() {
        let old = snapshot([gateway(1, "A")], at: now.addingTimeInterval(-2 * 60 * 60))
        XCTAssertTrue(FleetWidgetSummary.isStale(old, now: now))
        XCTAssertFalse(FleetWidgetSummary.isStale(snapshot([gateway(1, "A")]), now: now))
    }

    func testRowsShowGatewaysThatNeedYouFirstAndCapAtThree() {
        let rows = FleetWidgetSummary.rows(snapshot([
            gateway(1, "Beta", online: 1),
            gateway(2, "Alpha", online: 1),
            gateway(3, "Busy", running: 2, online: 2),
            gateway(4, "Waiting", attention: 1, online: 1),
        ]))
        XCTAssertEqual(rows.map(\.displayLabel), ["Waiting", "Busy", "Alpha"])
    }

    func testGatewayDetailLine() {
        XCTAssertEqual(FleetWidgetSummary.detail(gateway(1, "A", running: 1, attention: 2, online: 3)), "2 need you · 1 working")
        XCTAssertEqual(FleetWidgetSummary.detail(gateway(1, "A", online: 3)), "3 online")
        XCTAssertEqual(FleetWidgetSummary.detail(gateway(1, "A")), "Offline",
                       "a snapshot written before reachability keeps the old wording")
    }

    /// Build 104 bug: a gateway the app reached, with every bot idle, read
    /// "Offline" on the widget. Reachability now decides the idle line.
    func testIdleLineFollowsWhetherTheAppReachedTheGateway() {
        func reached(_ reachability: ExtensionSnapshot.Reachability, online: Int = 0) -> ExtensionSnapshot.Gateway {
            var row = gateway(1, "A", online: online)
            row.reachability = reachability
            return row
        }
        XCTAssertEqual(FleetWidgetSummary.detail(reached(.online, online: 2)), "2 online")
        XCTAssertEqual(FleetWidgetSummary.detail(reached(.online)), "Online")
        XCTAssertEqual(FleetWidgetSummary.detail(reached(.unreachable)), "Unreachable")
        XCTAssertEqual(FleetWidgetSummary.detail(reached(.unknown)), "Not checked yet")
        var busy = reached(.online, online: 2)
        busy.runningCount = 1
        XCTAssertEqual(FleetWidgetSummary.detail(busy), "1 working", "activity still leads")
    }

    func testActivityCountsNeverTreatUnknownAsOnline() {
        let counts = ExtensionSnapshotBuilder.counts(for: [.working, .thinking, .usingTool, .needsAttention, .waiting, .idle, .offline, .unknown])
        XCTAssertEqual(counts.running, 3)
        XCTAssertEqual(counts.needsAttention, 1)
        XCTAssertEqual(counts.online, 6)
    }

    func testInputsFollowGatewayOrderAndSkipGatewaysWithoutAHandle() {
        let workstation = GatewayID(rawValue: "workstation")
        let laptop = GatewayID(rawValue: "laptop")
        let gateways = [FleetGateway(id: workstation, displayName: "Workstation"),
                        FleetGateway(id: laptop, displayName: "Laptop")]
        let bots = [
            FleetBot(route: Route(gatewayID: workstation, profileSlug: ProfileSlug(rawValue: "default")),
                     displayName: "Default", activity: .working),
            FleetBot(route: Route(gatewayID: workstation, profileSlug: ProfileSlug(rawValue: "coder")),
                     displayName: "Coder", activity: .needsAttention),
        ]
        let roster = FleetRosterSnapshot(
            roster: FleetRoster(gateways: gateways, bots: bots),
            gatewayOutcomes: [workstation: .loaded(profileCount: 2)])
        let inputs = ExtensionSnapshotBuilder.inputs(
            gateways: gateways,
            roster: roster,
            handle: { $0 == workstation ? String(format: "handle%017d", 1) : nil },
            observedAt: now)
        XCTAssertEqual(inputs.count, 1)
        XCTAssertEqual(inputs.first?.displayName, "Workstation")
        XCTAssertEqual(inputs.first?.runningCount, 1)
        XCTAssertEqual(inputs.first?.needsAttentionCount, 1)
        XCTAssertEqual(inputs.first?.onlineCount, 2)
        XCTAssertEqual(inputs.first?.reachability, .online)
    }

    /// Real roster bots carry no live activity (`.unknown`), so before this
    /// fix every reachable gateway counted zero online bots. Presence comes
    /// from the gateway answering, the way the app's Bots screen works.
    func testBotsOnAGatewayThatAnsweredAreOnlineEvenWithoutActivity() {
        let workstation = GatewayID(rawValue: "workstation")
        let gateways = [FleetGateway(id: workstation, displayName: "Workstation")]
        let bots = ["default", "coder", "writer"].map {
            FleetBot(route: Route(gatewayID: workstation, profileSlug: ProfileSlug(rawValue: $0)), displayName: $0)
        }
        let roster = FleetRosterSnapshot(
            roster: FleetRoster(gateways: gateways, bots: bots),
            gatewayOutcomes: [workstation: .loaded(profileCount: 3)])
        let input = ExtensionSnapshotBuilder.inputs(
            gateways: gateways, roster: roster,
            handle: { _ in String(format: "handle%017d", 1) }, observedAt: now).first
        XCTAssertEqual(input?.onlineCount, 3)
        XCTAssertEqual(input?.runningCount, 0)
        XCTAssertEqual(input?.reachability, .online)

        let snapshot = ExtensionSnapshotBuilder.make(gateways: input.map { [$0] } ?? [], appLockEnabled: false, now: now)
        XCTAssertEqual(snapshot.gateways.first.map(FleetWidgetSummary.detail), "3 online")
    }

    func testGatewayThatFailedOrWasNotCheckedIsNotCountedOnline() {
        let failed = GatewayID(rawValue: "failed")
        let unchecked = GatewayID(rawValue: "unchecked")
        let gateways = [FleetGateway(id: failed, displayName: "Failed"),
                        FleetGateway(id: unchecked, displayName: "Unchecked")]
        let roster = FleetRosterSnapshot(
            roster: FleetRoster(gateways: gateways),
            gatewayOutcomes: [failed: .failed(status: .offline, detail: nil)])
        let inputs = ExtensionSnapshotBuilder.inputs(
            gateways: gateways, roster: roster,
            handle: { $0 == failed ? String(format: "handle%017d", 1) : String(format: "handle%017d", 2) },
            observedAt: now)
        XCTAssertEqual(inputs.map(\.reachability), [.unreachable, .unknown])
        XCTAssertEqual(inputs.map(\.onlineCount), [0, 0])

        let none = ExtensionSnapshotBuilder.inputs(
            gateways: gateways, roster: nil,
            handle: { _ in String(format: "handle%017d", 1) }, observedAt: now)
        XCTAssertEqual(none.map(\.reachability), [.unknown, .unknown], "no refresh yet: not checked")
    }

    /// The Inbox's pending approvals count as "needs you" even when the
    /// roster has no live activity for the bot that asked.
    func testPendingApprovalsCountAsNeedsYou() {
        let workstation = GatewayID(rawValue: "workstation")
        let gateways = [FleetGateway(id: workstation, displayName: "Workstation")]
        let roster = FleetRosterSnapshot(
            roster: FleetRoster(gateways: gateways),
            gatewayOutcomes: [workstation: .loaded(profileCount: 0)])
        let input = ExtensionSnapshotBuilder.inputs(
            gateways: gateways, roster: roster, pendingApprovals: [workstation: 2],
            handle: { _ in String(format: "handle%017d", 1) }, observedAt: now).first
        XCTAssertEqual(input?.needsAttentionCount, 2)
    }

    func testReachabilityRoundTripsAndOlderOrNewerValuesDecodeSafely() throws {
        var row = gateway(1, "A", online: 1)
        row.reachability = .online
        let encoded = try JSONEncoder().encode(row)
        XCTAssertEqual(try JSONDecoder().decode(ExtensionSnapshot.Gateway.self, from: encoded), row)

        let legacy = Data(#"{"handle":"handle00000000000000001","displayLabel":"A","runningCount":0,"needsAttentionCount":0,"onlineCount":0}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(ExtensionSnapshot.Gateway.self, from: legacy).reachability)

        let future = Data(#"{"handle":"handle00000000000000001","displayLabel":"A","runningCount":0,"needsAttentionCount":0,"onlineCount":0,"reachability":"sleeping"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(ExtensionSnapshot.Gateway.self, from: future).reachability, .unknown)
    }
}
