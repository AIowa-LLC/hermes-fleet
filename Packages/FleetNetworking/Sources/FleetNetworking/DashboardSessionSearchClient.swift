import Foundation
import FleetCore

/// Gateway-side conversation search (`GET /api/sessions/search?q=&limit=`).
///
/// Hermes searches its own session store: exact session ids first, then the
/// full text of every message (FTS5), then titles, with compressed sessions
/// folded into one lineage. Each result carries the session id, its profile
/// and a short snippet of the matching text.
///
/// Same credential resolver, pinned session and status mapping as the paged
/// history client. A missing route (older gateway) is `.unsupported`, so the
/// app can say that gateway wasn't searched. Queries are never logged.
public struct DashboardSessionSearchClient: SessionSearching, Sendable {
    public let gatewayID: GatewayID
    let baseURL: URL
    let httpCredential: @Sendable () async throws -> KanbanEventStreamClient.HTTPCredential
    let urlSession: URLSession

    /// The gateway clamps `limit` to 1…100.
    public static let maxLimit = 100
    /// Longest query sent; longer text is cut (the gateway gains nothing).
    static let maxQueryLength = 200

    public init(
        gatewayID: GatewayID,
        baseURL: URL,
        httpCredential: @escaping @Sendable () async throws -> KanbanEventStreamClient.HTTPCredential = { .none },
        urlSession: URLSession = .shared
    ) {
        self.gatewayID = gatewayID
        self.baseURL = baseURL
        self.httpCredential = httpCredential
        self.urlSession = urlSession
    }

    // MARK: - URL building (pure, testable)

    /// `…/api/sessions/search?q=Q&limit=L`, or nil when the base URL can't be used.
    public static func searchURL(base: URL, query: String, limit: Int) -> URL? {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        components?.path = GatewayEndpoint.path(joining: "/api/sessions/search", onto: base)
        components?.queryItems = [
            URLQueryItem(name: "q", value: String(query.prefix(maxQueryLength))),
            URLQueryItem(name: "limit", value: String(min(max(limit, 1), maxLimit))),
        ]
        return components?.url
    }

    // MARK: - SessionSearching

    public func search(query: String, limit: Int) async throws -> [SessionSearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard let url = Self.searchURL(base: baseURL, query: trimmed, limit: limit) else {
            throw SessionSearchError.malformed("bad search URL")
        }
        let data = try await perform(url: url)
        return try Self.decodeResults(data, gatewayID: gatewayID)
    }

    // MARK: - Decode (pure, testable)

    /// `{results: [...]}` → hits. A result without a safe session id is
    /// dropped; `id` (the lineage tip) is preferred over `session_id` (the
    /// matching row's session), so a compressed chat opens at its newest part.
    static func decodeResults(_ data: Data, gatewayID: GatewayID) throws -> [SessionSearchHit] {
        guard let root = try? JSONDecoder().decode(JSONValue.self, from: data),
              let results = root.objectValue?["results"]?.arrayValue else {
            throw SessionSearchError.malformed("search decode failed")
        }
        return results.compactMap { value -> SessionSearchHit? in
            guard let object = value.objectValue else { return nil }
            let candidates = [object["id"]?.stringValue, object["session_id"]?.stringValue]
            guard let sessionID = candidates.compactMap({ $0 }).first(where: RoutingGuard.isValidSessionKey) else {
                return nil
            }
            let title = object["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let snippetSource = object["snippet"]?.stringValue ?? object["preview"]?.stringValue ?? ""
            let lastActive = object["last_active"]?.numberValue ?? object["started_at"]?.numberValue
            return SessionSearchHit(
                gatewayID: gatewayID,
                sessionID: sessionID,
                profile: object["profile"]?.stringValue,
                title: (title?.isEmpty == false) ? title : nil,
                snippet: SessionSearchRules.cleanSnippet(snippetSource),
                lastActive: lastActive,
                source: object["source"]?.stringValue)
        }
    }

    // MARK: - Transport

    private func perform(url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        AuthREST.bounded(&request)
        do {
            switch try await httpCredential() {
            case .none:
                break
            case .sessionTokenHeader(let token):
                request.setValue(token, forHTTPHeaderField: "X-Hermes-Session-Token")
            case .cookie(let cookie):
                request.setValue(cookie.headerValue, forHTTPHeaderField: "Cookie")
            case .bearer(let token):
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
        } catch {
            if Redaction.isCancellation(error) { throw CancellationError() }
            throw SessionSearchError.transport(Redaction.userFacingErrorDescription(error))
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.boundedData(for: request, limit: AuthREST.maxResponseBytes)
        } catch {
            if Redaction.isCancellation(error) { throw CancellationError() }
            throw SessionSearchError.transport(Redaction.userFacingErrorDescription(error))
        }
        guard data.count <= AuthREST.maxResponseBytes else {
            throw SessionSearchError.malformed("search response too large")
        }
        guard let http = response as? HTTPURLResponse else {
            throw SessionSearchError.malformed("non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw Self.mapStatus(http.statusCode)
        }
        return data
    }

    /// Status → typed error. 404/405/501 mean the route is missing.
    static func mapStatus(_ status: Int) -> SessionSearchError {
        switch status {
        case 401, 403: .unauthorized
        case 404, 405, 501: .unsupported
        case 400, 422: .malformed("the gateway rejected the search")
        default: .transport("the gateway answered HTTP \(status)")
        }
    }
}
