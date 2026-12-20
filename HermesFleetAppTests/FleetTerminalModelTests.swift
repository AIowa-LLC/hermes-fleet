import XCTest
import FleetCore
import FleetSecurity
@testable import FleetUI
@testable import HermesFleetApp

/// Terminal: the screen model over a scripted SSH connector. Covers the
/// form checks, trust on first use, a changed server key, sign-in failure,
/// buffered output, resize and the end of a session.
@MainActor
final class FleetTerminalModelTests: XCTestCase {

    // MARK: - Scripted seam

    private final class ScriptedSession: TerminalSession, @unchecked Sendable {
        let events: AsyncStream<TerminalSessionEvent>
        private let continuation: AsyncStream<TerminalSessionEvent>.Continuation
        private let lock = NSLock()
        private var _sent: [Data] = []
        private var _sizes: [[Int]] = []
        private var _closed = false

        init() {
            (events, continuation) = AsyncStream.makeStream(of: TerminalSessionEvent.self)
        }

        var sent: [Data] { lock.withLock { _sent } }
        var sizes: [[Int]] { lock.withLock { _sizes } }
        var closed: Bool { lock.withLock { _closed } }

        func emit(_ event: TerminalSessionEvent) { continuation.yield(event) }
        func send(_ bytes: Data) { lock.withLock { _sent.append(bytes) } }
        func resize(columns: Int, rows: Int) { lock.withLock { _sizes.append([columns, rows]) } }
        func close() {
            lock.withLock { _closed = true }
            continuation.finish()
        }
    }

    private final class ScriptedConnector: TerminalConnecting, @unchecked Sendable {
        enum Outcome { case open, fail(TerminalConnectionError) }
        let session = ScriptedSession()
        private let lock = NSLock()
        private let fingerprint: String
        private let outcome: Outcome
        private var _requests: [TerminalConnectRequest] = []

        init(fingerprint: String = "SHA256:server-key-one", outcome: Outcome = .open) {
            self.fingerprint = fingerprint
            self.outcome = outcome
        }

        var requests: [TerminalConnectRequest] { lock.withLock { _requests } }

        func connect(
            _ request: TerminalConnectRequest,
            privateKey: Data,
            checkHostKey: @escaping @Sendable (String) async -> Bool
        ) async throws -> any TerminalSession {
            lock.withLock { _requests.append(request) }
            guard await checkHostKey(fingerprint) else { throw TerminalConnectionError.hostKeyRejected }
            switch outcome {
            case .open: return session
            case .fail(let error): throw error
            }
        }
    }

    private let gatewayID = GatewayID(rawValue: "gw-terminal")
    private var defaults: UserDefaults!
    private var suiteName = ""

    override func setUp() async throws {
        suiteName = "FleetTerminalModelTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
    }

    private func makeModel(
        connector: ScriptedConnector,
        knownHosts: InMemoryTerminalKnownHostStore = InMemoryTerminalKnownHostStore()
    ) -> FleetTerminalModel {
        let services = FleetTerminalServices(
            connector: connector,
            identity: InMemoryTerminalIdentityStore(),
            knownHosts: knownHosts,
            hostSettings: TerminalHostSettingsStore(defaults: defaults)
        )
        let model = FleetTerminalModel(services: services, gatewayID: gatewayID, suggestedHost: "mini.local")
        model.username = "hermes"
        return model
    }

    private func waitForPhase(_ model: FleetTerminalModel, _ matches: (FleetTerminalModel.Phase) -> Bool) async {
        for _ in 0..<1000 where !matches(model.phase) {
            await Task.yield()
        }
    }

    // MARK: - Tests

    func testSuggestedHostAndDefaultPortFillTheForm() {
        let model = makeModel(connector: ScriptedConnector())
        XCTAssertEqual(model.host, "mini.local")
        XCTAssertEqual(model.port, "22")
        XCTAssertEqual(model.phase, .setup)
    }

    func testInvalidFormShowsAnErrorAndNeverConnects() async {
        let connector = ScriptedConnector()
        let model = makeModel(connector: connector)
        model.username = ""
        await model.connect()
        XCTAssertEqual(model.formError, FleetTerminalModel.message(for: .missingUsername))
        XCTAssertEqual(model.phase, .setup)
        XCTAssertTrue(connector.requests.isEmpty)

        model.username = "hermes"
        model.port = "70000"
        await model.connect()
        XCTAssertEqual(model.formError, FleetTerminalModel.message(for: .invalidPort))
        XCTAssertTrue(connector.requests.isEmpty)
    }

    func testFirstUseAsksAndTrustingRemembersTheKey() async {
        let connector = ScriptedConnector()
        let knownHosts = InMemoryTerminalKnownHostStore()
        let model = makeModel(connector: connector, knownHosts: knownHosts)

        let connecting = Task { await model.connect() }
        await waitForPhase(model) { if case .confirmingHostKey = $0 { true } else { false } }
        XCTAssertEqual(model.phase, .confirmingHostKey(fingerprint: "SHA256:server-key-one"))

        model.answerHostKey(trust: true)
        await connecting.value

        XCTAssertEqual(model.phase, .connected)
        XCTAssertEqual(try knownHosts.fingerprint(for: "mini.local:22"), "SHA256:server-key-one")
        model.disconnect()
    }

