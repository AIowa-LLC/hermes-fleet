import FleetCore
import SwiftUI

/// Settings for push notifications: the switch, the relay URL, and where each
/// gateway stands.
struct PushNotificationsSettingsSection: View {
    let controller: PushNotificationsController
    let gatewayNames: [GatewayID: String]
    @Environment(\.fleetTheme) private var theme
    @State private var notice: String?
    @State private var toggleRefresh = 0
    @State private var relayDraft = ""
    @FocusState private var relayFocused: Bool

    var body: some View {
        Section {
            Toggle(isOn: Binding(
                get: { _ = toggleRefresh; return controller.isEnabled },
                set: { newValue in Task { await apply(newValue) } }
            )) {
                Label("Push notifications", systemImage: "app.badge")
                    .foregroundStyle(theme.textPrimary)
            }
            .accessibilityIdentifier("fleet.settings.push.toggle")

            TextField(relayPlaceholder, text: $relayDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textContentType(.URL)
                .focused($relayFocused)
                .submitLabel(.done)
                .onSubmit { controller.setRelayOverride(relayDraft) }
                .onChange(of: relayFocused) { _, focused in
                    if !focused, relayDraft != controller.relayOverrideText {
                        controller.setRelayOverride(relayDraft)
                    }
                }
                .foregroundStyle(theme.textPrimary)
                .accessibilityLabel("Push relay URL")
                .accessibilityIdentifier("fleet.settings.push.relay")

            if controller.isEnabled {
                if let line = phaseLine {
                    Text(line)
                        .font(.caption)
                        .foregroundStyle(phaseIsProblem ? FleetTheme.statusNeedsIntervention : theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("fleet.settings.push.phase")
                }
                ForEach(statusRows, id: \.id) { row in
                    HStack {
                        Text(row.name)
                            .foregroundStyle(theme.textPrimary)
                        Spacer()
                        Text(row.status)
                            .font(.caption)
                            .foregroundStyle(row.ok ? FleetTheme.statusOnline : FleetTheme.statusNeedsIntervention)
                    }
                    .accessibilityElement(children: .combine)
                }
            }

            if let notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(FleetTheme.statusNeedsIntervention)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("fleet.settings.push.notice")
            }
        } header: {
            Text("Push")
                .foregroundStyle(theme.textSecondary)
        } footer: {
            Text(footerText)
                .foregroundStyle(theme.textSecondary)
        }
        .onAppear { relayDraft = controller.relayOverrideText }
    }

    private var relayPlaceholder: String {
        controller.defaultRelayURL == nil ? "Relay URL (https://…)" : "Relay URL (built-in)"
    }

    private var footerText: String {
        var text = "Get notified about approvals, questions and finished tasks even when "
            + "Hermes Fleet is closed. Each Hermes computer needs Fleet Live Reporting with "
            + "push turned on. Notifications are sealed for this iPhone, so the relay and "
            + "Apple only see that something happened."
        if controller.relayOverrideIsInvalid {
            text += " The relay URL must start with https://."
        }
        return text
    }

    private var phaseIsProblem: Bool {
        switch controller.phase {
        case .permissionDenied, .tokenFailed, .needsRelay: true
        default: false
        }
    }

    private var phaseLine: String? {
        switch controller.phase {
        case .off, .ready: nil
        case .waitingForToken: "Waiting for iOS to set up push…"
        case .permissionDenied: "Notifications are off for Hermes Fleet in iOS Settings."
        case .tokenFailed: "iOS could not set up push for this build."
        case .needsRelay: "Add a relay URL to finish setting up push."
        case .registering: "Connecting to your Hermes computers…"
        }
    }

    private struct StatusRow {
        let id: GatewayID
        let name: String
        let status: String
        let ok: Bool
    }

    private var statusRows: [StatusRow] {
        controller.statuses
            .map { id, status in
                StatusRow(id: id, name: gatewayNames[id] ?? id.rawValue,
                          status: Self.text(for: status), ok: status == .registered)
            }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func text(for status: PushGatewayStatus) -> String {
        switch status {
        case .registered: "On"
        case .pluginMissing: "Needs Fleet Live Reporting"
        case .pushUnavailable: "Push is off on that computer"
        case .authFailed: "Sign-in refused"
        case .tooManyDevices: "Too many devices"
        case .relayFailed: "Relay refused"
        case .unreachable: "Can't reach it, will retry"
        }
    }

    private func apply(_ enabled: Bool) async {
        notice = nil
        let accepted = await controller.setEnabled(enabled)
        if enabled && !accepted {
            notice = "Notifications are off for Hermes Fleet in iOS Settings. Turn them on there first."
        }
        toggleRefresh += 1
    }
}
