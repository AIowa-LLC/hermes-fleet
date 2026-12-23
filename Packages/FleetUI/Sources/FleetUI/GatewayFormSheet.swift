import SwiftUI
import FleetCore
import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Add / edit gateway form sheet (U2 registry management).
///
/// P0-2: the form's field state is bound DIRECTLY to a
/// `GatewayFormDraftStore` owned by `AppEnvironment` (composition root), not
/// to ephemeral `@State`. When the H1 biometric lock engages (app
/// backgrounded), `FleetTabView` swaps the whole tab shell — and with
/// it this sheet and any `@State` — for `AppLockView`. Because the field
/// values live in the root-owned draft store, the sheet is re-presented after
/// unlock with the user's typed data intact ("return exactly where you were").
///
/// On Save it builds a `GatewayRegistration` plus an optional
/// `GatewayCredential` and hands both to the `onSave` seam callback, which
/// routes them straight to the registry + Keychain store. A credential, when
/// entered, is passed by value to the seam and never held, logged, or stored
/// in the view layer (spec §16/§29). The draft store holds the typed secret
/// text ONLY while the sheet is open; it is cleared on Cancel and on
/// successful Save.
struct GatewayFormSheet: View {
    @Environment(\.fleetTheme) private var theme
    private let title: String
    private let saveButton: String
    /// Non-nil when editing an existing gateway (prefill / registration id).
    private let existing: FleetGateway?
    /// P2-6: the save seam now THROWS on failure so the form can distinguish a
    /// successful save (dismiss + clear secrets) from a failure (keep the
    /// sheet open, preserve non-secret fields for retry, surface the error).
    private let onSave: (GatewayRegistration, GatewayCredential?, TLSKeyReview?) async throws -> Void
    /// Reads the key the endpoint actually presents (handshake only).
    private let reviewKey: (URL) async throws -> TLSKeyReview
    /// True when the edited gateway already has a stored pin.
    private let tlsPinned: Bool
    /// Hands a scanned invitation link to the pairing flow. Called only after
    /// this form has been dismissed, so the review sheet can present.
    private let onInvitation: ((String) -> Void)?

    /// The root-owned draft store this form binds to (P0-2).
    @Bindable private var draftStore: GatewayFormDraftStore

    @Environment(\.dismiss) private var dismiss
    @State private var isSaving = false
    /// F2: camera pairing-scanner presentation (fills the draft on success).
    @State private var isShowingScanner = false
    /// An invitation link the scanner took. Held only until this form is gone.
    @State private var pendingInvitation: String?
    /// Fingerprint awaiting the user's explicit confirmation.
    @State private var pendingReview: TLSKeyReview?
    @State private var isReviewing = false
    @State private var reviewError: String?

    init(
        title: String,
        saveButton: String,
        initial: FleetGateway?,
        draftStore: GatewayFormDraftStore,
        tlsPinned: Bool = false,
        onInvitation: ((String) -> Void)? = nil,
        reviewKey: @escaping (URL) async throws -> TLSKeyReview,
        onSave: @escaping (GatewayRegistration, GatewayCredential?, TLSKeyReview?) async throws -> Void
    ) {
        self.tlsPinned = tlsPinned
        self.onInvitation = onInvitation
        self.reviewKey = reviewKey
        self.title = title
        self.saveButton = saveButton
        self.existing = initial
        self.draftStore = draftStore
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Display Name", text: $draftStore.displayName)
                        .foregroundStyle(theme.textPrimary)
                        .accessibilityIdentifier("fleet.gateways.form.name")
                    // P0-2: paste button next to the URL field.
                    HStack(spacing: 8) {
                        TextField("Endpoint (http://host:port)", text: $draftStore.endpointText)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("fleet.gateways.form.endpoint")
                        pasteButton("fleet.gateways.form.paste.endpoint", into: $draftStore.endpointText)
                    }
                    if !draftStore.endpointText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       endpointURL == nil {
                        Text("Enter an http:// or https:// address with a host.")
                            .font(.footnote)
                            .foregroundStyle(FleetTheme.statusDestructive)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("fleet.gateways.form.endpoint.error")
                    }
                } header: {
                    Text("Gateway")
                        .foregroundStyle(theme.textSecondary)
                }

                // C1 IA re-order (design): manual entry / URL is the tier-1
                // primary path; the scanner is DEMOTED to a clearly-labeled
                // secondary action — no server-side pairing-code generator
                // exists yet, so the scanner cannot receive a code today.
                Section {
                    Button {
                        isShowingScanner = true
                    } label: {
                        Label("Scan Pairing Code", systemImage: "qrcode.viewfinder")
                            .foregroundStyle(theme.textSecondary)
                    }
                    .accessibilityIdentifier("fleet.gateways.form.scan")
                } header: {
                    Text("Pairing Code (Optional)")
                        .foregroundStyle(theme.textSecondary)
                } footer: {
                    Text("Requires gateway pairing support. Enter the address and credentials above instead.")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityIdentifier("fleet.gateways.form.scan.support-note")
                }

