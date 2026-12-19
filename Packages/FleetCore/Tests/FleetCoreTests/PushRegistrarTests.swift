import XCTest
@testable import FleetCore

/// The app-side push registration rules. Synthetic fixtures only: no real
/// relay host, device token, capability or key.
final class PushRegistrarTests: XCTestCase {

    private let gatewayA = GatewayID(rawValue: "gw-a")
    private let gatewayB = GatewayID(rawValue: "gw-b")
    private let start = Date(timeIntervalSince1970: 1_000_000)
    private let relayURL = URL(string: "https://relay.example.test")!

    private func device(token: String = String(repeating: "ab", count: 32),
                        relay: URL? = nil,
                        environment: PushEnvironment = .sandbox) -> PushDeviceContext {
        PushDeviceContext(relayURL: relay ?? relayURL, deviceToken: token, environment: environment,
                          bundleID: "com.example.fleet", devicePublicKey: "device-public-key",
                          label: "Test Phone")
    }

    private func makeRegistrar(relay: FakeRelay, store: InMemoryPushRegistrationStore,
                               clock: TestClock) -> PushRegistrar {
        let keys = KeyIDSource()
        return PushRegistrar(relay: relay, store: store,
                             makeKeyID: { keys.next() }, now: { clock.now })
    }

    func testFreshSyncRegistersWithRelayThenGateway() async throws {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        let gateway = FakeGateway()
        let store = InMemoryPushRegistrationStore()
        let registrar = makeRegistrar(relay: relay, store: store, clock: clock)

        let statuses = await registrar.sync(device: device(),
                                            targets: [PushGatewayTarget(id: gatewayA, client: gateway)])

        XCTAssertEqual(statuses, [gatewayA: .registered])
        let registers = await relay.registers
        XCTAssertEqual(registers.count, 1)
        XCTAssertNil(registers.first?.capability, "a fresh registration asks the relay for a capability")
        XCTAssertEqual(registers.first?.keyID, "key-1")
        let requests = await gateway.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.keyID, "key-1")
        XCTAssertEqual(requests.first?.sendCapability, "cap-1")
        XCTAssertEqual(requests.first?.devicePublicKey, "device-public-key")
        XCTAssertEqual(requests.first?.label, "Test Phone")
        let records = try await store.loadRecords()
        XCTAssertEqual(records[gatewayA]?.gatewayRegistrationID, "reg-1")
        let registered = await registrar.registeredGateways()
        XCTAssertEqual(registered, [gatewayA])
    }

    func testEachGatewayGetsItsOwnKeyID() async {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        let registrar = makeRegistrar(relay: relay, store: InMemoryPushRegistrationStore(),
                                      clock: clock)
        _ = await registrar.sync(device: device(), targets: [
            PushGatewayTarget(id: gatewayA, client: FakeGateway()),
            PushGatewayTarget(id: gatewayB, client: FakeGateway()),
        ])
        let keyIDs = await relay.registers.map(\.keyID)
        XCTAssertEqual(Set(keyIDs).count, 2, "a relay key id is never shared between gateways")
    }

    func testSyncInsideTheWindowDoesNothingNew() async {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        let gateway = FakeGateway()
        let registrar = makeRegistrar(relay: relay, store: InMemoryPushRegistrationStore(), clock: clock)
        let target = PushGatewayTarget(id: gatewayA, client: gateway)
        _ = await registrar.sync(device: device(), targets: [target])

        clock.now = start.addingTimeInterval(86_400)
        let statuses = await registrar.sync(device: device(), targets: [target])

        XCTAssertEqual(statuses, [gatewayA: .registered])
        let registerCount = await relay.registers.count
        let gatewayCount = await gateway.requests.count
        XCTAssertEqual(registerCount, 1)
        XCTAssertEqual(gatewayCount, 1)
    }

    func testRefreshPresentsTheStoredCapabilityAndKeepsTheGateway() async throws {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        let gateway = FakeGateway()
        let store = InMemoryPushRegistrationStore()
        let registrar = makeRegistrar(relay: relay, store: store, clock: clock)
        let target = PushGatewayTarget(id: gatewayA, client: gateway)
        _ = await registrar.sync(device: device(), targets: [target])

        clock.now = start.addingTimeInterval(20 * 86_400)
        await relay.setRefreshRotates(false)
        let statuses = await registrar.sync(device: device(), targets: [target])

        XCTAssertEqual(statuses, [gatewayA: .registered])
        let registers = await relay.registers
        XCTAssertEqual(registers.count, 2)
        XCTAssertEqual(registers.last?.capability, "cap-1")
        XCTAssertEqual(registers.last?.keyID, "key-1")
        let gatewayCount = await gateway.requests.count
        XCTAssertEqual(gatewayCount, 1, "a plain refresh does not bother the gateway")
        let records = try await store.loadRecords()
        XCTAssertEqual(records[gatewayA]?.expiresAt, clock.now.addingTimeInterval(30 * 86_400))
    }

    func testRotatedCapabilityReachesTheGateway() async throws {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        let gateway = FakeGateway()
        let store = InMemoryPushRegistrationStore()
        let registrar = makeRegistrar(relay: relay, store: store, clock: clock)
        let target = PushGatewayTarget(id: gatewayA, client: gateway)
        _ = await registrar.sync(device: device(), targets: [target])

        clock.now = start.addingTimeInterval(20 * 86_400)
        await relay.setRefreshRotates(true)
        let statuses = await registrar.sync(device: device(), targets: [target])

        XCTAssertEqual(statuses, [gatewayA: .registered])
        let requests = await gateway.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.last?.sendCapability, "cap-2")
        XCTAssertEqual(requests.last?.keyID, "key-1")
        let records = try await store.loadRecords()
        XCTAssertEqual(records[gatewayA]?.sendCapability, "cap-2")
    }

    func testUnreachableRelayKeepsTheRecordAndItsStatus() async throws {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        let store = InMemoryPushRegistrationStore()
        let registrar = makeRegistrar(relay: relay, store: store, clock: clock)
        let target = PushGatewayTarget(id: gatewayA, client: FakeGateway())
        _ = await registrar.sync(device: device(), targets: [target])
        let before = try await store.loadRecords()

        clock.now = start.addingTimeInterval(20 * 86_400)
        await relay.setFailure(.unreachable)
        let statuses = await registrar.sync(device: device(), targets: [target])

        XCTAssertEqual(statuses, [gatewayA: .registered])
        let after = try await store.loadRecords()
        XCTAssertEqual(after, before)
    }

    func testRelayRefusingTheRefreshStartsOver() async throws {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        let gateway = FakeGateway()
        let store = InMemoryPushRegistrationStore()
        let registrar = makeRegistrar(relay: relay, store: store, clock: clock)
        let target = PushGatewayTarget(id: gatewayA, client: gateway)
        _ = await registrar.sync(device: device(), targets: [target])

        clock.now = start.addingTimeInterval(20 * 86_400)
        await relay.setFailure(.unauthorized, once: true)
        let statuses = await registrar.sync(device: device(), targets: [target])

        XCTAssertEqual(statuses, [gatewayA: .registered])
        let unregistered = await gateway.unregistered
        XCTAssertEqual(unregistered, ["reg-1"])
        let records = try await store.loadRecords()
        XCTAssertEqual(records[gatewayA]?.relayKeyID, "key-2")
    }

    func testFreshRelayFailureStoresNothing() async throws {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        await relay.setFailure(.unreachable)
        let gateway = FakeGateway()
        let store = InMemoryPushRegistrationStore()
        let registrar = makeRegistrar(relay: relay, store: store, clock: clock)

        let statuses = await registrar.sync(device: device(),
                                            targets: [PushGatewayTarget(id: gatewayA, client: gateway)])

        XCTAssertEqual(statuses, [gatewayA: .relayFailed])
        let records = try await store.loadRecords()
        XCTAssertTrue(records.isEmpty)
        let gatewayCount = await gateway.requests.count
        XCTAssertEqual(gatewayCount, 0)
    }

    func testMissingKeyIDIsARelayFailure() async {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        let registrar = PushRegistrar(relay: relay, store: InMemoryPushRegistrationStore(),
                                      makeKeyID: { nil }, now: { clock.now })
        let statuses = await registrar.sync(device: device(),
                                            targets: [PushGatewayTarget(id: gatewayA, client: FakeGateway())])
        XCTAssertEqual(statuses, [gatewayA: .relayFailed])
        let registerCount = await relay.registers.count
        XCTAssertEqual(registerCount, 0)
    }

    func testGatewayErrorsMapToSettingsStatuses() async {
        let cases: [(PushGatewayRegistrationError, PushGatewayStatus)] = [
            (.pluginMissing, .pluginMissing),
            (.pushUnavailable, .pushUnavailable),
            (.authFailed, .authFailed),
            (.tooManyDevices, .tooManyDevices),
            (.rejected(status: 500), .unreachable),
            (.unreachable, .unreachable),
            (.keyIDInUse, .unreachable),
        ]
        for (error, expected) in cases {
            let clock = TestClock(start)
            let relay = FakeRelay(clock: clock)
            let gateway = FakeGateway(failure: error)
            let registrar = makeRegistrar(relay: relay, store: InMemoryPushRegistrationStore(),
                                          clock: clock)
            let statuses = await registrar.sync(device: device(),
                                                targets: [PushGatewayTarget(id: gatewayA, client: gateway)])
            XCTAssertEqual(statuses[gatewayA], expected, "\(error)")
        }
    }

    func testGatewayRefusalKeepsTheRelayRecordForTheNextTry() async throws {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        let gateway = FakeGateway(failure: .unreachable)
        let store = InMemoryPushRegistrationStore()
        let registrar = makeRegistrar(relay: relay, store: store, clock: clock)
        let target = PushGatewayTarget(id: gatewayA, client: gateway)
        _ = await registrar.sync(device: device(), targets: [target])

        await gateway.setFailure(nil)
        let statuses = await registrar.sync(device: device(), targets: [target])

        XCTAssertEqual(statuses, [gatewayA: .registered])
        let registerCount = await relay.registers.count
        XCTAssertEqual(registerCount, 1, "the relay registration is reused, not repeated")
        let records = try await store.loadRecords()
        XCTAssertEqual(records[gatewayA]?.gatewayRegistrationID, "reg-1")
    }

    func testKeyIDInUseDropsTheRelayRegistration() async throws {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        let store = InMemoryPushRegistrationStore()
        let registrar = makeRegistrar(relay: relay, store: store, clock: clock)
        _ = await registrar.sync(device: device(),
                                 targets: [PushGatewayTarget(id: gatewayA, client: FakeGateway(failure: .keyIDInUse))])
        let unregistered = await relay.unregistered
        XCTAssertEqual(unregistered, ["relay-1"])
        let records = try await store.loadRecords()
        XCTAssertNil(records[gatewayA])
    }

    func testNewDeviceTokenStartsFreshAndRemovesTheOldRegistration() async throws {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        let gateway = FakeGateway()
        let store = InMemoryPushRegistrationStore()
        let registrar = makeRegistrar(relay: relay, store: store, clock: clock)
        let target = PushGatewayTarget(id: gatewayA, client: gateway)
        _ = await registrar.sync(device: device(), targets: [target])

        let newToken = String(repeating: "cd", count: 32)
        let statuses = await registrar.sync(device: device(token: newToken), targets: [target])

        XCTAssertEqual(statuses, [gatewayA: .registered])
        let unregisteredGateway = await gateway.unregistered
        let unregisteredRelay = await relay.unregistered
        XCTAssertEqual(unregisteredGateway, ["reg-1"])
        XCTAssertEqual(unregisteredRelay, ["relay-1"])
        let records = try await store.loadRecords()
        XCTAssertEqual(records[gatewayA]?.deviceToken, newToken)
        XCTAssertEqual(records[gatewayA]?.relayKeyID, "key-2")
    }

    func testNewEnvironmentOrRelayStartsFresh() async throws {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        let store = InMemoryPushRegistrationStore()
        let registrar = makeRegistrar(relay: relay, store: store, clock: clock)
        let target = PushGatewayTarget(id: gatewayA, client: FakeGateway())
        _ = await registrar.sync(device: device(), targets: [target])
        _ = await registrar.sync(device: device(environment: .production), targets: [target])
        _ = await registrar.sync(device: device(relay: URL(string: "https://other.example.test")!),
                                 targets: [target])
        let keyIDs = await relay.registers.map(\.keyID)
        XCTAssertEqual(keyIDs, ["key-1", "key-2", "key-3"])
        let records = try await store.loadRecords()
        XCTAssertEqual(records[gatewayA]?.relayURL.host, "other.example.test")
    }

    func testRemovedGatewaysAreCleanedUp() async throws {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        let gatewayClientB = FakeGateway()
        let store = InMemoryPushRegistrationStore()
        let registrar = makeRegistrar(relay: relay, store: store, clock: clock)
        _ = await registrar.sync(device: device(), targets: [
            PushGatewayTarget(id: gatewayA, client: FakeGateway()),
            PushGatewayTarget(id: gatewayB, client: gatewayClientB),
        ])

        _ = await registrar.sync(device: device(),
                                 targets: [PushGatewayTarget(id: gatewayA, client: FakeGateway())],
                                 removed: [gatewayB: gatewayClientB])

        let records = try await store.loadRecords()
        XCTAssertEqual(Set(records.keys), [gatewayA])
        let unregistered = await gatewayClientB.unregistered
        XCTAssertEqual(unregistered.count, 1)
        let relayUnregistered = await relay.unregistered
        XCTAssertEqual(relayUnregistered.count, 1)
    }

    func testRemoveAllClearsEveryRegistration() async throws {
        let clock = TestClock(start)
        let relay = FakeRelay(clock: clock)
        let gatewayClientA = FakeGateway()
        let store = InMemoryPushRegistrationStore()
        let registrar = makeRegistrar(relay: relay, store: store, clock: clock)
        _ = await registrar.sync(device: device(), targets: [
            PushGatewayTarget(id: gatewayA, client: gatewayClientA),
            PushGatewayTarget(id: gatewayB, client: FakeGateway()),
        ])

        // Gateway B's client is unknown (removed from the fleet): its relay
        // registration still goes.
        await registrar.removeAll(clients: [gatewayA: gatewayClientA])

        let records = try await store.loadRecords()
        XCTAssertTrue(records.isEmpty)
        let unregisteredA = await gatewayClientA.unregistered
        XCTAssertEqual(unregisteredA, ["reg-1"])
        let relayUnregistered = await relay.unregistered
        XCTAssertEqual(relayUnregistered.count, 2)
        let registered = await registrar.registeredGateways()
        XCTAssertTrue(registered.isEmpty)
    }

    func testRelayURLAcceptsOnlyPlainHTTPSOrigins() {
        XCTAssertEqual(PushRelayURL.parse(" https://Relay.Example.test/ ")?.absoluteString,
                       "https://relay.example.test")
        XCTAssertEqual(PushRelayURL.parse("https://relay.example.test/base//")?.absoluteString,
                       "https://relay.example.test/base")
        XCTAssertEqual(PushRelayURL.parse("HTTPS://relay.example.test:8443")?.absoluteString,
                       "https://relay.example.test:8443")
        XCTAssertNil(PushRelayURL.parse(""))
        XCTAssertNil(PushRelayURL.parse("http://relay.example.test"))
        XCTAssertNil(PushRelayURL.parse("relay.example.test"))
        XCTAssertNil(PushRelayURL.parse("https://user:pass@relay.example.test"))
        XCTAssertNil(PushRelayURL.parse("https://relay.example.test/?a=1"))
        XCTAssertNil(PushRelayURL.parse("https://relay.example.test/#frag"))
        XCTAssertNil(PushRelayURL.parse("https:///path-only"))
    }
}

