import Foundation

/// One conversation that matched a gateway-side search
/// (`GET /api/sessions/search`). The gateway searches its whole session
/// store (titles and message text), so a hit can be a conversation the app
/// has never listed.
public struct SessionSearchHit: Sendable, Equatable, Identifiable {
    public let gatewayID: GatewayID
    /// The Hermes session to open (the newest session in a compressed
    /// lineage when the gateway reports one).
    public let sessionID: String
    /// The profile the session belongs to, as the gateway stamps it.
    public let profile: String?
    public let title: String?
    /// The matching text, already cleaned for display (one line, no markers).
    public let snippet: String
    public let lastActive: Double?
    public let source: String?

    public var id: String { "\(gatewayID.rawValue)/\(profile ?? "")/\(sessionID)" }

    public init(gatewayID: GatewayID, sessionID: String, profile: String?, title: String?,
                snippet: String, lastActive: Double?, source: String?) {
        self.gatewayID = gatewayID
        self.sessionID = sessionID
        self.profile = profile
        self.title = title
        self.snippet = snippet
        self.lastActive = lastActive
        self.source = source
    }

    /// The bot route this conversation opens under, or nil when the profile
    /// is not a safe routing key (the row is then shown but can't be opened).
    public var route: Route? {
        let slug = profile.flatMap { $0.isEmpty ? nil : $0 } ?? SessionSearchRules.defaultProfile
        return Route(validating: gatewayID, profileSlug: ProfileSlug(rawValue: slug))
    }
}

public enum SessionSearchError: Error, Sendable, Equatable {
    /// The gateway has no search route (an older Hermes).
    case unsupported
    case unauthorized
    case transport(String)
    case malformed(String)
}

/// Searches one gateway's stored conversations.
public protocol SessionSearching: Sendable {
    func search(query: String, limit: Int) async throws -> [SessionSearchHit]
}

/// The pure rules behind gateway search: when a query is worth sending, how
/// a snippet is cleaned, how results from several gateways are merged and
/// what the coverage line says.
public enum SessionSearchRules {
    /// Shorter queries match nearly everything, so they stay local.
    public static let minimumQueryLength = 2
    /// Typing pauses this long before a search goes out.
    public static let debounce: Duration = .milliseconds(350)
    /// Results asked of each gateway (the gateway caps at 100).
    public static let perGatewayLimit = 20
    /// Longest snippet shown.
    public static let maxSnippetLength = 160
    /// The profile Hermes calls its own when it stamps none.
    public static let defaultProfile = "default"

    /// The query as sent, or nil when it is too short to send.
    public static func normalizedQuery(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let collapsed = trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.count >= minimumQueryLength ? collapsed : nil
    }

    /// One display line: FTS highlight markers removed, whitespace collapsed,
    /// cut at `maxSnippetLength` with an ellipsis.
    public static func cleanSnippet(_ raw: String) -> String {
        var text = raw
        for marker in [">>>", "<<<", "<mark>", "</mark>", "<b>", "</b>"] {
            text = text.replacingOccurrences(of: marker, with: "")
        }
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard line.count > maxSnippetLength else { return line }
        let cut = line.prefix(maxSnippetLength - 1).trimmingCharacters(in: .whitespaces)
        return cut + "…"
    }

    /// Results from every gateway in one list: duplicates (same gateway,
    /// profile and session) dropped, newest activity first, then title.
    public static func merged(_ batches: [[SessionSearchHit]]) -> [SessionSearchHit] {
        var seen = Set<String>()
        var hits: [SessionSearchHit] = []
        for hit in batches.joined() where seen.insert(hit.id).inserted {
            hits.append(hit)
        }
        return hits.sorted { lhs, rhs in
            let left = lhs.lastActive ?? 0, right = rhs.lastActive ?? 0
            if left != right { return left > right }
            return (lhs.title ?? "").localizedCaseInsensitiveCompare(rhs.title ?? "") == .orderedAscending
        }
    }

    /// "Searched 2 of 3 gateways", or nil when every gateway answered.
    public static func coverageLabel(searched: Int, total: Int) -> String? {
        guard total > 0, searched < total else { return nil }
        let noun = total == 1 ? "gateway" : "gateways"
        return "Searched \(searched) of \(total) \(noun)"
    }
}