                if cleartextRisk {
                    // B2: prominent HTTP warning when the endpoint is not
                    // classified private/loopback. Saving remains gated on
                    // explicit confirmation below; a tunnel may encrypt transit.
                    Section {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("This gateway uses HTTP")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(FleetTheme.statusDestructive)
                                    .fixedSize(horizontal: false, vertical: true)
                                Text("Fleet can't verify application-layer encryption for HTTP. A trusted encrypted tunnel may protect traffic in transit. Avoid sending credentials over HTTP on public or untrusted networks. HTTPS is recommended.")
                                    .font(.caption)
                                    .foregroundStyle(theme.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(FleetTheme.statusDestructive)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("fleet.gateways.form.cleartext-warning")

                        Toggle("I understand — connect anyway", isOn: $draftStore.confirmsCleartextSend)
                            .accessibilityIdentifier("fleet.gateways.form.cleartext-confirm")
                    } header: {
                        Text("Security Warning")
                            .foregroundStyle(FleetTheme.statusDestructive)
                    }
                }

                if secureEndpoint {
                    Section {
                        Label {
                            Text("Hermes Fleet reads the certificate this address presents and shows its fingerprint. Compare it with one from a trusted source — the gateway operator or its console — before you trust it. Only that exact key is trusted; any other key is blocked.")
                                .font(.subheadline)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "lock.shield")
                                .foregroundStyle(theme.highlight)
                        }
                        .accessibilityIdentifier("fleet.gateways.form.tls-first-use-warning")

                        if let review = confirmedReview {
                            LabeledContent("Trusted key") {
                                Text(review.displayFingerprint)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                    .multilineTextAlignment(.trailing)
                            }
                            .accessibilityIdentifier("fleet.gateways.form.tls-review.confirmed")
                        } else if !endpointChanged && tlsPinned {
                            Label("Certificate already trusted for this address.", systemImage: "checkmark.shield")
                                .font(.subheadline)
                                .accessibilityIdentifier("fleet.gateways.form.tls-review.pinned")
                        }
                        Button {
                            startReview()
                        } label: {
                            if isReviewing {
                                ProgressView()
                            } else {
                                Text(confirmedReview == nil ? "Review Certificate" : "Review Again")
                            }
                        }
                        .disabled(isReviewing || endpointURL == nil)
                        .accessibilityIdentifier("fleet.gateways.form.tls-review")
                        if let reviewError {
                            Text(reviewError)
                                .font(.footnote)
                                .foregroundStyle(FleetTheme.statusDestructive)
                                .accessibilityIdentifier("fleet.gateways.form.tls-review.error")
                        }
                    } header: {
                        Text("Secure Pairing")
                            .foregroundStyle(theme.textSecondary)
                    }
                }

                Section {
                    Picker("Strategy", selection: $draftStore.strategy) {
                        Text("None").tag(GatewayAuthConfiguration.Strategy.none)
                        Text("Session Token").tag(GatewayAuthConfiguration.Strategy.sessionToken)
                        Text("Bearer Token").tag(GatewayAuthConfiguration.Strategy.bearerToken)
                        Text("Loopback Token").tag(GatewayAuthConfiguration.Strategy.loopbackToken)
                        Text("Username & Password").tag(GatewayAuthConfiguration.Strategy.usernamePassword)
                        Text("Sign in with OAuth").tag(GatewayAuthConfiguration.Strategy.oauthNative)
                    }
                    .accessibilityIdentifier("fleet.gateways.form.strategy")
                    if needsTokenEntry {
                        HStack(spacing: 8) {
                            SecureField("Token (optional now, editable later)", text: $draftStore.tokenText)
                                .textContentType(.password)
                                .accessibilityIdentifier("fleet.gateways.form.token")
                            pasteButton("fleet.gateways.form.paste.token", into: $draftStore.tokenText)
                        }
                    }
                    if needsUsernamePasswordEntry {
                        HStack(spacing: 8) {
                            TextField("Username", text: $draftStore.usernameText)
                                .textContentType(.username)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .accessibilityIdentifier("fleet.gateways.form.username")
                            pasteButton("fleet.gateways.form.paste.username", into: $draftStore.usernameText)
                        }
                        HStack(spacing: 8) {
                            SecureField("Password", text: $draftStore.passwordText)
                                .textContentType(.password)
                                .accessibilityIdentifier("fleet.gateways.form.password")
                            pasteButton("fleet.gateways.form.paste.password", into: $draftStore.passwordText)
                        }
                    }
                } header: {
                    Text("Authentication")
                        .foregroundStyle(theme.textSecondary)
                }