// MARK: Fakes

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date
    init(_ start: Date) { value = start }
    var now: Date {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private final class KeyIDSource: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> String? {
        lock.withLock {
            count += 1
            return "key-\(count)"
        }
    }
}

private actor FakeRelay: PushRelayRegistering {
    struct Register: Sendable {
        let keyID: String
        let capability: String?
    }

    private let clock: TestClock
    private let lifetime: TimeInterval = 30 * 86_400
    private(set) var registers: [Register] = []
    private(set) var unregistered: [String] = []
    private var devices: [String: String] = [:]
    private var capabilityCount = 0
    private var refreshRotates = false
    private var failure: PushRelayError?
    private var failOnce = false

    init(clock: TestClock) {
        self.clock = clock
    }

    func setRefreshRotates(_ value: Bool) { refreshRotates = value }

    func setFailure(_ error: PushRelayError?, once: Bool = false) {
        failure = error
        failOnce = once
    }

    func register(relayURL: URL, deviceToken: String, environment: PushEnvironment, bundleID: String,
                  relayKeyID: String, capability: String?) async throws -> PushRelayRegistration {
        if let failure {
            if failOnce { self.failure = nil }
            throw failure
        }
        registers.append(Register(keyID: relayKeyID, capability: capability))
        let identity = "\(relayURL.absoluteString)|\(deviceToken)|\(environment.rawValue)|\(relayKeyID)"
        let deviceID = devices[identity] ?? "relay-\(devices.count + 1)"
        devices[identity] = deviceID
        var issued: String?
        if capability == nil || refreshRotates {
            capabilityCount += 1
            issued = "cap-\(capabilityCount)"
        }
        return PushRelayRegistration(relayDeviceID: deviceID,
                                     expiresAt: clock.now.addingTimeInterval(lifetime),
                                     sendCapability: issued)
    }

    func unregister(relayURL: URL, relayDeviceID: String, capability: String) async throws {
        unregistered.append(relayDeviceID)
    }
}

private actor FakeGateway: PushGatewayRegistering {
    private(set) var requests: [PushGatewayRegistrationRequest] = []
    private(set) var unregistered: [String] = []
    private var failure: PushGatewayRegistrationError?
    private var count = 0

    init(failure: PushGatewayRegistrationError? = nil) {
        self.failure = failure
    }

    func setFailure(_ error: PushGatewayRegistrationError?) { failure = error }

    func register(_ request: PushGatewayRegistrationRequest) async throws -> String {
        if let failure { throw failure }
        requests.append(request)
        count += 1
        return "reg-\(count)"
    }

    func unregister(registrationID: String) async throws {
        unregistered.append(registrationID)
    }
}
