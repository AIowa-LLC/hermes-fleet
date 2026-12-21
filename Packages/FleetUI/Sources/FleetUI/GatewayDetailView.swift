import SwiftUI
import FleetCore

/// FOS-2 (SPEC §8) — the machine cockpit. Identity, honest coverage, the
/// machine-owned Needs You item, current work, and dense resource rows —
/// all sharing one explicit gateway.
struct GatewayDetailView: View {
    @Environment(\.fleetTheme) private var theme
    let environment: AppEnvironment
    let gatewayID: GatewayID
    @State private var authGatewayID: GatewayID?
    @State private var operationError: String?
    @State private var terminalGatewayID: GatewayID?

    private var gateway: FleetGateway? { environment.gateway(for: gatewayID) }
    private var connectionState: GatewayConnectionState { environment.displayedConnectionState(for: gatewayID) ?? .idle }
    private var needsAuth: Bool {
        if case .failed(.authenticationRequired) = connectionState { return true }
        return false
    }

    /// Known Bots: live roster answer, else retained last-known ghosts
    /// (labeled), else honestly unknown. Unknown stays unknown.
    private var bots: [FleetBot] {
        let live = environment.bots(on: gatewayID)
        return live.isEmpty ? environment.cachedBotsByGateway[gatewayID] ?? [] : live
    }
    private var working: [FleetBot] {
        bots.filter { [.working, .thinking, .usingTool].contains($0.activity) && environment.botPresence(for: $0.route) == .reachable }
    }
    private var observed: Int {
        bots.filter { $0.activity != .unknown && environment.botPresence(for: $0.route) == .reachable }.count
    }

    var body: some View {
        if let gateway {
            List {
                identitySection(gateway)
                if needsAuth {
                    Section {
                        Button {
                            authGatewayID = gatewayID
                        } label: {
                            Label("Sign in to this gateway", systemImage: "key")
                        }
                        .accessibilityIdentifier("fleet.gateway-detail.signin.\(gatewayID.rawValue)")
                    } header: {
                        Text("Needs You")
                    } footer: {
                        Text(environment.localCredentialFailures.contains(gatewayID)
                             ? GatewayConnectionCopy.localCredentialDetail
                             : "Sign-in is required before this phone can connect.")
                    }
                }
                Section {
                    contextualConnectionControls
                }
                workingSection
                Section("Live Operations") {
                    LiveOpsReportingStatusView(environment: environment, gatewayID: gatewayID)
                }
                Section("Resources") {
                    resource("Bots", "cpu", .bots(gatewayID), "bots")
                    resource("Groups", "person.3", .gatewayGroups(gatewayID), "groups")
                    resource("Projects", "folder", .projects(gatewayID), "projects")
                    resource("Kanban", "rectangle.split.3x1", .gatewayKanban(gatewayID), "kanban")
                    resource("Schedules", "calendar", .cron(gatewayID), "cron")
                    resource("Skills", "sparkles", .skills(gatewayID), "skills")
                    resource("Memory", "point.3.connected.trianglepath.dotted", .memoryGraph(gatewayID), "memory")
                    if environment.terminal != nil {
                        Button {
                            terminalGatewayID = gatewayID
                        } label: {
                            Label("Terminal", systemImage: "apple.terminal")
                        }
                        .accessibilityIdentifier("fleet.gateway-detail.\(gatewayID.rawValue).terminal")
                    }
                }
                // RC-84 P1: the honest capability/compatibility report —
                // detected from real probes, collapsed by default.
                Section {
                    DisclosureGroup {
                        capabilityRows
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Detected capabilities")
                            Text(capabilitySummary)
                                .font(.footnote)
                                .foregroundStyle(theme.textSecondary)
                        }
                    }
                    // `.contain` keeps the capability ROWS' own identifiers
                    // queryable (the compact-header pattern; without it the
                    // group id propagates onto every row's AX element).
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("fleet.gateway-detail.\(gatewayID.rawValue).capabilities")
                } footer: {
                    Text("Detected from this phone's actual gateway probes and observations — never assumed because a screen exists. Unprobed items stay Unknown.")
                }
                Section {
                    resource("Connection", "network", .gatewayConnection(gatewayID), "connection")
                } footer: {
                    Text("Connection controls affect this phone's connection. Bots continue on the gateway.")
                }
            }
            .navigationTitle(gateway.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $authGatewayID) { id in
                GatewayAuthSheet(environment: environment, gatewayID: id)
            }
            .fullScreenCover(item: $terminalGatewayID) { id in
                if let services = environment.terminal {
                    FleetTerminalScreen(
                        services: services,
                        gatewayID: id,
                        gatewayName: gateway.displayName,
                        suggestedHost: TerminalHostRules.suggestedHost(for: gateway.endpoint)
                    )
                }
            }
            .alert("Connection action failed", isPresented: Binding(
                get: { operationError != nil },
                set: { if !$0 { operationError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(operationError ?? "")
            }
            .accessibilityIdentifier("fleet.gateway-detail.\(gatewayID.rawValue)")
            .task {
                environment.liveOps.beginObserving(.gateway(gatewayID))
                defer { environment.liveOps.endObserving(.gateway(gatewayID)) }
                try? await Task.sleep(for: .seconds(3600 * 24))
            }
        }
    }

    // MARK: Identity + honest coverage (§8 items 1–2)

    private func identitySection(_ gateway: FleetGateway) -> some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "server.rack")
                    .font(.title3)
                    .foregroundStyle(theme.textSecondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(gateway.displayName).font(.headline)
                    Text(GatewayConnectionCopy.label(
                        connectionState,
                        localCredentialProblem: environment.localCredentialFailures.contains(gatewayID)))
                        .font(.subheadline)
                        .foregroundStyle(connectionState == .connected ? FleetTheme.statusOnline : theme.textSecondary)
                    Text(gateway.endpoint.map(Redaction.redactedURL) ?? "Endpoint not configured")
                        .font(.footnote)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .accessibilityIdentifier("fleet.gateway-detail.identity.\(gatewayID.rawValue)")
            LabeledContent("Known Bots") {
                switch environment.rosterSnapshot?.outcome(for: gatewayID) {
                case .loaded(let count): Text("\(count)").font(.body.monospacedDigit())
                default:
                    Text(bots.isEmpty ? "Unknown" : "\(bots.count) · last known")
                        .font(.body.monospacedDigit())
                        .foregroundStyle(theme.textSecondary)
                }
            }
            LabeledContent("Active") {
                if observed == 0 {
                    Text("Unknown").foregroundStyle(theme.textSecondary)
                } else {
                    Text("\(working.count) active · \(observed) of \(bots.count) observed").font(.footnote)
                }
            }
            .accessibilityIdentifier("fleet.gateway-detail.activity-coverage")
            Text("Attention coverage is limited to observed Bots and Groups on this gateway.")
                .font(.footnote)
                .foregroundStyle(theme.textSecondary)
        }
    }

