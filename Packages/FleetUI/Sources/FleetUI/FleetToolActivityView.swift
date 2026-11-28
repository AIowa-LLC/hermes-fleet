import SwiftUI
import FleetCore

/// Expandable, selectable output using only the transcript's actual tool data.
struct FleetToolActivityView: View {
    @Environment(\.fleetTheme) private var theme
    let title: String
    let detail: String?
    /// `tool.output_risk`: a badge when the gateway flagged this output.
    var risk: ToolOutputRisk? = nil
    @State private var expanded = false
    @State private var previewing = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup(isExpanded: $expanded) {
                if let detail, !detail.isEmpty {
                    Text(detail).font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(theme.textSecondary)
                        .textSelection(.enabled).lineLimit(12)
                    Button("Inspect output", systemImage: "arrow.up.left.and.arrow.down.right") { previewing = true }
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("fleet.conversation.tool.inspect")
                } else {
                    Text("No additional output reported.").font(.caption).foregroundStyle(theme.textSecondary)
                }
            } label: {
                HStack(spacing: FleetTheme.spacingSm) {
                    Label(title, systemImage: "wrench.and.screwdriver")
                        .font(.subheadline.weight(.medium)).foregroundStyle(theme.textPrimary)
                        .lineLimit(expanded ? nil : 2)
                    if let risk {
                        ToolRiskBadge(risk: risk)
                    }
                }
                .frame(minHeight: 44, alignment: .leading)
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(theme.surface, in: RoundedRectangle(cornerRadius: FleetTheme.radiusRow))
        .sheet(isPresented: $previewing) {
            NavigationStack {
                ScrollView {
                    Text(detail ?? "").font(.system(.body, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8).padding(.vertical, 6)
                }
                .navigationTitle("Tool output").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { previewing = false } } }
            }
            .presentationDetents([.medium, .large])
            .accessibilityIdentifier("fleet.preview.tool-output")
        }
    }
}

/// `tool.output_risk`: a small warning capsule on a flagged tool row. High
/// risk reads destructive red; low and medium read as a caution. The word
/// carries the level, so colour is never the only signal.
struct ToolRiskBadge: View {
    let risk: ToolOutputRisk

    private var tint: Color {
        risk == .high ? FleetTheme.statusDestructive : FleetTheme.statusNeedsIntervention
    }

    var body: some View {
        Label(risk.badgeTitle, systemImage: "exclamationmark.shield.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(tint.opacity(0.14)))
            .lineLimit(1)
            .fixedSize()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Output flagged, \(risk.badgeTitle.lowercased())")
            .accessibilityIdentifier("fleet.conversation.tool.risk")
    }
}
