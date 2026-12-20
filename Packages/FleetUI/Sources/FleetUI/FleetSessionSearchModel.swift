import Foundation
import Observation
import FleetCore

/// Searches every conversation on the user's gateways (titles and message
/// text), not just the ones already loaded into Chats.
///
/// Typing is debounced; a newer query cancels the one in flight, and a late
/// answer for an older query is dropped. Each gateway is asked once per
/// query; a gateway that can't search (older Hermes, no REST endpoint, a
/// refused credential, a network error) is left out of `coverage`, so the
/// screen can say "Searched 2 of 3 gateways" instead of implying nothing
/// matched there. The query text is never logged.
@MainActor
@Observable
public final class FleetSessionSearchModel {
    public enum Phase: Equatable, Sendable {
        /// No query long enough to send.
        case idle
        /// Waiting out the debounce or for gateways to answer.
        case searching
        /// Answers are in for `query`.
        case done
    }

    public private(set) var phase: Phase = .idle
    public private(set) var hits: [SessionSearchHit] = []
    /// "Searched 2 of 3 gateways" when some gateways couldn't be searched.
    public private(set) var coverage: String?
    /// The normalized query that `hits` answer.
    public private(set) var query: String = ""

    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var lastKey: String?

    public init(debounce: Duration = SessionSearchRules.debounce) {
        self.debounce = debounce
    }

    /// Start (or restart) a search. `targets` are the gateways to ask;
    /// `total` counts every gateway in scope, searchable or not.
    public func update(
        query raw: String,
        targets: [(GatewayID, any SessionSearching)],
        total: Int
    ) {
        guard let normalized = SessionSearchRules.normalizedQuery(raw), total > 0 else {
            reset()
            return
        }
        let key = normalized + "\u{1F}" + targets.map(\.0.rawValue).joined(separator: ",") + "\u{1F}\(total)"
        if key == lastKey, phase != .idle { return }
        lastKey = key

        task?.cancel()
        generation += 1
        let current = generation
        phase = .searching
        if normalized != query { hits = [] }
        coverage = nil
        let debounce = debounce

        task = Task { [weak self] in
            do {
                try await Task.sleep(for: debounce)
            } catch {
                return
            }
            let answers = await Self.ask(targets: targets, query: normalized)
            guard !Task.isCancelled, let self, self.generation == current else { return }
            self.query = normalized
            self.hits = SessionSearchRules.merged(answers.compactMap { $0 })
            self.coverage = SessionSearchRules.coverageLabel(
                searched: answers.filter { $0 != nil }.count,
                total: total)
            self.phase = .done
        }
    }

    /// Clear everything and stop any search in flight.
    public func reset() {
        task?.cancel()
        task = nil
        generation += 1
        lastKey = nil
        phase = .idle
        hits = []
        coverage = nil
        query = ""
    }

    /// Hits for conversations not already shown in the loaded list, keyed
    /// as `gatewayID/sessionID`.
    public nonisolated static func unseen(_ hits: [SessionSearchHit], shownKeys: Set<String>) -> [SessionSearchHit] {
        hits.filter { !shownKeys.contains(key(gatewayID: $0.gatewayID, sessionID: $0.sessionID)) }
    }

    public nonisolated static func key(gatewayID: GatewayID, sessionID: String) -> String {
        "\(gatewayID.rawValue)/\(sessionID)"
    }

    /// One answer per gateway: its hits, or nil when it couldn't be searched.
    nonisolated private static func ask(
        targets: [(GatewayID, any SessionSearching)],
        query: String
    ) async -> [[SessionSearchHit]?] {
        await withTaskGroup(of: [SessionSearchHit]?.self) { group in
            for (_, search) in targets {
                group.addTask {
                    try? await search.search(query: query, limit: SessionSearchRules.perGatewayLimit)
                }
            }
            var answers: [[SessionSearchHit]?] = []
            for await answer in group { answers.append(answer) }
            // Gateways in scope with no search at all never answered.
            return answers
        }
    }
}
