import XCTest
@testable import FleetUI

/// Refinement Phase 4: the first-run trust statement, and tripwires that keep
/// each of its claims true of the code.
final class RefinementPhase4Tests: XCTestCase {

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func swiftSources(under relative: String) -> [(path: String, text: String)] {
        let root = repoRoot.appendingPathComponent(relative)
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
        return walker.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
            .compactMap { url in
                (try? String(contentsOf: url, encoding: .utf8)).map { (url.path, $0) }
            }
    }

    func testFirstScreenSaysTheFourThingsInOrder() {
        XCTAssertEqual(OnboardingTrustPoints.points.map(\.title),
                       ["Open source", "Your servers", "No account", "No middleman"])
    }

    /// "Open source": the link goes to the public repository, which ships a
    /// license file.
    func testOpenSourceClaimPointsAtTheLicensedRepository() throws {
        XCTAssertEqual(OnboardingTrustPoints.sourceURL.absoluteString,
                       "https://github.com/AIowa-LLC/hermes-fleet")
        let license = try String(contentsOf: repoRoot.appendingPathComponent("LICENSE"), encoding: .utf8)
        XCTAssertTrue(license.contains("MIT License"), "the copy says MIT-licensed")
    }

    /// "No middleman": the connection to a gateway never goes through a relay.
    /// The push relay is used only to register opt-in notifications: the
    /// relay key id is made in exactly one place, the push registrar's
    /// composition, and push starts off.
    func testNoMiddlemanClaimHoldsWithPushOnlyThroughTheOptInRelay() throws {
        let callers = (swiftSources(under: "Packages") + swiftSources(under: "HermesFleetApp"))
            .filter { !$0.path.contains("/Tests/") && $0.text.contains("RelayKeyID.generate(") }
        XCTAssertEqual(callers.map { URL(fileURLWithPath: $0.path).lastPathComponent }, ["FleetServiceGraph.swift"],
                       "a relay anywhere but push registration contradicts \"No middleman\"")
        let graph = try XCTUnwrap(callers.first?.text)
        let start = try XCTUnwrap(graph.range(of: "static func makePushNotifications("))
        let use = try XCTUnwrap(graph.range(of: "RelayKeyID.generate("))
        XCTAssertGreaterThan(use.lowerBound, start.lowerBound, "the relay key id belongs to push registration")
        let next = graph[start.upperBound...].range(of: "static func ")
        XCTAssertLessThan(use.lowerBound, next?.lowerBound ?? graph.endIndex)

        let controller = try String(
            contentsOf: repoRoot.appendingPathComponent(
                "Packages/FleetUI/Sources/FleetUI/PushNotificationsController.swift"),
            encoding: .utf8)
        XCTAssertTrue(controller.contains("self.isEnabled = defaults.bool(forKey: Self.enabledKey)"),
                      "push starts off until the user turns it on")
        XCTAssertTrue(OnboardingTrustPoints.points.last?.detail.contains("Opt-in push") == true)
    }

    /// A build with no relay built in hides push from Settings, unless this
    /// install already turned it on or saved a relay and needs a way back out.
    func testPushIsHiddenInBuildsWithoutARelay() {
        let relay = URL(string: "https://relay.example.test")!
        XCTAssertFalse(PushNotificationsController.isOffered(
            defaultRelayURL: nil, relayOverrideText: "", isEnabled: false))
        XCTAssertFalse(PushNotificationsController.isOffered(
            defaultRelayURL: nil, relayOverrideText: "  \n", isEnabled: false))
        XCTAssertTrue(PushNotificationsController.isOffered(
            defaultRelayURL: relay, relayOverrideText: "", isEnabled: false))
        XCTAssertTrue(PushNotificationsController.isOffered(
            defaultRelayURL: nil, relayOverrideText: "", isEnabled: true))
        XCTAssertTrue(PushNotificationsController.isOffered(
            defaultRelayURL: nil, relayOverrideText: "https://relay.example.test", isEnabled: false))
    }

    /// "Your password goes only to this server and isn't saved": owner sign-in
    /// posts to the server's own login and keeps only the session it returns.
    func testOwnerSignInPostsToTheServerAndKeepsNoPassword() throws {
        let client = try String(
            contentsOf: repoRoot.appendingPathComponent(
                "Packages/FleetNetworking/Sources/FleetNetworking/OwnerEnrollmentClient.swift"),
            encoding: .utf8)
        XCTAssertTrue(client.contains("base.appendingPathComponent(\"auth/password-login\")"))
        let view = try String(
            contentsOf: repoRoot.appendingPathComponent(
                "Packages/FleetUI/Sources/FleetUI/GatewayOnboardingView.swift"),
            encoding: .utf8)
        XCTAssertTrue(view.contains("password = \"\""), "the view clears the password after sign-in")
        // Within signIn itself: the password goes into the request body and
        // only the returned session cookie leaves the function.
        let start = try XCTUnwrap(client.range(of: "public func signIn("))
        let end = try XCTUnwrap(client.range(of: "public func approveTLSFirstUse("))
        let signIn = String(client[start.lowerBound..<end.lowerBound]).lowercased()
        XCTAssertTrue(signIn.contains("return .sessioncookie("))
        for persistence in ["keychain", "userdefaults", "save", "store"] {
            XCTAssertFalse(signIn.contains(persistence), "signIn must not persist anything (\(persistence))")
        }
    }
}
