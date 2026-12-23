import Foundation
import FleetCore
import SwiftUI

/// ADR-0011 — Settings is a first-class tab (Build 43) restructured into the
/// ChatGPT anatomy: quick Theme value-pickers at the top, "App settings"
/// chevron rows pushing sub-screens (`FleetScreen.settingsSecurity` /
/// `.settingsData` — the Settings stack is typed `[FleetScreen]`, so the
/// sub-routes are Settings-owned FleetScreen cases), and the always-
/// reachable server enrollment door. Version, legal, and support live in
/// the About tab (`FleetAboutView`). No invented preferences (SPEC §12):
/// every control maps to implemented behavior.
public struct FleetSettingsView: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    private let appearanceController: FleetAppearanceController
    private let themeController: FleetThemeController
    /// Refinement Phase 3: nil omits the App Icon row (previews, tests).
    private let appIconController: FleetAppIconController?
    /// Dogfood round 2 (ADR-0011): the About row selects the About TAB
    /// (the drawer circle is retired — Settings is About's entry point).
    private let onSelectAbout: () -> Void
    /// Dogfood r4 (decision 6): Manage Gateways is duplicated into Settings
    /// — routes via open(.gateways), which selects the Fleet tab and pushes
    /// the registry cockpit (the Command Center routing contract).
    private let onOpenGateways: () -> Void
    /// P0-A: the runtime, used by the "Report a Problem" row to assemble the
    /// sanitized diagnostics report. Optional — previews and non-runtime
    /// call sites pass nil and the row is omitted (the
    /// `FleetSettingsDataView` pattern).
    private let environment: AppEnvironment?

    /// Opens owner enrollment for an additional server.
    @State private var showingOwnerEnrollment = false
    /// P0-A: presents the "Report a Problem" diagnostics report sheet.
    @State private var showingDiagnosticsReport = false
    @Environment(\.fleetTheme) private var theme

    public init(appearanceController: FleetAppearanceController = FleetAppearanceController.shared,
                themeController: FleetThemeController = FleetThemeController.shared,
                appIconController: FleetAppIconController? = FleetAppIconController.shared,
                onSelectAbout: @escaping () -> Void = {},
                onOpenGateways: @escaping () -> Void = {},
                environment: AppEnvironment? = nil) {
        self.appearanceController = appearanceController
        self.themeController = themeController
        self.appIconController = appIconController
        self.onSelectAbout = onSelectAbout
        self.onOpenGateways = onOpenGateways
        self.environment = environment
    }

    /// Gateway names for the push status rows, by id.
    private var gatewayNames: [GatewayID: String] {
        Dictionary((environment?.gateways ?? []).map { ($0.id, $0.displayName) },
                   uniquingKeysWith: { first, _ in first })
    }

    public var body: some View {
        Form {
            if let recoveryMessage = environment?.ownerEnrollmentRecoveryMessage {
                Section("Phone enrollment cleanup") {
                    Text(recoveryMessage)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityIdentifier("fleet.settings.enrollment-recovery-message")
                    Button("Retry cleanup") {
                        Task { await environment?.retryOwnerEnrollmentRecovery() }
                    }
                    .accessibilityIdentifier("fleet.settings.enrollment-recovery-retry")
                }
            }
            // ADR-0011 W2: Appearance collapses to ONE Menu row (ChatGPT
            // value-picker anatomy). Same options, same immediate apply
            // through FleetAppearanceController.shared; the identifier
            // `fleet.settings.appearance` is KEPT (contract continuity).
            Section {
                Menu {
                    ForEach(FleetAppearance.allCases) { appearance in
                        Button {
                            appearanceController.selection = appearance
                        } label: {
                            if appearance == appearanceController.selection {
                                Label(appearance.label, systemImage: "checkmark")
                            } else {
                                Text(appearance.label)
                            }
                        }
                    }
                } label: {
                    let layout = typeSize.isAccessibilitySize
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                        : AnyLayout(HStackLayout())
                    layout {
                        Label("Appearance", systemImage: "circle.lefthalf.filled")
                            .foregroundStyle(theme.textPrimary)
                        if !typeSize.isAccessibilitySize { Spacer() }
                        HStack(spacing: 6) {
                            Text(appearanceController.selection.label)
                                .foregroundStyle(theme.textSecondary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                                .foregroundStyle(theme.textSecondary)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .accessibilityLabel("Appearance, \(appearanceController.selection.label)")
                .accessibilityIdentifier("fleet.settings.appearance")

                // Refinement Phase 3: curated themes (each contrast-gated
                // in both appearances) replace the eight-color accent set,
                // plus the alternate app icon.
                FleetThemeMenuRow(controller: themeController)
                if let appIconController, appIconController.supportsAlternateIcons {
                    FleetAppIconMenuRow(controller: appIconController)
                }
            } header: {
                Text("Theme")
                    .foregroundStyle(theme.textSecondary)
            }

            // ADR-0011 W3/W4: App settings is a chevron group — Security
            // and Data & Storage push sub-screens on the Settings stack.
            Section {
                NavigationLink(value: FleetScreen.settingsSecurity) {
                    Label("Security", systemImage: "faceid")
                        .foregroundStyle(theme.textPrimary)
                }
                .accessibilityIdentifier("fleet.settings.security")
                // Dogfood r4: gateway management duplicated from the Fleet
                // dashboard into Settings (App settings group).
                Button {
                    onOpenGateways()
                } label: {
                    Label("Manage Gateways", systemImage: "server.rack")
                        .foregroundStyle(theme.textPrimary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("fleet.settings.gateways")
                NavigationLink(value: FleetScreen.settingsData) {
                    Label("Data & Storage", systemImage: "externaldrive")
                        .foregroundStyle(theme.textPrimary)
                }
                .accessibilityIdentifier("fleet.settings.data")
                // P0-A: the diagnostics door. Rendered only when the
                // runtime is available (previews pass nil).
                if let environment {
                    Button {
                        showingDiagnosticsReport = true
                    } label: {
                        Label("Report a Problem", systemImage: "exclamationmark.bubble")
                            .foregroundStyle(theme.textPrimary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("fleet.settings.report-problem")
                    .sheet(isPresented: $showingDiagnosticsReport) {
                        DiagnosticsReportSheet(environment: environment)
                    }
                }
            } header: {
                Text("App settings")
                    .foregroundStyle(theme.textSecondary)
            }

            // B3: approval notifications (opt-in). Only with a runtime.
            if let environment {
                InboxNotificationsSettingsSection(coordinator: environment.inboxNotifications)
            }

            // Hidden in builds with no push relay (see `isOffered`).
            if let push = environment?.pushNotifications, push.isOffered {
                PushNotificationsSettingsSection(controller: push, gatewayNames: gatewayNames)
            }

            if let environment {
                Section {
                    Button {
                        showingOwnerEnrollment = true
                    } label: {
                        Label("Connect Another Server", systemImage: "server.rack")
                            .foregroundStyle(theme.textPrimary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("fleet.settings.connect-server")
                } header: {
                    Text("Servers")
                        .foregroundStyle(theme.textSecondary)
                } footer: {
                    Text("Scan a pairing QR from the Hermes server you want to add.")
                        .foregroundStyle(theme.textSecondary)
                }
            }

            // ADR-0011 W8: version + legal + support rows moved to the
            // About tab (FleetAboutView) — retired ids are pinned by
            // source guards in the hosted composition tests.
            //
            // Dogfood round 2: the About tab's entry point is HERE (the
            // drawer circle is retired). The chevron reads as "more"; the
            // row selects the About tab.
            Section {
                // Same Button shape as the established Settings rows
                // (trailing-closure action, single Label, .plain style) —
                // the HStack/Spacer/chevron label variant did not fire in
                // Form on iOS 26 (measured: action never invoked).
                Button {
                    onSelectAbout()
                } label: {
                    Label("About", systemImage: "info.circle")
                        .foregroundStyle(theme.textPrimary)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("fleet.settings.about")
                FleetSupportLinkRow(identifier: "fleet.settings.project-support")
            } header: {
                Text("About")
                    .foregroundStyle(theme.textSecondary)
            } footer: {
                Text("Version, terms, privacy, and project links.")
                    .foregroundStyle(theme.textSecondary)
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.background.ignoresSafeArea())
        .tint(theme.highlight)
        .navigationTitle("Settings")
        .accessibilityIdentifier("fleet.settings")
        .sheet(isPresented: $showingOwnerEnrollment) {
            if let environment {
                AdditionalGatewaySheet(environment: environment)
            }
        }
    }
}

/// ADR-0011 W3: the Security sub-screen — the App Lock toggle and its real
/// biometric/passcode behavior, unchanged from the pre-restructure surface.
public struct FleetSettingsSecurityView: View {
    private let controller: AppLockController
    @Environment(\.fleetTheme) private var theme
    /// P0.2b: inline feedback when turning App Lock off was cancelled/failed,
    /// and a counter that forces the toggle to re-render to its real value.
    @State private var lockNotice: String?
    @State private var toggleRefresh = 0
    @State private var carPlayNotice: String?

    public init(controller: AppLockController) {
        self.controller = controller
    }

    public var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(
                    get: { _ = toggleRefresh; return controller.isEnabled },
                    set: { newValue in Task { await applyLockToggle(newValue) } }
                )) {
                    Label("App Lock", systemImage: "faceid")
                        .foregroundStyle(theme.textPrimary)
                }
                .disabled(controller.isVerifyingSetting)
                .accessibilityIdentifier("fleet.settings.app-lock.toggle")
                .accessibilityHint(controller.isEnabled
                    ? "Turning off asks for Face ID or your device passcode"
                    : "Turn on to require Face ID or your device passcode at launch")
                if let lockNotice {
                    Text(lockNotice)
                        .font(.caption)
                        .foregroundStyle(FleetTheme.statusNeedsIntervention)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("fleet.settings.app-lock.notice")
                }
            } footer: {
                Text("Require Face ID (or your device passcode) to unlock "
                     + "Hermes Fleet when the app opens. Stored gateway "
                     + "credentials stay protected by the Keychain. App Lock also hides "
                     + "app contents in the app switcher.")
                    .foregroundStyle(theme.textSecondary)
            }

            if controller.isEnabled {
                Section {
                    Toggle(isOn: Binding(
                        get: { _ = toggleRefresh; return controller.allowsCarPlayWhileLocked },
                        set: { newValue in Task { await applyCarPlayToggle(newValue) } }
                    )) {
                        Label("CarPlay While Locked", systemImage: "car")
                            .foregroundStyle(theme.textPrimary)
                    }
                    .disabled(controller.isVerifyingSetting)
                    .accessibilityIdentifier("fleet.settings.carplay-while-locked.toggle")
                    if let carPlayNotice {
                        Text(carPlayNotice)
                            .font(.caption)
                            .foregroundStyle(FleetTheme.statusNeedsIntervention)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("fleet.settings.carplay-while-locked.notice")
                    }
                } footer: {
                    Text("App Lock locks Hermes Fleet whenever your iPhone leaves the app, "
                         + "which is how it sits in a car. Turn this on to talk to your agent "
                         + "in CarPlay anyway. Replies in the car are spoken, never shown.")
                        .foregroundStyle(theme.textSecondary)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.background.ignoresSafeArea())
        .tint(theme.highlight)
        .navigationTitle("Security")
        .accessibilityIdentifier("fleet.settings.security.screen")
    }

    /// Turning App Lock off needs a fresh presence check; a cancelled or
    /// failed check leaves it on and says so inline.
    @MainActor
    private func applyLockToggle(_ enabled: Bool) async {
        lockNotice = nil
        let result = await controller.requestSetEnabled(enabled)
        if let message = PresenceFeedback.message(for: result, action: .turnOffAppLock) {
            lockNotice = message
            AccessibilityNotification.Announcement(message).post()
        }
        toggleRefresh += 1
    }

    /// Turning CarPlay-while-locked on needs a fresh presence check; a
    /// cancelled or failed check leaves it off and says so inline.
    @MainActor
    private func applyCarPlayToggle(_ allowed: Bool) async {
        carPlayNotice = nil
        let result = await controller.requestSetCarPlayWhileLocked(allowed)
        if let message = PresenceFeedback.message(for: result, action: .allowCarPlayWhileLocked) {
            carPlayNotice = message
            AccessibilityNotification.Announcement(message).post()
        }
        toggleRefresh += 1
    }
}

/// ADR-0011 W4: the Data & Storage sub-screen — the destructive cache-clear
/// action, its confirmation dialog, and failure alert, unchanged from the
/// pre-restructure surface.
public struct FleetSettingsDataView: View {
    private let environment: AppEnvironment?
    @State private var showingCacheClearConfirmation = false
    @State private var cacheClearFailed = false
    @State private var cacheClearError = ""
    @State private var clearingCache = false
    @Environment(\.fleetTheme) private var theme

    public init(environment: AppEnvironment? = nil) {
        self.environment = environment
    }

    public var body: some View {
        Form {
            Section {
                if environment != nil {
                    Button("Delete Local Cache", role: .destructive) {
                        showingCacheClearConfirmation = true
                    }
                    .disabled(clearingCache)
                    .accessibilityIdentifier("fleet.settings.delete-local-cache")
                }
            } footer: {
                Text("Deletes cached conversations, roster snapshots, health history, and recent destinations. Saved gateways and Keychain credentials are kept.")
                    .foregroundStyle(theme.textSecondary)
            }
        }
        .scrollContentBackground(.hidden)
        .background(theme.background.ignoresSafeArea())
        .tint(theme.highlight)
        .confirmationDialog("Delete local cache?", isPresented: $showingCacheClearConfirmation, titleVisibility: .visible) {
            Button("Delete Cache", role: .destructive) {
                guard let environment else { return }
                clearingCache = true
                Task {
                    do {
                        try await environment.clearLocalCache()
                    } catch {
                        cacheClearError = "The local cache could not be deleted. Try again after closing any active gateway operation."
                        cacheClearFailed = true
                    }
                    clearingCache = false
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes cached fleet and conversation data from this device. Saved gateways and credentials are not removed.")
        }
        .alert("Unable to Delete Cache", isPresented: $cacheClearFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(cacheClearError)
        }
        .navigationTitle("Data & Storage")
        .accessibilityIdentifier("fleet.settings.data.screen")
    }
}

/// Local-draft editor for the applied V1 palette. ColorPicker changes only
/// `draft`; the rest of the app observes `FleetThemeController.activePalette`
/// and therefore does not change until Apply (or the explicit Reset action).
public struct FleetThemeEditorView: View {
    private let controller: FleetThemeController
    @State private var draft: FleetThemePalette
    @State private var colorConversionFailed = false
    @State private var applyFailed = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    public init(controller: FleetThemeController = FleetThemeController.shared) {
        self.controller = controller
        #if DEBUG
        let debugPalette: FleetThemePalette? = if ProcessInfo.processInfo.arguments.contains("-issue6-low-contrast") {
            .lowContrastFixture
        } else if ProcessInfo.processInfo.arguments.contains("-b41-white-highlight") {
            FleetThemePalette(
                highlight: FleetStoredColor(hex: 0xFFFFFF),
                text: FleetStoredColor(hex: 0xF5F5F7),
                background: FleetStoredColor(hex: 0x101216))
        } else if ProcessInfo.processInfo.arguments.contains("-b41-invisible-palette") {
            FleetThemePalette(
                highlight: FleetStoredColor(hex: 0xFFFFFF),
                text: FleetStoredColor(hex: 0x1C1C1E),
                background: FleetStoredColor(hex: 0xFFFFFF))
        } else if ProcessInfo.processInfo.arguments.contains("-issue6-arbitrary-theme") {
            .arbitraryFixture
        } else {
            nil
        }
        _draft = State(initialValue: debugPalette ?? controller.activePalette)
        #else
        _draft = State(initialValue: controller.activePalette)
        #endif
    }

    public var body: some View {
        Form {
            Section {
                ColorPicker("Highlight", selection: highlightBinding, supportsOpacity: false)
                    .accessibilityValue(draft.highlight.hexString)
                    .accessibilityIdentifier("fleet.theme.highlight")
                ColorPicker("Text", selection: textBinding, supportsOpacity: false)
                    .accessibilityValue(draft.text.hexString)
                    .accessibilityIdentifier("fleet.theme.text")
                ColorPicker("Background", selection: backgroundBinding, supportsOpacity: false)
                    .accessibilityValue(draft.background.hexString)
                    .accessibilityIdentifier("fleet.theme.background")
            } header: {
                Text("Palette")
            } footer: {
                Text("Fleet stores one opaque sRGB palette. Any color is allowed; contrast warnings are advisory. A palette whose highlight or text would be invisible against its background in either appearance cannot be applied.")
            }

            if colorConversionFailed {
                Label(
                    "That color could not be stored as an opaque sRGB value. Try another color.",
                    systemImage: "exclamationmark.triangle")
                    .foregroundStyle(FleetTheme.statusNeedsIntervention)
                    .accessibilityIdentifier("fleet.theme.color-conversion-error")
            }

            Section("Preview") {
                preview
                    .accessibilityIdentifier("fleet.theme.preview")
            }

            Section("Contrast") {
                contrastSummary
            }

            Section {
                Button("Reset to Fleet Default") {
                    // Reset is a draft change like any other editor change;
                    // the app and persisted value remain untouched until the
                    // explicit Apply action.
                    draft = controller.defaultPalette
                    colorConversionFailed = false
                    applyFailed = false
                }
                .accessibilityIdentifier("fleet.theme.reset")
            }

            if applyFailed {
                Label(
                    "This palette cannot be applied: a color would be invisible against its background in light or dark appearance. Your current theme is unchanged.",
                    systemImage: "exclamationmark.triangle")
                    .foregroundStyle(FleetTheme.statusDestructive)
                    .accessibilityIdentifier("fleet.theme.apply-error")
            }
        }
        .navigationTitle("Theme")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .accessibilityIdentifier("fleet.theme.cancel")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Apply") {
                    if controller.apply(draft) {
                        applyFailed = false
                        dismiss()
                    } else {
                        applyFailed = true
                    }
                }
                .accessibilityIdentifier("fleet.theme.apply")
            }
        }
        .tint(previewTheme.highlight)
    }

    private var previewTheme: FleetThemeValues {
        FleetThemeValues(
            palette: draft,
            isDarkAppearance: colorScheme == .dark,
            isIncreasedContrast: colorSchemeContrast == .increased)
    }

    private var report: FleetThemeContrastReport {
        FleetThemeContrastReport(palette: draft, isDark: colorScheme == .dark)
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: FleetTheme.spacingSm) {
            Text("Assistant response")
                .font(FleetTheme.sectionHeaderFont)
                .foregroundStyle(previewTheme.textPrimary)
            Text("The same palette styles prose, links, code, and controls throughout Fleet.")
                .font(.body)
                .foregroundStyle(previewTheme.textPrimary)
            Link("Open documentation", destination: URL(string: "https://github.com/AIowa-LLC/hermes-fleet/blob/main/docs/features.md")!)
                .foregroundStyle(previewTheme.highlight)
            Text("inline code")
                .font(FleetTheme.monoFont)
                .foregroundStyle(previewTheme.textPrimary)
                .padding(.horizontal, FleetTheme.spacingSm)
                .padding(.vertical, FleetTheme.spacingXs)
                .background(previewTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: FleetTheme.radiusRow))
            Button("Primary action") {}
                .buttonStyle(.borderedProminent)
                .tint(previewTheme.highlight)
                .foregroundStyle(previewTheme.onHighlight)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(FleetTheme.spacingMd)
        .background(previewTheme.background)
        .overlay {
            RoundedRectangle(cornerRadius: FleetTheme.radiusCard)
                .stroke(previewTheme.border, lineWidth: 1)
        }
        .clipShape(RoundedRectangle(cornerRadius: FleetTheme.radiusCard))
    }

    @ViewBuilder
    private var contrastSummary: some View {
        VStack(alignment: .leading, spacing: FleetTheme.spacingXs) {
            Text("Text contrast: \(formatted(report.textToBackground))")
                .accessibilityIdentifier("fleet.theme.contrast.text")
            Text("Highlight contrast: \(formatted(report.highlightToBackground))")
                .accessibilityIdentifier("fleet.theme.contrast.highlight")
            Text("Highlight control text: \(formatted(report.highlightControlText))")
                .accessibilityIdentifier("fleet.theme.contrast.control")
            if report.hasWarning {
                Label("Low contrast — this combination may be difficult to read.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(FleetTheme.statusNeedsIntervention)
                    .accessibilityIdentifier("fleet.theme.contrast.warning")
            } else {
                Label("Contrast meets the Fleet preview thresholds.", systemImage: "checkmark.circle")
                    .foregroundStyle(FleetTheme.statusOnline)
            }
        }
        .font(FleetTheme.secondaryFont)
    }

    private func formatted(_ value: Double) -> String {
        String(format: "%.1f:1", value)
    }

    private var highlightBinding: Binding<Color> {
        Binding(
            get: { draft.highlight.swiftUIColor },
            set: {
                guard let color = FleetStoredColor(color: $0) else {
                    colorConversionFailed = true
                    return
                }
                colorConversionFailed = false
                draft.highlight = color
                if draft.appearance == .adaptiveFleetDefault {
                    draft.appearance = .adaptiveCustomHighlight
                }
            })
    }

    private var textBinding: Binding<Color> {
        Binding(
            get: { draft.text.swiftUIColor },
            set: {
                guard let color = FleetStoredColor(color: $0) else {
                    colorConversionFailed = true
                    return
                }
                colorConversionFailed = false
                draft.text = color
                draft.appearance = .fixed
            })
    }

    private var backgroundBinding: Binding<Color> {
        Binding(
            get: { draft.background.swiftUIColor },
            set: {
                guard let color = FleetStoredColor(color: $0) else {
                    colorConversionFailed = true
                    return
                }
                colorConversionFailed = false
                draft.background = color
                draft.appearance = .fixed
            })
    }
}

#if DEBUG
#Preview("Settings") {
    NavigationStack {
        FleetSettingsView()
    }
    .preferredColorScheme(.dark)
}

#Preview("Security") {
    NavigationStack {
        FleetSettingsSecurityView(controller: .init(auth: AlwaysSuccessSettingsAuth()))
    }
    .preferredColorScheme(.dark)
}

private struct AlwaysSuccessSettingsAuth: AppLockBiometricAuth {
    func canEvaluateBiometrics() -> Bool { true }
    func evaluateBiometrics(reason: String) async -> AppLockAuthResult { .success }
    func evaluateDevicePasscode(reason: String) async -> Bool { true }
}
#endif
