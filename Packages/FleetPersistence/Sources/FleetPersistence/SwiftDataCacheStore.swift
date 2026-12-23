import Foundation
import SwiftData
import FleetCore

/// SwiftData-backed non-secret cache (synthesis §12): caches session/event
/// history + seq watermarks + last replay_epoch for relaunch-resume; a stale
/// replay_epoch triggers a fail-closed reset. **Structurally no credentials:
/// every model holds only non-secret transcript/watermark fields — tokens and
/// tickets live exclusively in Keychain (`TokenStoring`), never here.**
///
/// Implements `CacheStoring` (FleetCore) so the replay/service layer and the
/// app composition root depend on the protocol, not on SwiftData (mirrors the
/// M7 seam pattern).
///
/// Concurrency: this is an `actor` owning a `ModelContainer` (@unchecked
/// Sendable). Each operation creates its own `ModelContext` inside the actor,
/// so a context is never shared across concurrency contexts (SwiftData
/// requirement). The cache is intentionally small and bounded (transcripts +
/// watermarks per registered gateway).
public actor SwiftDataCacheStore: CacheStoring, GatewayRecordStoring {
    /// The SwiftData container backing this cache. In-memory in tests /
    /// previews; file-backed in the app with NSFileProtectionComplete +
    /// backup-exclusion applied to the store file. Public read-only so the
    /// composition root can share the container with the ADR-0012 launch
    /// cache (same non-secret posture + file protection, distinct models).
    /// `nonisolated` (immutable + Sendable) so the composition root can
    /// read it without crossing the actor boundary (the `storeURL` pattern).
    nonisolated public let container: ModelContainer

    /// Where the file-backed store lives (nil for in-memory). Used to apply
    /// and verify file-protection attributes. Immutable and Sendable, so it is
    /// `nonisolated` — readable without crossing the actor boundary.
    nonisolated public let storeURL: URL?

    nonisolated public let writeFence = GatewayCacheWriteFence()

    public init(container: ModelContainer, storeURL: URL? = nil) {
        self.container = container
        self.storeURL = storeURL
    }

    // MARK: CacheStoring

    public func saveHistory(_ history: SessionHistory, for gatewayID: GatewayID) async throws {
        try writeFence.write(for: gatewayID) {
            let ctx = ModelContext(container)
            // Replace semantics: delete any existing transcript for this pair,
            // then insert the fresh rows in order.
            // Speed batch: fetch only this session's rows (was a full-table
            // scan filtered in memory).
            let existing = try ctx.fetch(Self.sessionRows(gatewayID: gatewayID.rawValue, sessionID: history.sessionID))
            for row in existing {
                ctx.delete(row)
            }
            for (index, message) in history.messages.enumerated() {
                ctx.insert(CachedMessageRow(
                    gatewayID: gatewayID.rawValue,
                    sessionID: history.sessionID,
                    order: index,
                    role: message.role.wireValue,
                    text: message.text,
                    timestamp: message.timestamp,
                    rowID: message.rowID,
                    displayKind: message.displayKind,
                    reasoning: message.reasoning,
                    toolName: message.toolName,
                    toolContext: message.toolContext,
                    reactionsData: Self.encodeReactions(message.reactions),
                    clientID: message.clientID
                ))
            }
            try ctx.save()
            reapplyProtectionAfterWrite()

        }
    }

    public func loadHistory(sessionID: String, for gatewayID: GatewayID) async throws -> SessionHistory? {
        let ctx = ModelContext(container)
        // Speed batch: the store filters and sorts, so opening a chat reads
        // one session's rows instead of every cached message on the device.
        var descriptor = Self.sessionRows(gatewayID: gatewayID.rawValue, sessionID: sessionID)
        descriptor.sortBy = [SortDescriptor(\CachedMessageRow.order)]
        let matching = try ctx.fetch(descriptor)
        guard !matching.isEmpty else { return nil }
        let messages = matching.map { row in
            SessionMessage(
                role: SessionMessageRole(wire: row.role),
                text: row.text,
                timestamp: row.timestamp,
                rowID: row.rowID,
                displayKind: row.displayKind,
                reasoning: row.reasoning,
                toolName: row.toolName,
                toolContext: row.toolContext,
                reactions: Self.decodeReactions(row.reactionsData),
                clientID: row.clientID
            )
        }
        return SessionHistory(sessionID: sessionID, count: messages.count, messages: messages)
    }

    /// One session's transcript rows, filtered by the store.
    nonisolated private static func sessionRows(
        gatewayID: String, sessionID: String
    ) -> FetchDescriptor<CachedMessageRow> {
        FetchDescriptor<CachedMessageRow>(
            predicate: #Predicate { $0.gatewayID == gatewayID && $0.sessionID == sessionID })
    }

    // MARK: R10-T2 reactions column codec

    /// One persisted reaction entry (Codable mirror of `MessageReaction`).
    private struct CachedReaction: Codable {
        let emoji: String
        let author: String
        let at: Double?
    }

    /// `[MessageReaction]?` → JSON string. nil stays nil; an EMPTY list
    /// encodes as `"[]"` so "disclosed none" survives the round trip
    /// distinct from "not disclosed".
    nonisolated private static func encodeReactions(_ reactions: [MessageReaction]?) -> String? {
        guard let reactions else { return nil }
        let entries = reactions.map { CachedReaction(emoji: $0.emoji, author: $0.author, at: $0.at) }
        guard let data = try? JSONEncoder().encode(entries) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// JSON string → `[MessageReaction]?`. nil / undecodable → nil (honest
    /// not-disclosed); `"[]"` → `[]` (disclosed none).
    nonisolated private static func decodeReactions(_ json: String?) -> [MessageReaction]? {
        guard let json, let data = json.data(using: .utf8),
              let entries = try? JSONDecoder().decode([CachedReaction].self, from: data)
        else { return nil }
        return entries.map { MessageReaction(emoji: $0.emoji, author: $0.author, at: $0.at) }
    }

    public func deleteHistory(sessionID: String, for gatewayID: GatewayID) async throws {
        let ctx = ModelContext(container)
        for row in try ctx.fetch(Self.sessionRows(gatewayID: gatewayID.rawValue, sessionID: sessionID)) {
            ctx.delete(row)
        }
        try ctx.save()
        reapplyProtectionAfterWrite()
    }

    public func saveWatermark(_ watermark: SessionEventWatermark, for gatewayID: GatewayID) async throws {
        try writeFence.write(for: gatewayID) {
            let ctx = ModelContext(container)
            let rows = try ctx.fetch(FetchDescriptor<CachedWatermarkRow>())
            for row in rows where row.gatewayID == gatewayID.rawValue && row.sessionID == watermark.sessionID {
                ctx.delete(row)
            }
            ctx.insert(CachedWatermarkRow(
                gatewayID: gatewayID.rawValue,
                sessionID: watermark.sessionID,
                lastSeenSeq: watermark.lastSeenSeq
            ))
            try ctx.save()
            reapplyProtectionAfterWrite()

        }
    }

    public func loadWatermarks() async throws -> [SessionEventWatermark] {
        let ctx = ModelContext(container)
        let rows = try ctx.fetch(FetchDescriptor<CachedWatermarkRow>())
        return rows.map { SessionEventWatermark(sessionID: $0.sessionID, lastSeenSeq: $0.lastSeenSeq) }
    }

    public func clearWatermarks() async throws {
        let ctx = ModelContext(container)
        for row in try ctx.fetch(FetchDescriptor<CachedWatermarkRow>()) {
            ctx.delete(row)
        }
        try ctx.save()
        reapplyProtectionAfterWrite()
    }

    public func saveReplayEpoch(_ epoch: String?, for gatewayID: GatewayID) async throws {
        try writeFence.write(for: gatewayID) {
            let ctx = ModelContext(container)
            let rows = try ctx.fetch(FetchDescriptor<CachedReplayEpochRow>())
            for row in rows where row.gatewayID == gatewayID.rawValue {
                ctx.delete(row)
            }
            ctx.insert(CachedReplayEpochRow(gatewayID: gatewayID.rawValue, epoch: epoch))
            try ctx.save()
            reapplyProtectionAfterWrite()

        }
    }

    public func loadReplayEpoch(for gatewayID: GatewayID) async throws -> String? {
        let ctx = ModelContext(container)
        let rows = try ctx.fetch(FetchDescriptor<CachedReplayEpochRow>())
        return rows.first { $0.gatewayID == gatewayID.rawValue }?.epoch
    }

    public func resetForReplayEpochChange(gatewayID: GatewayID) async throws {
        let ctx = ModelContext(container)
        let messageRows = try ctx.fetch(FetchDescriptor<CachedMessageRow>())
        for row in messageRows where row.gatewayID == gatewayID.rawValue {
            ctx.delete(row)
        }
        let watermarkRows = try ctx.fetch(FetchDescriptor<CachedWatermarkRow>())
        for row in watermarkRows where row.gatewayID == gatewayID.rawValue {
            ctx.delete(row)
        }
        let epochRows = try ctx.fetch(FetchDescriptor<CachedReplayEpochRow>())
        for row in epochRows where row.gatewayID == gatewayID.rawValue {
            ctx.delete(row)
        }
        try ctx.save()
        reapplyProtectionAfterWrite()
    }

    /// Delete every gateway-keyed cache row for exactly one gateway (exact
    /// `gatewayID` match, never a prefix): transcript rows, watermarks, replay
    /// epoch, health stats, Learning/Projects snapshots and the ADR-0012 launch
    /// cache rows that share this container. Other gateways' rows and the
    /// saved-gateway record (`CachedGatewayRow`, owned by the registry) are
    /// untouched. Everything commits in one `save()`; deleting rows does not
    /// shrink the SQLite file or its `-wal`/`-shm` sidecars immediately.
    public func purgeGateway(_ id: GatewayID) async throws {
        try writeFence.purge(for: id) {
            let key = id.rawValue
            let ctx = ModelContext(container)
            try ctx.delete(model: CachedMessageRow.self, where: #Predicate { $0.gatewayID == key })
            try ctx.delete(model: CachedWatermarkRow.self, where: #Predicate { $0.gatewayID == key })
            try ctx.delete(model: CachedReplayEpochRow.self, where: #Predicate { $0.gatewayID == key })
            try ctx.delete(model: CachedHealthStatsRow.self, where: #Predicate { $0.gatewayID == key })
            try ctx.delete(model: LearningGraphSnapshotRow.self, where: #Predicate { $0.gatewayID == key })
            try ctx.delete(model: ProjectsSnapshotRow.self, where: #Predicate { $0.gatewayID == key })
            try ctx.delete(model: LaunchRosterRow.self, where: #Predicate { $0.gatewayID == key })
            for row in try ctx.fetch(FetchDescriptor<LaunchSessionListRow>())
            where SwiftDataLaunchCacheStore.routeKey(row.routeKey, belongsToGateway: key) {
                ctx.delete(row)
            }
            try ctx.save()
            reapplyProtectionAfterWrite()

        }
    }

    /// Delete all privacy-bearing cached content but keep the saved gateway
    /// records intact. Credentials are not in this store and remain in the
    /// Keychain until the user removes a gateway.
    public func clearCachedData() async throws {
        let ctx = ModelContext(container)
        for row in try ctx.fetch(FetchDescriptor<CachedMessageRow>()) { ctx.delete(row) }
        for row in try ctx.fetch(FetchDescriptor<CachedWatermarkRow>()) { ctx.delete(row) }
        for row in try ctx.fetch(FetchDescriptor<CachedReplayEpochRow>()) { ctx.delete(row) }
        for row in try ctx.fetch(FetchDescriptor<CachedHealthStatsRow>()) { ctx.delete(row) }
        for row in try ctx.fetch(FetchDescriptor<LearningGraphSnapshotRow>()) { ctx.delete(row) }
        for row in try ctx.fetch(FetchDescriptor<ProjectsSnapshotRow>()) { ctx.delete(row) }
        try ctx.save()
        reapplyProtectionAfterWrite()
    }
}

// MARK: - HealthStatsStoring (H2 Connection health dashboard)

extension SwiftDataCacheStore: HealthStatsStoring {
    /// Replace the persisted health snapshot for a gateway (one row per
    /// gateway; last writer wins — the accumulator persists after every
    /// transition, so the row is always the latest observed state).
    public func saveHealthStats(_ stats: GatewayHealthStats, for gatewayID: GatewayID) async throws {
        try writeFence.write(for: gatewayID) {
            let ctx = ModelContext(container)
            let rows = try ctx.fetch(FetchDescriptor<CachedHealthStatsRow>())
            for row in rows where row.gatewayID == gatewayID.rawValue {
                ctx.delete(row)
            }
            ctx.insert(CachedHealthStatsRow(
                gatewayID: gatewayID.rawValue,
                currentStateRaw: stats.currentState.rawValue,
                firstObservedAt: stats.firstObservedAt,
                lastTransitionAt: stats.lastTransitionAt,
                connectedMilliseconds: stats.connectedMilliseconds,
                disconnectedMilliseconds: stats.disconnectedMilliseconds,
                reconnectCount: stats.reconnectCount,
                lastDisconnectReason: stats.lastDisconnectReason,
                lastDisconnectAt: stats.lastDisconnectAt,
                lastPingRTTMilliseconds: stats.lastPingRTTMilliseconds,
                averagePingRTTMilliseconds: stats.averagePingRTTMilliseconds,
                pingSampleCount: stats.pingSampleCount
            ))
            try ctx.save()
            reapplyProtectionAfterWrite()

        }
    }

    public func loadHealthStats(for gatewayID: GatewayID) async throws -> GatewayHealthStats? {
        let ctx = ModelContext(container)
        let rows = try ctx.fetch(FetchDescriptor<CachedHealthStatsRow>())
        guard let row = rows.first(where: { $0.gatewayID == gatewayID.rawValue }) else {
            return nil
        }
        return GatewayHealthStats(
            currentState: GatewayStatus(rawValue: row.currentStateRaw) ?? .offline,
            firstObservedAt: row.firstObservedAt,
            lastTransitionAt: row.lastTransitionAt,
            connectedMilliseconds: row.connectedMilliseconds,
            disconnectedMilliseconds: row.disconnectedMilliseconds,
            reconnectCount: row.reconnectCount,
            lastDisconnectReason: row.lastDisconnectReason,
            lastDisconnectAt: row.lastDisconnectAt,
            lastPingRTTMilliseconds: row.lastPingRTTMilliseconds,
            averagePingRTTMilliseconds: row.averagePingRTTMilliseconds,
            pingSampleCount: row.pingSampleCount
        )
    }

    public func deleteHealthStats(for gatewayID: GatewayID) async throws {
        let ctx = ModelContext(container)
        let rows = try ctx.fetch(FetchDescriptor<CachedHealthStatsRow>())
        for row in rows where row.gatewayID == gatewayID.rawValue {
            ctx.delete(row)
        }
        try ctx.save()
        reapplyProtectionAfterWrite()
    }

    // MARK: GatewayRecordStoring (P0-4 — durable gateway roster)

    public func saveGatewayRecord(_ record: StoredGatewayRecord) async throws {
        try writeFence.register(id: GatewayID(rawValue: record.id)) {
            let ctx = ModelContext(container)
            // Upsert semantics keyed by gateway id: delete-then-insert (the record
            // is non-secret presentation data — atomicity loss on a crash between
            // the two writes is a benign empty-slot re-add, not data corruption).
            let rows = try ctx.fetch(FetchDescriptor<CachedGatewayRow>())
            for row in rows where row.gatewayID == record.id {
                ctx.delete(row)
            }
            ctx.insert(CachedGatewayRow(
                gatewayID: record.id,
                displayName: record.displayName,
                endpoint: record.endpoint,
                authStrategyRaw: record.authConfiguration.strategy.rawValue,
                credentialStored: record.authConfiguration.credentialStored,
                authConfigured: record.authConfigured
            ))
            try ctx.save()
            reapplyProtectionAfterWrite()

        }
    }

    public func deleteGatewayRecord(id: GatewayID) async throws {
        let ctx = ModelContext(container)
        let rows = try ctx.fetch(FetchDescriptor<CachedGatewayRow>())
        for row in rows where row.gatewayID == id.rawValue {
            ctx.delete(row)
        }
        try ctx.save()
        reapplyProtectionAfterWrite()
    }

    public func loadGatewayRecords() async throws -> [StoredGatewayRecord] {
        let ctx = ModelContext(container)
        let rows = try ctx.fetch(FetchDescriptor<CachedGatewayRow>())
        return rows
            .sorted { $0.gatewayID < $1.gatewayID }
            .map { row in
                StoredGatewayRecord(
                    id: row.gatewayID,
                    displayName: row.displayName,
                    endpoint: row.endpoint,
                    authConfiguration: GatewayAuthConfiguration(
                        strategy: GatewayAuthConfiguration.Strategy(rawValue: row.authStrategyRaw) ?? .none,
                        credentialStored: row.credentialStored
                    ),
                    authConfigured: row.authConfigured
                )
            }
    }

    /// SQLite can create or replace WAL/SHM files during a write. Re-apply
    /// protection after each successful mutation; failures remain fail-soft
    /// and are logged without paths or data by `LocalFileProtection`.
    private func reapplyProtectionAfterWrite() {
        guard let storeURL else { return }
        CacheStoreProtection.applyStoreFamilyBestEffort(to: storeURL)
    }
}

// MARK: - Factories

public extension SwiftDataCacheStore {
    /// In-memory store for tests / previews (no file, no protection needed).
    /// Built through `FleetMigrationPlan` (schema V1), which also covers the
    /// ADR-0012 launch-cache row models that share this container.
    static func makeInMemory() throws -> SwiftDataCacheStore {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer.fleetCache(configuration: config)
        return SwiftDataCacheStore(container: container)
    }

    /// File-backed store at `storeURL`, applying NSFileProtectionComplete +
    /// backup-exclusion to the store file (spec §12 / synthesis §12). The
    /// parent directory is created if needed. On macOS (host package tests)
    /// file protection is not enforced, but backup exclusion is still applied
    /// and the store round-trips normally. Throws when the store cannot be
    /// opened; the app composition root uses `openWithRecovery` instead.
    static func makeFileBacked(storeURL: URL) throws -> SwiftDataCacheStore {
        let container = try openFileBackedContainer(storeURL: storeURL)
        // The store file is created eagerly at container init (verified); apply
        // the protection attributes to it and any sidecars now.
        try CacheStoreProtection.applyStoreFamily(to: storeURL)
        return SwiftDataCacheStore(container: container, storeURL: storeURL)
    }

    /// Opens (creating if needed) the versioned container for `storeURL`
    /// without applying file protection.
    internal static func openFileBackedContainer(storeURL: URL) throws -> ModelContainer {
        let directory = storeURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Protect the parent before SQLite creates WAL/SHM files so they
        // inherit the directory class. This is best-effort for availability;
        // the primary store file remains fail-closed after container open.
        _ = CacheStoreProtection.applyBestEffort(to: directory)
        return try ModelContainer.fleetCache(configuration: ModelConfiguration(url: storeURL))
    }
}

/// Applies the on-disk cache protection attributes required by synthesis §12:
/// NSFileProtectionComplete + backup-excluded, so a device backup never ships
/// the (non-secret but privacy-bearing) transcript cache.
public enum CacheStoreProtection {
    public static func apply(to url: URL) throws {
        try LocalFileProtection.apply(to: url)
    }

    /// Strictly protect the directory, primary store, and any existing SQLite
    /// sidecars. New sidecars inherit the protected directory; re-running after
    /// writes catches files created later.
    public static func applyStoreFamily(to storeURL: URL) throws {
        try apply(to: storeURL.deletingLastPathComponent())
        try apply(to: storeURL)
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: storeURL.path + suffix)
            guard FileManager.default.fileExists(atPath: sidecar.path) else { continue }
            try apply(to: sidecar)
        }
    }

    /// Read-back summary for the in-app diagnostics report. Only fixed role
    /// labels and attributes are returned; no local paths enter diagnostics.
    public static func verify(storeURL: URL) -> CacheStoreProtectionReport {
        let sidecars = [
            ("directory", storeURL.deletingLastPathComponent()),
            ("store", storeURL),
            ("wal", URL(fileURLWithPath: storeURL.path + "-wal")),
            ("shm", URL(fileURLWithPath: storeURL.path + "-shm")),
        ]
        let entries = sidecars.compactMap { role, url -> CacheStoreProtectionReport.Entry? in
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return CacheStoreProtectionReport.Entry(role: role, attributes: LocalFileProtection.read(from: url))
        }
        return CacheStoreProtectionReport(entries: entries)
    }

    @discardableResult
    static func applyBestEffort(to url: URL) -> Bool {
        LocalFileProtection.applyBestEffort(to: url)
    }

    /// Re-apply protection after a successful SQLite write. The primary-store
    /// write already succeeded, so attribute failures are logged but do not
    /// turn a saved transcript into a reported write failure.
    @discardableResult
    static func applyStoreFamilyBestEffort(to storeURL: URL) -> Bool {
        var succeeded = applyBestEffort(to: storeURL.deletingLastPathComponent())
        succeeded = applyBestEffort(to: storeURL) && succeeded
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: storeURL.path + suffix)
            guard FileManager.default.fileExists(atPath: sidecar.path) else { continue }
            succeeded = applyBestEffort(to: sidecar) && succeeded
        }
        return succeeded
    }

    /// Read back the protection attributes for verification (used by the
    /// app-level boundary test on iOS; on macOS file protection reads as nil).
    public static func read(from url: URL) -> (backupExcluded: Bool?, fileProtection: String?) {
        let attributes = LocalFileProtection.read(from: url)
        return (attributes.backupExcluded, attributes.protectionClass)
    }
}

/// Snapshot of the attributes reported for the cache directory, main store,
/// and any present SQLite sidecars. Role labels are fixed and path-free.
public struct CacheStoreProtectionReport: Sendable, Equatable {
    public struct Entry: Sendable, Equatable {
        public let role: String
        public let attributes: LocalFileProtection.Attributes

        public init(role: String, attributes: LocalFileProtection.Attributes) {
            self.role = role
            self.attributes = attributes
        }

        public var isProtected: Bool { attributes.isProtected }
    }

    public let entries: [Entry]

    public init(entries: [Entry]) {
        self.entries = entries
    }

    public var isFullyProtected: Bool {
        !entries.isEmpty && entries.allSatisfy(\.isProtected)
    }

    public var diagnosticsDetail: String {
        guard !entries.isEmpty else { return "local cache protection incomplete (no entries)" }
        let unprotected = entries.filter { !$0.isProtected }.map { entry in
            let attributes = entry.attributes
            var failures: [String] = []
            if attributes.backupExcluded != true {
                failures.append(attributes.backupExcluded == nil ? "backup unknown" : "backup included")
            }
            #if os(iOS)
            if attributes.protectionClass != FileProtectionType.complete.rawValue {
                failures.append(attributes.protectionClass == nil ? "class unknown" : "class not complete")
            }
            #endif
            return entry.role + ":" + failures.joined(separator: "/")
        }
        guard !unprotected.isEmpty else { return "local cache protection verified" }
        return "local cache protection incomplete (\(unprotected.joined(separator: ", ")))"
    }
}
