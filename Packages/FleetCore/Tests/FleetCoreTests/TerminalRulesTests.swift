import XCTest
@testable import FleetCore

final class TerminalRulesTests: XCTestCase {
    func testSuggestedHostIsTheGatewayHost() {
        XCTAssertEqual(TerminalHostRules.suggestedHost(for: URL(string: "https://mini.example.test:8443/gw")), "mini.example.test")
        XCTAssertEqual(TerminalHostRules.suggestedHost(for: nil), "")
    }

    func testValidatedTrimsAndKeepsAGoodHost() throws {
        let settings = try TerminalHostRules.validated(host: "  Mini.Local ", port: 2222, username: " tony ")
        XCTAssertEqual(settings, TerminalHostSettings(host: "Mini.Local", port: 2222, username: "tony"))
        XCTAssertEqual(settings.hostKeyIdentity, "mini.local:2222")
    }

    func testValidatedAcceptsAddressesAndBracketedIPv6() throws {
        XCTAssertEqual(try TerminalHostRules.validated(host: "192.0.2.10", port: 22, username: "ops").host, "192.0.2.10")
        XCTAssertEqual(try TerminalHostRules.validated(host: "[2001:db8::1]", port: 22, username: "ops").host, "2001:db8::1")
    }

    func testValidatedRejectsSchemesPathsAndUserInfo() {
        for bad in ["ssh://mini.local", "mini.local/path", "root@mini.local", "mini local", "-oProxyCommand", "a:b"] {
            XCTAssertThrowsError(try TerminalHostRules.validated(host: bad, port: 22, username: "ops"), bad) { error in
                XCTAssertEqual(error as? TerminalHostError, .invalidHost, bad)
            }
        }
        XCTAssertThrowsError(try TerminalHostRules.validated(host: "  ", port: 22, username: "ops")) {
            XCTAssertEqual($0 as? TerminalHostError, .missingHost)
        }
    }

    func testValidatedRejectsBadPortsAndUserNames() {
        XCTAssertThrowsError(try TerminalHostRules.validated(host: "mini.local", port: 0, username: "ops")) {
            XCTAssertEqual($0 as? TerminalHostError, .invalidPort)
        }
        XCTAssertThrowsError(try TerminalHostRules.validated(host: "mini.local", port: 70_000, username: "ops")) {
            XCTAssertEqual($0 as? TerminalHostError, .invalidPort)
        }
        XCTAssertThrowsError(try TerminalHostRules.validated(host: "mini.local", port: 22, username: "")) {
            XCTAssertEqual($0 as? TerminalHostError, .missingUsername)
        }
        for bad in ["-oops", "a b", "me;rm", "../x"] {
            XCTAssertThrowsError(try TerminalHostRules.validated(host: "mini.local", port: 22, username: bad), bad) {
                XCTAssertEqual($0 as? TerminalHostError, .invalidUsername, bad)
            }
        }
    }

    func testClampedSizeAndConnectRequestKeepSizesSane() {
        XCTAssertTrue(TerminalHostRules.clampedSize(columns: 1, rows: 1) == (20, 5))
        XCTAssertTrue(TerminalHostRules.clampedSize(columns: 9_000, rows: 9_000) == (500, 300))
        let request = TerminalConnectRequest(settings: TerminalHostSettings(host: "h", username: "u"), columns: 0, rows: 40)
        XCTAssertEqual(request.columns, 20)
        XCTAssertEqual(request.rows, 40)
    }

    func testAuthorizedKeysLineMatchesOpenSSHFormat() {
        let raw = Data((0..<32).map { UInt8($0) })
        XCTAssertEqual(
            TerminalDeviceKey.authorizedKeysLine(ed25519PublicKey: raw),
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f hermes-fleet"
        )
        XCTAssertNil(TerminalDeviceKey.authorizedKeysLine(ed25519PublicKey: Data(repeating: 1, count: 31)))
    }

    func testDeviceKeyFingerprintMatchesSSHKeygen() {
        let raw = Data((0..<32).map { UInt8($0) })
        XCTAssertEqual(TerminalDeviceKey.fingerprint(ed25519PublicKey: raw), "SHA256:ZkAslGjFiUHdGf/WUL8rQvkib4PTvQatUV0OUQSncCA")
    }

    func testHostKeyFingerprintFromOpenSSHLine() {
        XCTAssertEqual(
            TerminalHostKeyRules.fingerprint(openSSHPublicKey: "ssh-ed25519 aGVsbG8gaG9zdCBrZXk="),
            "SHA256:Xz4iht11bFQIUYDJviaxj3x5gtTBMjFIMwlxHUO2O3k"
        )
        XCTAssertNil(TerminalHostKeyRules.fingerprint(openSSHPublicKey: "ssh-ed25519"))
        XCTAssertNil(TerminalHostKeyRules.fingerprint(openSSHPublicKey: "ssh-ed25519 !!!"))
    }

    func testHostKeyDecisionNeverAcceptsAChangedKey() {
        XCTAssertEqual(TerminalHostKeyRules.decide(presented: "SHA256:a", remembered: nil), .firstUse)
        XCTAssertEqual(TerminalHostKeyRules.decide(presented: "SHA256:a", remembered: "SHA256:a"), .trusted)
        XCTAssertEqual(TerminalHostKeyRules.decide(presented: "SHA256:b", remembered: "SHA256:a"), .changed(remembered: "SHA256:a"))
    }
}
