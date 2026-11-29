import XCTest
@testable import FleetCore

/// CarPlay agent and chat pickers: agent-named voice titles, the machine and
/// agent directory, and the chat list with relative ages.
final class CarPlayDirectoryTests: XCTestCase {

    private func route(_ gateway: String, _ slug: String) -> Route {
        Route(gatewayID: GatewayID(rawValue: gateway), profileSlug: ProfileSlug(rawValue: slug))
    }

    private func makeMachine(_ gateway: String, _ name: String, online: Bool = true) -> CarPlayMachineInput {
        CarPlayMachineInput(id: GatewayID(rawValue: gateway), name: name, isOnline: online)
    }

    private func makeAgent(_ gateway: String, _ slug: String, _ name: String, busy: Bool = false) -> CarPlayAgentInput {
        CarPlayAgentInput(route: route(gateway, slug), name: name, isBusy: busy)
    }

    private func makeChat(_ id: String, _ title: String, last: Double = 0, started: Double = 0) -> CarPlayChatInput {
        CarPlayChatInput(sessionID: id, title: title, lastActive: last, startedAt: started)
    }

    func testAgentNamedVariantsPrependForActivePhases() {
        let connecting = CarPlayVoiceScreen.spec(for: .connecting, agentName: "Atlas")
        XCTAssertEqual(connecting.titleVariants, ["Connecting to Atlas", "Connecting to your agent", "Connecting"])
        XCTAssertEqual(connecting.identifier, CarPlayVoiceScreen.spec(for: .connecting).identifier)

        let ready = CarPlayVoiceScreen.spec(for: .ready, agentName: "  Atlas ")
        XCTAssertEqual(ready.titleVariants, ["Tap Talk to start with Atlas", "Talk to Atlas", "Tap Talk to start", "Ready"])
        XCTAssertEqual(ready.identifier, CarPlayVoiceScreen.spec(for: .ready).identifier)
        XCTAssertEqual(ready.symbolName, CarPlayVoiceScreen.spec(for: .ready).symbolName)
        XCTAssertEqual(ready.repeats, CarPlayVoiceScreen.spec(for: .ready).repeats)

        XCTAssertEqual(
            CarPlayVoiceScreen.spec(for: .listening, agentName: "Nova").titleVariants,
            ["Nova is listening", "Listening"]
        )
        XCTAssertEqual(
            CarPlayVoiceScreen.spec(for: .thinking, agentName: "Nova").titleVariants,
            ["Nova is thinking", "Thinking"]
        )
        XCTAssertEqual(
            CarPlayVoiceScreen.spec(for: .speaking, agentName: "Nova").titleVariants,
            ["Nova is speaking", "Speaking"]
        )
    }

    func testNilOrBlankNameMatchesPlainSpec() {
        for phase in CarPlayVoicePhase.allCases {
            XCTAssertEqual(CarPlayVoiceScreen.spec(for: phase, agentName: nil), CarPlayVoiceScreen.spec(for: phase))
            XCTAssertEqual(CarPlayVoiceScreen.spec(for: phase, agentName: ""), CarPlayVoiceScreen.spec(for: phase))
            XCTAssertEqual(CarPlayVoiceScreen.spec(for: phase, agentName: " \n "), CarPlayVoiceScreen.spec(for: phase))
        }
        XCTAssertEqual(CarPlayVoiceScreen.allSpecs(agentName: nil), CarPlayVoiceScreen.allSpecs)
        XCTAssertEqual(CarPlayVoiceScreen.allSpecs(agentName: "").count, CarPlayVoicePhase.allCases.count)
    }

    func testLockedNoAgentAndUnavailableIgnoreTheName() {
        for phase in [CarPlayVoicePhase.locked, .noAgent, .unavailable] {
            XCTAssertEqual(CarPlayVoiceScreen.spec(for: phase, agentName: "Atlas"), CarPlayVoiceScreen.spec(for: phase))
        }
    }

    func testChatPickerMatchesAgentPickerForEveryPhase() {
        for phase in CarPlayVoicePhase.allCases {
            XCTAssertEqual(
                CarPlayVoiceScreen.showsChatPicker(for: phase),
                CarPlayVoiceScreen.showsAgentPicker(for: phase),
                "chat picker rule differs from agent picker for \(phase)"
            )
        }
    }

