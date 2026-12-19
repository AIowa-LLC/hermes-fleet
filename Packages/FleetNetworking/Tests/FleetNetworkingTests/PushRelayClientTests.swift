import XCTest
import FleetCore
@testable import FleetNetworking

/// Stub transport for the push registration clients. Its own statics, so it
/// never shares state with the other stub protocols.
final class PushStubURLProtocol: URLProtocol, @unchecked Sendable {
    struct Plan {
        var status: Int = 200
        var body: Data = Data()
        var failure: Error? = nil
    }

    nonisolated(unsafe) static var plan = Plan()
    nonisolated(unsafe) static var captured: [URLRequest] = []
    nonisolated(unsafe) static var capturedBodies: [Data] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.captured.append(request)
        Self.capturedBodies.append(Self.body(of: request))
        let plan = Self.plan
        if let failure = plan.failure {
            client?.urlProtocol(self, didFailWithError: failure)
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: plan.status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: plan.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession may hand the body over as a stream rather than `httpBody`.
    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }

    static func reset() {
        plan = Plan()
        captured = []
        capturedBodies = []
    }
}

/// Synthetic fixtures only: no real relay, gateway, device token or capability.
final class PushRelayClientTests: XCTestCase {

    private let relayURL = URL(string: "https://relay.example.invalid")!
    private let deviceID = "AbCdEfGhIjKlMnOpQrStUv"
    private let capability = String(repeating: "c", count: 43)
    private let token = String(repeating: "ab", count: 32)

    override func setUp() {
        super.setUp()
        PushStubURLProtocol.reset()
    }

    override func tearDown() {
        PushStubURLProtocol.reset()
        super.tearDown()
    }

    private func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PushStubURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    private func register(capability: String? = nil) async throws -> PushRelayRegistration {
        try await PushRelayClient(urlSession: session()).register(
            relayURL: relayURL, deviceToken: token, environment: .sandbox,
            bundleID: "com.example.fleet", relayKeyID: "relay-key-id-0123456789ab", capability: capability)
    }

    func testFreshRegistrationPostsTheContractAndReadsTheCapability() async throws {
        PushStubURLProtocol.plan = .init(status: 201, body: json([
            "relay_device_id": deviceID, "expires_at": 2_000_000, "send_capability": capability,
        ]))

        let result = try await register()

        XCTAssertEqual(result.relayDeviceID, deviceID)
        XCTAssertEqual(result.expiresAt, Date(timeIntervalSince1970: 2_000_000))
        XCTAssertEqual(result.sendCapability, capability)
        let request = try XCTUnwrap(PushStubURLProtocol.captured.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://relay.example.invalid/v1/register")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(
            with: PushStubURLProtocol.capturedBodies[0]) as? [String: String])
        XCTAssertEqual(body, [
            "device_token": token, "environment": "sandbox",
            "bundle_id": "com.example.fleet", "relay_key_id": "relay-key-id-0123456789ab",
        ])
    }

    func testRefreshSendsTheCapabilityAndReturnsNoNewOne() async throws {
        PushStubURLProtocol.plan = .init(status: 200, body: json([
            "relay_device_id": deviceID, "expires_at": 2_000_000,
        ]))

        let result = try await register(capability: capability)

        XCTAssertNil(result.sendCapability)
        XCTAssertEqual(PushStubURLProtocol.captured.first?.value(forHTTPHeaderField: "Authorization"),
                       "Bearer \(capability)")
    }

    func testOffContractResponsesAreMalformed() async {
        let bodies: [(Int, [String: Any])] = [
            (201, ["relay_device_id": deviceID, "expires_at": 2_000_000]),
            (201, ["relay_device_id": deviceID, "expires_at": 2_000_000, "send_capability": "short"]),
            (200, ["relay_device_id": "too-short", "expires_at": 2_000_000]),
            (200, ["relay_device_id": deviceID]),
        ]
        for (status, body) in bodies {
            PushStubURLProtocol.plan = .init(status: status, body: json(body))
            do {
                _ = try await register()
                XCTFail("expected malformed for \(body)")
            } catch {
                XCTAssertEqual(error as? PushRelayError, .malformedResponse)
            }
        }
    }

    func testStatusCodesMapToRelayErrors() async {
        let cases: [(Int, PushRelayError)] = [
            (401, .unauthorized), (403, .unauthorized), (429, .rateLimited),
            (503, .unreachable), (400, .rejected(status: 400)),
        ]
        for (status, expected) in cases {
            PushStubURLProtocol.plan = .init(status: status, body: json(["error": "x"]))
            do {
                _ = try await register()
                XCTFail("expected \(expected)")
            } catch {
                XCTAssertEqual(error as? PushRelayError, expected)
            }
        }
    }

    func testTransportFailureIsUnreachableAndNonHTTPSIsRefused() async {
        PushStubURLProtocol.plan = .init(failure: URLError(.notConnectedToInternet))
        do {
            _ = try await register()
            XCTFail("expected unreachable")
        } catch {
            XCTAssertEqual(error as? PushRelayError, .unreachable)
        }
        PushStubURLProtocol.reset()
        do {
            _ = try await PushRelayClient(urlSession: session()).register(
                relayURL: URL(string: "http://relay.example.invalid")!, deviceToken: token,
                environment: .production, bundleID: "com.example.fleet",
                relayKeyID: "relay-key-id-0123456789ab", capability: nil)
            XCTFail("expected invalid relay URL")
        } catch {
            XCTAssertEqual(error as? PushRelayError, .invalidRelayURL)
        }
        XCTAssertTrue(PushStubURLProtocol.captured.isEmpty, "nothing is sent to a non-https relay")
    }

    func testUnregisterDeletesWithTheCapabilityAndTreatsGoneAsDone() async throws {
        let client = PushRelayClient(urlSession: session())
        PushStubURLProtocol.plan = .init(status: 404)
        try await client.unregister(relayURL: relayURL, relayDeviceID: deviceID, capability: capability)
        let request = try XCTUnwrap(PushStubURLProtocol.captured.first)
        XCTAssertEqual(request.httpMethod, "DELETE")
        XCTAssertEqual(request.url?.absoluteString, "https://relay.example.invalid/v1/register/\(deviceID)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(capability)")

        PushStubURLProtocol.reset()
        do {
            try await client.unregister(relayURL: relayURL, relayDeviceID: "../escape", capability: capability)
            XCTFail("expected a refused id")
        } catch {
            XCTAssertEqual(error as? PushRelayError, .rejected(status: 400))
        }
        XCTAssertTrue(PushStubURLProtocol.captured.isEmpty)
    }
}

