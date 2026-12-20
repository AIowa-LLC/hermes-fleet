import XCTest
@testable import FleetUI
import FleetCore

/// Dogfood finding 1 (chat-list polish) — how the Chats screen reports a
/// PARTIAL refresh failure.
///
/// A refresh can fail for some routes while other routes still hold usable
/// cached/retained sessions. The failure must stay truthful and retryable,
/// but it must not push a list the user can actually use off the screen.
/// These are pure presentation decisions, so they are unit-testable without
/// a UI host; navigation, protocol, and gateway semantics are untouched.
final class FleetChatsPresentationTests: XCTestCase {

    private let workstation = GatewayID(rawValue: "workstation")
    private let arch = GatewayID(rawValue: "arch")

    private func route(_ gateway: GatewayID, _ slug: String) -> Route {
        Route(gatewayID: gateway, profileSlug: ProfileSlug(rawValue: slug))
    }

    // MARK: - Desktop Recents parity

    func testCronRunsDoNotAppearAsChats() {
        let run = SessionSummary(
            id: "scheduled-run-1", title: "Repeated job title",
            startedAt: 100, lastActive: 200, messageCount: 38, source: "cron")
        XCTAssertFalse(FleetChatsPresentation.isRecentConversation(run))
    }

    func testOnlyPersistedLocalConversationsAppearInRecents() {
        let interactive = SessionSummary(
            id: "chat-1", title: "A real chat", messageCount: 1, source: "desktop")
        let empty = SessionSummary(
            id: "draft-1", title: "", messageCount: 0, source: "desktop")
        let messaging = SessionSummary(
            id: "thread-1", title: "External thread", messageCount: 4, source: "telegram")
        let newerClient = SessionSummary(
            id: "chat-2", title: "Another chat", messageCount: 2, source: "ios")
        XCTAssertTrue(FleetChatsPresentation.isRecentConversation(interactive))
        XCTAssertFalse(FleetChatsPresentation.isRecentConversation(empty))
        XCTAssertFalse(FleetChatsPresentation.isRecentConversation(messaging))
        XCTAssertTrue(FleetChatsPresentation.isRecentConversation(newerClient))
    }

    func testRecencyUsesLastActivityWithCreationFallback() {
        let active = SessionSummary(
            id: "chat-1", title: "Chat", startedAt: 100, lastActive: 300,
            messageCount: 2, source: "desktop")
        let olderGateway = SessionSummary(
            id: "chat-2", title: "Chat", startedAt: 200,
            messageCount: 2, source: "desktop")
        XCTAssertEqual(FleetChatsPresentation.recency(active), 300)
        XCTAssertEqual(FleetChatsPresentation.recency(olderGateway), 200)
        XCTAssertTrue(FleetChatsPresentation.isRecentConversation(active))
        XCTAssertTrue(FleetChatsPresentation.isRecentConversation(olderGateway),
                      "same titles with distinct IDs remain distinct chats")
    }

    func testSidebarRecentsDoesNotTruncateValidSessionsAtTwelve() {
        let defaultRoute = route(workstation, "default")
        let sessions = (0..<15).map { index in
            SessionSummary(
                id: "chat-\(index)", title: "Conversation \(index)",
                startedAt: Double(index), lastActive: Double(index),
                messageCount: 1, source: "desktop")
        }

        let entries = FleetChatsPresentation.sidebarRecentEntries(
            sessionsByRoute: [defaultRoute: sessions],
            registeredGatewayIDs: [workstation],
            canonicalConversationIDs: [], pinnedConversationIDs: [], hiddenEntryIDs: [])

        XCTAssertEqual(entries.count, 15)
        XCTAssertTrue(entries.contains { $0.session.title == "Conversation 0" },
                      "the least recent valid row must remain reachable in the drawer")
    }