    func testMachinesKeepInputOrderAndDropMachinesWithoutAgents() {
        let machines = [
            makeMachine("gw-a", "Studio Mac"),
            makeMachine("gw-b", "Desk Mini"),
            makeMachine("gw-c", "Travel Box")
        ]
        let agents = [
            makeAgent("gw-b", "default", "Writer"),
            makeAgent("gw-a", "default", "Planner"),
            makeAgent("gw-b", "ops", "Ops"),
            makeAgent("gw-x", "default", "Orphan")
        ]
        let rows = CarPlayDirectory.machines(machines, agents: agents, current: nil)
        XCTAssertEqual(rows.map { $0.id }, [GatewayID(rawValue: "gw-a"), GatewayID(rawValue: "gw-b")])
        XCTAssertEqual(rows[0].agents.map { $0.title }, ["Planner"])
        XCTAssertEqual(rows[1].agents.map { $0.title }, ["Writer", "Ops"])
        XCTAssertFalse(CarPlayDirectory.needsMachineLevel([rows[0]]))
    }

    func testDuplicateMachinesAndRoutesAreSkipped() {
        let machines = [
            makeMachine("gw-a", "Studio Mac"),
            makeMachine("gw-a", "Other Name")
        ]
        let agents = [
            makeAgent("gw-a", "default", "Planner"),
            makeAgent("gw-a", "default", "Planner again")
        ]
        let rows = CarPlayDirectory.machines(machines, agents: agents, current: nil)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].title, "Studio Mac")
        XCTAssertEqual(rows[0].agents.map { $0.title }, ["Planner"])
    }

    func testOfflineMachineDisablesAgentsButKeepsCurrentEnabled() {
        let rows = CarPlayDirectory.machines(
            [makeMachine("gw-a", "Studio Mac", online: false)],
            agents: [makeAgent("gw-a", "default", "Planner"), makeAgent("gw-a", "ops", "Ops")],
            current: route("gw-a", "default")
        )
        XCTAssertEqual(rows.count, 1)
        XCTAssertFalse(rows[0].isOnline)
        XCTAssertEqual(rows[0].detail, "Offline")
        XCTAssertTrue(rows[0].containsCurrent)
        XCTAssertTrue(rows[0].agents[0].isEnabled)
        XCTAssertFalse(rows[0].agents[1].isEnabled)
        XCTAssertEqual(rows[0].agents[1].detail, "Offline")
    }

    func testTalkingNowAndBusyDetails() {
        let rows = CarPlayDirectory.machines(
            [makeMachine("gw-a", "Studio Mac")],
            agents: [
                makeAgent("gw-a", "default", "Planner"),
                makeAgent("gw-a", "ops", "Ops", busy: true),
                makeAgent("gw-a", "idle", "Idle")
            ],
            current: route("gw-a", "default")
        )
        XCTAssertEqual(rows[0].agents.map { $0.detail }, ["Talking now", "Busy", nil])
        XCTAssertEqual(rows[0].agents.map { $0.isCurrent }, [true, false, false])
        XCTAssertTrue(rows[0].agents.allSatisfy { $0.isEnabled })
        XCTAssertEqual(rows[0].detail, "3 agents · Online")
    }

    func testBlankNamesFallBackToSlugAndMachineID() {
        let rows = CarPlayDirectory.machines(
            [makeMachine("gw-a", "   ")],
            agents: [makeAgent("gw-a", "researcher", "  ")],
            current: nil
        )
        XCTAssertEqual(rows[0].title, "gw-a")
        XCTAssertEqual(rows[0].detail, "1 agent · Online")
        XCTAssertEqual(rows[0].agents[0].title, "researcher")
        XCTAssertNil(rows[0].agents[0].detail)
    }

    func testAgentCapKeepsCurrentAgent() {
        let agents = (1...15).map { makeAgent("gw-a", "slug-\($0)", "Agent \($0)") }
        let rows = CarPlayDirectory.machines(
            [makeMachine("gw-a", "Studio Mac")],
            agents: agents,
            current: route("gw-a", "slug-15")
        )
        XCTAssertEqual(rows[0].agents.count, CarPlayDirectory.maximumAgentsPerMachine)
        XCTAssertEqual(rows[0].agents.last?.title, "Agent 15")
        XCTAssertEqual(rows[0].agents.last?.isCurrent, true)
        XCTAssertTrue(rows[0].containsCurrent)
        XCTAssertFalse(rows[0].agents.contains { $0.title == "Agent 12" })
    }

    func testMachineCapAndOnlineDetailCountsListedAgents() {
        let machines = (1...14).map { makeMachine("gw-\($0)", "Mac \($0)") }
        var agents = (1...14).map { makeAgent("gw-\($0)", "default", "Agent \($0)") }
        agents.append(makeAgent("gw-1", "ops", "Ops"))
        let rows = CarPlayDirectory.machines(machines, agents: agents, current: nil)
        XCTAssertEqual(rows.count, CarPlayDirectory.maximumMachinesListed)
        XCTAssertEqual(rows.last?.title, "Mac 12")
        XCTAssertEqual(rows[0].detail, "2 agents · Online")
        XCTAssertEqual(rows[1].detail, "1 agent · Online")
    }

    func testNeedsMachineLevelOnlyForSeveralMachines() {
        XCTAssertFalse(CarPlayDirectory.needsMachineLevel([]))
        let one = CarPlayDirectory.machines(
            [makeMachine("gw-a", "Studio Mac")],
            agents: [makeAgent("gw-a", "default", "Planner")],
            current: nil
        )
        XCTAssertFalse(CarPlayDirectory.needsMachineLevel(one))
        let two = CarPlayDirectory.machines(
            [makeMachine("gw-a", "Studio Mac"), makeMachine("gw-b", "Desk Mini")],
            agents: [makeAgent("gw-a", "default", "Planner"), makeAgent("gw-b", "default", "Writer")],
            current: nil
        )
        XCTAssertTrue(CarPlayDirectory.needsMachineLevel(two))
    }

    func testChatRowsStartWithNewChatAndSortNewestFirst() {
        let chats = [
            makeChat("s-old", "Old", last: 100),
            makeChat("s-new", "New", last: 500),
            makeChat("s-started", "Started", started: 300),
            makeChat("s-tie", "Tie", last: 300)
        ]
        let rows = CarPlayChatList.rows(chats, currentSessionID: nil, now: 1_000)
        XCTAssertEqual(rows[0].sessionID, nil)
        XCTAssertEqual(rows[0].title, CarPlayChatList.newChatTitle)
        XCTAssertNil(rows[0].detail)
        XCTAssertFalse(rows[0].isCurrent)
        // Ties on 300 keep input order: the started-only chat came before the tie.
        XCTAssertEqual(rows.dropFirst().map { $0.sessionID }, ["s-new", "s-started", "s-tie", "s-old"])
    }

    func testChatRowsDeduplicateAndCapKeepingCurrent() {
        var chats = (1...10).map { makeChat("s-\($0)", "Chat \($0)", last: Double($0) * 10) }
        chats.append(makeChat("s-3", "Duplicate", last: 999))
        let rows = CarPlayChatList.rows(chats, currentSessionID: "s-1", now: 1_000)
        // New Chat, the seven newest other chats, then the current chat in the last slot.
        XCTAssertEqual(rows.count, 1 + CarPlayChatList.maximumChatsListed)
        XCTAssertEqual(
            rows.dropFirst().map { $0.sessionID },
            ["s-10", "s-9", "s-8", "s-7", "s-6", "s-5", "s-4", "s-1"]
        )
        XCTAssertFalse(rows.contains { $0.title == "Duplicate" })
        XCTAssertEqual(rows.last?.isCurrent, true)
        XCTAssertEqual(rows.last?.detail, "Current chat")
    }

    func testChatTitlesAndCurrentDetail() {
        let chats = [
            makeChat("s-1", "   ", last: 1_000),
            makeChat("s-2", "  Planning  ", last: 1_000)
        ]
        let rows = CarPlayChatList.rows(chats, currentSessionID: "s-2", now: 1_000)
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows[1].title, "Untitled chat")
        XCTAssertEqual(rows[1].detail, "Just now")
        XCTAssertFalse(rows[1].isCurrent)
        XCTAssertEqual(rows[2].title, "Planning")
        XCTAssertEqual(rows[2].detail, "Current chat")
        XCTAssertTrue(rows[2].isCurrent)
    }

    func testChatAgeThresholdsStartedAtFallbackAndNil() {
        let now: Double = 10_000_000
        func age(last: Double = 0, started: Double = 0) -> String? {
            CarPlayChatList.age(of: makeChat("s", "t", last: last, started: started), now: now)
        }
        XCTAssertEqual(age(last: now - 30), "Just now")
        XCTAssertEqual(age(last: now + 500), "Just now")
        XCTAssertEqual(age(last: now - 60), "1 min ago")
        XCTAssertEqual(age(last: now - 3_599), "59 min ago")
        XCTAssertEqual(age(last: now - 3_600), "1 hr ago")
        XCTAssertEqual(age(last: now - 82_800), "23 hr ago")
        XCTAssertEqual(age(last: now - 86_400), "Yesterday")
        XCTAssertEqual(age(last: now - 169_200), "Yesterday")
        XCTAssertEqual(age(last: now - 172_800), "2 days ago")
        XCTAssertEqual(age(last: now - 518_400), "6 days ago")
        XCTAssertEqual(age(last: now - 604_800), "1 week ago")
        XCTAssertEqual(age(last: now - 1_209_600), "2 weeks ago")
        // lastActive wins when known; startedAt is used only when lastActive is 0.
        XCTAssertEqual(age(last: now - 60, started: now - 3_600), "1 min ago")
        XCTAssertEqual(age(started: now - 3_600), "1 hr ago")
        XCTAssertNil(age())
    }
}
