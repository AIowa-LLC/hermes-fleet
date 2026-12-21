import XCTest
import CryptoKit
import NIOCore
import NIOPosix
import NIOSSH
import FleetCore
@testable import FleetNetworking

final class NIOSSHTerminalConnectorTests: XCTestCase {
    private var group: MultiThreadedEventLoopGroup!

    override func setUp() {
        super.setUp()
        group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    }

    override func tearDown() async throws {
        try await group.shutdownGracefully()
        group = nil
        try await super.tearDown()
    }

    private func makeAuthDelegate(_ outcome: SSHConnectOutcome) -> DeviceKeyAuthenticationDelegate {
        DeviceKeyAuthenticationDelegate(
            username: "ops",
            privateKey: NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()),
            outcome: outcome
        )
    }

    private func nextOffer(
        _ delegate: DeviceKeyAuthenticationDelegate,
        methods: NIOSSHAvailableUserAuthenticationMethods
    ) async throws -> NIOSSHUserAuthenticationOffer? {
        let promise = group.next().makePromise(of: NIOSSHUserAuthenticationOffer?.self)
        delegate.nextAuthenticationType(availableMethods: methods, nextChallengePromise: promise)
        return try await promise.futureResult.get()
    }

    func testDeviceKeyIsOfferedOnceThenLoginStops() async throws {
        let outcome = SSHConnectOutcome()
        let delegate = makeAuthDelegate(outcome)

        let first = try await nextOffer(delegate, methods: .all)
        XCTAssertEqual(first?.username, "ops")
        guard case .some(.privateKey) = first?.offer else { return XCTFail("expected the device key") }
        XCTAssertFalse(outcome.authenticationFailed)

        let second = try await nextOffer(delegate, methods: .all)
        XCTAssertNil(second)
        XCTAssertTrue(outcome.authenticationFailed)
    }

    func testNoOfferWhenTheServerTakesNoPublicKeys() async throws {
        let outcome = SSHConnectOutcome()
        let offer = try await nextOffer(makeAuthDelegate(outcome), methods: .password)
        XCTAssertNil(offer)
        XCTAssertTrue(outcome.authenticationFailed)
    }

    func testHostKeyCheckSeesTheFingerprintAndAcceptsOnYes() async throws {
        let outcome = SSHConnectOutcome()
        let seen = SeenFingerprints()
        let delegate = HostKeyCheckDelegate(check: { fingerprint in
            seen.append(fingerprint)
            return true
        }, outcome: outcome)
        let hostKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
        let promise = group.next().makePromise(of: Void.self)
        delegate.validateHostKey(hostKey: hostKey, validationCompletePromise: promise)
        try await promise.futureResult.get()

        let expected = TerminalHostKeyRules.fingerprint(openSSHPublicKey: String(openSSHPublicKey: hostKey))
        XCTAssertNotNil(expected)
        XCTAssertEqual(seen.values, [expected!])
        XCTAssertFalse(outcome.hostKeyRejected)
    }

    func testHostKeyCheckRefusesOnNo() async throws {
        let outcome = SSHConnectOutcome()
        let delegate = HostKeyCheckDelegate(check: { _ in false }, outcome: outcome)
        let hostKey = NIOSSHPrivateKey(ed25519Key: Curve25519.Signing.PrivateKey()).publicKey
        let promise = group.next().makePromise(of: Void.self)
        delegate.validateHostKey(hostKey: hostKey, validationCompletePromise: promise)
        do {
            try await promise.futureResult.get()
            XCTFail("a refused host key must stop the connection")
        } catch {
            XCTAssertEqual(error as? TerminalConnectionError, .hostKeyRejected)
        }
        XCTAssertTrue(outcome.hostKeyRejected)
    }

    func testErrorsMapToWhatTheScreenExplains() {
        struct Other: Error {}
        let plain = SSHConnectOutcome()
        XCTAssertEqual(NIOSSHTerminalConnector.mapError(Other(), outcome: plain), .unreachable)
        XCTAssertEqual(NIOSSHTerminalConnector.mapError(ChannelError.connectTimeout(.seconds(1)), outcome: plain), .timedOut)
        XCTAssertEqual(NIOSSHTerminalConnector.mapError(TerminalConnectionError.shellRefused, outcome: plain), .shellRefused)

        let refusedLogin = SSHConnectOutcome()
        refusedLogin.markAuthenticationFailed()
        XCTAssertEqual(NIOSSHTerminalConnector.mapError(Other(), outcome: refusedLogin), .authenticationFailed)

        let refusedKey = SSHConnectOutcome()
        refusedKey.markHostKeyRejected()
        refusedKey.markAuthenticationFailed()
        XCTAssertEqual(NIOSSHTerminalConnector.mapError(Other(), outcome: refusedKey), .hostKeyRejected)
    }

    func testABadDeviceKeyFailsBeforeAnyConnection() async {
        do {
            _ = try await NIOSSHTerminalConnector().connect(
                TerminalConnectRequest(settings: TerminalHostSettings(host: "192.0.2.1", username: "ops"), columns: 80, rows: 24),
                privateKey: Data([1, 2, 3]),
                checkHostKey: { _ in true }
            )
            XCTFail("expected identityUnavailable")
        } catch {
            XCTAssertEqual(error as? TerminalConnectionError, .identityUnavailable)
        }
    }
}

private final class SeenFingerprints: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func append(_ value: String) { lock.withLock { stored.append(value) } }
    var values: [String] { lock.withLock { stored } }
}