    func testSidebarRecentsDeduplicatesWithinRouteButKeepsProfilesSeparate() {
        let defaultRoute = route(workstation, "default")
        let agentRoute = route(workstation, "agent-smith")
        let sameIDOlder = SessionSummary(
            id: "shared-session", title: "Older duplicate", lastActive: 10,
            messageCount: 1, source: "desktop")
        let sameIDNewer = SessionSummary(
            id: "shared-session", title: "Newer duplicate", lastActive: 20,
            messageCount: 1, source: "desktop")

        let entries = FleetChatsPresentation.sidebarRecentEntries(
            sessionsByRoute: [
                defaultRoute: [sameIDOlder, sameIDNewer],
                agentRoute: [sameIDNewer],
            ],
            registeredGatewayIDs: [workstation],
            canonicalConversationIDs: [], pinnedConversationIDs: [], hiddenEntryIDs: [])

        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(Set(entries.map(\.route)), [defaultRoute, agentRoute])
        XCTAssertEqual(
            entries.first { $0.route == defaultRoute }?.session.title,
            "Newer duplicate")
    }

    func testSidebarRecentsAppliesOwnershipAndLocalVisibilityAndUsesCurrentRefresh() {
        let defaultRoute = route(workstation, "default")
        let agentRoute = route(workstation, "agent-smith")
        let removedGatewayRoute = route(arch, "default")
        let visible = SessionSummary(
            id: "visible", title: "Visible", lastActive: 50,
            messageCount: 1, source: "desktop")
        let hidden = SessionSummary(
            id: "hidden", title: "Archived", lastActive: 40,
            messageCount: 1, source: "desktop")
        let pinned = SessionSummary(
            id: "pinned", title: "Pinned", lastActive: 30,
            messageCount: 1, source: "desktop")
        let canonical = SessionSummary(
            id: "canonical", title: "Bot Chat", lastActive: 20,
            messageCount: 1, source: "desktop")
        let scheduled = SessionSummary(
            id: "scheduled", title: "Scheduled run", lastActive: 60,
            messageCount: 1, source: "cron")
        let stale = SessionSummary(
            id: "removed", title: "Removed gateway", lastActive: 70,
            messageCount: 1, source: "desktop")

        let firstSnapshot = FleetChatsPresentation.sidebarRecentEntries(
            sessionsByRoute: [
                defaultRoute: [visible, hidden, pinned, canonical, scheduled],
                removedGatewayRoute: [stale],
            ],
            registeredGatewayIDs: [workstation],
            canonicalConversationIDs: [FleetConversationIdentity.individual(
                route: defaultRoute, sessionID: canonical.id).id],
            pinnedConversationIDs: [FleetConversationIdentity.individual(
                route: defaultRoute, sessionID: pinned.id).id],
            hiddenEntryIDs: ["\(defaultRoute.id)/\(hidden.id)"])

        XCTAssertEqual(firstSnapshot.map(\.session.id), [visible.id])

        let refreshedSnapshot = FleetChatsPresentation.sidebarRecentEntries(
            sessionsByRoute: [agentRoute: [visible]],
            registeredGatewayIDs: [workstation],
            canonicalConversationIDs: [], pinnedConversationIDs: [], hiddenEntryIDs: [])
        XCTAssertEqual(refreshedSnapshot.map(\.route), [agentRoute])
        XCTAssertFalse(refreshedSnapshot.contains { $0.route == defaultRoute && $0.session.id == visible.id },
                       "the projection follows the current session feed and does not resurrect stale entries")
    }

    // MARK: - Failure surface decision

    func testNoFailuresRendersNoFailureSurface() {
        XCTAssertEqual(
            FleetChatsPresentation.refreshFailureSurface(
                failedRouteCount: 0, hasUsableSessions: false),
            .none)
        XCTAssertEqual(
            FleetChatsPresentation.refreshFailureSurface(
                failedRouteCount: 0, hasUsableSessions: true),
            .none)
    }

    func testFailureWithUsableSessionsStaysCompactAndInline() {
        XCTAssertEqual(
            FleetChatsPresentation.refreshFailureSurface(
                failedRouteCount: 1, hasUsableSessions: true),
            .inline,
            "a partial failure must not displace conversations the user can still read")
    }

    func testFailureWithNothingUsableRaisesTheStrongerSurface() {
        XCTAssertEqual(
            FleetChatsPresentation.refreshFailureSurface(
                failedRouteCount: 2, hasUsableSessions: false),
            .prominent)
    }