                // P2-6: inline, non-secret save-failure message. The sheet stays
                // open and the non-secret fields are preserved so the user can
                // retry without re-entering endpoint/auth strategy.
                if let saveError = draftStore.saveError {
                    Section {
                        Label {
                            Text(saveError)
                                .font(.caption)
                                .foregroundStyle(FleetTheme.statusDestructive)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(FleetTheme.statusDestructive)
                        }
                        .accessibilityIdentifier("fleet.gateways.form.error")
                    } header: {
                        Text("Save Failed")
                            .foregroundStyle(FleetTheme.statusDestructive)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(theme.background.ignoresSafeArea())
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        // P0-2 / P2-6: intentional dismissal — wipe the draft
                        // (including secret material) so it never lingers.
                        draftStore.clear()
                        dismiss()
                    }
                    .accessibilityIdentifier("fleet.gateways.form.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saveButton) { save() }
                        .disabled(!isValid || isSaving)
                        .tint(isValid && !isSaving ? theme.highlight : theme.textSecondary)
                        .accessibilityIdentifier("fleet.gateways.form.save")
                }
            }
        }
        .tint(theme.highlight)
        // F2: camera pairing scanner — successful scan fills the draft and
        // returns here for Save.
        .alert(
            "Trust this certificate?",
            isPresented: .init(
                get: { pendingReview != nil },
                set: { if !$0 { pendingReview = nil } }
            ),
            presenting: pendingReview
        ) { review in
            Button("Trust This Key") {
                // Bind the confirmation to exactly this endpoint and key.
                draftStore.tlsReview = review
                pendingReview = nil
            }
            .accessibilityIdentifier("fleet.gateways.form.tls-review.trust")
            Button("Cancel", role: .cancel) {
                draftStore.tlsReview = nil
                pendingReview = nil
            }
            .accessibilityIdentifier("fleet.gateways.form.tls-review.cancel")
        } message: { review in
            Text("\(trimmedName.isEmpty ? "This gateway" : trimmedName) at \(Redaction.redactedURL(review.endpoint)) presented this key (SHA-256):\n\n\(review.displayFingerprint)\n\nCompare it with a trusted source before you trust it. If it does not match, cancel.")
        }
        .sheet(isPresented: $isShowingScanner, onDismiss: scannerDidDismiss) {
            GatewayPairingScannerView(draftStore: draftStore) { raw in
                pendingInvitation = raw
            }
        }
        // P0-2: the form is deliberate — prevent accidental swipe-dismiss so
        // the user is never silently thrown out of an in-progress credential
        // entry. Dismissal is explicit (Cancel / Save).
        .interactiveDismissDisabled()
        .onDisappear(perform: handOffPendingInvitation)
    }

    /// An invitation took over from the scanner: the scanner is gone, so close
    /// this form too. The hand-off happens in `handOffPendingInvitation`.
    private func scannerDidDismiss() {
        if pendingInvitation != nil { dismiss() }
    }

    /// Runs once this form has actually left the screen. A sheet cannot present
    /// over a form that still covers its presenter, so the review sheet waits.
    /// The draft is cleared because the invitation supersedes the typed form.
    private func handOffPendingInvitation() {
        guard let link = pendingInvitation else { return }
        pendingInvitation = nil
        draftStore.clear()
        onInvitation?(link)
    }

    /// P0-2: explicit "Paste" affordance next to a credential / URL field —
    /// reads the system pasteboard into the bound field. Standard long-press
    /// paste with the keyboard visible remains available (never disabled).
    private func pasteButton(_ id: String, into binding: Binding<String>) -> some View {
        Button {
            #if canImport(UIKit)
            if let text = testPasteValue(for: id) ?? UIPasteboard.general.string {
                binding.wrappedValue = text
            }
            #endif
        } label: {
            Label("Paste", systemImage: "doc.on.clipboard")
                .font(.caption)
                .labelStyle(.titleAndIcon)
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier(id)
    }

    private func testPasteValue(for identifier: String) -> String? {
        #if DEBUG
        guard ProcessInfo.processInfo.environment["HERMES_FLEET_UI_TEST_PASTE_FIXTURES"] == "1" else { return nil }
        switch identifier {
        case "fleet.gateways.form.paste.endpoint": return "https://gateway.example.invalid:8642"
        case "fleet.gateways.form.paste.username": return "fleet-operator"
        case "fleet.gateways.form.paste.password": return "NOT-A-CREDENTIAL"
        default: return nil
        }
        #else
        return nil
        #endif
    }

    /// Token strategies need a secure entry field. `.none` does not.
    private var needsTokenEntry: Bool {
        switch draftStore.strategy {
        case .none: return false
        case .sessionToken, .bearerToken, .loopbackToken: return true
        case .usernamePassword, .deviceCredential, .oauthNative: return false
        }
    }

    /// The username/password strategy needs username + password fields.
    private var needsUsernamePasswordEntry: Bool {
        draftStore.strategy == .usernamePassword
    }

    private var trimmedName: String {
        draftStore.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var endpointURL: URL? {
        guard let url = URL(string: draftStore.endpointText.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        // P1-6: treat the endpoint as an ORIGIN — reject user-info
        // (user:pass@host) and strip query/fragment at the form boundary too,
        // so credential material never leaves the text field.
        return try? GatewayEndpoint.normalizedOrigin(from: url)
    }

    /// B2 warning scope: the endpoint is `http://` AND its host is NOT
    /// classified private or loopback. This is a warning predicate, not a
    /// claim about tunnel encryption. `PrivateNetwork` performs the
    /// network-free classification; HTTPS follows the separate TLS path.
    private var cleartextRisk: Bool {
        guard let url = endpointURL,
              url.scheme?.lowercased() == "http",
              let host = url.host,
              !host.isEmpty else { return false }
        return !PrivateNetwork.isPrivateOrLoopbackHost(host)
    }

    private var isValid: Bool {
        !trimmedName.isEmpty && endpointURL != nil
            && (!cleartextRisk || draftStore.confirmsCleartextSend)
            && (!secureEndpoint || confirmedReview != nil || (existing != nil && !endpointChanged))
    }

    /// The user's confirmed review, only while it still matches the endpoint
    /// in the field (an address edit makes it stale).
    private var confirmedReview: TLSKeyReview? {
        guard let review = draftStore.tlsReview, let endpoint = endpointURL,
              (try? review.validate(for: endpoint)) != nil else { return nil }
        return review
    }

    /// Editing an existing gateway to a different address.
    private var endpointChanged: Bool {
        guard let existing else { return true }
        guard let current = endpointURL, let original = existing.endpoint,
              let originalOrigin = try? GatewayEndpoint.normalizedOrigin(from: original) else { return true }
        return current.absoluteString.lowercased() != originalOrigin.absoluteString.lowercased()
    }

    private func startReview() {
        guard let endpoint = endpointURL, !isReviewing else { return }
        isReviewing = true
        reviewError = nil
        draftStore.tlsReview = nil
        Task {
            do {
                let review = try await reviewKey(endpoint)
                isReviewing = false
                pendingReview = review
            } catch {
                isReviewing = false
                reviewError = (error as? TLSKeyReviewError)?.errorDescription
                    ?? "Could not read a certificate from this address."
            }
        }
    }

    private var secureEndpoint: Bool {
        endpointURL?.scheme?.lowercased() == "https"
    }

    private func save() {
        guard isValid, let endpoint = endpointURL else { return }
        isSaving = true
        let registration = GatewayRegistration(
            id: existing?.id,
            displayName: trimmedName,
            endpoint: endpoint,
            authConfiguration: GatewayAuthConfiguration(
                strategy: draftStore.strategy,
                credentialStored: existing?.authConfiguration.credentialStored ?? false
            )
        )
        // The credential for token strategies is the token itself; for the
        // username/password strategy it is the password with the username
        // attached (stored as one Keychain item — the authenticator reads
        // both halves). Never echoed by the view layer.
        let credential: GatewayCredential? = {
            if draftStore.strategy == .usernamePassword {
                guard !draftStore.usernameText.isEmpty, !draftStore.passwordText.isEmpty else { return nil }
                return GatewayCredential(rawValue: draftStore.passwordText, username: draftStore.usernameText)
            }
            guard needsTokenEntry, !draftStore.tokenText.isEmpty else { return nil }
            return GatewayCredential(rawValue: draftStore.tokenText)
        }()

        Task {
            do {
                // P2-6: only dismiss on SUCCESS. On failure the sheet stays
                // open with the non-secret fields preserved for retry and the
                // (non-secret) error surfaced inline — no discarded input.
                try await onSave(registration, credential, confirmedReview)
                isSaving = false
                // P0-2: successful save wipes the draft (secret material
                // included) so nothing lingers after the sheet closes.
                draftStore.clear()
                dismiss()
            } catch {
                isSaving = false
                draftStore.saveError = Self.nonSecret(error)
            }
        }
    }

    /// Non-secret error description for inline display (mirrors GatewaysView).
    static func nonSecret(_ error: any Error) -> String {
        Redaction.userFacingErrorDescription(error)
    }
}
