import SwiftUI
import WidgetKit
import FleetClientKit

/// Home Screen and Lock Screen widgets. They read the redacted fleet
/// snapshot the app writes (per-gateway names and coarse counts only, names
/// replaced by "Gateway N" while App Lock is on) and never touch the
/// network. With no snapshot they ask the user to open the app.
@main
struct FleetWidgetBundle: WidgetBundle {
    var body: some Widget {
        FleetStatusWidget()
    }
}

struct FleetStatusEntry: TimelineEntry {
    let date: Date
    let snapshot: ExtensionSnapshot?
}

struct FleetStatusProvider: TimelineProvider {
    /// The app reloads the widget whenever the fleet changes; this is only a
    /// backstop so the "Updated …" time can't go far out of date.
    static let backstop: TimeInterval = 30 * 60

    func placeholder(in context: Context) -> FleetStatusEntry {
        FleetStatusEntry(date: Date(), snapshot: Self.sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (FleetStatusEntry) -> Void) {
        completion(FleetStatusEntry(date: Date(), snapshot: context.isPreview ? Self.sample : Self.read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<FleetStatusEntry>) -> Void) {
        let now = Date()
        completion(Timeline(
            entries: [FleetStatusEntry(date: now, snapshot: Self.read())],
            policy: .after(now.addingTimeInterval(Self.backstop))))
    }

    /// The app's snapshot, or nil when there is none (or it can't be read:
    /// shared data off, before the first unlock after a reboot, or a newer
    /// format than this widget knows).
    static func read() -> ExtensionSnapshot? {
        let container = FleetSharedContainer.resolve(configuration: FleetSharedConfiguration(bundle: .main))
        return try? ExtensionSnapshotStore(container: container).read()
    }

    /// Gallery preview: made-up names, never the user's data.
    static let sample = ExtensionSnapshot(
        generatedAt: Date(),
        contentHidden: false,
        gateways: [
            ExtensionSnapshot.Gateway(handle: "sample-handle-000001", displayLabel: "Workstation",
                                      runningCount: 2, needsAttentionCount: 1, onlineCount: 3,
                                      reachability: .online),
            ExtensionSnapshot.Gateway(handle: "sample-handle-000002", displayLabel: "Laptop",
                                      runningCount: 0, needsAttentionCount: 0, onlineCount: 2,
                                      reachability: .online),
        ])
}

struct FleetStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "FleetStatus", provider: FleetStatusProvider()) { entry in
            FleetStatusView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Fleet status")
        .description("Which bots need you and which are working, across your gateways.")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

struct FleetStatusView: View {
    @Environment(\.widgetFamily) private var family
    let entry: FleetStatusEntry

    private var headline: FleetWidgetSummary.Headline { FleetWidgetSummary.headline(entry.snapshot) }

    /// Approvals open the inbox; anything else just opens the app.
    private var tapURL: URL? {
        if case .needsYou = headline { return URL(string: "hermes-fleet://inbox") }
        return nil
    }

    private var symbol: String {
        switch headline {
        case .needsYou: "exclamationmark.bubble.fill"
        case .working: "bolt.fill"
        case .coverageIncomplete: "wifi.exclamationmark"
        case .quiet: "checkmark.circle.fill"
        case .openApp, .noGateways: "server.rack"
        }
    }

    var body: some View {
        content
            .widgetURL(tapURL)
    }

    @ViewBuilder
    private var content: some View {
        switch family {
        case .accessoryInline:
            Label(headline.text, systemImage: symbol)
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 0) {
                    Image(systemName: symbol).font(.caption)
                    Text(headline.shortText).font(.headline)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(headline.text)
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 2) {
                Label("Fleet", systemImage: symbol).font(.caption.weight(.semibold))
                Text(headline.text).font(.headline).lineLimit(2)
            }
        case .systemMedium:
            HStack(alignment: .top, spacing: 12) {
                summary
                if let snapshot = entry.snapshot, !snapshot.gateways.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(FleetWidgetSummary.rows(snapshot), id: \.handle) { gateway in
                            VStack(alignment: .leading, spacing: 0) {
                                Text(gateway.displayLabel).font(.subheadline.weight(.semibold)).lineLimit(1)
                                Text(FleetWidgetSummary.detail(gateway))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        default:
            summary
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: symbol)
                .font(.title2)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(headline.text)
                .font(.headline)
                .lineLimit(3)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            if let snapshot = entry.snapshot {
                let totals = FleetWidgetSummary.totals(snapshot)
                Text(totals.gatewayCount == 1 ? "1 gateway" : "\(totals.gatewayCount) gateways")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if FleetWidgetSummary.isStale(snapshot, now: entry.date) {
                    Text("Updated \(snapshot.generatedAt, style: .relative) ago")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