    // MARK: - Failure scoping (report only what Chats can retry)

    /// A route that has LEFT the roster cannot be re-read by the Chats
    /// `Retry` (the refresh walks the current roster), so its stale error must
    /// not pin the failure banner on screen forever.
    func testStaleFailuresOnRoutesOutsideTheRosterAreNotReported() {
        let inRoster = route(workstation, "default")
        let stale = route(arch, "default")
        let reported = FleetChatsPresentation.currentFailureRoutes(
            failedRoutes: [inRoster, stale],
            rosterRoutes: [inRoster])
        XCTAssertEqual(reported, [inRoster], "only the retryable failure is reported")
    }

    /// ...but a real, still-retryable failure is never swallowed.
    func testInRosterFailuresAreNeverSwallowed() {
        let a = route(workstation, "default")
        let b = route(workstation, "researcher")
        let reported = FleetChatsPresentation.currentFailureRoutes(
            failedRoutes: [a, b],
            rosterRoutes: [a, b])
        XCTAssertEqual(reported, [a, b])
    }

    func testNoFailuresReportsEmptySet() {
        XCTAssertTrue(
            FleetChatsPresentation.currentFailureRoutes(
                failedRoutes: [], rosterRoutes: [route(workstation, "default")]).isEmpty)
    }

    // MARK: - Truthful prominent copy

    func testProminentCopyDistinguishesTotalFromPartialOutage() {
        let total = FleetChatsPresentation.prominentFailureDetail(
            failedRouteCount: 2, totalRouteCount: 2)
        let partial = FleetChatsPresentation.prominentFailureDetail(
            failedRouteCount: 1, totalRouteCount: 2)
        XCTAssertNotEqual(total, partial, "partial vs total copy must be truthful")
        XCTAssertTrue(total.localizedCaseInsensitiveContains("none of your gateways"),
                      "total outage may claim no gateway returned conversations (got: \(total))")
        XCTAssertFalse(partial.localizedCaseInsensitiveContains("none of your gateways"),
                       "a partial outage must not claim the whole fleet is down (got: \(partial))")
        for copy in [total, partial] {
            XCTAssertTrue(copy.localizedCaseInsensitiveContains("retry"),
                          "the failure copy must offer the retry path (got: \(copy))")
        }
    }

    func testProminentCopyTreatsMoreFailuresThanRoutesAsTotal() {
        // Defensive: never under-claim when the counts disagree.
        XCTAssertEqual(
            FleetChatsPresentation.prominentFailureDetail(failedRouteCount: 3, totalRouteCount: 2),
            FleetChatsPresentation.prominentFailureDetail(failedRouteCount: 2, totalRouteCount: 2))
    }

    // MARK: - Issue 3: bottom breathing room is a design token, not a magic number

    func testBottomBreathingRoomComesFromTheDesignTokenScale() {
        XCTAssertEqual(FleetChatsListLayout.bottomBreathingRoom, FleetTheme.spacingXl,
                       "the reserve must come from the design-token scale, never a device constant")
        XCTAssertGreaterThan(FleetChatsListLayout.bottomBreathingRoom, 0)
    }

    // MARK: - Finding 5: settled claims only after the refresh completes

    /// While the refresh is still running, other routes have not returned yet,
    /// so the prominent surface must NOT claim they "returned no
    /// conversations"; once it settles, the settled wording returns.
    func testProminentPartialCopyGatesSettledClaimUntilRefreshCompletes() {
        let settled = FleetChatsPresentation.prominentFailureDetail(
            failedRouteCount: 1, totalRouteCount: 2, isRefreshing: false)
        let loading = FleetChatsPresentation.prominentFailureDetail(
            failedRouteCount: 1, totalRouteCount: 2, isRefreshing: true)
        XCTAssertNotEqual(loading, settled,
                          "the partial copy must change while other routes are still loading")
        XCTAssertTrue(settled.localizedCaseInsensitiveContains("returned no conversations"),
                      "settled partial copy states the honest settled claim (got: \(settled))")
        XCTAssertFalse(loading.localizedCaseInsensitiveContains("returned no conversations"),
                       "a still-refreshing surface must not claim the rest returned nothing (got: \(loading))")
        for copy in [settled, loading] {
            XCTAssertTrue(copy.localizedCaseInsensitiveContains("retry"),
                          "the failure copy must keep the retry path visible (got: \(copy))")
        }
    }