    func testDecliningTheKeyStopsWithoutRememberingIt() async {
        let connector = ScriptedConnector()
        let knownHosts = InMemoryTerminalKnownHostStore()
        let model = makeModel(connector: connector, knownHosts: knownHosts)

        let connecting = Task { await model.connect() }
        await waitForPhase(model) { if case .confirmingHostKey = $0 { true } else { false } }
        model.answerHostKey(trust: false)
        await connecting.value

        XCTAssertEqual(model.phase, .ended(FleetTerminalModel.message(for: .hostKeyRejected, hostKeyChanged: false)))
        XCTAssertNil(try knownHosts.fingerprint(for: "mini.local:22"))
    }

    func testRememberedKeyConnectsWithoutAsking() async throws {
        let knownHosts = InMemoryTerminalKnownHostStore()
        try knownHosts.remember("SHA256:server-key-one", for: "mini.local:22")
        let model = makeModel(connector: ScriptedConnector(), knownHosts: knownHosts)

        await model.connect()

        XCTAssertEqual(model.phase, .connected)
        model.disconnect()
    }

    func testChangedKeyIsRefusedAndCanBeForgotten() async throws {
        let knownHosts = InMemoryTerminalKnownHostStore()
        try knownHosts.remember("SHA256:server-key-one", for: "mini.local:22")
        let model = makeModel(connector: ScriptedConnector(fingerprint: "SHA256:server-key-two"), knownHosts: knownHosts)

        await model.connect()

        XCTAssertTrue(model.hostKeyChanged)
        XCTAssertEqual(model.phase, .ended(FleetTerminalModel.message(for: .hostKeyChanged, hostKeyChanged: true)))
        XCTAssertEqual(try knownHosts.fingerprint(for: "mini.local:22"), "SHA256:server-key-one")

        model.forgetHostKey()
        XCTAssertNil(try knownHosts.fingerprint(for: "mini.local:22"))
        XCTAssertFalse(model.hostKeyChanged)
        XCTAssertEqual(model.phase, .setup)
    }

    func testRefusedKeyLoginPointsAtAuthorizedKeys() async throws {
        let knownHosts = InMemoryTerminalKnownHostStore()
        try knownHosts.remember("SHA256:server-key-one", for: "mini.local:22")
        let model = makeModel(connector: ScriptedConnector(outcome: .fail(.authenticationFailed)), knownHosts: knownHosts)

        await model.connect()

        guard case .ended(let message) = model.phase else { return XCTFail("expected ended, got \(model.phase)") }
        XCTAssertTrue(message.contains("authorized_keys"))
    }

    func testOutputWaitsForTheScreenAndInputReachesTheShell() async throws {
        let knownHosts = InMemoryTerminalKnownHostStore()
        try knownHosts.remember("SHA256:server-key-one", for: "mini.local:22")
        let connector = ScriptedConnector()
        let model = makeModel(connector: connector, knownHosts: knownHosts)
        await model.connect()

        connector.session.emit(.output(Data("hello".utf8)))
        for _ in 0..<200 { await Task.yield() }

        var shown: [Data] = []
        model.attach { shown.append($0) }
        XCTAssertEqual(shown, [Data("hello".utf8)])

        model.send(Data("ls\r".utf8))
        XCTAssertEqual(connector.session.sent, [Data("ls\r".utf8)])

        model.resize(columns: 2, rows: 1000)
        XCTAssertEqual(connector.session.sizes, [[20, 300]])
        model.disconnect()
        XCTAssertTrue(connector.session.closed)
    }

    func testShellExitEndsTheSessionWithItsStatus() async throws {
        let knownHosts = InMemoryTerminalKnownHostStore()
        try knownHosts.remember("SHA256:server-key-one", for: "mini.local:22")
        let connector = ScriptedConnector()
        let model = makeModel(connector: connector, knownHosts: knownHosts)
        await model.connect()

        connector.session.emit(.closed(exitStatus: 3))
        await waitForPhase(model) { if case .ended = $0 { true } else { false } }

        XCTAssertEqual(model.phase, .ended(FleetTerminalModel.endedMessage(exitStatus: 3)))
    }

    func testHostSettingsAreSavedPerGateway() async throws {
        let knownHosts = InMemoryTerminalKnownHostStore()
        try knownHosts.remember("SHA256:server-key-one", for: "studio.local:2222")
        let model = makeModel(connector: ScriptedConnector(), knownHosts: knownHosts)
        model.host = "studio.local"
        model.port = "2222"
        await model.connect()
        model.disconnect()

        let again = makeModel(connector: ScriptedConnector())
        XCTAssertEqual(again.host, "studio.local")
        XCTAssertEqual(again.port, "2222")
        XCTAssertEqual(TerminalHostSettingsStore(defaults: defaults).settings(for: gatewayID)?.username, "hermes")
    }

    func testDeviceKeyIsShownAsAnAuthorizedKeysLine() {
        let model = makeModel(connector: ScriptedConnector())
        model.loadDeviceKey()
        XCTAssertTrue(model.deviceKeyLine?.hasPrefix("ssh-ed25519 ") ?? false)
        XCTAssertTrue(model.deviceKeyLine?.hasSuffix(" hermes-fleet") ?? false)
        XCTAssertTrue(model.deviceKeyFingerprint?.hasPrefix("SHA256:") ?? false)
    }
}