final class DashboardPushRegistrationClientTests: XCTestCase {

    private let baseURL = URL(string: "https://gateway.example.invalid:9120")!

    override func setUp() {
        super.setUp()
        PushStubURLProtocol.reset()
    }

    override func tearDown() {
        PushStubURLProtocol.reset()
        super.tearDown()
    }

    private func client(
        credential: @escaping @Sendable () async throws -> KanbanEventStreamClient.HTTPCredential = {
            .sessionTokenHeader("stub-session-token")
        }
    ) -> DashboardPushRegistrationClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PushStubURLProtocol.self]
        return DashboardPushRegistrationClient(baseURL: baseURL, httpCredential: credential,
                                               urlSession: URLSession(configuration: config))
    }

    private let registration = PushGatewayRegistrationRequest(
        relayURL: URL(string: "https://relay.example.invalid")!,
        relayDeviceID: "AbCdEfGhIjKlMnOpQrStUv",
        sendCapability: String(repeating: "c", count: 43),
        devicePublicKey: "device-public-key",
        keyID: "relay-key-id-0123456789ab",
        label: "Test Phone")

    private func json(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    func testRegisterPostsThePluginContractWithTheSessionToken() async throws {
        PushStubURLProtocol.plan = .init(status: 201, body: json(["id": "0123456789ab"]))

        let id = try await client().register(registration)

        XCTAssertEqual(id, "0123456789ab")
        let request = try XCTUnwrap(PushStubURLProtocol.captured.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString,
                       "https://gateway.example.invalid:9120/api/plugins/fleet-liveops/push/register")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Hermes-Session-Token"), "stub-session-token")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(
            with: PushStubURLProtocol.capturedBodies[0]) as? [String: String])
        XCTAssertEqual(body, [
            "relay_url": "https://relay.example.invalid",
            "relay_device_id": "AbCdEfGhIjKlMnOpQrStUv",
            "send_capability": String(repeating: "c", count: 43),
            "device_public_key": "device-public-key",
            "key_id": "relay-key-id-0123456789ab",
            "label": "Test Phone",
        ])
    }

    func testRegisterMapsPluginRefusals() async {
        let cases: [(Int, [String: Any], PushGatewayRegistrationError)] = [
            (404, [:], .pluginMissing),
            (405, [:], .pluginMissing),
            (401, [:], .authFailed),
            (503, [:], .pushUnavailable),
            (502, [:], .unreachable),
            (409, ["error": "too_many_devices"], .tooManyDevices),
            (409, ["error": "key_id_in_use"], .keyIDInUse),
            (422, [:], .rejected(status: 422)),
            (201, ["id": "NOT-A-LOCAL-ID"], .unreachable),
        ]
        for (status, body, expected) in cases {
            PushStubURLProtocol.plan = .init(status: status, body: json(body))
            do {
                _ = try await client().register(registration)
                XCTFail("expected \(expected)")
            } catch {
                XCTAssertEqual(error as? PushGatewayRegistrationError, expected, "status \(status)")
            }
        }
    }

    func testCredentialFailureIsAuthFailedAndSendsNothing() async {
        struct NoCredential: Error {}
        do {
            _ = try await client(credential: { throw NoCredential() }).register(registration)
            XCTFail("expected authFailed")
        } catch {
            XCTAssertEqual(error as? PushGatewayRegistrationError, .authFailed)
        }
        XCTAssertTrue(PushStubURLProtocol.captured.isEmpty)
    }

    func testUnregisterDeletesKnownIDsOnlyAndTreatsGoneAsDone() async throws {
        PushStubURLProtocol.plan = .init(status: 404)
        try await client(credential: { .bearer("stub-bearer") }).unregister(registrationID: "0123456789ab")
        let request = try XCTUnwrap(PushStubURLProtocol.captured.first)
        XCTAssertEqual(request.httpMethod, "DELETE")
        XCTAssertEqual(request.url?.path, "/api/plugins/fleet-liveops/push/register/0123456789ab")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer stub-bearer")

        PushStubURLProtocol.reset()
        try await client().unregister(registrationID: "../../escape")
        XCTAssertTrue(PushStubURLProtocol.captured.isEmpty, "an id off the plugin's shape is never sent")
    }
}