    /// With EVERY current route failed there is nothing left loading, so the
    /// total-outage claim is already settled and identical either way.
    func testProminentTotalCopyIsUnchangedWhileRefreshing() {
        XCTAssertEqual(
            FleetChatsPresentation.prominentFailureDetail(
                failedRouteCount: 2, totalRouteCount: 2, isRefreshing: true),
            FleetChatsPresentation.prominentFailureDetail(
                failedRouteCount: 2, totalRouteCount: 2, isRefreshing: false))
    }

    /// Default preserves the historical (settled) signature for callers that
    /// do not pass a refresh state.
    func testProminentCopyDefaultsToSettled() {
        XCTAssertEqual(
            FleetChatsPresentation.prominentFailureDetail(failedRouteCount: 1, totalRouteCount: 2),
            FleetChatsPresentation.prominentFailureDetail(
                failedRouteCount: 1, totalRouteCount: 2, isRefreshing: false))
    }

    // MARK: - Finding 4: truthful, filter-scoped empty state

    /// The first-run copy may only appear when nothing filters the list.
    func testEmptyStateKeepsFirstRunCopyOnlyWithoutAnyFilter() {
        let state = FleetChatsPresentation.emptyState(
            hasQuery: false, hasGatewayFilter: false, hasUsableSessions: false)
        XCTAssertEqual(state.title, "Your next idea starts here")
    }

    /// A gateway filter that hides usable conversations must NOT claim the user
    /// has no data — the copy is scoped to the filtered gateway.
    func testEmptyStateIsFilterScopedWhenGatewayFilterHidesUsableData() {
        let state = FleetChatsPresentation.emptyState(
            hasQuery: false, hasGatewayFilter: true, hasUsableSessions: true)
        XCTAssertNotEqual(state.title, "Your next idea starts here",
                          "a filtered-empty screen must not claim there is no data")
        XCTAssertTrue(state.title.localizedCaseInsensitiveContains("gateway"),
                      "the empty copy must name the filtered scope (got: \(state.title))")
        XCTAssertTrue(state.description.localizedCaseInsensitiveContains("gateway"),
                      "the empty description must offer the gateway-scoped path (got: \(state.description))")
    }

    /// The gateway-filter copy is truthful whether or not data exists
    /// elsewhere — it never claims absence of usable data.
    func testEmptyStateGatewayScopeNeverClaimsNoData() {
        for usable in [true, false] {
            let state = FleetChatsPresentation.emptyState(
                hasQuery: false, hasGatewayFilter: true, hasUsableSessions: usable)
            XCTAssertFalse(state.title.localizedCaseInsensitiveContains("next idea"))
            XCTAssertFalse(state.description.localizedCaseInsensitiveContains("choose a bot to begin"))
        }
    }

    /// A query keeps its own copy — and wins over the gateway scope — but still
    /// never falls back to the first-run claim.
    func testEmptyStateQueryCopyIsUnchangedAndNeverFirstRun() {
        let queryOnly = FleetChatsPresentation.emptyState(
            hasQuery: true, hasGatewayFilter: false, hasUsableSessions: false)
        XCTAssertEqual(queryOnly.title, "No matching conversations")
        let both = FleetChatsPresentation.emptyState(
            hasQuery: true, hasGatewayFilter: true, hasUsableSessions: true)
        XCTAssertEqual(both.title, "No matching conversations")
    }

    /// Defensive: with no filter, usable sessions hidden by something else must
    /// still not be reported as "no data".
    func testEmptyStateWithoutFilterAndUsableSessionsNeverClaimsFirstRun() {
        let state = FleetChatsPresentation.emptyState(
            hasQuery: false, hasGatewayFilter: false, hasUsableSessions: true)
        XCTAssertNotEqual(state.title, "Your next idea starts here",
                          "usable (if unrendered) conversations must not be denied")
    }

