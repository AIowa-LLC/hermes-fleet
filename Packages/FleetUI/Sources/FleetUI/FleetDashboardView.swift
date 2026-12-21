import SwiftUI
import FleetCore
import FleetPersistence

/// FOS-4 (t_2f5bf49a, SPEC §7/§17) — the TRUTHFUL Fleet Home.
///
/// DEV14 hierarchy: connection status line → glance facts → Needs your
/// attention → Running now → Resume a conversation → Gateways → a secondary
/// "Connection history" link (routine connection chatter no longer renders on
/// Home). The numbered list below is the FOS-4 original, kept for the
/// truth contracts it states.
///
/// Composition (in first-viewport priority order):
/// 1. compact 2×2 glance strip (connected n/m · known Bots · Active ·
///    needs-you) obeying COVERAGE TRUTH — unknown/incomplete never renders
///    zero, `0/0` renders "No gateways";
/// 2. Needs You — ALREADY-OBSERVED authoritative items only (classified
///    gateway auth/config failures + attention observed in OPENED rooms),
///    deduped, one expanded preview + count, previews NAVIGATE (no approve
///    buttons here), coverage caveat when incomplete ("N known items");
/// 3. Active Now — REAL execution only (working/thinking/usingTool from
///    actual roster signals); a worker heartbeat renders "Recent worker
///    activity", never Thinking; when the sources cannot provide
///    fleet-complete activity the honest coverage copy renders — never
///    `bots.prefix(10)` disguised as Active;
/// 4. Continue — this phone's recent-open index (≤2 rows, exact
///    source-qualified destinations, never same-name substitution);
/// 5. Gateways — compact rows (name, connection state, known bot count +
///    freshness) into Gateway Detail; exceptions first; no raw endpoints;
/// 6. Connection activity — last, ≤3 observations, "Connection summary"
///    destination (FleetActivityView; HealthDashboardView demoted below it).
///
/// Cost contract (SPEC §17): the view contains NO networking — roster
/// observation happens through the app-seam coordinator
/// (`refreshSummaryIfDue`), zero `session.list` per bot and zero
/// `groups.state` per room issue from Home.
public struct FleetDashboardView: View {
    @Environment(\.fleetTheme) private var theme
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    private let environment: AppEnvironment
    /// Refinement Phase 2: the Groups hub card selects the Groups tab (the
    /// shell owns tab selection; Home has no other way to reach a tab root).
    private let onOpenGroups: () -> Void

    @State private var now = Date()
    /// P0.2a: the Home approval row whose full command is being reviewed.
    @State private var reviewingItem: LiveOpsAttentionItem?
    @State private var refreshOutcome = FleetRefreshOutcome()

    public init(environment: AppEnvironment, onOpenGroups: @escaping () -> Void = {}) {
        self.environment = environment
        self.onOpenGroups = onOpenGroups
    }

    // MARK: derived truth (pure reads of observable state — no I/O here)

    private var hasGateways: Bool { !environment.gateways.isEmpty }
    private var rosterLoaded: Bool { environment.rosterSnapshot != nil }

    private var connectedCount: Int {
        environment.gateways.filter { environment.displayedConnectionState(for: $0.id) == .connected }.count
    }

    /// Union inventory (SPEC §7 Known Bots): live successful roster PLUS
    /// retained last-known snapshots for failed sources. nil = not loaded.
    private var knownBotCount: Int? {
        guard let snapshot = environment.rosterSnapshot else { return nil }
        var routes = Set<Route>()
        for gateway in environment.gateways {
            if case .loaded = snapshot.outcome(for: gateway.id) {
                routes.formUnion(snapshot.bots(on: gateway.id).map(\.route))
            } else if let cached = environment.cachedBotsByGateway[gateway.id] {
                routes.formUnion(cached.map(\.route))
            }
        }
        return routes.count
    }

    private var executingBots: [FleetBot] {
        guard let snapshot = environment.rosterSnapshot else { return [] }
        return snapshot.roster.allBots.filter {
            $0.activity == .working || $0.activity == .thinking || $0.activity == .usingTool
        }
    }

    /// Recent worker heartbeats (SPEC §7 freshness: 90s window) — labeled
    /// "Recent worker activity", NEVER counted as executing.
    private var recentWorkerBots: [FleetBot] {
        guard let snapshot = environment.rosterSnapshot else { return [] }
        let cutoff = now.addingTimeInterval(-90)
        return snapshot.roster.allBots.filter { bot in
            bot.activity != .working && bot.activity != .thinking && bot.activity != .usingTool
                && bot.workerSession != nil
                && Date(timeIntervalSince1970: bot.workerSession!.lastActive) > cutoff
        }
    }

    private var attentionItems: [FleetAttentionItem] { environment.attentionItems() }
    private var attentionCoverageComplete: Bool { environment.attentionCoverage().allGatewaysClassified }

    // MARK: Live Ops v1 (additive — mission "mobile control room" upgrade)

    private var liveOpsSnapshot: LiveOpsSnapshot? { environment.liveOps.snapshot }
    /// Live Ops is the primary concept once at least one gateway has ever
    /// reported it; otherwise Home falls back to the existing honest
    /// roster-derived Active Now section unchanged.
    private var liveOpsAvailable: Bool {
        guard let liveOpsSnapshot else { return false }
        return liveOpsSnapshot.gateways.contains(where: \.hasEverReported)
    }
    private var liveOperations: [LiveOperation] {
        (liveOpsSnapshot?.allOperations ?? []).sorted { $0.startedAt > $1.startedAt }
    }
    private var liveOpsAttentionItems: [LiveOpsAttentionItem] { environment.liveOps.attentionItems }
    /// Pending approvals-inbox items, minus those a Live Ops row already shows.
    private var inboxAttentionItems: [InboxItem] {
        FleetHomeAttention.pendingInboxItems(
            inbox: environment.inbox.items,
            liveOpsAttention: liveOpsAttentionItems)
    }
    private var needsYouTotal: Int {
        FleetHomeAttention.needsYouCount(
            attentionCount: attentionItems.count,
            liveOpsCount: liveOpsAttentionItems.count,
            inboxPendingCount: inboxAttentionItems.count)
    }

