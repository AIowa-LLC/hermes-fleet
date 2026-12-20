import XCTest
@testable import FleetCore

final class SessionSearchRulesTests: XCTestCase {
    private let gateway = GatewayID(rawValue: "workstation")

    private func hit(_ session: String, profile: String? = "default", title: String? = nil,
                     lastActive: Double? = nil, gateway: GatewayID? = nil) -> SessionSearchHit {
        SessionSearchHit(gatewayID: gateway ?? self.gateway, sessionID: session, profile: profile,
                         title: title, snippet: "", lastActive: lastActive, source: nil)
    }

    func testShortOrBlankQueriesAreNotSent() {
        XCTAssertNil(SessionSearchRules.normalizedQuery(""))
        XCTAssertNil(SessionSearchRules.normalizedQuery("   "))
        XCTAssertNil(SessionSearchRules.normalizedQuery(" a "))
        XCTAssertEqual(SessionSearchRules.normalizedQuery("ab"), "ab")
    }

    func testQueryWhitespaceIsCollapsed() {
        XCTAssertEqual(SessionSearchRules.normalizedQuery("  deploy \n  logs  "), "deploy logs")
    }

    func testSnippetLosesHighlightMarkersAndLineBreaks() {
        XCTAssertEqual(SessionSearchRules.cleanSnippet("check the >>>deploy<<<\n\n  logs"),
                       "check the deploy logs")
        XCTAssertEqual(SessionSearchRules.cleanSnippet("a <b>bold</b> <mark>hit</mark>"), "a bold hit")
    }

    func testLongSnippetIsCutWithAnEllipsis() {
        let long = String(repeating: "word ", count: 80)
        let cleaned = SessionSearchRules.cleanSnippet(long)
        XCTAssertLessThanOrEqual(cleaned.count, SessionSearchRules.maxSnippetLength)
        XCTAssertTrue(cleaned.hasSuffix("…"))
    }

    func testHitRouteUsesItsProfile() {
        XCTAssertEqual(hit("s1", profile: "researcher").route,
                       Route(gatewayID: gateway, profileSlug: ProfileSlug(rawValue: "researcher")))
    }

    func testHitWithoutAProfileOpensUnderTheDefaultBot() {
        XCTAssertEqual(hit("s1", profile: nil).route?.profileSlug.rawValue, "default")
        XCTAssertEqual(hit("s1", profile: "").route?.profileSlug.rawValue, "default")
    }

    func testUnsafeProfileGivesNoRoute() {
        XCTAssertNil(hit("s1", profile: "../etc").route)
        XCTAssertNil(hit("s1", profile: "a/b").route)
    }

    func testMergeDropsDuplicatesAndPutsNewestFirst() {
        let other = GatewayID(rawValue: "laptop")
        let merged = SessionSearchRules.merged([
            [hit("old", lastActive: 10), hit("new", lastActive: 30)],
            [hit("new", lastActive: 30), hit("new", lastActive: 20, gateway: other)],
        ])
        XCTAssertEqual(merged.map(\.id), ["workstation/default/new", "laptop/default/new", "workstation/default/old"])
    }

    func testMergeBreaksTiesByTitle() {
        let merged = SessionSearchRules.merged([[hit("b", title: "Beta"), hit("a", title: "alpha")]])
        XCTAssertEqual(merged.map(\.sessionID), ["a", "b"])
    }

    func testCoverageLabelOnlyWhenSomeGatewaysDidNotAnswer() {
        XCTAssertNil(SessionSearchRules.coverageLabel(searched: 3, total: 3))
        XCTAssertNil(SessionSearchRules.coverageLabel(searched: 0, total: 0))
        XCTAssertEqual(SessionSearchRules.coverageLabel(searched: 2, total: 3), "Searched 2 of 3 gateways")
        XCTAssertEqual(SessionSearchRules.coverageLabel(searched: 0, total: 1), "Searched 0 of 1 gateway")
    }
}