    // MARK: - Search on the gateways

    private func hit(_ gateway: GatewayID, _ id: String, lastActive: Double) -> SessionSearchHit {
        SessionSearchHit(gatewayID: gateway, sessionID: id, profile: "default", title: id,
                         snippet: "match", lastActive: lastActive, source: "desktop")
    }

    @MainActor
    private func waitUntilDone(_ model: FleetSessionSearchModel) async {
        for _ in 0..<200 where model.phase != .done {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    func testGatewaySearchMergesAnswersAndSaysWhichGatewaysWereSearched() async {
        let model = FleetSessionSearchModel(debounce: .zero)
        let answering = ScriptedSessionSearch(result: .success([
            hit(workstation, "old", lastActive: 10), hit(workstation, "new", lastActive: 30)]))
        let older = ScriptedSessionSearch(result: .failure(SessionSearchError.unsupported))
        model.update(query: "  deploy   plan ", targets: [(workstation, answering), (arch, older)], total: 3)
        XCTAssertEqual(model.phase, .searching)
        await waitUntilDone(model)

        XCTAssertEqual(model.phase, .done)
        XCTAssertEqual(model.query, "deploy plan")
        XCTAssertEqual(model.hits.map(\.sessionID), ["new", "old"])
        XCTAssertEqual(model.coverage, "Searched 1 of 3 gateways")
        XCTAssertEqual(answering.queries, ["deploy plan"])
    }

    @MainActor
    func testShortQueryNeverReachesAGateway() async {
        let model = FleetSessionSearchModel(debounce: .zero)
        let search = ScriptedSessionSearch(result: .success([]))
        model.update(query: "d", targets: [(workstation, search)], total: 1)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(model.phase, .idle)
        XCTAssertTrue(search.queries.isEmpty)
    }

    @MainActor
    func testNewerQueryReplacesTheOlderSearch() async {
        let model = FleetSessionSearchModel(debounce: .milliseconds(30))
        let search = ScriptedSessionSearch(result: .success([hit(workstation, "a", lastActive: 1)]))
        model.update(query: "first", targets: [(workstation, search)], total: 1)
        model.update(query: "second", targets: [(workstation, search)], total: 1)
        await waitUntilDone(model)

        XCTAssertEqual(model.query, "second")
        XCTAssertEqual(search.queries, ["second"], "the first query was cancelled before it was sent")
        XCTAssertNil(model.coverage, "every gateway answered")
    }

    @MainActor
    func testClearingTheQueryClearsGatewayResults() async {
        let model = FleetSessionSearchModel(debounce: .zero)
        let search = ScriptedSessionSearch(result: .success([hit(workstation, "a", lastActive: 1)]))
        model.update(query: "deploy", targets: [(workstation, search)], total: 1)
        await waitUntilDone(model)
        model.update(query: "", targets: [(workstation, search)], total: 1)
        XCTAssertEqual(model.phase, .idle)
        XCTAssertTrue(model.hits.isEmpty)
    }

    func testGatewayResultsSkipConversationsAlreadyListed() {
        let hits = [hit(workstation, "listed", lastActive: 2), hit(arch, "listed", lastActive: 1)]
        let shown: Set<String> = [FleetSessionSearchModel.key(gatewayID: workstation, sessionID: "listed")]
        XCTAssertEqual(
            FleetSessionSearchModel.unseen(hits, shownKeys: shown).map(\.gatewayID),
            [arch], "the same session id on another gateway is a different conversation")
    }
}

/// A gateway search that records each query and returns a fixed answer.
private final class ScriptedSessionSearch: SessionSearching, @unchecked Sendable {
    private let lock = NSLock()
    private let result: Result<[SessionSearchHit], Error>
    private var recorded: [String] = []

    init(result: Result<[SessionSearchHit], Error>) { self.result = result }

    var queries: [String] { lock.withLock { recorded } }

    func search(query: String, limit: Int) async throws -> [SessionSearchHit] {
        lock.withLock { recorded.append(query) }
        return try result.get()
    }
}