    private var continueEntries: [FleetContinueIndexStore.Entry] {
        Array(environment.continueIndex.entries().prefix(2))
    }

    // MARK: body

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: FleetTheme.spacingXl) {
                if hasGateways {
                    // Refinement Phase 2: the top tells the fleet story —
                    // state, the machines and their agents, then the two
                    // places that need the user. Everything below is unchanged.
                    connectionStatusLine
                    glanceStrip
                    coverageLine
                    FleetMachineStrip(machines: machineSummaries, management: environment.botManagement)
                    FleetHubCards(environment: environment, onOpenGroups: onOpenGroups)
                    needsYouSection
                    if liveOpsAvailable {
                        liveOperationsSection
                    } else {
                        liveReportingSetupSection
                        activeSection
                    }
                    continueSection
                    gatewaysSection
                    connectionHistoryLink
                } else {
                    emptyFleetState
                }
            }
            .padding(.horizontal, FleetTheme.spacingLg)
            .padding(.vertical, FleetTheme.spacingXl)
            .frame(maxWidth: 1200)
            .frame(maxWidth: .infinity)
        }
        .background(theme.background.ignoresSafeArea())
        .navigationTitle("Fleet")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("fleet.dashboard")
        .refreshable {
            // One coalesced bounded summary refresh (joins in-flight work).
            await environment.refreshSummaryIfDue()
            refreshOutcome.record(failed: false)
        }
        .fleetRefreshHaptics(refreshOutcome)
        .task {
            // Home entry: at most one due roster refresh per gateway,
            // bounded by the roster service (≤3 in flight, 10s deadline).
            await environment.refreshSummaryIfDue()
            await environment.refreshHealthStats()
            // Keep relative timestamps fresh while visible; cheap 60s tick.
            while !Task.isCancelled {
                now = Date()
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .task {
            // Live Ops v1: Home is one polling context. Registered for the
            // lifetime of this `.task` — cancelled the instant Home
            // disappears, so a backgrounded/dismissed dashboard never keeps
            // the fleet-wide poll loop running.
            environment.liveOps.beginObserving(.home)
            defer { environment.liveOps.endObserving(.home) }
            try? await Task.sleep(for: .seconds(3600 * 24))
        }
    }

    // MARK: 0. Connection status line (DEV14)

    /// Gateways whose connection lifecycle says they are NOT reachable
    /// (failed or dropped). Idle/connecting/not-yet-checked are not "offline".
    private var offlineGateways: [FleetGateway] {
        environment.gateways.filter { gateway in
            switch environment.displayedConnectionState(for: gateway.id) {
            case .failed, .disconnected: return true
            default: break
            }
            // A classified failed roster probe is also an observed outage.
            if case .failed = environment.rosterSnapshot?.outcome(for: gateway.id) { return true }
            return false
        }
    }

    /// One concise line: "Connected · 1 gateway" / "1 of 2 gateways offline".
    private var connectionHeadline: String {
        let total = environment.gateways.count
        let noun = total == 1 ? "gateway" : "gateways"
        let offline = offlineGateways.count
        if offline > 0 {
            return "\(offline) of \(total) \(noun) offline"
        }
        if connectedCount == total { return "Connected · \(total) \(noun)" }
        return "Connecting · \(connectedCount) of \(total) \(noun) connected"
    }

    private var connectionHeadlineIsHealthy: Bool {
        offlineGateways.isEmpty && connectedCount == environment.gateways.count
    }

    private var connectionStatusLine: some View {
        VStack(alignment: .leading, spacing: FleetTheme.spacingXs) {
            HStack(alignment: .firstTextBaseline, spacing: FleetTheme.spacingSm) {
                Image(systemName: connectionHeadlineIsHealthy ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(connectionHeadlineIsHealthy ? FleetTheme.statusExecuting : FleetTheme.statusNeedsIntervention)
                    .accessibilityHidden(true)
                Text(connectionHeadline)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // The reason a gateway is down, from classified state only.
            ForEach(offlineGateways.prefix(3)) { gateway in
                Text("\(gateway.displayName): \(gatewayStateLabel(gateway))")
                    .font(FleetTheme.secondaryFont)
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("fleet.dashboard.status")
    }

    // MARK: 1. Glance strip (compact 2×2 facts, no bordered tiles)

    private var glanceStrip: some View {
        // FOS-6: the shared component (stacks one-per-line at
        // accessibility type sizes). Identifiers unchanged. No
        // container-level id (repo lesson).
        FleetGlanceStrip(
            a: FleetGlanceFact(
                value: "\(connectedCount)/\(environment.gateways.count)",
                label: "Gateways connected",
                id: "fleet.dashboard.glance.connected"),
            b: FleetGlanceFact(
                value: knownBotCount.map { "\($0)" } ?? "…",
                label: "Bots",
                id: "fleet.dashboard.glance.bots"),
            c: FleetGlanceFact(
                value: activeGlanceValue,
                label: "Running now",
                id: "fleet.dashboard.glance.active"),
            d: FleetGlanceFact(
                value: needsYouGlanceValue,
                label: needsYouGlanceLabel,
                id: "fleet.dashboard.glance.needsYou")
        )
    }

    /// Active glance VALUE: Live Ops' own active count (working/starting/
    /// waiting) when at least one gateway has ever reported it — a truer,
    /// session-level signal than the roster's per-bot activity flag; falls
    /// back to the existing roster-derived count otherwise. `.partial`
    /// coverage never renders zero (SPEC §7).
    private var activeGlanceValue: String {
        if liveOpsAvailable, let count = liveOpsSnapshot?.activeCount {
            return count.value.map { "\($0)" } ?? "—"
        }
        guard rosterLoaded else { return "—" }
        let count = executingBots.count
        return count > 0 ? "\(count)" : "—"
    }

    private var needsYouGlanceValue: String {
        let count = needsYouTotal
        if count > 0 { return "\(count)" }
        return attentionCoverageComplete ? "0" : "—"
    }

    /// Coverage qualifier rides the LABEL: "Needing you" only under
    /// complete coverage; otherwise "Known attention items" (SPEC §7 —
    /// an incomplete inbox never reads as complete).
    private var needsYouGlanceLabel: String {
        guard attentionItems.count > 0 else {
            return "Needs you"
        }
        return attentionCoverageComplete ? "Needing you" : "Known attention items"
    }

    /// Coverage line under the strip: what was checked, when, and what
    /// could not be (partial outage never reads as zero).
    private var coverageLine: some View {
        Text(coverageText)
            .font(FleetTheme.secondaryFont)
            .foregroundStyle(theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("fleet.dashboard.coverage")
    }

    private var coverageText: String {
        guard let snapshot = environment.rosterSnapshot else {
            return hasGateways ? "Checking your gateways…" : ""
        }
        let failed = environment.gateways.filter {
            if case .failed = snapshot.outcome(for: $0.id) { return true }
            return false
        }
        var parts: [String] = []
        if let observed = environment.rosterObservedAt {
            parts.append("Last checked \(FleetDashboardFormatting.relativeTime(from: observed, since: now))")
        }
        if failed.isEmpty {
            if !rosterLoaded { parts.append("activity not available from these gateways") }
        } else {
            let names = failed.map(\.displayName).joined(separator: ", ")
            parts.append("unavailable from this phone: \(names)")
        }
        if let caveat = environment.liveOps.coverageCaveat {
            parts.append(caveat)
        }
        return parts.joined(separator: " · ")
    }

    // MARK: 2. Needs You (observed items only; previews navigate)

    @ViewBuilder
    private var needsYouSection: some View {
        let totalCount = needsYouTotal
        if totalCount == 0 {
            VStack(alignment: .leading, spacing: FleetTheme.spacingMd) {
                needsYouHeader
                Text(attentionCoverageComplete
                     ? "Nothing needs your attention."
                     : "Nothing known needs your attention. Some gateways couldn't be checked.")
                    .font(FleetTheme.secondaryFont)
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("fleet.dashboard.needsYou.empty")
            }
        } else {
            VStack(alignment: .leading, spacing: FleetTheme.spacingMd) {
                needsYouHeader
                // Live Ops rows lead (an approval blocking a running agent is
                // the most time-sensitive class of "needs you"), then the
                // existing observed items — one expanded preview + count
                // (SPEC §7 first-viewport rule); every item navigates/acts.
                ForEach(liveOpsAttentionItems.prefix(3)) { item in
                    liveOpsAttentionRow(item)
                }
                // Pending inbox requests (not already a Live Ops row) come next;
                // each row opens the Inbox focused on its item.
                let inboxSlots = max(0, 3 - liveOpsAttentionItems.count)
                let inboxShown = Array(inboxAttentionItems.prefix(inboxSlots))
                ForEach(inboxShown) { item in
                    inboxAttentionRow(item)
                }
                let remainingSlots = max(0, inboxSlots - inboxShown.count)
                ForEach(attentionItems.prefix(remainingSlots)) { item in
                    attentionRow(item)
                }
                let shown = min(liveOpsAttentionItems.count, 3) + inboxShown.count
                    + min(attentionItems.count, remainingSlots)
                if totalCount > shown {
                    Text("+ \(totalCount - shown) more")
                        .font(FleetTheme.secondaryFont)
                        .foregroundStyle(theme.textSecondary)
                }
                if !attentionCoverageComplete {
                    Text("\(totalCount) known item\(totalCount == 1 ? "" : "s") — more may be pending elsewhere")
                        .font(FleetTheme.secondaryFont)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityIdentifier("fleet.dashboard.needsYou.caveat")
                }
            }
            .sheet(item: $reviewingItem) { item in
                reviewSheet(for: item)
            }
        }
    }

    /// A Live Ops attention row: a pending approval renders inline
    /// Approve/Deny (Approve is biometric-gated, same posture as the
    /// conversation approval banner); a waiting session with no known
    /// approval renders "Waiting for you" and navigates to Operation Detail.
    private func liveOpsAttentionRow(_ item: LiveOpsAttentionItem) -> some View {
        let rowID = "fleet.dashboard.needsYou.liveOps.\(item.operation.id.gatewayID.rawValue).\(sanitized(item.operation.id.runtimeSessionID))"
        return Group {
            if let approval = item.pendingApproval {
                VStack(alignment: .leading, spacing: FleetTheme.spacingSm) {
                    HStack(alignment: .top, spacing: FleetTheme.spacingMd) {
                        Image(systemName: "hand.raised")
                            .foregroundStyle(FleetTheme.statusNeedsIntervention)
                            .accessibilityHidden(true)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Approval needed")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(theme.textPrimary)
                            // P0.2a: same origin header and review rule as
                            // the conversation approval card.
                            ApprovalOriginHeader(origin: environment.liveOps.origin(
                                for: item,
                                gatewayLabel: gatewayName(item.operation.id.gatewayID)))
                            ApprovalCommandPreviewView(command: approval.command) {
                                reviewingItem = item
                            }
                            if let message = environment.liveOps.actionError(for: item) {
                                Text(message)
                                    .font(FleetTheme.secondaryFont)
                                    .foregroundStyle(FleetTheme.statusDegraded)
                                    .lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    let busy = environment.liveOps.isResolving(item)
                    HStack(spacing: FleetTheme.spacingSm) {
                        Spacer(minLength: 0)
                        Button("Deny") { Task { await environment.liveOps.deny(item) } }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                            .accessibilityIdentifier("\(rowID).deny")
                            .frame(minWidth: 88, minHeight: 44)
                            .fixedSize()
                        // The prominent fill is `theme.highlight` (white in the
                        // dark default), so the label needs `onHighlight` ink —
                        // the default white label vanished on the white pill.
                        Button {
                            Task { await environment.liveOps.approve(item) }
                        } label: {
                            Text("Approve")
                                .foregroundStyle(theme.onHighlight)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(busy || !environment.liveOps.canApprove(item))
                        .accessibilityHint(environment.liveOps.canApprove(item)
                            ? "" : "Review the full command first")
                        .accessibilityIdentifier("\(rowID).approve")
                        .frame(minWidth: 104, minHeight: 44)
                        .fixedSize()
                    }
                }
            } else {
                NavigationLink {
                    LiveOperationDetailView(environment: environment, operation: item.operation)
                } label: {
                    HStack(spacing: FleetTheme.spacingMd) {
                        Image(systemName: "hourglass")
                            .foregroundStyle(FleetTheme.statusNeutral)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(operationTitle(item.operation)) · \(gatewayName(item.operation.id.gatewayID))")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(theme.textPrimary)
                            Text("Waiting for you")
                                .font(FleetTheme.secondaryFont)
                                .foregroundStyle(theme.textSecondary)
                        }
                        Spacer()
                        Text("Review")
                            .font(FleetTheme.secondaryFont)
                            .foregroundStyle(theme.highlight)
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                            .accessibilityHidden(true)
                    }
                }
                .buttonStyle(.fleetPressable)
                .accessibilityIdentifier(rowID)
            }
        }
    }

    /// Review sheet for a Home approval row; completing it lifts the same
    /// Approve gate the conversation card uses.
    @ViewBuilder
    private func reviewSheet(for item: LiveOpsAttentionItem) -> some View {
        if let approval = item.pendingApproval {
            ApprovalReviewSheet(
                origin: environment.liveOps.origin(
                    for: item, gatewayLabel: gatewayName(item.operation.id.gatewayID)),
                command: approval.command,
                detail: approval.detail,
                isReviewed: environment.liveOps.canApprove(item)
            ) {
                environment.liveOps.markReviewed(item)
            }
        }
    }

    private func operationTitle(_ operation: LiveOperation) -> String {
        operation.title.isEmpty ? "Untitled session" : operation.title
    }

    private func gatewayName(_ id: GatewayID) -> String {
        environment.gateway(for: id)?.displayName ?? id.rawValue
    }

    private var needsYouHeader: some View {
        Text("Needs your attention")
            .font(FleetTheme.sectionHeaderFont)
            .foregroundStyle(theme.textSecondary)
            .accessibilityIdentifier("fleet.dashboard.needsYou.header")
    }

    /// A pending inbox request on Home. Tapping it opens the Inbox focused on
    /// that item; Home itself never hosts the decision controls.
    private func inboxAttentionRow(_ item: InboxItem) -> some View {
        Button {
            environment.openInbox(focus: item.id)
        } label: {
            HStack(spacing: FleetTheme.spacingMd) {
                Image(systemName: FleetInboxPresentation.symbol(for: item.kind))
                    .foregroundStyle(FleetTheme.statusNeedsIntervention)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(FleetHomeAttention.rowTitle(item))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(theme.textPrimary)
                    Text(FleetHomeAttention.rowDetail(item))
                        .font(FleetTheme.secondaryFont)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
                Text("Review")
                    .font(FleetTheme.secondaryFont)
                    .foregroundStyle(theme.highlight)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.fleetPressable)
        .accessibilityIdentifier("fleet.dashboard.needsYou.inbox.\(sanitized(item.id.rawValue))")
    }

    private func attentionRow(_ item: FleetAttentionItem) -> some View {
        NavigationLink(value: destination(for: item)) {
            HStack(spacing: FleetTheme.spacingMd) {
                Image(systemName: attentionIcon(item.kind))
                    .foregroundStyle(theme.highlight)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(theme.textPrimary)
                    if let detail = item.detail, !detail.isEmpty {
                        Text(detail)
                            .font(FleetTheme.secondaryFont)
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Text("Review")
                    .font(FleetTheme.secondaryFont)
                    .foregroundStyle(theme.highlight)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.fleetPressable)
        .accessibilityIdentifier("fleet.dashboard.needsYou.row.\(sanitized(item.id))")
    }

    private func destination(for item: FleetAttentionItem) -> FleetScreen {
        switch item.destination {
        case .gatewayAuthentication(let id), .gatewayConnection(let id):
            return .gatewayConnection(id)
        case .room(let roomID):
            return .room(roomID)
        }
    }

    private func attentionIcon(_ kind: FleetAttentionItem.Kind) -> String {
        switch kind {
        case .gatewayAuthRequired: return "person.crop.circle.badge.exclamationmark"
        case .gatewayConfigProblem: return "wrench.and.screwdriver"
        case .roomApproval: return "hand.raised"
        case .roomRetry: return "arrow.clockwise"
        case .roomDriverBlocked: return "nosign"
        }
    }

    // MARK: 3. Active Now (real execution only)

    private var activeHeader: some View {
        Text("Running now")
            .font(FleetTheme.sectionHeaderFont)
            .foregroundStyle(theme.textSecondary)
            .accessibilityIdentifier("fleet.dashboard.active.header")
    }

    @ViewBuilder
    private var activeSection: some View {
        VStack(alignment: .leading, spacing: FleetTheme.spacingMd) {
            activeHeader
            if !executingBots.isEmpty {
                ForEach(executingBots.prefix(2)) { bot in
                    activeRow(bot)
                }
                if executingBots.count > 2 {
                    Text("+ \(executingBots.count - 2) more")
                        .font(FleetTheme.secondaryFont)
                        .foregroundStyle(theme.textSecondary)
                }
            } else if !recentWorkerBots.isEmpty {
                // A heartbeat proves recency, not execution (SPEC §7).
                ForEach(recentWorkerBots.prefix(2)) { bot in
                    recentWorkerRow(bot)
                }
            } else {
                Text("Live Bot activity is not available from these gateways.")
                    .font(FleetTheme.secondaryFont)
                    .foregroundStyle(theme.textSecondary)
                    .accessibilityIdentifier("fleet.dashboard.active.unavailable")
            }
        }
    }

    private func activeRow(_ bot: FleetBot) -> some View {
        NavigationLink(value: FleetScreen.botDetail(bot.route)) {
            HStack(spacing: FleetTheme.spacingMd) {
                BotAvatar(bot: bot, management: environment.botManagement)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bot.displayName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(theme.textPrimary)
                    Text(activeSubtitle(bot))
                        .font(FleetTheme.secondaryFont)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.fleetPressable)
        .accessibilityIdentifier("fleet.dashboard.active.row.\(bot.route.gatewayID.rawValue)#\(bot.route.profileSlug.rawValue)")
    }

    private func activeSubtitle(_ bot: FleetBot) -> String {
        let gatewayName = environment.gateway(for: bot.route.gatewayID)?.displayName
            ?? bot.route.gatewayID.rawValue
        let state: String
        switch bot.activity {
        case .working: state = "Working"
        case .thinking: state = "Thinking"
        case .usingTool: state = "Using tool"
        default: state = "Activity unknown"
        }
        // F1 (dogfood corrective pass): the Active Now subtitle is a
        // user-facing latest-session surface — derive it through the shared
        // presentation-only sanitizer. The stored `SessionSummary.preview` is
        // never mutated and never rendered raw.
        if let raw = bot.latestSession?.preview ?? bot.latestSession?.title,
           !raw.isEmpty {
            let readable = SessionPreviewText.humanReadable(raw)
            if !readable.isEmpty {
                return "\(state) · \(gatewayName) · \(readable)"
            }
        }
        return "\(state) · \(gatewayName)"
    }

    private func recentWorkerRow(_ bot: FleetBot) -> some View {
        NavigationLink(value: FleetScreen.botDetail(bot.route)) {
            HStack(spacing: FleetTheme.spacingMd) {
                BotAvatar(bot: bot, management: environment.botManagement)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bot.displayName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(theme.textPrimary)
                    Text("Recent worker activity · \(environment.gateway(for: bot.route.gatewayID)?.displayName ?? bot.route.gatewayID.rawValue)")
                        .font(FleetTheme.secondaryFont)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
            }
        }
        .buttonStyle(.fleetPressable)
        .accessibilityIdentifier("fleet.dashboard.active.recent.\(bot.route.gatewayID.rawValue)#\(bot.route.profileSlug.rawValue)")
    }

    // MARK: 3b. Live Operations (Live Ops v1 — primary concept when available)

    private var liveOperationsHeader: some View {
        Text("Running now")
            .font(FleetTheme.sectionHeaderFont)
            .foregroundStyle(theme.textSecondary)
            .accessibilityIdentifier("fleet.dashboard.liveOps.header")
    }

    private var nonIdleOperations: [LiveOperation] { liveOperations.filter(\.isActive) }
    private var idleOperationCount: Int { liveOperations.count - nonIdleOperations.count }

    @ViewBuilder
    private var liveReportingSetupSection: some View {
        let gateways = environment.liveOps.snapshot?.gateways.filter { $0.reportingSetup != .unknown } ?? []
        if !gateways.isEmpty {
            VStack(alignment: .leading, spacing: FleetTheme.spacingMd) {
                Text("Live reporting")
                    .font(FleetTheme.sectionHeaderFont)
                    .foregroundStyle(theme.textSecondary)
                    .accessibilityIdentifier("fleet.dashboard.liveOps.header")
                ForEach(gateways) { gateway in
                    reportingStatus(gateway)
                }
            }
        }
    }

    private func reportingStatus(_ gateway: LiveOpsGatewaySnapshot) -> some View {
        VStack(alignment: .leading, spacing: FleetTheme.spacingSm) {
            if environment.gateways.count > 1 {
                Text(environment.gateway(for: gateway.gatewayID)?.displayName ?? "Hermes gateway")
                    .font(FleetTheme.secondaryFont)
            }
            LiveOpsReportingStatusView(environment: environment, gatewayID: gateway.gatewayID)
        }
    }

    @ViewBuilder
    private var liveOperationsSection: some View {
        VStack(alignment: .leading, spacing: FleetTheme.spacingMd) {
            liveOperationsHeader
            ForEach(environment.liveOps.snapshot?.gateways.filter { $0.reportingSetup != .unknown || $0.observationNote != nil } ?? []) { gateway in
                reportingStatus(gateway)
            }
            if nonIdleOperations.isEmpty && idleOperationCount == 0 {
                Text(liveOpsSnapshot?.gateways.contains(where: { $0.reportingSetup == .required }) == true
                     ? "Set up reporting to see Desktop operations."
                     : "Nothing running right now.")
                    .font(FleetTheme.secondaryFont)
                    .foregroundStyle(theme.textSecondary)
                    .accessibilityIdentifier("fleet.dashboard.liveOps.empty")
            } else {
                ForEach(nonIdleOperations.prefix(4)) { operation in
                    liveOperationCard(operation)
                }
                if idleOperationCount > 0 {
                    Text("\(idleOperationCount) other session\(idleOperationCount == 1 ? " is" : "s are") idle")
                        .font(FleetTheme.secondaryFont)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityIdentifier("fleet.dashboard.liveOps.idleCount")
                }
            }
        }
    }

    private func liveOperationCard(_ operation: LiveOperation) -> some View {
        let stale = environment.liveOps.isStale(operation)
        return NavigationLink {
            LiveOperationDetailView(environment: environment, operation: operation)
        } label: {
            VStack(alignment: .leading, spacing: FleetTheme.spacingSm) {
                HStack(spacing: FleetTheme.spacingSm) {
                    statusPill(operation, stale: stale)
                    Text(operationTitle(operation))
                        .font(.body.weight(.semibold))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityHidden(true)
                }
                Text(operationSubtitle(operation, stale: stale))
                    .font(FleetTheme.secondaryFont)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                if !operation.preview.isEmpty {
                    Text(operation.preview)
                        .font(FleetTheme.secondaryFont)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(2)
                }
                TimelineView(.periodic(from: operation.startedAt, by: 60)) { _ in
                    Text(operationMetaLine(operation, stale: stale))
                        .font(FleetTheme.monoCaptionFont)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .padding(FleetTheme.spacingMd)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .overlay(
                RoundedRectangle(cornerRadius: FleetTheme.radiusCard)
                    .strokeBorder(theme.textMuted.opacity(0.15))
            )
        }
        .buttonStyle(.fleetPressable)
        .accessibilityIdentifier("fleet.dashboard.liveOps.operation.\(operation.id.gatewayID.rawValue)#\(sanitized(operation.id.runtimeSessionID))")
    }

    private func statusPill(_ operation: LiveOperation, stale: Bool) -> some View {
        let (label, color): (String, Color) = {
            if stale { return ("Stale", FleetTheme.statusNeutral) }
            if operation.isDelegating { return ("Delegating", FleetTheme.statusExecuting) }
            switch operation.status {
            case .working: return ("Working", FleetTheme.statusExecuting)
            case .starting: return ("Starting", FleetTheme.statusExecuting)
            case .waiting: return ("Waiting", FleetTheme.statusNeedsIntervention)
            case .idle: return ("Idle", FleetTheme.statusNeutral)
            case .unknown: return ("Unknown", FleetTheme.statusNeutral)
            }
        }()
        return Text(label)
            .font(FleetTheme.monoCaptionFont)
            .foregroundStyle(color)
            .padding(.horizontal, FleetTheme.spacingSm)
            .padding(.vertical, 2)
            .background(FleetTheme.statusPillTint(color), in: Capsule())
    }

    private func operationSubtitle(_ operation: LiveOperation, stale: Bool) -> String {
        let gateway = gatewayName(operation.id.gatewayID)
        let statusWord: String
        switch operation.status {
        case .working: statusWord = "Working"
        case .starting: statusWord = "Starting"
        case .waiting: statusWord = "Waiting"
        case .idle: statusWord = "Idle"
        case .unknown: statusWord = "Unknown"
        }
        let modelPart = operation.model.isEmpty ? "" : " · \(operation.model)"
        let activity = operation.isDelegating ? "Delegating" : statusWord
        let freshness = stale ? "Last known \(activity)" : activity
        return "\(freshness)\(modelPart) · \(gateway)"
    }

    private func operationMetaLine(_ operation: LiveOperation, stale: Bool) -> String {
        var parts: [String] = []
        if let subagents = operation.subagents {
            parts.append("\(subagents.count) subagent\(subagents.count == 1 ? "" : "s")")
        }
        let elapsed = FleetDashboardFormatting.relativeTime(from: operation.startedAt, since: now)
        parts.append(elapsed)
        if stale, let lastReported = environment.liveOps.lastReportedAt(operation) {
            parts.append("Last reported \(FleetDashboardFormatting.relativeTime(from: lastReported, since: now))")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: 4. Continue (this phone's recent-open index)

    private var continueHeader: some View {
        Text("Resume a conversation")
            .font(FleetTheme.sectionHeaderFont)
            .foregroundStyle(theme.textSecondary)
            .accessibilityIdentifier("fleet.dashboard.continue.header")
    }

    @ViewBuilder
    private var continueSection: some View {
        VStack(alignment: .leading, spacing: FleetTheme.spacingMd) {
            continueHeader
            let entries = continueEntries
            if entries.isEmpty {
                Text("No recent conversations on this iPhone")
                    .font(FleetTheme.secondaryFont)
                    .foregroundStyle(theme.textSecondary)
                    .accessibilityIdentifier("fleet.dashboard.continue.empty")
                // New conversation entry only when a usable target exists
                // (a roster bot). It picks an exact bot, never a name match.
                if let anyBot = environment.rosterSnapshot?.roster.allBots.first {
                    NavigationLink(value: FleetScreen.botDetail(anyBot.route)) {
                        Label("New conversation", systemImage: "square.and.pencil")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(theme.highlight)
                    }
                    .buttonStyle(.fleetPressable)
                    .accessibilityIdentifier("fleet.dashboard.continue.new")
                }
            } else {
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    continueRow(entry, index: index)
                }
            }
        }
    }

    /// Open the EXACT conversation by its source-qualified identity
    /// (Route + session id / room id) — never a re-search by title.
    private func continueDestination(for entry: FleetContinueIndexStore.Entry) -> FleetScreen? {
        let gatewayID = GatewayID(rawValue: entry.gatewayIDRaw)
        guard environment.gateways.contains(where: { $0.id == gatewayID }) else {
            return nil // removed source never resolves to another gateway
        }
        switch entry.kind {
        case .room:
            guard let provenance = entry.roomProvenance.flatMap({ RoomProvenance(rawValue: $0) }),
                  let key = entry.roomKey else { return nil }
            return .room(FleetRoomID(provenance: provenance, gatewayID: gatewayID, key: key))
        case .ordinaryConversation, .canonicalBotChat:
            guard let profile = entry.routeProfile, let sessionID = entry.sessionID else {
                return nil
            }
            let route = Route(gatewayID: gatewayID, profileSlug: ProfileSlug(rawValue: profile))
            return .conversation(route, sessionID: sessionID, canonical: entry.kind == .canonicalBotChat)
        }
    }

    /// Labels for a Continue row. Conversations re-resolve against the live
    /// session list (so a title the gateway assigned after the open shows up)
    /// and never fall back to the profile slug stored by older builds. Rooms
    /// keep their recorded labels.
    private func continueLabels(for entry: FleetContinueIndexStore.Entry) -> (title: String, subtitle: String) {
        guard entry.kind != .room, let profile = entry.routeProfile, let sessionID = entry.sessionID else {
            return (entry.title, entry.subtitle)
        }
        let gatewayID = GatewayID(rawValue: entry.gatewayIDRaw)
        let route = Route(gatewayID: gatewayID, profileSlug: ProfileSlug(rawValue: profile))
        let gatewayName = environment.gateway(for: gatewayID)?.displayName
            ?? entry.gatewayName ?? entry.gatewayIDRaw
        let botName = environment.botIncludingGhost(for: route).map { BotRosterPresentation.displayTitle(for: $0) }
            ?? entry.botName ?? profile
        let labels = FleetDashboardFormatting.continueLabels(
            session: environment.sessionsByRoute[route]?.first { $0.id == sessionID },
            storedSessionTitle: entry.sessionTitle,
            botName: botName,
            gatewayName: gatewayName)
        return (labels.title, labels.subtitle)
    }

    @ViewBuilder
    private func continueRow(_ entry: FleetContinueIndexStore.Entry, index: Int) -> some View {
        if let destination = continueDestination(for: entry) {
            NavigationLink(value: destination) {
                HStack(spacing: FleetTheme.spacingMd) {
                    VStack(alignment: .leading, spacing: 2) {
                        let labels = continueLabels(for: entry)
                        Text(labels.title)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(theme.textPrimary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("\(labels.subtitle) · \(FleetDashboardFormatting.relativeTime(from: entry.openedAt, since: now))")
                            .font(FleetTheme.secondaryFont)
                            .foregroundStyle(theme.textSecondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityHidden(true)
                }
            }
            .buttonStyle(.fleetPressable)
            .accessibilityIdentifier("fleet.dashboard.continue.row.\(index)")
        }
    }

    // MARK: 5. Gateways (compact rows; exceptions first; no endpoints)

    private var gatewaysHeader: some View {
        SectionHeader(title: "Gateways", destination: FleetScreen.gateways, actionTitle: "See all")
            .accessibilityIdentifier("fleet.dashboard.gateways.header")
    }

    private var orderedGateways: [FleetGateway] {
        // Exceptions first (anything not connected/loaded), then stable
        // registration order (SPEC §7 information priority rule 4).
        environment.gateways.partitioned { gateway in
            gatewayIsException(gateway)
        }
    }

    private func gatewayIsException(_ gateway: FleetGateway) -> Bool {
        if let outcome = environment.rosterSnapshot?.outcome(for: gateway.id) {
            if case .failed = outcome { return true }
            if case .loaded = outcome { return environment.displayedConnectionState(for: gateway.id) != .connected }
        }
        return environment.displayedConnectionState(for: gateway.id) != .connected
    }

    private var gatewaysSection: some View {
        VStack(alignment: .leading, spacing: FleetTheme.spacingMd) {
            gatewaysHeader
            VStack(spacing: FleetTheme.spacingSm) {
                ForEach(orderedGateways) { gateway in
                    gatewayRow(gateway)
                }
            }
            // Build 43: the Gateways tab is retired — Fleet owns gateway
            // management. This is the obvious first-class entry to the FULL
            // registry cockpit (add / edit / pair / connect / remove), not
            // buried behind the section header's "See all" affordance.
            NavigationLink(value: FleetScreen.gateways) {
                Label("Manage Gateways", systemImage: "server.rack")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, FleetTheme.spacingSm)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("fleet.dashboard.gateways.manage")
        }
    }

    private func gatewayRow(_ gateway: FleetGateway) -> some View {
        NavigationLink(value: FleetScreen.gatewayDetail(gateway.id)) {
            HStack(spacing: FleetTheme.spacingMd) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(gateway.displayName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(theme.textPrimary)
                    Text(gatewaySubtitle(gateway))
                        .font(FleetTheme.secondaryFont)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
                Text(gatewayStateLabel(gateway))
                    .font(FleetTheme.secondaryFont)
                    .foregroundStyle(theme.textSecondary)
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.fleetPressable)
        .accessibilityIdentifier("fleet.dashboard.gateway.\(gateway.id.rawValue)")
    }

    // MARK: Fleet strip (refinement Phase 2)

    /// One summary per machine, exceptions first (the Gateways order). Bots
    /// come from the live roster when it loaded, else the last-known cache;
    /// an unanswered roster stays unknown.
    private var machineSummaries: [FleetMachineSummary] {
        orderedGateways.map { gateway in
            var bots: [FleetBot] = []
            var known: Int?
            var lastKnown = false
            switch environment.rosterSnapshot?.outcome(for: gateway.id) {
            case .loaded:
                bots = environment.rosterSnapshot?.bots(on: gateway.id) ?? []
                known = bots.count
            case .failed:
                if let cached = environment.cachedBotsByGateway[gateway.id], !cached.isEmpty {
                    bots = cached
                    known = cached.count
                    lastKnown = true
                }
            case nil:
                break
            }
            return FleetMachineSummary(
                id: gateway.id,
                name: gateway.displayName,
                stateLabel: gatewayStateLabel(gateway),
                tone: gatewayTone(gateway),
                bots: bots,
                knownBotCount: known,
                isLastKnown: lastKnown)
        }
    }

    /// Tone for the strip's status dot, from the same classified state as
    /// `gatewayStateLabel` (the label always carries the meaning).
    private func gatewayTone(_ gateway: FleetGateway) -> FleetMachineTone {
        func tone(for status: GatewayStatus) -> FleetMachineTone {
            switch status {
            case .authenticationRequired: .needsYou
            case .unsupported, .degraded: .degraded
            default: .neutral
            }
        }
        switch environment.displayedConnectionState(for: gateway.id) {
        case .connected: return .connected
        case .connecting: return .connecting
        case .failed(let status): return tone(for: status)
        case .disconnected, .idle, nil:
            if case .failed(let status, _) = environment.rosterSnapshot?.outcome(for: gateway.id) {
                return tone(for: status)
            }
            return .neutral
        }
    }

    /// Connection state label — classified truth, never a guess.
    private func gatewayStateLabel(_ gateway: FleetGateway) -> String {
        switch environment.displayedConnectionState(for: gateway.id) {
        case .connected: return "Connected"
        case .connecting: return "Connecting"
        case .failed(let status):
            switch status {
            case .authenticationRequired: return "Sign in required"
            case .unsupported: return "Unsupported endpoint"
            case .degraded: return "Degraded"
            default: return "Offline"
            }
        case .disconnected, .idle, nil:
            // The maintained lifecycle may be idle while the LAST roster
            // probe still classified this gateway (SPEC §7: keep the two
            // observations distinguishable; the subtitle carries freshness).
            if let outcome = environment.rosterSnapshot?.outcome(for: gateway.id) {
                if case .failed(let status, _) = outcome {
                    switch status {
                    case .authenticationRequired: return "Sign in required"
                    case .unsupported: return "Unsupported endpoint"
                    case .degraded: return "Degraded"
                    default: return "Offline"
                    }
                }
            }
            return "Not checked"
        }
    }

    /// Known bot count + freshness for the row subtitle.
    private func gatewaySubtitle(_ gateway: FleetGateway) -> String {
        guard let snapshot = environment.rosterSnapshot else { return "Not checked yet" }
        switch snapshot.outcome(for: gateway.id) {
        case .loaded:
            let count = snapshot.bots(on: gateway.id).count
            return count == 0 ? "No Bots reported" : "\(count) Bots"
        case .failed:
            if let cached = environment.cachedBotsByGateway[gateway.id], !cached.isEmpty {
                return "\(cached.count) Bots · last known"
            }
            return "Bot count unavailable"
        case nil:
            return "Not checked"
        }
    }

    // MARK: 6. Connection history (secondary link; routine chatter lives there)

    /// DEV14: routine reconnect/disconnect observations no longer render on
    /// Home. A gateway that is down right now is surfaced by the status line
    /// and Needs your attention; the full history is one tap away.
    private var connectionHistoryLink: some View {
        NavigationLink(value: FleetScreen.activity) {
            HStack(spacing: FleetTheme.spacingMd) {
                Label("Connection history", systemImage: "clock.arrow.circlepath")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.highlight)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.fleetPressable)
        .accessibilityIdentifier("fleet.dashboard.activity.header")
    }

    // MARK: Empty fleet (no registered gateway)

    private var emptyFleetState: some View {
        VStack(alignment: .leading, spacing: FleetTheme.spacingMd) {
            FleetGlanceFact(value: "No gateways", label: "Connected", id: "fleet.dashboard.glance.connected")
            Text("Add a Hermes server in Gateways to see your fleet here.")
                .font(FleetTheme.secondaryFont)
                .foregroundStyle(theme.textSecondary)
            NavigationLink(value: FleetScreen.gateways) {
                Label("Add Gateway", systemImage: "plus")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(theme.highlight)
            }
            .buttonStyle(.fleetPressable)
            .accessibilityIdentifier("fleet.dashboard.empty.add")
        }
        // NOTE: no container-level accessibilityIdentifier (see glance strip).
    }

    // MARK: helpers

    private func sanitized(_ id: String) -> String {
        id.replacingOccurrences(of: "|", with: ".")
    }
}

extension Array {
    /// Stable partition (order preserved within each side).
    fileprivate func partitioned(by predicate: (Element) -> Bool) -> [Element] {
        var first: [Element] = []
        var second: [Element] = []
        for element in self {
            if predicate(element) { first.append(element) } else { second.append(element) }
        }
        return first + second
    }
}

#if DEBUG
#Preview("Dashboard — empty fleet") {
    NavigationStack {
        FleetDashboardView(
            environment: AppEnvironment(
                registry: PreviewRegistry(),
                roster: PreviewRoster(),
                cache: try! SwiftDataCacheStore.makeInMemory(),
                sessionList: PreviewSessionList(),
                connectionFactory: { gateway, _ in PreviewConnection(gatewayID: gateway.id) },
                health: PreviewHealthAccumulator()
            )
        )
    }
    .preferredColorScheme(.dark)
}

private struct PreviewConnection: GatewayConnectivityProviding {
    let gatewayID: GatewayID
    var status: GatewayStatus { .offline }
    func adoptedReady() async -> GatewayReadyAdoption? { nil }
    func connect() async throws {}
    func disconnect() async {}
    func currentGateway() async -> FleetGateway {
        FleetGateway(id: gatewayID, displayName: gatewayID.rawValue, endpoint: nil)
    }
}

private struct PreviewRegistry: GatewayRegistryManaging {
    func allGateways() async -> [FleetGateway] { [] }
    func gateway(for id: GatewayID) async -> FleetGateway? { nil }
    func addGateway(_ registration: GatewayRegistration) async throws -> FleetGateway {
        FleetGateway(
            id: registration.id ?? GatewayID(rawValue: "preview-\(registration.displayName)"),
            displayName: registration.displayName,
            endpoint: registration.endpoint
        )
    }
    func updateGateway(_ id: GatewayID, edits: GatewayEdit) async throws -> FleetGateway {
        FleetGateway(id: id, displayName: "preview", endpoint: nil)
    }
    func removeGateway(_ id: GatewayID) async throws {}
    func testConnection(to id: GatewayID) async throws -> GatewayTestResult {
        GatewayTestResult(status: .offline)
    }
    func saveCredential(_ credential: GatewayCredential, for id: GatewayID) async throws {}
    func clearCredential(for id: GatewayID) async throws {}
    func hasCredential(for id: GatewayID) async -> Bool { false }
    func restorePersistedGateways() async throws -> [FleetGateway] { [] }
}

private struct PreviewRoster: FleetRosterProviding {
    func refreshRoster() async -> FleetRosterSnapshot {
        FleetRosterSnapshot()
    }
}

private struct PreviewSessionList: SessionListProviding {
    func fetchSessions(for route: Route, limit: Int) async throws -> [SessionSummary] { [] }
}

private struct PreviewHealthAccumulator: ConnectionHealthAccumulating {
    func record(_ event: ConnectionHealthEvent, for gatewayID: GatewayID) async {}
    func snapshot() async -> [GatewayID: GatewayHealthStats] { [:] }
    func stats(for gatewayID: GatewayID) async -> GatewayHealthStats? { nil }
    func rehydrate(gatewayIDs: [GatewayID]) async {}
    func forget(gatewayID: GatewayID) async {}
}
#endif
