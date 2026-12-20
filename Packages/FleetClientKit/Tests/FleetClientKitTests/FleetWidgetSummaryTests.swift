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
        XCTAssertEqual(FleetWidgetSummary.headline(snapshot([gateway(1, "A", running: 3, online: 3)])).text, "3 bots working")
        XCTAssertEqual(FleetWidgetSummary.headline(snapshot([gateway(1, "A", online: 2)])), .quiet)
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
        XCTAssertEqual(FleetWidgetSummary.detail(gateway(1, "A")), "Offline")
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
        let bots = [
            FleetBot(route: Route(gatewayID: workstation, profileSlug: ProfileSlug(rawValue: "default")),
                     displayName: "Default", activity: .working),
            FleetBot(route: Route(gatewayID: workstation, profileSlug: ProfileSlug(rawValue: "coder")),
                     displayName: "Coder", activity: .needsAttention),
        ]
        let inputs = ExtensionSnapshotBuilder.inputs(
            gateways: [FleetGateway(id: workstation, displayName: "Workstation"),
                       FleetGateway(id: laptop, displayName: "Laptop")],
            bots: bots,
            handle: { $0 == workstation ? String(format: "handle%017d", 1) : nil },
            observedAt: now)
        XCTAssertEqual(inputs.count, 1)
        XCTAssertEqual(inputs.first?.displayName, "Workstation")
        XCTAssertEqual(inputs.first?.runningCount, 1)
        XCTAssertEqual(inputs.first?.needsAttentionCount, 1)
        XCTAssertEqual(inputs.first?.onlineCount, 2)
    }
}