    // MARK: Contextual connection controls (§8: Connect / Sign In / Retry)

    @ViewBuilder
    private var contextualConnectionControls: some View {
        // Primary contextual action only. Disconnect/Reconnect and full
        // diagnostics live under Connection — copy never says "stop machine
        // or Bots".
        switch connectionState {
        case .idle, .disconnected:
            Button {
                Task { await environment.connect(to: gatewayID) }
            } label: {
                Label("Connect", systemImage: "bolt")
            }
            .accessibilityIdentifier("fleet.gateway-detail.connect.\(gatewayID.rawValue)")
        case .connecting:
            Label("Connecting…", systemImage: "hourglass")
                .foregroundStyle(theme.textSecondary)
        case .connected:
            NavigationLink(value: FleetScreen.gatewayConnection(gatewayID)) {
                Label("Connection", systemImage: "network")
            }
            .accessibilityIdentifier("fleet.gateway-detail.connection-link.\(gatewayID.rawValue)")
        case .failed(.authenticationRequired):
            Button {
                authGatewayID = gatewayID
            } label: {
                Label("Sign In", systemImage: "key")
            }
            .accessibilityIdentifier("fleet.gateway-detail.signin.\(gatewayID.rawValue)")
        case .failed:
            Button {
                Task { await environment.connect(to: gatewayID) }
            } label: {
                Label("Retry Connection", systemImage: "arrow.clockwise")
            }
            .accessibilityIdentifier("fleet.gateway-detail.retry.\(gatewayID.rawValue)")
        }
    }

    // MARK: Working here (§8 item 4 — max 3 known executing Bots)

    @ViewBuilder
    private var workingSection: some View {
        if !working.isEmpty {
            Section("Working here") {
                ForEach(working.prefix(3)) { bot in
                    NavigationLink(value: FleetScreen.botDetail(bot.route)) {
                        LabeledContent(bot.displayName, value: bot.activity.rawValue)
                    }
                    .accessibilityIdentifier("fleet.gateway-detail.working.\(bot.route.id)")
                }
                if working.count > 3 {
                    Text("+ \(working.count - 3) more")
                        .font(.footnote)
                        .foregroundStyle(theme.textSecondary)
                }
            }
        } else {
            Section {
                Text("Activity unknown — no current execution observations for this gateway.")
                    .font(.footnote)
                    .foregroundStyle(theme.textSecondary)
            } header: { Text("Working here") }
        }
    }

