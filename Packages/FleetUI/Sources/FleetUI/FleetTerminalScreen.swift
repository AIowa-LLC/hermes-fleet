import SwiftUI
import UIKit
import FleetCore

/// Terminal: an SSH shell on the machine a gateway runs on, opened full
/// screen from Gateway Detail. The form remembers host, port and user per
/// gateway; the device key is made on this iPhone and shown so it can be
/// added to the host's `authorized_keys`.
struct FleetTerminalScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.fleetTheme) private var theme
    @State private var model: FleetTerminalModel
    @State private var copiedKey = false
    let gatewayName: String

    init(services: FleetTerminalServices, gatewayID: GatewayID, gatewayName: String, suggestedHost: String) {
        _model = State(initialValue: FleetTerminalModel(services: services, gatewayID: gatewayID, suggestedHost: suggestedHost))
        self.gatewayName = gatewayName
    }

    var body: some View {
        NavigationStack {
            Group {
                if model.phase == .connected {
                    FleetTerminalSurface(model: model)
                        .ignoresSafeArea(.container, edges: .bottom)
                } else {
                    form
                }
            }
            .navigationTitle("Terminal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        model.disconnect()
                        dismiss()
                    }
                    .accessibilityIdentifier("fleet.terminal.done")
                }
                if model.phase == .connected {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Disconnect") {
                            model.disconnect()
                        }
                        .accessibilityIdentifier("fleet.terminal.disconnect")
                    }
                }
            }
            .alert("Trust this server?", isPresented: confirmingHostKey) {
                Button("Trust and Connect") { model.answerHostKey(trust: true) }
                Button("Cancel", role: .cancel) { model.answerHostKey(trust: false) }
            } message: {
                Text(hostKeyQuestion)
            }
        }
        .task { model.loadDeviceKey() }
        .onDisappear { model.disconnect() }
    }

    private var confirmingHostKey: Binding<Bool> {
        Binding(
            get: { if case .confirmingHostKey = model.phase { true } else { false } },
            set: { presented in
                if !presented, case .confirmingHostKey = model.phase { model.answerHostKey(trust: false) }
            }
        )
    }

    private var hostKeyQuestion: String {
        guard case .confirmingHostKey(let fingerprint) = model.phase else { return "" }
        return "This is the first time this iPhone has connected to \(model.host). The server's key fingerprint is \(fingerprint). Trust it only if it matches the key on that machine."
    }

    private var form: some View {
        Form {
            Section {
                TextField("Host", text: $model.host)
                    .textContentType(.URL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("fleet.terminal.host")
                TextField("Port", text: $model.port)
                    .keyboardType(.numberPad)
                    .accessibilityIdentifier("fleet.terminal.port")
                TextField("User name", text: $model.username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("fleet.terminal.username")
            } header: {
                Text("SSH to \(gatewayName)")
            } footer: {
                if let formError = model.formError {
                    Text(formError).foregroundStyle(FleetTheme.statusDestructive)
                }
            }

            Section {
                if model.phase == .connecting || isConfirming {
                    HStack {
                        ProgressView()
                        Text("Connecting…").foregroundStyle(theme.textSecondary)
                    }
                    .accessibilityIdentifier("fleet.terminal.connecting")
                } else {
                    Button {
                        Task { await model.connect() }
                    } label: {
                        Label("Connect", systemImage: "apple.terminal")
                    }
                    .accessibilityIdentifier("fleet.terminal.connect")
                }
            }

            if case .ended(let message) = model.phase {
                Section {
                    Text(message)
                        .accessibilityIdentifier("fleet.terminal.ended")
                    if model.hostKeyChanged {
                        Button("Forget the Saved Server Key", role: .destructive) {
                            model.forgetHostKey()
                        }
                        .accessibilityIdentifier("fleet.terminal.forget-host-key")
                    }
                }
            }

            Section {
                if let line = model.deviceKeyLine {
                    Text(line)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("fleet.terminal.device-key")
                    Button {
                        UIPasteboard.general.string = line
                        copiedKey = true
                    } label: {
                        Label(copiedKey ? "Copied" : "Copy Key", systemImage: copiedKey ? "checkmark" : "doc.on.doc")
                    }
                    .accessibilityIdentifier("fleet.terminal.copy-key")
                    if let fingerprint = model.deviceKeyFingerprint {
                        Text(fingerprint)
                            .font(.caption2.monospaced())
                            .foregroundStyle(theme.textSecondary)
                    }
                } else {
                    Text("This iPhone's key isn't available.")
                        .foregroundStyle(theme.textSecondary)
                }
            } header: {
                Text("This iPhone's key")
            } footer: {
                Text("Add this line to ~/.ssh/authorized_keys for the user above. The private key stays in this iPhone's Keychain and is never shown or sent anywhere.")
            }
        }
    }

    private var isConfirming: Bool {
        if case .confirmingHostKey = model.phase { return true }
        return false
    }
}
