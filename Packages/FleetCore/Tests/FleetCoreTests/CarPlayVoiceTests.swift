import XCTest
@testable import FleetCore

/// CarPlay voice screen model: per-phase specs, actions, the agent picker
/// rule, the App Lock access policy, and agent route choice.
final class CarPlayVoiceTests: XCTestCase {

    private func route(_ gateway: String, _ slug: String) -> Route {
        Route(gatewayID: GatewayID(rawValue: gateway), profileSlug: ProfileSlug(rawValue: slug))
    }

    func testIdentifiersAreUniqueAndPrefixed() {
        let identifiers = CarPlayVoicePhase.allCases.map { CarPlayVoiceScreen.spec(for: $0).identifier }
        XCTAssertEqual(Set(identifiers).count, identifiers.count)
        for phase in CarPlayVoicePhase.allCases {
            XCTAssertEqual(
                CarPlayVoiceScreen.spec(for: phase).identifier,
                "fleet.carplay." + phase.rawValue
            )
        }
    }

    func testEveryTitleVariantIsNonEmptyAndAtMostThirtyCharacters() {
        for phase in CarPlayVoicePhase.allCases {
            let variants = CarPlayVoiceScreen.spec(for: phase).titleVariants
            XCTAssertFalse(variants.isEmpty, "\(phase) has no title variants")
            for title in variants {
                XCTAssertFalse(title.isEmpty, "\(phase) has an empty title")
                XCTAssertLessThanOrEqual(title.count, 30, "\(phase) title too long: \(title)")
            }
        }
    }

    func testNoTitleContainsANewline() {
        for phase in CarPlayVoicePhase.allCases {
            for title in CarPlayVoiceScreen.spec(for: phase).titleVariants {
                XCTAssertFalse(title.contains("\n"), "\(phase) title has a newline")
            }
        }
    }

    func testAnimatedPhasesRepeatAndOthersDoNot() {
        let animated: Set<CarPlayVoicePhase> = [.connecting, .listening, .thinking, .speaking]
        for phase in CarPlayVoicePhase.allCases {
            XCTAssertEqual(
                CarPlayVoiceScreen.spec(for: phase).repeats,
                animated.contains(phase),
                "unexpected repeats for \(phase)"
            )
        }
    }

    func testPrimaryActionPerPhase() {
        let expected: [CarPlayVoicePhase: CarPlayVoiceAction?] = [
            .connecting: nil,
            .ready: .talk,
            .listening: .send,
            .thinking: .stop,
            .speaking: .skip,
            .locked: nil,
            .noAgent: nil,
            .unavailable: .retry
        ]
        XCTAssertEqual(expected.count, CarPlayVoicePhase.allCases.count)
        for phase in CarPlayVoicePhase.allCases {
            XCTAssertEqual(
                CarPlayVoiceScreen.primaryAction(for: phase),
                expected[phase] ?? nil,
                "unexpected primary action for \(phase)"
            )
        }
    }

    func testActionTitles() {
        XCTAssertEqual(CarPlayVoiceScreen.title(for: .talk), "Talk")
        XCTAssertEqual(CarPlayVoiceScreen.title(for: .send), "Send")
        XCTAssertEqual(CarPlayVoiceScreen.title(for: .skip), "Skip")
        XCTAssertEqual(CarPlayVoiceScreen.title(for: .stop), "Stop")
        XCTAssertEqual(CarPlayVoiceScreen.title(for: .retry), "Try Again")
    }

    func testAgentPickerShownOnlyInReadyAndUnavailable() {
        for phase in CarPlayVoicePhase.allCases {
            let expected = (phase == .ready || phase == .unavailable)
            XCTAssertEqual(
                CarPlayVoiceScreen.showsAgentPicker(for: phase),
                expected,
                "unexpected picker rule for \(phase)"
            )
        }
    }

    func testAllSpecsMatchesAllCasesOrderAndCount() {
        let specs = CarPlayVoiceScreen.allSpecs
        XCTAssertEqual(specs.count, CarPlayVoicePhase.allCases.count)
        XCTAssertEqual(specs, CarPlayVoicePhase.allCases.map(CarPlayVoiceScreen.spec(for:)))
    }

    func testAccessPolicyAllowsWhenAppLockIsOff() {
        XCTAssertTrue(CarPlayAccessPolicy.allowsVoice(appLockEnabled: false, isUnlocked: false, allowWhileLocked: false))
    }

    func testAccessPolicyAllowsWhenUnlocked() {
        XCTAssertTrue(CarPlayAccessPolicy.allowsVoice(appLockEnabled: true, isUnlocked: true, allowWhileLocked: false))
    }

    func testAccessPolicyRefusesWhenLockedAndNotAllowed() {
        XCTAssertFalse(CarPlayAccessPolicy.allowsVoice(appLockEnabled: true, isUnlocked: false, allowWhileLocked: false))
    }

    func testAccessPolicyAllowsWhenLockedButAllowedWhileLocked() {
        XCTAssertTrue(CarPlayAccessPolicy.allowsVoice(appLockEnabled: true, isUnlocked: false, allowWhileLocked: true))
    }

    func testPreferredRouteSkipsUnavailableRecentsAndPicksFirstAvailableRecent() {
        let a = route("gw-a", "default")
        let b = route("gw-b", "default")
        let c = route("gw-c", "researcher")
        let available = [c, b]
        // The most recent route is gone, so the next recent that is available wins,
        // even though a bare available list would have returned c first.
        XCTAssertEqual(
            CarPlayAgentChoice.preferredRoute(recent: [a, b, c], available: available),
            b
        )
        // Duplicates in the recent list are harmless.
        XCTAssertEqual(
            CarPlayAgentChoice.preferredRoute(recent: [c, c, b], available: available),
            c
        )
    }

    func testPreferredRouteFallsBackToFirstAvailableAndNilWhenNothingAvailable() {
        let a = route("gw-a", "default")
        let b = route("gw-b", "default")
        // No recent route is available, so the first available route is used.
        XCTAssertEqual(
            CarPlayAgentChoice.preferredRoute(recent: [a], available: [b]),
            b
        )
        // Nothing is available at all, so there is no route to talk to.
        XCTAssertNil(CarPlayAgentChoice.preferredRoute(recent: [a], available: []))
        XCTAssertNil(CarPlayAgentChoice.preferredRoute(recent: [], available: []))
    }

    // MARK: Home list (the root under the presented voice screen)

    func testHomeRowsOfferChatsOnlyWithAnAgent() {
        XCTAssertEqual(CarPlayHome.rows(hasAgent: true), [.talk, .agents, .chats])
        XCTAssertEqual(CarPlayHome.rows(hasAgent: false), [.talk, .agents])
    }

    func testHomeTitlesNameTheAgentOnTalkAndHaveSymbols() {
        XCTAssertEqual(CarPlayHome.title(for: .talk, agentName: "Atlas"), "Talk to Atlas")
        XCTAssertEqual(CarPlayHome.title(for: .talk, agentName: "  "), "Talk")
        XCTAssertEqual(CarPlayHome.title(for: .talk, agentName: nil), "Talk")
        XCTAssertEqual(CarPlayHome.title(for: .agents, agentName: "Atlas"), "Agents")
        XCTAssertEqual(CarPlayHome.title(for: .chats, agentName: "Atlas"), "Chats")
        for row in CarPlayHomeRow.allCases {
            XCTAssertFalse(CarPlayHome.symbolName(for: row).isEmpty)
        }
    }
}