    // MARK: Capability report (RC-84 P1)

    /// Everything the report may truthfully read, from state this phone
    /// already gathered — no network work here.
    private var capabilityEvidence: GatewayCapabilityEvidence {
        let advertised = environment.testResults[gatewayID]?.capabilities.allStrings
            ?? environment.rosterSnapshot?.roster.gateways[gatewayID]?.capabilities
            ?? []
        return GatewayCapabilityEvidence(
            advertisedCapabilities: advertised,
            groupsCreate: groupsCreateTruth,
            rosterOutcome: environment.rosterSnapshot?.outcome(for: gatewayID))
    }

    /// The persisted gateway-level `groups.capabilities` probe result
    /// (absence = never probed → unknown, fail closed).
    private var groupsCreateTruth: GroupsCreateCapability {
        guard let probed = environment.canCreateRoomsByGateway[gatewayID] else { return .unknown }
        return probed ? .supported : .unsupported
    }

    private var capabilitySummary: String {
        GatewayCapabilityReport.summary(GatewayCapabilityReport.rows(capabilityEvidence))
    }

    @ViewBuilder
    private var capabilityRows: some View {
        let rows = GatewayCapabilityReport.rows(capabilityEvidence)
        ForEach(rows) { row in
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(row.feature.title)
                    Spacer()
                    Text(row.availability.label)
                        .font(.footnote)
                        .foregroundStyle(theme.textSecondary)
                }
                if let reason = row.availability.reason {
                    Text(reason)
                        .font(.footnote)
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("fleet.gateway-detail.\(gatewayID.rawValue).capability.\(row.feature.rawValue)")
        }
    }

    @ViewBuilder
    private func resource(_ title: String, _ icon: String, _ screen: FleetScreen, _ key: String) -> some View {
        // Build 41 §6: Kanban routes through the owning tab (not a local
        // push) — Kanban owns the Kanban experience.
        if case .gatewayKanban = screen {
            Button {
                environment.requestScreen(screen)
            } label: {
                Label(title, systemImage: icon)
            }
            .accessibilityIdentifier("fleet.gateway-detail.\(gatewayID.rawValue).\(key)")
        } else {
            NavigationLink(value: screen) { Label(title, systemImage: icon) }
                .accessibilityIdentifier("fleet.gateway-detail.\(gatewayID.rawValue).\(key)")
        }
    }
}

/// §8 connection-state vocabulary shared by the cockpit and Connection rows.
enum GatewayConnectionCopy {
    /// #214: three causes, three labels — unreachable, the gateway asking for
    /// sign-in, and a credential problem on this phone never share copy.
    static func label(_ state: GatewayConnectionState, localCredentialProblem: Bool = false) -> String {
        if localCredentialProblem, state == .failed(.authenticationRequired) {
            return "Credential missing on this phone"
        }
        return switch state {
        case .idle: "Not checked"
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .disconnected: "Disconnected"
        case .failed(.authenticationRequired): "Sign in required"
        case .failed(.unsupported): "Unsupported endpoint"
        case .failed(.degraded): "Degraded"
        case .failed: "Unavailable from this phone"
        }
    }

    static let localCredentialDetail = "This phone's saved credential for this gateway is missing or unreadable. Sign in again, or remove the gateway and pair it with a new invitation."
}

/// §8 child: Groups hosted on (or replicated into view for) one gateway.
struct GatewayGroupsView: View {
    @Environment(\.fleetTheme) private var theme
    let environment: AppEnvironment
    let gatewayID: GatewayID
    var body: some View {
        List {
            if environment.rooms(for: gatewayID).isEmpty {
                Text("No Groups observed on this gateway. Refresh Bots to check again.")
                    .foregroundStyle(theme.textSecondary)
            }
            ForEach(environment.rooms(for: gatewayID), id: \.id) { room in
                NavigationLink(value: FleetScreen.room(room.id)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(room.name)
                        Text(room.id.provenance == .desktopLegacy ? "Managed by Hermes Desktop · read only" : "Hosted Group")
                            .font(.footnote)
                            .foregroundStyle(theme.textSecondary)
                    }
                }
                .accessibilityIdentifier("fleet.gateway-groups.row.\(room.id.key)")
            }
        }
        .navigationTitle("Groups")
        .navigationBarTitleDisplayMode(.inline)
    }
}
