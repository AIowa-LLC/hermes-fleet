import XCTest
import FleetCore
@testable import FleetNetworking

/// Gateway conversation search over `GET /api/sessions/search`. Synthetic
/// responses only, shaped after the upstream route's documented fields.
final class DashboardSessionSearchClientTests: XCTestCase {
    override func tearDown() {
        SessionSearchURLProtocol.handler = nil
        SessionSearchURLProtocol.lastRequest = nil
        super.tearDown()
    }

    func testSearchURLCarriesQueryAndClampedLimit() throws {
        let base = try XCTUnwrap(URL(string: "https://gw.example.invalid:8443"))
        let url = try XCTUnwrap(DashboardSessionSearchClient.searchURL(base: base, query: "deploy logs", limit: 500))
        XCTAssertEqual(url.path, "/api/sessions/search")
        let items = try queryItems(url)
        XCTAssertEqual(items["q"], "deploy logs")
        XCTAssertEqual(items["limit"], "100")
        let low = try XCTUnwrap(DashboardSessionSearchClient.searchURL(base: base, query: "x", limit: 0))
        XCTAssertEqual(try queryItems(low)["limit"], "1")
    }

    func testSearchURLKeepsAPathScopedEndpoint() throws {
        let base = try XCTUnwrap(URL(string: "https://gw.example.invalid/hermes"))
        let url = try XCTUnwrap(DashboardSessionSearchClient.searchURL(base: base, query: "ab", limit: 5))
        XCTAssertEqual(url.path, "/hermes/api/sessions/search")
    }

    func testResultsDecodeToHitsWithCleanSnippets() async throws {
        SessionSearchURLProtocol.handler = { _ in
            (200, Self.body([
                ["session_id": "child-2", "id": "tip-3", "profile": "researcher", "title": "Deploy review",
                 "snippet": "check the >>>deploy<<< logs", "last_active": 1_797_775_387.0, "source": "cli"],
                ["session_id": "s-9", "snippet": "untitled match", "started_at": 100.0],
            ]))
        }
        let hits = try await makeClient(credential: .sessionTokenHeader("synthetic-token"))
            .search(query: "deploy", limit: 20)
        XCTAssertEqual(hits.count, 2)
        XCTAssertEqual(hits[0].sessionID, "tip-3", "the lineage tip opens the newest part of the chat")
        XCTAssertEqual(hits[0].profile, "researcher")
        XCTAssertEqual(hits[0].title, "Deploy review")
        XCTAssertEqual(hits[0].snippet, "check the deploy logs")
        XCTAssertEqual(hits[0].lastActive, 1_797_775_387)
        XCTAssertEqual(hits[0].gatewayID, GatewayID(rawValue: "workstation"))
        XCTAssertEqual(hits[1].sessionID, "s-9")
        XCTAssertNil(hits[1].title)
        XCTAssertEqual(hits[1].lastActive, 100)

        let request = try XCTUnwrap(SessionSearchURLProtocol.lastRequest)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Hermes-Session-Token"), "synthetic-token")
        XCTAssertEqual(try queryItems(XCTUnwrap(request.url))["q"], "deploy")
    }

    func testUnsafeSessionIDsAreDropped() async throws {
        SessionSearchURLProtocol.handler = { _ in
            (200, Self.body([["session_id": "../escape", "snippet": "x"], ["session_id": "ok-1", "snippet": "y"]]))
        }
        let hits = try await makeClient(credential: .none).search(query: "ab", limit: 20)
        XCTAssertEqual(hits.map(\.sessionID), ["ok-1"])
    }

    func testBlankQuerySendsNothing() async throws {
        let hits = try await makeClient(credential: .none).search(query: "   ", limit: 20)
        XCTAssertTrue(hits.isEmpty)
        XCTAssertNil(SessionSearchURLProtocol.lastRequest)
    }

    func testMissingRouteIsUnsupported() async throws {
        SessionSearchURLProtocol.handler = { _ in (404, Data(#"{"detail":"Not Found"}"#.utf8)) }
        do {
            _ = try await makeClient(credential: .none).search(query: "ab", limit: 20)
            XCTFail("expected unsupported")
        } catch SessionSearchError.unsupported {}
    }

    func testRefusedCredentialIsUnauthorized() async throws {
        SessionSearchURLProtocol.handler = { _ in (401, Data()) }
        do {
            _ = try await makeClient(credential: .none).search(query: "ab", limit: 20)
            XCTFail("expected unauthorized")
        } catch SessionSearchError.unauthorized {}
    }

    func testServerErrorIsTransport() async throws {
        SessionSearchURLProtocol.handler = { _ in (500, Data(#"{"detail":"Search failed"}"#.utf8)) }
        do {
            _ = try await makeClient(credential: .none).search(query: "ab", limit: 20)
            XCTFail("expected transport")
        } catch SessionSearchError.transport {}
    }

    func testUnreadableBodyIsMalformed() async throws {
        SessionSearchURLProtocol.handler = { _ in (200, Data("not json".utf8)) }
        do {
            _ = try await makeClient(credential: .none).search(query: "ab", limit: 20)
            XCTFail("expected malformed")
        } catch SessionSearchError.malformed {}
    }

    // MARK: - Helpers

    private func makeClient(credential: KanbanEventStreamClient.HTTPCredential) throws -> DashboardSessionSearchClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SessionSearchURLProtocol.self]
        return DashboardSessionSearchClient(
            gatewayID: GatewayID(rawValue: "workstation"),
            baseURL: try XCTUnwrap(URL(string: "https://gw.example.invalid:8443")),
            httpCredential: { credential },
            urlSession: URLSession(configuration: config))
    }

    private static func body(_ results: [[String: Any]]) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["results": results])) ?? Data()
    }

    private func queryItems(_ url: URL) throws -> [String: String] {
        let comps = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        var result: [String: String] = [:]
        for item in comps.queryItems ?? [] { result[item.name] = item.value }
        return result
    }
}

/// URLProtocol mock for the search route. Synthetic responses only.
final class SessionSearchURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        let (status, body) = Self.handler?(request) ?? (500, Data())
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
