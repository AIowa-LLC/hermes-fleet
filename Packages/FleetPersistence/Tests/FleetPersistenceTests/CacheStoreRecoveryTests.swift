import XCTest
import SwiftData
import FleetCore
@testable import FleetPersistence

/// P0.4b: quarantine-and-rebuild when the cache store cannot be opened.
final class CacheStoreRecoveryTests: XCTestCase {
    private var directory: URL!
    private var storeURL: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CacheStoreRecovery-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("HermesFleetCache", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        storeURL = directory.appendingPathComponent("cache.store")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory.deletingLastPathComponent())
    }

    private func gateway(_ id: String, name: String) -> StoredGatewayRecord {
        StoredGatewayRecord(
            id: id, displayName: name, endpoint: "https://\(id)",
            authConfiguration: GatewayAuthConfiguration(strategy: .sessionToken, credentialStored: true),
            authConfigured: true)
    }

    func testProtectionVerifierReadsTheStoreFamilyAndPassesWithoutPaths() throws {
        try Data("synthetic-cache".utf8).write(to: storeURL)
        for suffix in ["-wal", "-shm"] {
            try Data("synthetic-\(suffix)".utf8).write(to: URL(fileURLWithPath: storeURL.path + suffix))
        }
        try CacheStoreProtection.applyStoreFamily(to: storeURL)

        let report = CacheStoreProtection.verify(storeURL: storeURL)

        XCTAssertTrue(report.isFullyProtected)
        XCTAssertEqual(Set(report.entries.map(\.role)), ["directory", "store", "wal", "shm"])
        XCTAssertEqual(report.diagnosticsDetail, "local cache protection verified")
        XCTAssertFalse(report.diagnosticsDetail.contains(storeURL.path))
    }

    func testProtectionVerifierReportsMissingBackupExclusionByRoleOnly() throws {
        let report = CacheStoreProtectionReport(entries: [
            .init(role: "store", attributes: .init(backupExcluded: false, protectionClass: nil)),
        ])

        XCTAssertFalse(report.isFullyProtected)
        XCTAssertTrue(report.diagnosticsDetail.contains("store:backup included"))
        XCTAssertFalse(report.diagnosticsDetail.contains(storeURL.path))
    }

    /// Writes a healthy store with two saved gateways and one transcript.
    private func seedHealthyStore() async throws {
        let store = try SwiftDataCacheStore.makeFileBacked(storeURL: storeURL)
        try await store.saveGatewayRecord(gateway("gw-a.example.invalid", name: "Alpha"))
        try await store.saveGatewayRecord(gateway("gw-b.example.invalid", name: "Beta"))
        try await store.saveHistory(
            SessionHistory(sessionID: "s1", count: 1, messages: [
                SessionMessage(role: .user, text: "private transcript", timestamp: 1, rowID: "r1"),
            ]),
            for: GatewayID(rawValue: "gw-a.example.invalid"))
    }

    private func quarantineGenerations() throws -> [URL] {
        let root = SwiftDataCacheStore.quarantineDirectory(for: storeURL)
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    }

    // MARK: Healthy path

    func testHealthyStoreOpensWithoutRecovery() async throws {
        try await seedHealthyStore()
        let result = try SwiftDataCacheStore.openWithRecovery(storeURL: storeURL)
        XCTAssertNil(result.recovery)
        let gateways = try await result.store.loadGatewayRecords()
        XCTAssertEqual(gateways.count, 2)
        XCTAssertTrue(try quarantineGenerations().isEmpty)
    }

    // MARK: Quarantine + salvage

    func testUnreadableStoreIsQuarantinedRebuiltAndGatewaysSalvaged() async throws {
        try await seedHealthyStore()

        let result = try SwiftDataCacheStore.openWithRecovery(
            storeURL: storeURL, faults: [.unreadablePrimaryStore])

        let report = try XCTUnwrap(result.recovery)
        XCTAssertEqual(report.outcome, .quarantinedAndRebuilt)
        XCTAssertEqual(report.registry, .salvaged(count: 2))
        XCTAssertTrue(report.notices.isEmpty, "a fully salvaged registry needs no notice")

        // Gateways survive; the transcript went with the quarantined file.
        let gateways = try await result.store.loadGatewayRecords()
        XCTAssertEqual(gateways.map(\.displayName), ["Alpha", "Beta"])
        XCTAssertEqual(gateways.first?.authConfiguration.strategy, .sessionToken)
        XCTAssertEqual(gateways.first?.authConfiguration.credentialStored, true)
        let history = try await result.store.loadHistory(
            sessionID: "s1", for: GatewayID(rawValue: "gw-a.example.invalid"))
        XCTAssertNil(history, "transcripts are not carried into the rebuilt store")

        // The rebuilt store is file-backed, protected, and usable.
        XCTAssertEqual(result.store.storeURL, storeURL)
        XCTAssertEqual(CacheStoreProtection.read(from: storeURL).backupExcluded, true)
        try await result.store.saveGatewayRecord(gateway("gw-c.example.invalid", name: "Gamma"))

        // The store directory itself is untouched (fresh-install detection).
        var isDirectory: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory))
        XCTAssertTrue(isDirectory.boolValue)
    }

    func testQuarantinedFilesAreBackupExcludedAndScratchIsRemoved() async throws {
        try await seedHealthyStore()
        let result = try SwiftDataCacheStore.openWithRecovery(
            storeURL: storeURL, faults: [.unreadablePrimaryStore])
        XCTAssertNotNil(result.recovery)

        let root = SwiftDataCacheStore.quarantineDirectory(for: storeURL)
        XCTAssertEqual(CacheStoreProtection.read(from: root).backupExcluded, true)
        let generations = try quarantineGenerations()
        XCTAssertEqual(generations.count, 1, "only the timestamped generation remains (no scratch dir)")
        let generation = try XCTUnwrap(generations.first)
        XCTAssertEqual(CacheStoreProtection.read(from: generation).backupExcluded, true)

        let files = try FileManager.default.contentsOfDirectory(at: generation, includingPropertiesForKeys: nil)
        XCTAssertTrue(files.contains { $0.lastPathComponent == "cache.store" })
        for file in files {
            XCTAssertEqual(
                CacheStoreProtection.read(from: file).backupExcluded, true,
                "\(file.lastPathComponent) must be backup-excluded")
        }
    }

    func testOnlyOneQuarantineGenerationIsKept() async throws {
        try await seedHealthyStore()
        _ = try SwiftDataCacheStore.openWithRecovery(
            storeURL: storeURL, faults: [.unreadablePrimaryStore],
            now: Date(timeIntervalSince1970: 1_700_000_000))
        let first = try quarantineGenerations()
        XCTAssertEqual(first.count, 1)

        _ = try SwiftDataCacheStore.openWithRecovery(
            storeURL: storeURL, faults: [.unreadablePrimaryStore],
            now: Date(timeIntervalSince1970: 1_700_000_900))
        let second = try quarantineGenerations()
        XCTAssertEqual(second.count, 1)
        XCTAssertNotEqual(first.first?.lastPathComponent, second.first?.lastPathComponent)
    }

    // MARK: Genuinely corrupt file

    func testCorruptStoreFileIsQuarantinedAndFreshStoreWorks() async throws {
        try Data("this is not a sqlite database".utf8).write(to: storeURL)

        let result = try SwiftDataCacheStore.openWithRecovery(storeURL: storeURL)

        let report = try XCTUnwrap(result.recovery)
        XCTAssertEqual(report.outcome, .quarantinedAndRebuilt)
        XCTAssertEqual(report.registry, .lost, "the registry could not be read from a corrupt file")
        XCTAssertTrue(report.notices.contains(.savedGatewaysNeedReadding))
        XCTAssertFalse(report.notices.contains(.runningWithoutLocalCache))

        try await result.store.saveGatewayRecord(gateway("gw-d.example.invalid", name: "Delta"))
        let loaded = try await result.store.loadGatewayRecords()
        XCTAssertEqual(loaded.map(\.displayName), ["Delta"])
        XCTAssertEqual(try quarantineGenerations().count, 1)
    }

    // MARK: Fallbacks

    func testFreshStoreFailureFallsBackToInMemoryWithoutTrapping() async throws {
        try await seedHealthyStore()
        let result = try SwiftDataCacheStore.openWithRecovery(
            storeURL: storeURL, faults: [.unreadablePrimaryStore, .freshFileBackedStore])

        let report = try XCTUnwrap(result.recovery)
        XCTAssertEqual(report.outcome, .inMemoryFallback)
        XCTAssertTrue(report.notices.contains(.runningWithoutLocalCache))
        XCTAssertNil(result.store.storeURL, "in-memory store has no file")
        let gateways = try await result.store.loadGatewayRecords()
        XCTAssertEqual(gateways.count, 2, "salvaged gateways still serve this session")
    }

    func testUnrecoverableFailureThrowsInsteadOfTrapping() throws {
        XCTAssertThrowsError(try SwiftDataCacheStore.openWithRecovery(
            storeURL: storeURL,
            faults: [.unreadablePrimaryStore, .freshFileBackedStore, .inMemoryStore])
        ) { error in
            let report = (error as? CacheOpenError)?.report
            XCTAssertEqual(report?.outcome, .inMemoryFallback)
        }
    }

    func testLockedStoreIsLeftUntouchedAndRunsInMemory() async throws {
        // Locked files are opaque to recovery: it must not open or decode
        // them. A live SwiftData seed can checkpoint after the byte snapshot,
        // so use static bytes with no unrelated writer and cover every member.
        let primary = try XCTUnwrap(storeURL)
        let members = [primary, URL(fileURLWithPath: primary.path + "-wal"),
                       URL(fileURLWithPath: primary.path + "-shm")]
        let before = members.enumerated().map { index, url in
            (url, Data("locked cache member \(index)".utf8))
        }
        for (url, bytes) in before { try bytes.write(to: url) }

        let result = try SwiftDataCacheStore.openWithRecovery(
            storeURL: storeURL, faults: [.unreadablePrimaryStore, .protectedDataUnavailable])

        let report = try XCTUnwrap(result.recovery)
        XCTAssertEqual(report.outcome, .storeLockedInMemory)
        XCTAssertEqual(report.registry, .nothingToRestore)
        XCTAssertTrue(report.notices.contains(.runningWithoutLocalCache))
        XCTAssertNil(result.store.storeURL, "locked data must use an in-memory store")
        try await result.store.saveGatewayRecord(gateway("memory.example.invalid", name: "In memory"))
        let loaded = try await result.store.loadGatewayRecords()
        XCTAssertEqual(loaded.map(\.displayName), ["In memory"], "fallback must remain usable")
        for (url, bytes) in before {
            XCTAssertEqual(try Data(contentsOf: url), bytes,
                           "\(url.lastPathComponent) must not be touched")
        }
        XCTAssertTrue(try quarantineGenerations().isEmpty)
    }

    // MARK: Redaction

    func testDiagnosticsDetailCarriesNoPathsOrNames() async throws {
        try await seedHealthyStore()
        let result = try SwiftDataCacheStore.openWithRecovery(
            storeURL: storeURL, faults: [.unreadablePrimaryStore])
        let detail = try XCTUnwrap(result.recovery).diagnosticsDetail

        XCTAssertFalse(detail.contains("/"), "no filesystem path")
        XCTAssertFalse(detail.contains(directory.lastPathComponent))
        XCTAssertFalse(detail.contains("gw-a"), "no hostnames")
        XCTAssertFalse(detail.contains("Alpha"), "no gateway names")
        XCTAssertTrue(detail.contains("InjectedCacheOpenFault"), "type-only cause")
    }
}
