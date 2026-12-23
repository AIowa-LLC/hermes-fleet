import Foundation
import Observation
import FleetCore
import FleetPersistence
#if canImport(UIKit)
import UIKit
#endif

/// Builds a single-gateway connection for a registered gateway, so the app
/// runtime can drive the connect/disconnect/reconnect lifecycle without
/// depending on transport construction itself.
///
/// Mirrors `GatewayConnectionFactory` in FleetNetworking but lives in FleetUI
/// (a different typealias name to avoid cross-module ambiguity) so SwiftUI
/// depends only on the FleetCore seam — never on the transport module (M0
/// hard guard). Injected at the composition root (app target): production
/// builds a `SingleGatewayConnection`; DEBUG simulator builds a scripted
/// connection; tests inject scripted doubles.
public typealias FleetConnectionFactory = @Sendable (
    _ gateway: FleetGateway,
    _ credential: GatewayCredential?
) -> any GatewayConnectivityProviding

/// Builds a per-gateway conversation session (U3): connectivity + conversation
/// + replay + history over one transport. Mirrors `FleetConnectionFactory` but
/// lives in FleetUI so SwiftUI depends only on the FleetCore seam — never on
/// the transport module (M0 hard guard). Injected at the composition root:
/// production builds a `GatewayConversationSession`; DEBUG builds a scripted
/// session; tests inject scripted doubles.
public typealias FleetConversationFactory = @Sendable (
    _ gateway: FleetGateway,
    _ credential: GatewayCredential?
) -> any ConversationSessionProviding

/// Starts native OAuth for a gateway. Browser presentation stays in the app
/// target; FleetUI only invokes this injected handler.
public typealias FleetNativeOAuthSignInHandler = @MainActor @Sendable (
    _ gateway: FleetGateway
) async throws -> Void

/// Deletes the gateway's native OAuth token pair from secure storage.
public typealias FleetNativeOAuthSignOutHandler = @Sendable (
    _ gatewayID: GatewayID
) async throws -> Void

/// Builds a per-gateway kanban board watcher (t_3b321b7b). Lives in FleetUI
/// for the same M0-guard reason as the factories above: SwiftUI depends only
/// on the FleetCore `KanbanBoardWatching` seam — never on the transport
/// module. Injected at the composition root: production builds a
/// `KanbanEventStreamClient`; DEBUG builds a scripted watcher; tests inject
/// doubles.
public typealias FleetKanbanWatcherFactory = @Sendable (
    _ gateway: FleetGateway
) -> any KanbanBoardWatching

/// Builds a per-gateway management seam (R9-T5/T6 — cron + skills). Lives in
/// FleetUI for the same M0-guard reason as the factories above: SwiftUI
/// depends only on the FleetCore `GatewayManagementProviding` seam — never on
/// the transport module. Injected at the composition root: production builds
/// a `GatewayManagementClient` over the gateway's transport; DEBUG builds a
/// scripted seam; tests inject doubles.
public typealias FleetManagementSeamFactory = @Sendable (
    _ gateway: FleetGateway
) -> any GatewayManagementProviding

/// Card B — builds a per-gateway dashboard cron seam (`/api/cron/jobs*`).
/// Same M0-guard construction as the management seam above: SwiftUI depends
/// only on the FleetCore `CronDashboardProviding` seam — never on the
/// transport module. Injected at the composition root: production builds a
/// `DashboardCronClient` over the dashboard REST surface; DEBUG builds a
/// scripted seam; tests inject doubles.
public typealias FleetCronDashboardFactory = @Sendable (
    _ gateway: FleetGateway
) -> any CronDashboardProviding

/// Builds a per-gateway conversation search (`GET /api/sessions/search`).
/// SwiftUI depends only on the FleetCore `SessionSearching` seam. Nil for a
/// gateway with no REST endpoint; production builds a
/// `DashboardSessionSearchClient`; tests inject doubles.
public typealias FleetSessionSearchFactory = @Sendable (
    _ gateway: FleetGateway
) -> (any SessionSearching)?

/// Card D — builds a per-gateway artifact retriever (`GET /api/media`).
/// Same M0-guard construction as the seams above: SwiftUI depends only on
/// the FleetCore `ArtifactRetrieving` seam — never on the transport module.
/// Injected at the composition root: production builds
/// `GatewayArtifactRetrieval.make`; DEBUG builds a scripted retriever; tests
/// inject doubles.
public typealias FleetArtifactRetrievalFactory = @Sendable (
    _ gateway: FleetGateway
) -> any ArtifactRetrieving

/// Builds a per-gateway learning seam (R9-T7 — memory graph). Same M0-guard
/// construction as the management seam above.
public typealias FleetLearningSeamFactory = @Sendable (
    _ gateway: FleetGateway
) -> any GatewayLearningProviding

/// Builds a per-gateway projects seam (R10-T3 — remote file browser).
/// Same M0-guard construction as the seams above.
public typealias FleetProjectsSeamFactory = @Sendable (
    _ gateway: FleetGateway
) -> any GatewayProjectsProviding

/// True Bots Mode — builds a per-gateway Bot Mode chat seam (canonical
/// "Bot Chat" lookup + safe creation). Same M0-guard construction as the
/// seams above: SwiftUI depends only on the FleetCore
/// `BotModeChatProviding` seam — never on the transport module.
public typealias FleetBotModeChatFactory = @Sendable (
    _ gateway: FleetGateway
) -> any BotModeChatProviding

/// True Bots Mode slice 2 — builds a per-gateway bot profile management
/// seam (describe/configure/create/avatar/ui-meta key writes).
public typealias FleetBotProfileFactory = @Sendable (
    _ gateway: FleetGateway
) -> any BotProfileManaging

/// True Bots Mode slice 2 — builds a per-gateway room source (hosted +
/// desktop-legacy providers unioned app-side).
public typealias FleetRoomSourceFactory = @Sendable (
    _ gateway: FleetGateway
) -> any FleetRoomSourceProviding

/// R10-T4 — builds the on-device voice engine (Speech framework STT +
/// AVSpeechSynthesizer TTS) shared by every conversation view model. nil ⇒
/// the fail-closed `UnsupportedVoiceTranscriber` (mic affordances hidden).
/// Lives in FleetUI for the same M0-guard reason as the factories above:
/// SwiftUI depends only on the FleetCore `VoiceTranscribing` seam — never on
/// AVFoundation/Speech directly.
public typealias FleetVoiceEngineFactory = @Sendable () -> (any VoiceTranscribing)?

/// Builds the voice-note recorder for one conversation (microphone capture
/// plus on-device transcription). nil means the fail-closed
/// `UnsupportedVoiceNoteRecorder`, and Voice Note stays out of the Add menu.
/// Same M0-guard reason as the voice engine: FleetUI depends only on the
/// FleetCore `VoiceNoteRecording` seam.
public typealias FleetVoiceNoteRecorderFactory = @Sendable () -> (any VoiceNoteRecording)?

// MARK: - Live Ops v1 (fleet-wide session/subagent observation)
//
// `FleetLiveOpsFactory` itself is declared in LiveOpsStore.swift (next to
// the store it feeds) — this MARK only covers this file's additive wiring:
// one injected factory param (default nil) + a small `liveOps` accessor. See
// LiveOpsStore.swift for the polling/attention/approval logic.

/// Injected invalidation hooks keep FleetUI independent of FleetNetworking's
/// ephemeral session store while ensuring credential/configuration changes
/// cannot retain an authenticated lease for old gateway state.
public typealias FleetGatewaySessionInvalidator = @Sendable (_ gatewayID: GatewayID) async -> Void
public typealias FleetGatewaySessionInvalidatorAll = @Sendable () async -> Void

/// Observable, per-gateway connection lifecycle (spec §13 states; §31
/// "disconnect does not crash").
///
/// U1: the runtime owns the lifecycle — connect / disconnect / reconnect are
/// driven here and their phases are `@Observable` so SwiftUI renders
/// Connecting / Connected / Offline / failed-state transitions without
/// importing the transport module.
public enum GatewayConnectionState: Equatable, Sendable {
    /// Never connected this session (fresh registry entry).
    case idle
    /// `connect()` in flight (socket handshake / `gateway.ready` wait).
    case connecting
    /// Fully connected and serving (status online/degraded).
    case connected
    /// Cleanly disconnected (client requested teardown; status offline).
    case disconnected
    /// A connect attempt failed. `status` is the classified §13 status
    /// (authRequired / offline / unsupported / degraded) — never a guess.
    case failed(GatewayStatus)

    /// Map a transport seam status onto the observable lifecycle vocabulary.
    init(status: GatewayStatus) {
        switch status {
        case .online, .degraded: self = .connected
        case .connecting: self = .connecting
        case .offline, .authenticationRequired, .unsupported: self = .failed(status)
        }
    }
}

/// The observable application runtime for the Hermes Fleet cockpit.
///
/// U1 composition (all behind FleetCore seams — NO FleetNetworking import in
/// FleetUI):
/// - `any GatewayRegistryManaging` — gateway registry CRUD + credentials +
///   testConnection (concrete `GatewayRegistryService` injected at root).
/// - `any FleetRosterProviding` — the M8 multi-gateway union roster (concrete
///   `FleetRosterService` injected at root).
/// - `any CacheStoring` — the M10 non-secret persistence cache (concrete
///   `SwiftDataCacheStore` injected at root).
/// - `FleetConnectionFactory` — per-gateway connection lifecycle seam.
///
/// The app owns the connection lifecycle: `connect` / `disconnect` /
/// `reconnect` transition `connectionStates[id]` which SwiftUI observes.
@MainActor
@Observable
public final class AppEnvironment {
    // MARK: Observable state (SwiftUI reads these)

    /// Registered gateways in stable ID order.
    public private(set) var gateways: [FleetGateway] = []
    /// Latest union-roster snapshot (nil until the first refresh).
    public private(set) var rosterSnapshot: FleetRosterSnapshot?
    /// True while a roster refresh is in flight.
    public private(set) var isRefreshing = false
    /// Count of cached session watermarks (proves the cache seam is wired;
    /// non-secret — synthesis §12).
    public private(set) var cachedWatermarkCount = 0
    /// Per-gateway connection lifecycle, observable.
    public private(set) var connectionStates: [GatewayID: GatewayConnectionState] = [:]
    /// Gateways that were connected when the app left the screen and that it
    /// will reconnect on its own when it comes back. Their transport is torn
    /// down while the app is in the background, but that is the app's own
    /// lifecycle, not an outage, so screens show them as connecting until the
    /// foreground restore settles (see `displayedConnectionState(for:)`).
    public private(set) var resumingGateways: Set<GatewayID> = []
    /// #214: gateways whose last connect failed because this phone's saved
    /// credential is missing or unreadable (not a gateway sign-in rejection).
    public private(set) var localCredentialFailures: Set<GatewayID> = []

    /// H2: latest per-gateway connection-health snapshots (uptime %,
    /// reconnects, last-disconnect reason, ping RTT). Updated by
    /// `refreshHealthStats()`; the Health dashboard refreshes it live.
    public private(set) var healthStats: [GatewayID: GatewayHealthStats] = [:]

    /// P0-2: in-progress Add/Edit-Gateway form draft. Lives HERE (composition
    /// root) so it survives the H1 biometric lock / scenePhase teardown — the
    /// form sheet is destroyed on background+relock, and `GatewaysView`
    /// re-presents it from this store on unlock. In-memory only, never
    /// persisted.
    public let gatewayFormDraft = GatewayFormDraftStore()

    /// P0-A "Report a Problem": the bounded in-memory fault ring the
    /// diagnostics report renders. Details are redacted at record time and
    /// again at render time; nothing here is persisted.
    public let diagnosticsRecorder: DiagnosticsRecorder
    /// F0: performance signposts (tests inject a recording sink).
    @ObservationIgnored public var signposts: FleetSignposts = .shared

    /// P0.4b: non-blocking notices from a local-cache recovery at launch (the
    /// store could not be opened and was quarantined/rebuilt, or the session
    /// runs without a persistent cache). Empty on a normal launch. Session
    /// state only: the next launch opens the rebuilt store normally.
    public private(set) var localCacheNotices: [LocalCacheRecoveryReport.Notice] = []

    /// Per-gateway connection-test result, observable (§13 reachable /
    /// unreachable probe). Set only after `testConnection` completes; a
    /// gateway with no entry has never been tested this session.
    public private(set) var testResults: [GatewayID: GatewayTestResult] = [:]
    public private(set) var testResultObservedAt: [GatewayID: Date] = [:]

    /// Gateways currently running a connection test (for a Testing… row).
    public private(set) var testingGatewayIDs: Set<GatewayID> = []

    /// Dogfood r4: true when ANY loaded session is unread (menu-button
    /// badge aggregate). Recomputed on every successful session-list read.
    public private(set) var anyUnreadSessions = false

    /// ADR-0012: TRUE from cache hydration at launch until the first
    /// successful LIVE refresh settles — the temporal stale signal (launch
    /// freshness). Distinct from FOS-5 outage markers: the fleet painted is
    /// the last-known-good one, and a live refresh is in flight.
    public private(set) var isViewingCachedFleet = false

    /// Dogfood r4: OBSERVABLE last-read watermarks (key = entry id). Rows
    /// read THIS dict — a raw UserDefaults read is untracked and would
    /// never re-render a cleared dot. Persisted mirror: FleetUnreadStore.
    public private(set) var readWatermarks: [String: Double] = FleetUnreadStore.watermarks()

    /// Sessions per bot route, fetched via the read-only `session.list` seam.
    /// Observable so Bot detail re-renders as a fetch resolves.
    public private(set) var sessionsByRoute: [Route: [SessionSummary]] = [:]

    /// Routes whose `session.list` fetch is in flight.
    public private(set) var loadingRoutes: Set<Route> = []

    /// True Bots Mode: pending navigation request — a screen push that
    /// originates outside the view tree (the canonical Bot Chat open).
    /// FleetTabView observes this and appends it to the active tab's path.
    public internal(set) var pendingBotChatNavigation: FleetScreen?
    /// FOS-5: one-shot screen push request (consumed by the shell).
    public internal(set) var pendingScreenNavigation: FleetScreen?
    /// Codex-style floating gear request: the shell selects the Settings tab.
    public var pendingSettingsTabRequest = false

    /// True Bots Mode slice 2: bot profile management (create/edit/duplicate/
    /// avatar/sections) over the per-gateway seam.
    public let botManagement: BotManagementController

    // MARK: Live Ops v1 (additive — see LiveOpsStore.swift)

    /// Fleet-wide Live Ops observation (Home summary strip, Needs You
    /// approval rows, Operation Detail). Always constructed — with no
    /// factory wired it simply never has a seam to poll and reports nothing,
    /// so callers can read `environment.liveOps` unconditionally.
    public let liveOps: LiveOpsStore

    /// Phase B: the app-level approvals inbox. Lives for the app's lifetime.
    /// It opens no connection: open conversations register as sources, and the
    /// Live Ops approvals seam is its poll source (see `InboxStore`).
    public let inbox: InboxStore

    /// Phase B deep link: the inbox item the Inbox screen should open on
    /// arrival (or immediately, if it is already showing). One-shot: the
    /// Inbox clears it once consumed. Use `openInbox(focus:)` to set it.
    public var pendingInboxFocus: InboxItemID?

    /// Open the Inbox destination (Fleet stack), optionally focused on one
    /// item. Notifications, Live Activities, and `FleetInboxDeepLink` all enter
    /// the inbox through here.
    public func openInbox(focus itemID: InboxItemID? = nil) {
        pendingInboxFocus = itemID
        requestScreen(.inbox)
    }

    /// B3: local notifications for new inbox items. Off until the user opts in
    /// in Settings; the composition root starts it.
    public let inboxNotifications: InboxNotificationCoordinator
    /// Push notifications through a relay. Set by the composition root after
    /// init; nil in previews, tests and the simulator walkthrough.
    public var pushNotifications: PushNotificationsController?
    /// Synced from `connectionStates` changes; set at the end of init so the
    /// observer cannot run before `inbox` exists.
    @ObservationIgnored private var inboxSync: (@MainActor () -> Void)?

    /// FOS-4 (SPEC §7 Continue / §17): device-local recent-open index.
    /// Records opens ONLY after a real destination resolved; ≤50 refs,
    /// 30-day retention, pruned when a gateway is removed. No secrets.
    public private(set) var continueIndex: FleetContinueIndexStore
    /// P0.4a: device-local unsent 1:1 composer drafts (file-protected,
    /// backup-excluded, bounded, pruned on gateway removal).
    public private(set) var conversationDrafts: ConversationDraftStore
    /// Local conversation pins (drawer Pinned section). Local-only UserDefaults
    /// store — no server pinning contract; loaded during `load()`.
    public private(set) var pinnedConversations: [FleetConversationPin] = []
    private let conversationPinStore: any ConversationPinStoring

    /// FOS-4 (SPEC §7 Needs You): attention items observed from OPENED
    /// rooms (driver pending approvals/retries/blocked) — keyed by gateway,
    /// replaced by each fresh observation of that room. Home renders these
    /// WITHOUT any groups.state fan-out: only what this phone already read.
    public private(set) var observedRoomAttention: [GatewayID: [FleetAttentionItem]] = [:]

    /// FOS-4 (SPEC §7 freshness): when the current roster snapshot settled.
    /// Anchors "Last checked …" labels (the snapshot itself is timeless).
    public private(set) var rosterObservedAt: Date?

    /// When each gateway's roster was last successfully read (`profiles.list`
    /// answered). A failed read keeps the previous time, so cached bots are
    /// never presented as freshly observed.
    public private(set) var rosterObservedAtByGateway: [GatewayID: Date] = [:]

    /// FOS-4 (SPEC §17): the ONE summary scheduler (app seam — never a row
    /// view). Foreground cadence 30s/gateway, failure backoff 30/60/120/300,
    /// coalesced refreshes; observation happens only on explicit triggers
    /// (Home entry / pull-to-refresh), never on a timer.
    private let summaryScheduler = FleetSummaryScheduler()
    @ObservationIgnored private var summarySourceStates: [GatewayID: FleetSummaryScheduler.SourceState] = [:]
    @ObservationIgnored private var summaryRefreshInFlight = false

    /// App-launch hydration is shared by the initial authentication task and
    /// the post-passcode-unlock path. Marking this before the awaits prevents
    /// those paths from restoring the registry or refreshing the roster twice
    /// when automatic authentication succeeds.
    @ObservationIgnored private var didHydrateEnvironment = false
    @ObservationIgnored private var hydrationTask: Task<Void, Never>?

    /// Background owns teardown until an unlocked foreground lifecycle
    /// explicitly resumes it. This prevents delayed recovery from reopening
    /// gateways after the app has been suspended.
    @ObservationIgnored private var connectionsSuspended = false
    @ObservationIgnored private var connectionGenerations: [GatewayID: UInt64] = [:]
    @ObservationIgnored private var activeConnectionAttemptGenerations: [GatewayID: UInt64] = [:]
    @ObservationIgnored private var gatewayRemovalInProgress: Set<GatewayID> = []
    // Standalone environments (not composed under HermesFleetApp's lock
    // controller) retain their historical behavior. The app root explicitly
    // closes this gate before authentication and while inactive/locked.
    @ObservationIgnored private var foregroundRecoveryAllowed = true
    @ObservationIgnored private var lifecycleGeneration: UInt64 = 0
    @ObservationIgnored private var conversationRestoreGeneration: UInt64 = 0
    @ObservationIgnored private var backgroundTeardownTask: Task<Void, Never>?
    @ObservationIgnored private var foregroundResumeTask: Task<Void, Never>?

    /// Build-88 first-run invariant: "zero gateways" is authoritative only
    /// after the durable record store has ANSWERED for this launch. Until
    /// then the phase stays `.loading` — an unresolved registry must never
    /// render the setup surface (the transient onboarding flash this guards).
    @ObservationIgnored private var durableGatewayRestoreCompleted = false

    /// First-run gate (hydration model): the root shell distinguishes
    /// "registry not loaded yet" from "loaded and empty" so a brand-new user
    /// lands on setup BEFORE the normal tab UI, without a fragile
    /// hasSeenOnboarding flag. The authoritative state is the hydrated
    /// gateway registry itself: `.loading` until the first `load()` settles,
    /// then `.unconfigured` (zero gateways) or `.configured` (≥1). Removing
    /// the final gateway flips back to `.unconfigured` — returning to setup
    /// is the intended product behavior. In-process only; the registry
    /// (SwiftData records) remains the durable truth.
    public enum HydrationPhase: Equatable, Sendable {
        case loading
        case unconfigured
        case configured
    }

    /// Current first-run phase. Observable so the root shell can gate the
    /// whole UI on it (see FleetTabView).
    public private(set) var hydrationPhase: HydrationPhase = .loading

    /// Recompute the first-run phase from the hydrated registry. Called at
    /// the end of every `load()`/`reloadGateways()` settlement so the phase
    /// always reflects reality (add → configured; remove-the-last →
    /// unconfigured).
    ///
    /// Build-88 invariant: `.unconfigured` is settled ONLY once durable
    /// gateway restoration has completed for this launch; while the durable
    /// answer is unresolved the phase holds at `.loading` and the setup
    /// surface cannot flash from an intermediate empty registry.
    private func settleHydrationPhase() {
        guard durableGatewayRestoreCompleted else { return }
        hydrationPhase = gateways.isEmpty ? .unconfigured : .configured
    }

    /// Bots per gateway from the last SUCCESSFUL refresh — the offline-ghost
    /// cache (a failed refresh renders these dimmed, identity retained).
    public private(set) var cachedBotsByGateway: [GatewayID: [FleetBot]] = [:]

    /// Room rows per gateway (hosted + desktop legacy) from the room-source
    /// seam; empty until first load, honest absence otherwise.
    public private(set) var roomsByGateway: [GatewayID: [FleetRoom]] = [:]

    /// Reconciled normal-list roster. Hosted rooms are the interactive
    /// primary when a verified Desktop relationship exists; legacy-only
    /// projections are intentionally excluded from this list.
    public var allRooms: [FleetRoom] {
        roomUnion.primaryRooms
    }

    /// Recoverable Desktop bounded-history projections. This is deliberately
    /// separate from `allRooms` so historical records never masquerade as
    /// interactive hosted rooms or create duplicate navigation rows.
    public var legacyRoomArchive: [FleetRoom] {
        roomUnion.legacyArchiveRooms
    }

    /// Source-preserving union for diagnostics and gateway health surfaces.
    /// No caller should use this as the normal interactive room list.
    public var sourceRoomRepresentations: [FleetRoom] {
        roomUnion.allRooms
    }

    /// Device-local store for phone-bridged rooms (non-secret JSON).
    private let bridgedStore: BridgedRooms.Store

    private var roomUnion: FleetRoomUnion {
        var union = FleetRoomUnion()
        union.ingest(roomsByGateway.values.flatMap { $0 })
        return union
    }

    /// Non-secret synchronization warnings keyed by canonical room identity.
    /// A room can still be authoritative and interactive on its host while a
    /// participant replica is temporarily behind; the warning prevents the
    /// UI from implying that replication succeeded when it did not.
    public private(set) var roomSyncWarnings: [String: String] = [:]

    /// F1: last-known GATEWAY-level `groups.create` capability (from the
    /// room source's `groups.capabilities` probe, persisted across
    /// refreshes — a transport hiccup must not hide the Create Room entry
    /// on a capable gateway). Absent = never probed = fail closed.
    public private(set) var canCreateRoomsByGateway: [GatewayID: Bool] = [:]

    /// True Bots Mode: request navigation to the canonical Bot Chat screen.
    /// Called by `BotChatOpenButton` after a successful fail-closed resolve.
    public func openBotChat(route: Route, sessionID: String) {
        pendingBotChatNavigation = .conversation(route, sessionID: sessionID, canonical: true)
        canonicalOpenIDs[route] = sessionID
    }

    /// FOS-5 (SPEC §10 Compose): request a screen push from anywhere in the
    /// app (sheet-origin navigation that cannot embed a NavigationLink). The
    /// shell observes this and opens the destination on the OWNING tab.
    public func requestScreen(_ screen: FleetScreen) {
        pendingScreenNavigation = screen
    }

    /// App Intents/deep links may arrive before the conversation view exists.
    /// Validate the source-qualified identity here, then let the normal shell
    /// open path resolve the live session and surface stale/deleted sessions
    /// honestly rather than guessing another gateway or title.
    public func openConversationFromShortcut(route: Route, sessionID: String, canonical: Bool) {
        guard route.isRoutingSafe,
              RoutingGuard.isValidSessionKey(sessionID) else { return }
        pendingScreenNavigation = .conversation(
            route, sessionID: sessionID, canonical: canonical)
    }

    /// Codex-style floating gear: request the Settings TAB from any surface
    /// (the shell selects the tab; no screen push involved).
    public func requestSettingsTab() {
        pendingSettingsTabRequest = true
    }

    /// D03: whether (route, sessionID) is the canonical "Bot Chat" for the
    /// bot — either the roster-reported canonical session (id or compression
    /// tip) or a session this environment opened through the canonical path.
    /// Drives the exact "Bot Chat" screen title (identity, not decoration).
    public func isCanonicalBotChat(route: Route, sessionID: String) -> Bool {
        if canonicalOpenIDs[route] == sessionID { return true }
        guard let bot = rosterSnapshot?.bot(for: route) else { return false }
        guard let canonical = bot.canonicalSession else { return false }
        return canonical.id == sessionID || canonical.resolvedID == sessionID
    }

    /// Sessions this environment opened through the canonical path.
    @ObservationIgnored private var canonicalOpenIDs: [Route: String] = [:]

    /// Last classified read error per route (non-secret), for the Bot-detail
    /// error state. Absent until a fetch fails.
    public private(set) var sessionReadErrors: [Route: String] = [:]

    /// When each route's sessions were last successfully observed. This is
    /// in-process freshness metadata only; a failed read never stamps a
    /// route fresh and never removes its cached sessions.
    @ObservationIgnored private var sessionsObservedAt: [Route: Date] = [:]
    @ObservationIgnored private var sessionReadGenerations: [Route: Int] = [:]
    @ObservationIgnored private var loadingSessionGenerations: [Route: Int] = [:]

    /// Chats session-list freshness window.
    public static let sessionFreshnessTTL: TimeInterval = 30

    // MARK: Injected seams (composition root)

    private let registry: any GatewayRegistryManaging
    private let roster: any FleetRosterProviding
    private let cache: any CacheStoring
    /// Optional production TLS trust stores. Scripted/test environments do
    /// not need the UI re-pair surface and leave these nil.
    private let tlsPinStore: (any TLSPinStoring)?
    private let tlsApprovalStore: (any TLSFirstUseApprovalStoring)?
    private let tlsKeyProbe: (any TLSKeyProbing)?
    private let nativeOAuthSignIn: FleetNativeOAuthSignInHandler?
    private let nativeOAuthSignOut: FleetNativeOAuthSignOutHandler?
    /// Terminal: SSH to the machine a gateway runs on. Nil in scripted and
    /// test environments, which hides the Terminal row.
    public let terminal: FleetTerminalServices?
    /// ADR-0012: the launch cache (last-good roster + session lists).
    /// Defaults to an in-memory store; the composition root injects the
    /// SwiftData-backed concrete. Structurally non-secret.
    private let launchCache: any FleetLaunchCaching

    private let connectionFactory: FleetConnectionFactory
    /// H2: connection-health accumulator (FleetCore seam; concrete
    /// `GatewayHealthStatsAccumulator` fed by the composition root's transport
    /// feed task — FleetUI never touches the transport module).
    private let health: any ConnectionHealthAccumulating
    /// Read-only `session.list` path for Bot detail (injected concrete:
    /// `GatewaySessionListService` in production, scripted in DEBUG/tests).
    private let sessionList: any SessionListProviding
    /// R9-T1: biometric seam for the approval gate (FaceID-gated approve /
    /// confirmed YOLO enable). Injected by the app composition root; the
    /// default fails closed.
    private let biometrics: any AppLockBiometricAuth
    /// U3 conversation sessions per gateway (injected concrete:
    /// `GatewayConversationSession` in production, scripted in DEBUG/tests).
    private let conversationFactory: FleetConversationFactory?
    /// t_3b321b7b: kanban board watcher factory — one watcher per gateway
    /// (the concrete `KanbanEventStreamClient` in production, scripted in
    /// DEBUG/tests).
    private let kanbanWatcherFactory: FleetKanbanWatcherFactory?
    /// R9-T5/T6: management seam factory (cron + skills) — one per gateway
    /// (the concrete `GatewayManagementClient` in production, scripted in
    /// DEBUG/tests).
    private let managementSeamFactory: FleetManagementSeamFactory?
    /// Card B: the dashboard cron seam factory (nil in environments that
    /// have no REST cron surface wired — the Cron destination fails closed).
    private let cronDashboardFactory: FleetCronDashboardFactory?
    /// Search across conversations on each gateway (nil: Chats only filters
    /// what is already loaded).
    private let sessionSearchFactory: FleetSessionSearchFactory?
    /// Card D: per-gateway artifact retriever factory (nil in environments
    /// with no artifact transport wired — inline generation media and the
    /// Artifacts destination then report "unavailable", fail closed).
    private let artifactRetrievalFactory: FleetArtifactRetrievalFactory?
    /// Cached per-gateway artifact retrievers.
    @ObservationIgnored private var artifactRetrievers: [GatewayID: any ArtifactRetrieving] = [:]
    /// Card D: the shared retrieval store (per-reference dedupe + honest
    /// expired/missing states). One per app: the same artifact rendered in a
    /// transcript and in the Artifacts list shares one entry.
    public let artifactImages = ArtifactImageStore()
    /// Card D: the device-local observed-artifact library (Artifacts
    /// destination content). Tests attach a hermetic temp-file store.
    public private(set) var artifactLibrary: FleetArtifactLibrary
    /// True Bots Mode: per-gateway canonical-chat seam factory (the concrete
    /// `GatewayBotModeClient` in production, scripted in DEBUG/tests).
    private let botModeChatFactory: FleetBotModeChatFactory?
    /// Cached per-gateway Bot Mode chat seams (mirrors managementSeams).
    @ObservationIgnored private var botModeChatSeams: [GatewayID: any BotModeChatProviding] = [:]
    /// Slice 2: room-source factory (app-side union provider).
    private let roomSourceFactory: FleetRoomSourceFactory?
    @ObservationIgnored private var roomSources: [GatewayID: any FleetRoomSourceProviding] = [:]
    /// Slice 4: room-chat command seam factory (app-side `groups.*`
    /// adapter; scripted in DEBUG/tests).
    private let roomCommandFactory: FleetRoomCommandFactory?
    @ObservationIgnored private var roomCommands: [GatewayID: any RoomChatCommanding] = [:]
    /// Slice 4: driver-status seam factory (groups.state driver_status).
    private let roomDriverStatusFactory: FleetRoomDriverStatusFactory?
    @ObservationIgnored private var roomDriverStatuses: [GatewayID: any RoomDriverStatusProviding] = [:]
    /// Slice 5 (D19): RoomLink command seam factory (app-side
    /// `GatewayRoomLinkClient` adapter; scripted in DEBUG/tests).
    private let roomLinkFactory: FleetRoomLinkFactory?
    @ObservationIgnored private var roomLinks: [GatewayID: any RoomLinkCommanding] = [:]
    /// R9-T7: learning seam factory (memory graph) — one per gateway (the
    /// concrete `GatewayLearningClient` in production, scripted in
    /// DEBUG/tests).
    private let learningSeamFactory: FleetLearningSeamFactory?
    /// R9-T7: learning-graph snapshot store (offline browse). Optional —
    /// tests inject doubles; production passes the composition root's
    /// SwiftData cache store adapted to the FleetCore seam.
    private let learningSnapshotStore_: (any LearningGraphSnapshotStoring)?
    /// R10-T3: projects seam factory (remote file browser) — one per
    /// gateway (the concrete `GatewayProjectsClient` in production,
    /// scripted in DEBUG/tests).
    private let projectsSeamFactory: FleetProjectsSeamFactory?

    /// R10-T4 — builds the shared on-device voice engine (nil ⇒ fail-closed
    /// default; mic affordances hidden).
    private let voiceEngineFactory: FleetVoiceEngineFactory?
    /// Builds each conversation's voice-note recorder (nil hides Voice Note).
    private let voiceNoteRecorderFactory: FleetVoiceNoteRecorderFactory?
    /// R10-T3: projects-tree snapshot store (offline browse). Same
    /// construction as the learning snapshot store.
    private let projectsSnapshotStore_: (any ProjectsSnapshotStoring)?
    /// Gateways to register on first launch (empty registry) so the U1
    /// navigation skeleton is walkable in the simulator. Presentation data
    /// only — the user manages the real fleet in U2.
    private let seedRegistrations: [GatewayRegistration]
    /// First-run owner enrollment seam supplied by the app composition root.
    public let pairing: PairingCoordinator
    @ObservationIgnored private let pairingService: (any GatewayPairing)?
    public let ownerEnrollment: (any OwnerEnrollmentProviding)?
    /// Serializes owner-enrollment requests across onboarding view lifetimes.
    /// Cancellation invalidates UI updates, but the lock remains until the
    /// request and any required remote rollback have both settled.
    public private(set) var ownerEnrollmentTransactionID: UUID?
    /// A cleanup failure after interrupted owner enrollment. The action keeps
    /// the short-lived owner authorization in memory so the user can retry
    /// server-side revocation without repeating enrollment.
    public private(set) var ownerEnrollmentRecoveryMessage: String?
    private var ownerEnrollmentRecoveryAction: (@MainActor () async throws -> Void)?

    /// Active connection per gateway (owned by the runtime; survives view
    /// teardowns so disconnect/reconnect are stable).
    private var activeConnections: [GatewayID: any GatewayConnectivityProviding] = [:]

    /// Dogfood r2 (2026-09-23): per-gateway auto-recovery. A watch loop per
    /// gateway with recorded connection intent samples the transport state
    /// and drives a bounded, policy-gated reconnect (spec §8.6) — a failed
    /// connect or a post-open drop used to leave the row stuck ("Degraded"
    /// that never heals). The watch is ALSO the only writer of a failure the
    /// runtime did not itself record (a drop used to leave
    /// `connectionStates` stale-`.connected`).
    @ObservationIgnored private var connectionWatchTasks: [GatewayID: Task<Void, Never>] = [:]
    @ObservationIgnored private var reconnectRetryTasks: [GatewayID: Task<Void, Never>] = [:]
    @ObservationIgnored private var reconnectBackoffs: [GatewayID: ReconnectBackoff] = [:]
    @ObservationIgnored private static let recoveryOrigin = ContinuousClock.now

    /// Desired connection intent is deliberately distinct from live transport
    /// state. The store contains gateway IDs only; production backs it with
    /// UserDefaults and tests/simulator may keep it in-process.
    private let connectionIntent: ConnectionIntentStore
    /// Bounded auto-recovery cadence (spec §8.6) — injectable so tests drive
    /// the recovery loop at millisecond cadence.
    private let recoveryTiming: ConnectionRecoveryTiming
    private let gatewaySessionInvalidator: FleetGatewaySessionInvalidator?
    private let gatewaySessionInvalidatorAll: FleetGatewaySessionInvalidatorAll?

    /// Lazily-built U3 conversation sessions per gateway (one per gateway;
    /// created on first conversation screen use).
    private var conversationSessions: [GatewayID: any ConversationSessionProviding] = [:]

    /// Long-lived Kanban event watchers, retained by the runtime so a
    /// background/lock boundary can stop their reconnect pumps even when the
    /// board view itself remains mounted. The concrete watcher is restartable
    /// when a board view is opened again.
    @ObservationIgnored private var kanbanWatchers: [GatewayID: any KanbanBoardWatching] = [:]

    /// R9-T5/T6: lazily-built management seams per gateway (one per
    /// gateway; created on first Cron/Skills pane use — the pane's
    /// transport survives view teardowns like a conversation session's).
    private var managementSeams: [GatewayID: any GatewayManagementProviding] = [:]

    /// Card B: lazily-built dashboard cron seams per gateway (same lifetime
    /// as the management seams; the Cron destination binds one on appear).
    private var cronDashboards: [GatewayID: any CronDashboardProviding] = [:]

    /// Lazily-built conversation searches per gateway.
    private var sessionSearches: [GatewayID: any SessionSearching] = [:]

    /// R9-T7: lazily-built learning seams per gateway (same lifetime as
    /// the management seams).
    private var learningSeams: [GatewayID: any GatewayLearningProviding] = [:]

    /// R10-T3: lazily-built projects seams per gateway (same lifetime as
    /// the learning seams).
    private var projectsSeams: [GatewayID: any GatewayProjectsProviding] = [:]

    /// Generation of the newest roster refresh (t_e77c614c). Bumped each time
    /// `refreshRoster()` starts; an in-flight refresh whose captured token no
    /// longer matches is STALE and must not settle observable state (the
    /// `OnboardingViewModel.beginOperation()` fencing pattern).
    @ObservationIgnored private var rosterGeneration = 0

    /// A successful connection repairs the roster source, but its probe may
    /// race an already-running refresh. Coalesce that repair into one
    /// trailing observation instead of starting a refresh storm.
    @ObservationIgnored private var needsPostConnectRosterSync = false
    @ObservationIgnored private var postConnectSyncQueued = false

    public init(
        registry: any GatewayRegistryManaging,
        roster: any FleetRosterProviding,
        cache: any CacheStoring,
        tlsPinStore: (any TLSPinStoring)? = nil,
        tlsApprovalStore: (any TLSFirstUseApprovalStoring)? = nil,
        tlsKeyProbe: (any TLSKeyProbing)? = nil,
        sessionList: any SessionListProviding,
        connectionFactory: @escaping FleetConnectionFactory,
        conversationFactory: FleetConversationFactory? = nil,
        kanbanWatcherFactory: FleetKanbanWatcherFactory? = nil,
        managementSeamFactory: FleetManagementSeamFactory? = nil,
        cronDashboardFactory: FleetCronDashboardFactory? = nil,
        sessionSearchFactory: FleetSessionSearchFactory? = nil,
        artifactRetrievalFactory: FleetArtifactRetrievalFactory? = nil,
        artifactLibrary: FleetArtifactLibrary? = nil,
        learningSeamFactory: FleetLearningSeamFactory? = nil,
        learningSnapshotStore: (any LearningGraphSnapshotStoring)? = nil,
        projectsSeamFactory: FleetProjectsSeamFactory? = nil,
        projectsSnapshotStore: (any ProjectsSnapshotStoring)? = nil,
        botModeChatFactory: FleetBotModeChatFactory? = nil,
        botProfileFactory: FleetBotProfileFactory? = nil,
        roomSourceFactory: FleetRoomSourceFactory? = nil,
        roomCommandFactory: FleetRoomCommandFactory? = nil,
        roomDriverStatusFactory: FleetRoomDriverStatusFactory? = nil,
        roomLinkFactory: FleetRoomLinkFactory? = nil,
        health: any ConnectionHealthAccumulating,
        biometrics: any AppLockBiometricAuth = NeverLockBiometricAuth(),
        liveOpsFactory: FleetLiveOpsFactory? = nil,
        inboxHistory: (any InboxHistoryStoring)? = nil,
        localNotifier: (any FleetLocalNotifier)? = nil,
        inboxURLScheme: String = "hermes-fleet",
        seedRegistrations: [GatewayRegistration] = [],
        bridgedStoreURL: URL? = nil,
        voiceEngineFactory: FleetVoiceEngineFactory? = nil,
        voiceNoteRecorderFactory: FleetVoiceNoteRecorderFactory? = nil,
        connectionIntentDefaults: UserDefaults? = nil,
        gatewaySessionInvalidator: FleetGatewaySessionInvalidator? = nil,
        gatewaySessionInvalidatorAll: FleetGatewaySessionInvalidatorAll? = nil,
        conversationPinStore: any ConversationPinStoring = FileConversationPinStore(),
        launchCache: (any FleetLaunchCaching)? = nil,
        diagnosticsRecorder: DiagnosticsRecorder = DiagnosticsRecorder(),
        localCacheRecovery: LocalCacheRecoveryReport? = nil,
        recoveryTiming: ConnectionRecoveryTiming = .standard,
        ownerEnrollment: (any OwnerEnrollmentProviding)? = nil,
        pairingService: (any GatewayPairing)? = nil,
        nativeOAuthSignIn: FleetNativeOAuthSignInHandler? = nil,
        nativeOAuthSignOut: FleetNativeOAuthSignOutHandler? = nil,
        terminal: FleetTerminalServices? = nil
    ) {
        self.registry = registry
        self.roster = roster
        self.cache = cache
        self.tlsPinStore = tlsPinStore
        self.tlsApprovalStore = tlsApprovalStore
        self.tlsKeyProbe = tlsKeyProbe
        self.sessionList = sessionList
        self.connectionFactory = connectionFactory
        self.conversationFactory = conversationFactory
        self.kanbanWatcherFactory = kanbanWatcherFactory
        self.managementSeamFactory = managementSeamFactory
        self.cronDashboardFactory = cronDashboardFactory
        self.sessionSearchFactory = sessionSearchFactory
        self.artifactRetrievalFactory = artifactRetrievalFactory
        self.artifactLibrary = artifactLibrary ?? FleetArtifactLibrary(url: FleetArtifactLibrary.defaultURL())
        self.learningSeamFactory = learningSeamFactory
        self.learningSnapshotStore_ = learningSnapshotStore
        self.projectsSeamFactory = projectsSeamFactory
        self.projectsSnapshotStore_ = projectsSnapshotStore
        self.botModeChatFactory = botModeChatFactory
        self.health = health
        self.biometrics = biometrics
        self.seedRegistrations = seedRegistrations
        let storageProtectionReporter: BridgedRooms.Store.ProtectionFailureReporter = { failure in
            Task { @MainActor in
                diagnosticsRecorder.record(category: "persistence", detail: failure.diagnosticsDetail)
            }
        }
        let resolvedBridgedStoreURL = bridgedStoreURL ?? BridgedRooms.Store.defaultURL()
        self.bridgedStore = BridgedRooms.Store(
            url: resolvedBridgedStoreURL, protectionReporter: storageProtectionReporter)
        self.voiceEngineFactory = voiceEngineFactory
        self.voiceNoteRecorderFactory = voiceNoteRecorderFactory
        self.connectionIntent = ConnectionIntentStore(defaults: connectionIntentDefaults)
        self.gatewaySessionInvalidator = gatewaySessionInvalidator
        self.gatewaySessionInvalidatorAll = gatewaySessionInvalidatorAll
        self.conversationPinStore = conversationPinStore
        self.launchCache = launchCache ?? InMemoryLaunchCache()
        self.diagnosticsRecorder = diagnosticsRecorder
        if let localCacheRecovery {
            // Type-only detail (no paths, hostnames or names); every recovery
            // path leaves a diagnostics line.
            diagnosticsRecorder.record(category: "persistence", detail: localCacheRecovery.diagnosticsDetail)
            self.localCacheNotices = localCacheRecovery.notices
        }
        if let cacheStore = cache as? SwiftDataCacheStore, let storeURL = cacheStore.storeURL {
            let protectionReport = CacheStoreProtection.verify(storeURL: storeURL)
            if !protectionReport.isFullyProtected {
                diagnosticsRecorder.record(
                    category: "persistence", detail: protectionReport.diagnosticsDetail)
            }
        }
        self.recoveryTiming = recoveryTiming
        self.ownerEnrollment = ownerEnrollment
        self.pairingService = pairingService
        self.nativeOAuthSignIn = nativeOAuthSignIn
        self.nativeOAuthSignOut = nativeOAuthSignOut
        self.terminal = terminal
        self.pairing = PairingCoordinator(service: pairingService)
        self.roomSourceFactory = roomSourceFactory
        self.roomCommandFactory = roomCommandFactory
        self.roomDriverStatusFactory = roomDriverStatusFactory
        self.roomLinkFactory = roomLinkFactory
        // FOS-4: the device-local recent-open index. Tests inject a temp-file
        // store via `attachContinueIndex(_:)`; production uses the default
        // Application Support location. (Assigned BEFORE any self capture.)
        self.continueIndex = FleetContinueIndexStore(url: FleetContinueIndexStore.defaultURL())
        self.conversationDrafts = ConversationDraftStore(url: ConversationDraftStore.defaultURL())
        self.botManagement = BotManagementController(factory: botProfileFactory)
        // Live Ops v1: nil factory ⇒ an empty seam map — the store still
        // exists (callers never optional-chain `environment.liveOps`), it
        // just never has anything to poll. Constructed BEFORE any closure
        // captures `self` below — Swift requires every stored property
        // assigned before `self` can be used (even a weak capture).
        self.liveOps = LiveOpsStore(factory: liveOpsFactory ?? { _ in nil }, biometrics: biometrics)
        let inboxStore = InboxStore(
            history: inboxHistory ?? InMemoryInboxHistoryStore(),
            biometrics: biometrics)
        self.inbox = inboxStore
        self.inboxNotifications = InboxNotificationCoordinator(
            inbox: inboxStore,
            notifier: localNotifier ?? UnavailableLocalNotifier(),
            settings: InboxNotificationSettingsStore(),
            urlScheme: inboxURLScheme)
        artifactImages.protectionReporter = { failure in
            diagnosticsRecorder.record(category: "persistence", detail: failure.diagnosticsDetail)
        }
        pairing.attach(host: self)
        botManagement.setGatewayProvider { [weak self] in self?.gateways ?? [] }
        liveOps.setProviders(
            gateways: { [weak self] in self?.gateways ?? [] },
            connectionState: { [weak self] id in self?.connectionStates[id] ?? .idle })
        // Phase B: the inbox reconciles the sessions Live Ops reports as
        // waiting (never a roster-wide fan-out) and follows connection state.
        inbox.setProviders(
            gateways: { [weak self] in self?.gateways ?? [] },
            connectionState: { [weak self] id in self?.connectionStates[id] ?? .idle })
        inbox.setSessionProvider { [weak self] id in
            guard let snapshot = self?.liveOps.snapshot,
                  let gateway = snapshot.gateways.first(where: { $0.gatewayID == id }) else { return [] }
            return gateway.operations.filter { $0.status.isWaiting }.map { $0.id.runtimeSessionID }
        }
        inbox.setPollSource { [weak self] id in
            guard let approvals = self?.liveOps.approvalsSeam(for: id) else { return nil }
            return InboxApprovalPollSource(gatewayID: id, approvals: approvals)
        }
    }

    /// FOS-4: swap the Continue index store (tests inject a hermetic one).
    public func attachContinueIndex(_ store: FleetContinueIndexStore) {
        continueIndex = store
    }

    /// P0.4a: swap the conversation draft store (tests inject a hermetic one).
    public func attachConversationDrafts(_ store: ConversationDraftStore) {
        conversationDrafts = store
    }

    /// Card D: swap the artifact library store (tests inject a hermetic one).
    public func attachArtifactLibrary(_ library: FleetArtifactLibrary) {
        artifactLibrary = library
    }

    // MARK: Card D — artifact retrieval (generation media)

    /// Build the artifact retriever for a gateway. Nil when no factory is
    /// wired (inline generation media and the Artifacts destination render
    /// their unavailable state, fail closed).
    public func makeArtifactRetriever(for gatewayID: GatewayID) -> (any ArtifactRetrieving)? {
        if let existing = artifactRetrievers[gatewayID] { return existing }
        guard let factory = artifactRetrievalFactory,
              let gateway = gateways.first(where: { $0.id == gatewayID }) else { return nil }
        let retriever = factory(gateway)
        artifactRetrievers[gatewayID] = retriever
        return retriever
    }

    /// Record an observed artifact citation (device-local library, upsert by
    /// gateway+path). Called from the conversation transcript when a
    /// generation result lands — including replayed frames (dedupe by
    /// identity, never duplication).
    public func recordObservedArtifact(
        _ reference: ArtifactReference,
        sourceTitle: String?,
        sourceSubtitle: String?
    ) {
        artifactLibrary.record(
            reference: reference,
            sourceTitle: sourceTitle,
            sourceSubtitle: sourceSubtitle)
    }

    // MARK: Load / refresh

    /// Load gateways from the registry. On a truly empty registry, seeds the
    /// known gateways (DEBUG simulator walkthrough) — never overrides a
    /// user-managed fleet.
    public func load() async {
        // UI-test hygiene ordering (HERMES_FLEET_NAV_RESET): pinned
        // conversations hydrate EAGERLY below — before the shell's reset
        // block runs — so the pin store clears at this hydration choke
        // point. A pin written by an earlier suite on a shared simulator
        // otherwise flips the next suite's swipe action to "Unpin".
        #if DEBUG
        if ProcessInfo.processInfo.environment["HERMES_FLEET_NAV_RESET"] == "1" {
            FileConversationPinStore.resetForUITests()
            await bridgedStore.resetForUITests()
            RoomDraftStore.resetForUITests()
            conversationDrafts.removeAll()
        }
        #endif
        // P0-4: FIRST rebuild the registry from the durable record store so a
        // user-added gateway survives app close / relaunch (never-connected
        /// entries included, restored disconnected). Restore runs BEFORE the
        /// seeding check so a restored user fleet suppresses seeding.
        do {
            _ = try await registry.restorePersistedGateways()
            durableGatewayRestoreCompleted = true
        } catch {
            // Build-88: a failed durable read is NOT "zero gateways" — retry
            // immediately (no delays) before letting the first-run gate treat
            // the registry as authoritative; store-open / file-protection
            // conditions clear between attempts on real devices. If every
            // attempt fails the phase holds at `.loading` (settleHydrationPhase)
            // instead of flashing the setup surface.
            var restored = (try? await registry.restorePersistedGateways()) != nil
            if !restored {
                restored = (try? await registry.restorePersistedGateways()) != nil
            }
            durableGatewayRestoreCompleted = restored
            // A broken record store must not brick launch — log and continue
            // with the (possibly empty) in-memory registry.
            #if DEBUG
            print("P0-4 gateway restore failed: \(error) retried=2 restored=\(restored)")
            #endif
        }
        let existing = await registry.allGateways()
        if existing.isEmpty, !seedRegistrations.isEmpty {
            for registration in seedRegistrations {
                try? await registry.addGateway(registration)
            }
        }
        await reloadGateways()
        // ADR-0012 (W3): hydrate the observable fleet from the launch cache
        // BEFORE any network work — cold launch paints the last fleet the
        // user saw. Registry identity (restored above) owns the gateways;
        // the cache supplies bots + session lists. Best-effort: a broken
        // cache must never brick launch (fail-open to today's behavior).
        await hydrateFromLaunchCache()
        cachedWatermarkCount = (try? await cache.loadWatermarks())?.count ?? 0
        // Drawer Pinned section: local pins load best-effort (a broken store
        // must not brick launch); rows render unavailable until routable.
        pinnedConversations = (try? await conversationPinStore.loadPins()) ?? []
        // First-run gate: load() has settled — the registry's emptiness (or
        // not) is now authoritative, so the root shell may leave .loading.
        settleHydrationPhase()
    }

    // MARK: ADR-0012 — launch cache

    /// W3: paint the fleet from the persisted launch cache. Gateways come
    /// from the live registry (already restored); bots + session lists come
    /// from cache; hydrated gateways are marked `.loaded` so their sections
    /// render without outage chrome. Entries for gateways no longer
    /// registered are ignored here AND pruned on disk — by
    /// `removeLaunchCache(for:)` when a gateway is removed and by
    /// `prune(keeping:)` on every settled roster write-through.
    private func hydrateFromLaunchCache() async {
        // F0: closes `launch.to-paint` on every path (cached paint, or
        // settled with nothing to paint).
        var paintVariant = FleetSignpostVariant.empty
        defer { signposts.endLaunchToPaint(variant: paintVariant) }
        guard let rosters = try? await launchCache.loadRosterCache(),
              let lists = try? await launchCache.loadSessionListCache() else { return }
        let knownIDs = Set(gateways.map(\.id))
        let usableRosters = rosters.filter { knownIDs.contains($0.gatewayID) }
        guard !usableRosters.isEmpty || !lists.isEmpty else { return }

        var botsByGateway: [GatewayID: [FleetBot]] = [:]
        for entry in usableRosters {
            botsByGateway[entry.gatewayID] = entry.bots.map(FleetLaunchCacheMapper.live(from:))
        }
        var roster = FleetRoster(gateways: gateways)
        for (_, bots) in botsByGateway {
            for bot in bots { roster.upsertBot(bot) }
        }
        // FOS-5 "never invent state": only gateways actually hydrated from
        // cache are classified `.loaded` — including an answered zero-bot
        // entry (empty-is-authoritative). A registered gateway with no cached
        // entry stays UNCLASSIFIED (no outcome) until the live refresh
        // settles: it must not be presented as reachable with zero bots.
        let outcomes: [GatewayID: GatewayRosterOutcome] = botsByGateway.reduce(into: [:]) { acc, entry in
            acc[entry.key] = .loaded(profileCount: entry.value.count)
        }
        rosterSnapshot = FleetRosterSnapshot(roster: roster, gatewayOutcomes: outcomes)
        cachedBotsByGateway = botsByGateway
        for list in lists where knownIDs.contains(list.route.gatewayID) {
            sessionsByRoute[list.route] = list.sessions
            baselineUnreadStateIfNeeded(route: list.route, sessions: list.sessions)
        }
        recomputeUnreadAggregate()
        isViewingCachedFleet = true
        paintVariant = .cached
    }

    /// W4: write-through after a settled refresh — one row per gateway that
    /// ANSWERED (success replaces; failed gateways keep their last-good
    /// entry: the persisted FOS-5 ghost).
    private func writeRosterToLaunchCache(snapshot: FleetRosterSnapshot) async {
        for gateway in snapshot.roster.allGateways {
            guard case .loaded = snapshot.outcome(for: gateway.id) else { continue }
            let bots = snapshot.bots(on: gateway.id)
            let entry = CachedGatewayRoster(
                gatewayID: gateway.id,
                bots: bots.map(FleetLaunchCacheMapper.dto(from:)))
            try? await launchCache.saveRosterCache(entry)
        }
        // ADR-0012 decision 2 — ORPHAN PRUNING ON WRITE: a settled write-through
        // sweeps rows for gateways the registry no longer knows (removed while
        // this refresh was in flight, or dropped by a registry edit). Rows for
        // REGISTERED gateways are kept even when this refresh failed — that is
        // the persisted FOS-5 ghost, not an orphan.
        try? await launchCache.prune(keeping: Set(gateways.map(\.id)))
    }

    /// W7/W8b: clears the persisted launch cache + the stale flag.
    public func resetLaunchCacheForUITests() async {
        try? await launchCache.clearLaunchCache()
        isViewingCachedFleet = false
    }

    /// Hydrate protected app content exactly once per runtime instance.
    ///
    /// The composition root calls this only after App Lock authentication has
    /// completed. Keeping the guard here makes the initial-authentication and
    /// passcode-fallback paths idempotent even though each is launched from a
    /// separate SwiftUI task.
    public func hydrateIfNeeded() async {
        guard !didHydrateEnvironment else { return }
        if let hydrationTask {
            await hydrationTask.value
            return
        }
        let task = Task { await self.performHydration() }
        hydrationTask = task
        await task.value
        didHydrateEnvironment = true
        hydrationTask = nil
    }

    private func performHydration() async {
        await load()
        // ADR-0012 (W6): the two launch waves are INDEPENDENT (the registry
        // gates both; neither gates the other) — run them concurrently so
        // cold launch pays one round-trip window, not two serial ones.
        async let rosterWave: Void = refreshRoster()
        async let connectionWave: Void = restoreIntendedConnections()
        _ = await (rosterWave, connectionWave)
    }

    private func reloadGateways() async {
        gateways = await registry.allGateways()
        connectionIntent.prune(to: Set(gateways.map(\.id)))
        for gateway in gateways where connectionStates[gateway.id] == nil {
            connectionStates[gateway.id] = .idle
        }
        // H2: restore persisted health stats for any registered gateway the
        // accumulator has not observed this session (e.g. a gateway re-added
        // after an app restart — the registry is in-memory, the health store
        // is not). Live entries are untouched by the accumulator's guard.
        await health.rehydrate(gatewayIDs: gateways.map(\.id))
        healthStats = await health.snapshot()
        // First-run gate: keep the phase honest on every registry settlement
        // (add-gateway → configured; remove-the-last → unconfigured).
        settleHydrationPhase()
    }

    /// Begins a tracked roster refresh and returns its generation token used
    /// to fence settlement against newer overlapping refreshes (the
    /// `OnboardingViewModel.beginOperation()` reference pattern).
    private func beginRosterRefresh() -> Int {
        rosterGeneration += 1
        return rosterGeneration
    }

    /// Refresh the union fleet roster (M8). Never throws for a single-gateway
    /// outage (partial-availability contract).
    ///
    /// t_e77c614c: generation-fenced — a rapid retap starts a newer refresh
    /// whose token supersedes any still-in-flight older one; the stale
    /// completion is silently dropped so observable state always reflects
    /// only the most recent refresh.
    public func refreshRoster() async {
        // A refresh beginning now probes every registered gateway. Clear the
        // pending repair before awaiting so a connect that lands during this
        // wave can re-arm the trailing refresh below.
        needsPostConnectRosterSync = false
        let token = beginRosterRefresh()
        isRefreshing = true
        let previousOutcomes = rosterSnapshot?.gatewayOutcomes ?? [:]
        let snapshot = await roster.refreshRoster()
        // Stale completion: a newer refresh owns settlement — silently drop
        // the result (observable state stays what the newest refresh set).
        guard token == rosterGeneration else { return }
        rosterSnapshot = snapshot
        rosterObservedAt = Date()
        for (id, outcome) in snapshot.gatewayOutcomes {
            if case .loaded = outcome { rosterObservedAtByGateway[id] = rosterObservedAt }
        }
        isRefreshing = false
        // ADR-0012 (W4): a settled LIVE refresh owns the truth — write the
        // cache through and clear the launch-stale flag.
        await writeRosterToLaunchCache(snapshot: snapshot)
        isViewingCachedFleet = false
        // FOS-4 (SPEC §17): settle the per-gateway scheduler bookkeeping —
        // success resets the backoff ladder; a classified failure climbs it.
        for gateway in gateways {
            let state = summarySourceStates[gateway.id] ?? .empty
            switch snapshot.outcome(for: gateway.id) {
            case .loaded:
                summarySourceStates[gateway.id] = summaryScheduler.onSuccess(state)
            case .failed(let status, let detail):
                summarySourceStates[gateway.id] = summaryScheduler.onFailure(state)
                // P0-A: a roster failure is a recorded fault.
                recordFault(
                    category: "Roster refresh", gateway: gateway,
                    status: status, detail: detail)
            case nil:
                // The refresh settled without classifying this gateway —
                // an uncovered observation counts as a failure for backoff
                // (it must not be re-driven immediately).
                summarySourceStates[gateway.id] = summaryScheduler.onFailure(state)
            }
        }
        // Slice 2: cache each SUCCESSFUL gateway's bots for offline-ghost
        // rendering on later failed refreshes (identity retained).
        // FOS-5 (SPEC §9): a SUCCESSFUL refresh that reports ZERO bots clears
        // that gateway's ghost cache — a failing-to-clear cache would
        // resurrect deleted bots on a later outage. Empty is authoritative
        // when the gateway answered.
        for gateway in snapshot.roster.allGateways {
            if case .loaded = snapshot.outcome(for: gateway.id) {
                // A recovered gateway may have changed session state while it
                // was unreachable. Invalidate only that gateway's cached
                // observations; unrelated gateways remain fresh.
                if case .failed = previousOutcomes[gateway.id] {
                    invalidateSessions(on: gateway.id)
                }
                let bots = snapshot.bots(on: gateway.id)
                if !bots.isEmpty {
                    cachedBotsByGateway[gateway.id] = bots
                } else {
                    cachedBotsByGateway[gateway.id] = nil
                }
            }
        }
        // Slice 2: best-effort room + section-registry sync after roster
        // refresh (observational, never blocks the roster).
        await loadRooms()
        await loadAllSections()

        if needsPostConnectRosterSync {
            needsPostConnectRosterSync = false
            queuePostConnectRosterSync()
        }
    }

    /// Re-observe the authoritative roster after a gateway transport repair.
    /// Presence still comes only from a successful `profiles.list` outcome;
    /// connection state alone never fabricates an online bot.
    private func scheduleRosterSyncAfterConnectionRepair(for id: GatewayID) {
        // Reset the documented per-gateway summary backoff after an explicit
        // connection repair so the next Bots/Home observation is due now.
        summarySourceStates[id] = nil
        if isRefreshing {
            needsPostConnectRosterSync = true
        } else {
            queuePostConnectRosterSync()
        }
    }

    /// FB2: whether `id`'s last roster observation is failed or never
    /// classified — the condition under which a connection repair must force
    /// an authoritative roster refresh rather than leaving Bot Detail on a
    /// stale/ghost presence until a manual Refresh or Test Connection.
    private func hasStaleRosterOutcome(for id: GatewayID) -> Bool {
        switch rosterSnapshot?.outcome(for: id) {
        case .loaded: return false
        case .failed, nil: return true
        }
    }

    /// FB2 (TestFlight Build 90 #2): request the same bounded, coalesced
    /// roster resync as an explicit connect repair, but ONLY when this
    /// gateway's last observation is failed/stale. Called from every path
    /// that can observe a gateway becoming reachable again OUTSIDE the
    /// explicit `connect(to:)` success transition (the transport's own
    /// auto-recovery landing on `.online`, and the manual §13 Test
    /// Connection probe) — those paths previously corrected the connection
    /// chip but never re-armed the roster, leaving presence a ghost until an
    /// unrelated due-check happened to land.
    private func scheduleRosterSyncIfStaleAfterRepair(for id: GatewayID) {
        guard hasStaleRosterOutcome(for: id) else { return }
        scheduleRosterSyncAfterConnectionRepair(for: id)
    }

    /// FB2 (gap): the connection can already be `.connected` the whole time
    /// while its last roster observation is `.failed` (e.g. one refresh timed
    /// out) — no `.connected`/`.online` TRANSITION and no manual Test
    /// Connection ever happens, so neither of the two repair triggers above
    /// fires, and Bot Detail is left on the ghost outcome until the summary
    /// backoff (up to 300s) happens to land.
    ///
    /// Bot Detail calls this on appearance for the gateway it is showing.
    /// Fires ONLY when the gateway is currently connected AND its last
    /// observation is failed/unclassified — never for a disconnected gateway
    /// (never fabricates presence over a real outage) and never when the
    /// outcome is already `.loaded` (no redundant refresh on every visit).
    /// Reuses the same coalesced, generation-fenced `refreshRoster()` — an
    /// already in-flight refresh absorbs this request instead of stacking
    /// another one, and repeat appearances after a settled `.loaded` outcome
    /// are no-ops (no polling loop).
    public func refreshRosterIfStaleForVisibleBot(on gatewayID: GatewayID) {
        guard connectionStates[gatewayID] == .connected else { return }
        scheduleRosterSyncIfStaleAfterRepair(for: gatewayID)
    }

    private func queuePostConnectRosterSync() {
        guard !postConnectSyncQueued else { return }
        postConnectSyncQueued = true
        Task {
            postConnectSyncQueued = false
            await refreshRoster()
        }
    }

    // MARK: FOS-4 — bounded Home summary observation (SPEC §17)

    /// Whether ANY registered gateway is due for its bounded summary
    /// observation right now (30s foreground cadence / failure backoff).
    public func summaryObservationDue() -> Bool {
        gateways.contains { summaryScheduler.isDue(summarySourceStates[$0.id] ?? .empty) }
    }

    /// Home-entry / pull-to-refresh observation: triggers at most ONE
    /// roster refresh when any gateway is due; a second pull joins the
    /// in-flight cycle instead of stacking another wave (coalesced). The
    /// wave itself is bounded by the roster service (≤3 gateways in flight,
    /// 10s per-gateway deadline).
    public func refreshSummaryIfDue() async {
        guard summaryObservationDue(), !summaryRefreshInFlight else { return }
        summaryRefreshInFlight = true
        defer { summaryRefreshInFlight = false }
        await refreshRoster()
    }

    /// FOS-4 (SPEC §7 Needs You): publish observations from an OPENED room's
    /// driver status into the known-items aggregator (freshness = now).
    /// Called by RoomChatView's existing scoped read — Home NEVER fans out
    /// groups.state on its own; it renders only these published items.
    public func publishRoomAttention(
        room: FleetRoom,
        status: RoomDriverStatus?,
        observedAt: Date = Date()
    ) {
        var items: [FleetAttentionItem] = []
        if let status {
            for approval in status.pendingApprovals {
                items.append(FleetAttentionItem(
                    id: "room-approval|\(room.id.gatewayID.rawValue)|\(room.id.key)|\(approval.id)",
                    kind: .roomApproval,
                    gatewayID: room.id.gatewayID,
                    title: "Review \(room.name)",
                    detail: approval.approval["prompt"]?.stringValue
                        ?? approval.approval["summary"]?.stringValue,
                    observedAt: observedAt,
                    destination: .room(room.id)))
            }
            for retry in status.pendingRetries {
                items.append(FleetAttentionItem(
                    id: "room-retry|\(room.id.gatewayID.rawValue)|\(room.id.key)|\(retry.taskID)",
                    kind: .roomRetry,
                    gatewayID: room.id.gatewayID,
                    title: "Retry \(room.name)",
                    detail: "A turn failed and is waiting",
                    observedAt: observedAt,
                    destination: .room(room.id)))
            }
            if status.blocked {
                items.append(FleetAttentionItem(
                    id: "room-blocked|\(room.id.gatewayID.rawValue)|\(room.id.key)",
                    kind: .roomDriverBlocked,
                    gatewayID: room.id.gatewayID,
                    title: "Review blocked Group",
                    detail: room.name,
                    observedAt: observedAt,
                    destination: .room(room.id)))
            }
        }
        // Replace this gateway's published set: a fresh observation of the
        // same room supersedes its earlier items (same request/generation
        // ids dedupe naturally; cleared pendings drop out).
        var perGateway = observedRoomAttention[room.id.gatewayID] ?? []
        let roomPrefix = "room-approval|\(room.id.gatewayID.rawValue)|\(room.id.key)|",
            retryPrefix = "room-retry|\(room.id.gatewayID.rawValue)|\(room.id.key)|",
            blockedPrefix = "room-blocked|\(room.id.gatewayID.rawValue)|\(room.id.key)"
        perGateway.removeAll {
            $0.id.hasPrefix(roomPrefix) || $0.id.hasPrefix(retryPrefix) || $0.id == blockedPrefix
        }
        perGateway.append(contentsOf: items)
        observedRoomAttention[room.id.gatewayID] = perGateway
    }

    /// FOS-4: the aggregated Needs You items (gateway-classified live
    /// failures + already-observed room items), priority-sorted.
    public func attentionItems() -> [FleetAttentionItem] {
        var items = FleetAttentionProjection.gatewayItems(
            gateways: gateways, snapshot: rosterSnapshot)
        for (_, roomItems) in observedRoomAttention {
            items.append(contentsOf: roomItems)
        }
        return items.sorted(by: FleetAttentionItem.prioritySort)
    }

    /// FOS-4: Needs You coverage truth — complete only when every gateway
    /// answered AND no room was ever observed (room summaries are
    /// per-room; a complete inbox needs class-C gateway support).
    public func attentionCoverage() -> FleetAttentionCoverage {
        let coverage = FleetAttentionCoverage.compute(gateways: gateways, snapshot: rosterSnapshot)
        if !observedRoomAttention.values.allSatisfy({ $0.isEmpty }) {
            return FleetAttentionCoverage(allGatewaysClassified: false)
        }
        return coverage
    }

    /// Slice 2: rooms per gateway from the room-source seam (best-effort;
    /// failures leave previous state — honest absence, no fabricated rows).
    public func loadRooms() async {
        await loadBridgedRooms()
        guard let roomSourceFactory else { return }
        for gateway in gateways {
            let source: any FleetRoomSourceProviding
            if let existing = roomSources[gateway.id] {
                source = existing
            } else {
                source = roomSourceFactory(gateway)
                roomSources[gateway.id] = source
            }
            let rooms = await annotateRoomMemberOwners(await source.rooms())
            // A source has no throwing result channel, so an empty response
            // is only authoritative when the roster refresh classified this
            // gateway as loaded. During an outage retain the last-known room
            // identity/history instead of turning a temporary failure into a
            // disappearing group.
            let sourceAnswered = rosterSnapshot?.outcome(for: gateway.id).map {
                if case .loaded = $0 { return true }
                return false
            } ?? true
            if !rooms.isEmpty || sourceAnswered || roomsByGateway[gateway.id] == nil {
                roomsByGateway[gateway.id] = rooms
            } else if var cached = roomsByGateway[gateway.id] {
                // Keep the durable identity/history visible, but revoke
                // client-side write affordances while the host's capability
                // truth is unavailable. Reconnect replaces this row with a
                // fresh groups.list result.
                for index in cached.indices {
                    cached[index].hosted?.driverAvailable = false
                }
                roomsByGateway[gateway.id] = cached
            }
            // F1: persist the GATEWAY-level create capability — zero-room
            // capable gateways must keep the Create Room entry; `.unknown`
            // (probe failure) never flips the gate either way, and a
            // definitive `.unsupported` is honest truth (downgrade allowed).
            let capability = await source.createRoomCapability()
            switch capability {
            case .supported: canCreateRoomsByGateway[gateway.id] = true
            case .unsupported: canCreateRoomsByGateway[gateway.id] = false
            case .unknown: break
            }
        }
        await synchronizeKnownHostedRooms()
    }

    /// A hosted room stores the target installation in each peer member
    /// descriptor, not the registry's presentation label. Resolve that
    /// durable identity through the live negotiated RoomLink catalog so a
    /// refreshed/relaunched room still shows the participant's owning
    /// gateway. Failed probes leave the member's verified identity intact and
    /// do not substitute a guessed gateway based on its display name.
    private func annotateRoomMemberOwners(_ rooms: [FleetRoom]) async -> [FleetRoom] {
        let installationIDs = Set(
            rooms.flatMap(\.members)
                .filter { $0.sourceScoped }
                .compactMap(\.connectionID)
        )
        guard !installationIDs.isEmpty else { return rooms }

        var labels: [String: String] = [:]
        for gateway in gateways {
            guard let link = roomLinkSeam(for: gateway.id),
                  let negotiation = try? await link.negotiate(),
                  installationIDs.contains(negotiation.installationID) else { continue }
            labels[negotiation.installationID] = gateway.displayName
        }

        guard !labels.isEmpty else { return rooms }
        return rooms.map { room in
            var annotated = room
            annotated.members = room.members.map { member in
                guard member.sourceScoped,
                      member.connectionLabel == nil,
                      let connectionID = member.connectionID,
                      let label = labels[connectionID] else { return member }
                var resolved = member
                resolved.connectionLabel = label
                return resolved
            }
            return annotated
        }
    }

    /// Reconciled interactive rooms for one gateway. A legacy projection is
    /// available through `legacyRoomArchive`, not as a normal group row.
    public func rooms(for gatewayID: GatewayID) -> [FleetRoom] {
        allRooms.filter { $0.id.gatewayID == gatewayID }
    }

    /// Resolves a navigation identity from the unified cache. The exact
    /// source row wins; the canonical fallback covers a duplicate
    /// advertisement whose preferred source changed during refresh.
    public func room(for id: FleetRoomID) -> FleetRoom? {
        if let exact = roomsByGateway.values.flatMap({ $0 }).first(where: { $0.id == id }) {
            return exact
        }
        return allRooms.first {
            $0.id.provenance == id.provenance && $0.id.key == id.key
        }
    }

    /// Creates one fleet-wide hosted group. The initiating screen does not
    /// supply a home gateway: a candidate host is selected from authoritative
    /// capability/RoomLink probes and scored by how many selected members it
    /// owns. Selected member routes are revalidated immediately before any
    /// groups.create call.
    public func createRoom(
        name: String, members: [RoomMemberCandidate],
        setupID: String = UUID().uuidString
    ) async throws -> FleetRoom {
        // A picker snapshot is only a starting point. Re-observe the fleet
        // before freezing the member list so a Bot that went offline or was
        // removed cannot be silently replaced by another route.
        await refreshRoster()
        try validateLiveRoomMembers(members)
        let remoteExists = Set(members.map(\.route.gatewayID)).count > 1
        let orderedHosts = gateways.sorted { lhs, rhs in
            let leftCount = members.filter { $0.route.gatewayID == lhs.id }.count
            let rightCount = members.filter { $0.route.gatewayID == rhs.id }.count
            if leftCount != rightCount { return leftCount > rightCount }
            if lhs.displayName != rhs.displayName { return lhs.displayName < rhs.displayName }
            return lhs.id.rawValue < rhs.id.rawValue
        }

        var skipReasons: [String] = []
        for host in orderedHosts {
            let remoteMembers = members.filter { $0.route.gatewayID != host.id }
            if remoteMembers.isEmpty {
                // Cold start: the roster loop may not have a definitive
                // capability answer yet (.unknown). Await ONE fresh probe so
                // a ready gateway is never skipped for being unprobed — and
                // record the definitive truth (F1 rule).
                var hostCanCreate = canCreateRooms(on: host.id)
                if !hostCanCreate, let source = roomSources[host.id],
                   await source.createRoomCapability() == .supported {
                    hostCanCreate = true
                    canCreateRoomsByGateway[host.id] = true
                }
                guard hostCanCreate else {
                    skipReasons.append("\(host.displayName): gateway not offering hosted Group creation")
                    continue
                }
                return try await createRoom(
                    gatewayID: host.id, name: name, members: members, setupID: setupID)
            }
            guard roomLinkSeam(for: host.id) as? any CrossGatewayRoomCommanding != nil else {
                skipReasons.append("\(host.displayName): RoomLink not connected")
                continue
            }
            guard (try? await validateLinkedRoomHost(gatewayID: host.id, members: members)) != nil else {
                skipReasons.append("\(host.displayName): cross-gateway RoomLink not available (peer endpoints or profiles)")
                continue
            }
            return try await createRoom(
                gatewayID: host.id, name: name, members: members, setupID: setupID)
        }

        // Bridged fallback (GC2 follow-up): no gateway can host this
        // selection, but every member has a working conversation connection
        // on this device. Create a phone-bridged room instead of failing —
        // mixed-gateway Groups must never require gateway-side RoomLink work.
        let detail = skipReasons.isEmpty
            ? (remoteExists
                ? "Mixing gateways needs RoomLink (direct endpoints) enabled on the affected gateways."
                : "No connected gateways host the selected Bots.")
            : skipReasons.joined(separator: "; ")
        return try await createBridgedRoom(
            name: name, members: members,
            reason: "No connected gateway can host this Group right now. \(detail)")
    }

    /// Create (or re-open) a phone-bridged room. Cannot fail on gateway
    /// grounds — the record is device-local; relaying happens per send.
    private func createBridgedRoom(
        name: String, members: [RoomMemberCandidate], reason: String
    ) async throws -> FleetRoom {
        let timestamp = Date().timeIntervalSince1970
        let memberRefs = members.map { member in
            BridgedRooms.MemberRef(
                gatewayID: member.route.gatewayID.rawValue,
                profile: member.route.profileSlug.rawValue,
                displayName: member.displayName,
                routeID: member.route.id,
                gatewayLabel: gateways.first(where: { $0.id == member.route.gatewayID })?.displayName)
        }
        var record = BridgedRooms.RoomRecord(
            roomKey: "fleet-bridged-" + UUID().uuidString.lowercased(),
            name: name,
            members: memberRefs,
            createdAt: timestamp)
        // Note the honest reason in the transcript — the room works, but the
        // user should know why it is bridged (system note, not an error).
        let note = BridgedRooms.EventRecord(
            seq: 1,
            eventID: "fleet-bridged-\(record.roomKey)-note",
            kind: "room.activity",
            actorKind: "system",
            actorID: "bridge",
            actorDisplayName: nil,
            actorProfile: nil,
            payloadText: "Group runs on this iPhone — gateways couldn't host it (\(reason))",
            reasonCode: nil,
            createdAt: timestamp)
        record.events = [note]
        // Commit the complete creation atomically before publishing its row.
        try await bridgedStore.upsert(record)
        await loadBridgedRooms()
        let room = BridgedRooms.fleetRoom(
            for: await bridgedStore.record(roomKey: record.roomKey) ?? record)
        retainRoomIfAbsent(room)
        return room
    }

    /// Load bridged rooms into the roomsByGateway union under the bridged
    /// scope so the Groups list and `room(for:)` resolve them.
    private func loadBridgedRooms() async {
        let snapshot = await bridgedStore.roomsSnapshot()
        let rooms = snapshot
            .filter { $0.disbandedAt == nil }
            .map { BridgedRooms.fleetRoom(for: $0) }
        roomsByGateway[BridgedRooms.gatewayScope] = rooms
    }

    // MARK: Slice 4 — room chat (D15/D16)

    /// The lazily-built room-command seam for a gateway (nil = fail-closed:
    /// controls hidden/disabled-with-explanation).
    public func roomCommandSeam(for gatewayID: GatewayID) -> (any RoomChatCommanding)? {
        if let existing = roomCommands[gatewayID] { return existing }
        // Phone-bridged rooms: one relay per room, resolved from the local
        // store — no gateway involved.
        if gatewayID == BridgedRooms.gatewayScope {
            let relay = BridgedRoomRelay(
                store: bridgedStore,
                resolver: { [weak self] gatewayID in
                    await self?.conversationSession(for: gatewayID)
                })
            roomCommands[gatewayID] = relay
            return relay
        }
        guard let factory = roomCommandFactory,
              let gateway = gateways.first(where: { $0.id == gatewayID }),
              let seam = factory(gateway) else { return nil }
        roomCommands[gatewayID] = seam
        return seam
    }

    /// The lazily-built driver-status seam for a gateway.
    public func roomDriverStatusSeam(for gatewayID: GatewayID) -> (any RoomDriverStatusProviding)? {
        if let existing = roomDriverStatuses[gatewayID] { return existing }
        guard let factory = roomDriverStatusFactory,
              let gateway = gateways.first(where: { $0.id == gatewayID }),
              let seam = factory(gateway) else { return nil }
        roomDriverStatuses[gatewayID] = seam
        return seam
    }

    /// Builds a room-chat view model for one room (seams from this gateway).
    public func makeRoomChatViewModel(room: FleetRoom) -> RoomChatViewModel {
        RoomChatViewModel(
            room: room,
            commands: roomCommandSeam(for: room.id.gatewayID),
            driverStatus: roomDriverStatusSeam(for: room.id.gatewayID),
            voice: voiceEngineFactory?())
    }

    // MARK: Slice 5 — RoomLink (D19)

    /// The lazily-built RoomLink command seam for a gateway (nil = the
    /// RoomLink panel renders its honest no-connection state).
    public func roomLinkSeam(for gatewayID: GatewayID) -> (any RoomLinkCommanding)? {
        if let existing = roomLinks[gatewayID] { return existing }
        guard let factory = roomLinkFactory,
              let gateway = gateways.first(where: { $0.id == gatewayID }),
              let seam = factory(gateway) else { return nil }
        roomLinks[gatewayID] = seam
        return seam
    }

    /// Builds a RoomLink view model for one room.
    public func makeRoomLinkViewModel(room: FleetRoom) -> RoomLinkViewModel {
        RoomLinkViewModel(
            room: room,
            commands: roomLinkSeam(for: room.id.gatewayID))
    }

    /// Mention candidates from the LIVE fleet roster (D20): every gateway,
    /// hidden bots included (they stay mentionable by design §3.4).
    public func mentionCandidates() -> [MentionCandidate] {
        var botsByGateway: [GatewayID: [FleetBot]] = [:]
        for gateway in gateways {
            botsByGateway[gateway.id] = bots(on: gateway.id)
        }
        return FleetMentionCandidates.from(
            botsByGateway: botsByGateway,
            gatewayLabel: { [self] id in
                gateway(for: id)?.displayName ?? id.rawValue
            })
    }

    /// True when the gateway supports creating hosted rooms (F1: derived
    /// from the gateway-level `groups.capabilities` probe — a capable
    /// gateway with ZERO hosted rooms still offers Create Room, so the
    /// first room on a fresh gateway is creatable). Falls back to the
    /// legacy room-row check only when no probe answer has been recorded;
    /// never true on legacy-only evidence. Gates the Create Room entry
    /// (unsupported gateway: honest update-required explanation, not a
    /// dead button).
    public func canCreateRooms(on gatewayID: GatewayID) -> Bool {
        if let probed = canCreateRoomsByGateway[gatewayID] {
            return probed
        }
        return rooms(for: gatewayID).contains { room in
            room.id.provenance == .hosted
                && room.hosted?.advertisedMethods?.contains("groups.create") == true
                && room.hosted?.driverAvailable == true
        }
    }

    /// Creates a hosted room via the gateway's command seam. Throws the
    /// typed failure (unsupported old gateway → update explanation).
    public func createRoom(
        gatewayID: GatewayID, name: String, members: [RoomMemberCandidate],
        setupID: String = UUID().uuidString
    ) async throws -> FleetRoom {
        try validateLiveRoomMembersIfKnown(members)
        if let home = roomLinkSeam(for: gatewayID) as? any CrossGatewayRoomCommanding {
            return try await createLinkedRoom(home: home, gatewayID: gatewayID, name: name, members: members, setupID: setupID)
        }
        guard members.allSatisfy({ $0.route.gatewayID == gatewayID }) else {
            throw RoomCommandFailure.unsupportedMethod("Scoped RoomLink setup")
        }
        guard let seam = roomCommandSeam(for: gatewayID) else {
            throw RoomCommandFailure.notConnected
        }
        let wireMembers = HostedRoomMemberCodec.wireMembers(members, gatewayID: gatewayID)
        // Plain creates mint a Fleet room id (upstream requires a
        // client-supplied room_id; RoomLink setups already pass setupID).
        let mintedRoomID = "fleet-" + UUID().uuidString.lowercased()
        let roomID = try await seam.createRoom(roomID: mintedRoomID, name: name, members: wireMembers)
        // F1: a successful create is definitive gateway-level truth — the
        // entry must not regress if a later probe fails (.unknown).
        canCreateRoomsByGateway[gatewayID] = true
        // Reveal the room immediately from the authoritative create result.
        let room = FleetRoom(
            id: FleetRoomID(provenance: .hosted, gatewayID: gatewayID, key: roomID),
            name: name,
            members: members.map {
                FleetRoomMember(
                    name: $0.displayName,
                    handle: $0.route.profileSlug.rawValue,
                    connectionID: $0.route.gatewayID.rawValue,
                    connectionLabel: $0.route.gatewayID == gatewayID
                        ? nil : gateway(for: $0.route.gatewayID)?.displayName,
                    sourceScoped: $0.route.gatewayID != gatewayID)
            },
            hosted: HostedRoomState(
                authorityGatewayID: gatewayID.rawValue,
                authorityEpoch: 1,
                advertisedMethods: nil,
                driverAvailable: false))
        await loadRooms()
        retainRoomIfAbsent(room)
        return room
    }

    /// "Continue as Interactive Group" (diagnostic 2026-09-15, fix B).
    ///
    /// Continues a Desktop legacy-projection room into an authoritative
    /// hosted room on its gateway by reusing the projection's durable room
    /// id: `groups.create` with that exact id makes Desktop ↔ hosted
    /// identity equality-by-construction. The legacy room itself is NEVER
    /// mutated or deleted — it remains the read-only historical record.
    ///
    /// Fail-closed gates (all typed `RoomCommandFailure`s):
    /// - name-keyed (pre-id) projection → no durable id, no continuation;
    /// - projected members are verified against the LIVE roster by profile
    ///   slug only (display names are not identity); unverified members
    ///   abort with an explanation naming them;
    /// - the hosted 2-member minimum must be met by verified locals.
    public func continueLegacyRoomAsInteractive(_ room: FleetRoom) async throws -> FleetRoom {
        let gatewayID = room.id.gatewayID
        // Roster candidates for THIS gateway (durable per-gateway identity).
        let roster = bots(on: gatewayID).map {
            RoomMemberCandidate(route: $0.route, displayName: $0.displayName)
        }
        let plan = LegacyRoomContinuation.plan(for: room, roster: roster)
        switch plan.status {
        case .missingDurableID:
            // Rich user copy rides rpcFailed (repo precedent: the RoomLink
            // partial-setup message) — unsupportedMethod's explanation is
            // generic gateway copy and would discard the specifics.
            throw RoomCommandFailure.rpcFailed(
                "This room has no durable identity bridge (older Desktop projection). "
                    + "Create a new Group and pick its members instead.", 0)
        case .insufficientMembers(let resolved, let minimum):
            let missing = plan.unresolvedMembers.isEmpty
                ? "fewer than \(minimum) projected members"
                : "members not on this gateway: \(plan.unresolvedMembers.joined(separator: ", "))"
            throw RoomCommandFailure.rpcFailed(
                "Cannot verify \(resolved) of at least \(minimum) members (\(missing)). "
                    + "Add the missing profiles to this gateway, then retry.", 0)
        case .ready:
            guard let roomID = plan.roomID else {
                throw RoomCommandFailure.unsupportedMethod("No durable room id.")
            }
            guard let seam = roomCommandSeam(for: gatewayID) else {
                throw RoomCommandFailure.notConnected
            }
            let wireMembers = HostedRoomMemberCodec.wireMembers(plan.candidates, gatewayID: gatewayID)
            _ = try await seam.createRoom(roomID: roomID, name: room.name, members: wireMembers)
            canCreateRoomsByGateway[gatewayID] = true
            // Reveal from the authoritative reload when it knows the room;
            // otherwise reveal from the create result itself (same shape the
            // plain create flow returns) so the roster shows the hosted room
            // immediately. The legacy projection row is retained untouched.
            let revealed: FleetRoom
            if let hosted = rooms(for: gatewayID).first(where: {
                $0.id.provenance == .hosted && $0.id.key == roomID
            }) {
                revealed = hosted
            } else {
                revealed = FleetRoom(
                    id: FleetRoomID(provenance: .hosted, gatewayID: gatewayID, key: roomID),
                    name: room.name,
                    members: plan.candidates.map {
                        FleetRoomMember(name: $0.displayName, handle: $0.route.profileSlug.rawValue)
                    },
                    hosted: HostedRoomState(
                        authorityGatewayID: gatewayID.rawValue,
                        authorityEpoch: 1,
                        advertisedMethods: nil,
                        driverAvailable: false))
                var updated = (roomsByGateway[gatewayID] ?? []).filter {
                    !($0.id.provenance == .hosted && $0.id.key == roomID)
                }
                updated.append(revealed)
                roomsByGateway[gatewayID] = updated
            }
            // No eager loadRooms here: a reload racing the synchronous
            // reveal could erase the hosted row before the UI reads it.
            // The room is authoritative on the gateway — the next roster
            // refresh lists it via groups.list.
            return revealed
        }
    }

    public func compatibleRoomGateways(homeID: GatewayID) async -> Set<GatewayID> {
        guard let home = roomLinkSeam(for: homeID) as? any CrossGatewayRoomCommanding,
              let snapshot = try? await home.roomLinkTarget(profile: "default"), snapshot.supportsHome else { return [] }
        var compatible = Set<GatewayID>()
        for gateway in gateways where gateway.id != homeID {
            guard let target = roomLinkSeam(for: gateway.id) as? any CrossGatewayRoomCommanding,
                  let targetSnapshot = try? await target.roomLinkTarget(profile: "default"),
                  targetSnapshot.supportsTarget,
                  targetSnapshot.negotiation.installationID != snapshot.negotiation.installationID else { continue }
            compatible.insert(gateway.id)
        }
        return compatible
    }

    private func createLinkedRoom(home: any CrossGatewayRoomCommanding, gatewayID: GatewayID,
                                  name: String, members: [RoomMemberCandidate], setupID: String) async throws -> FleetRoom {
        try validateLiveRoomMembersIfKnown(members)
        let remote = members.filter { $0.route.gatewayID != gatewayID }
        var targets: [Route: RoomLinkTargetSnapshot] = [:]
        if !remote.isEmpty {
            let homeSnapshot = try await home.roomLinkTarget(profile: "default")
            guard homeSnapshot.supportsHome else { throw RoomCommandFailure.unsupportedMethod("Direct RoomLink") }
            for member in remote {
                guard let target = roomLinkSeam(for: member.route.gatewayID) as? any CrossGatewayRoomCommanding else {
                    throw RoomCommandFailure.unsupportedMethod("Scoped RoomLink")
                }
                let snapshot = try await target.roomLinkTarget(profile: member.route.profileSlug.rawValue)
                guard snapshot.supportsTarget,
                      snapshot.negotiation.profile == member.route.profileSlug.rawValue,
                      snapshot.negotiation.installationID != homeSnapshot.negotiation.installationID else {
                    throw RoomCommandFailure.unsupportedMethod("Compatible profile-scoped RoomLink")
                }
                targets[member.route] = snapshot
            }
        }
        let room = try await home.createScopedRoom(roomID: setupID, name: name,
            members: members.map { CrossGatewayRoomSetup.member($0, target: targets[$0.route]) })
        for member in remote {
            guard let target = roomLinkSeam(for: member.route.gatewayID) as? any CrossGatewayRoomCommanding,
                  let snapshot = targets[member.route] else { throw RoomCommandFailure.notConnected }
            var grant: ScopedRoomGrant?
            do {
                let issued = try await target.inviteScopedRoom(room: room, profile: member.route.profileSlug.rawValue,
                    memberID: CrossGatewayRoomSetup.memberID(member.route))
                grant = issued
                try await home.registerScopedPeer(roomID: room.id.key,
                    memberID: CrossGatewayRoomSetup.memberID(member.route), target: snapshot, grant: issued)
            } catch {
                if let grant { try? await target.revokeScopedPeer(grant) }
                await loadRooms()
                throw RoomCommandFailure.rpcFailed("Room \(room.id.key) exists, but a remote link was not confirmed. The gateways must reach each other directly with matching execution policies. Retry this unchanged form to resume setup; no message was sent.", 0)
            }
        }
        var revealed = room
        revealed.members = members.map {
            FleetRoomMember(
                name: $0.displayName,
                handle: $0.route.profileSlug.rawValue,
                connectionID: $0.route.gatewayID.rawValue,
                connectionLabel: $0.route.gatewayID == gatewayID
                    ? nil : gateway(for: $0.route.gatewayID)?.displayName,
                sourceScoped: $0.route.gatewayID != gatewayID)
        }
        await replicate(
            room: room,
            authorityGatewayID: gatewayID,
            targetGatewayIDs: Set(remote.map(\.route.gatewayID)))
        await loadRooms()
        retainRoomIfAbsent(revealed)
        return revealed
    }

    private func validateLiveRoomMembers(_ members: [RoomMemberCandidate]) throws {
        guard let snapshot = rosterSnapshot else {
            throw RoomCommandFailure.rpcFailed(
                "Refresh the fleet roster before creating a Group so participant availability can be verified.", 0)
        }
        let unavailable = members.filter {
            snapshot.bot(for: $0.route) == nil || snapshot.botPresence(for: $0.route) != .reachable
        }
        guard unavailable.isEmpty else {
            let labels = unavailable.map { "\($0.displayName) (\($0.route.gatewayID.rawValue))" }
            throw RoomCommandFailure.rpcFailed(
                "The fleet changed while this Group was being configured. Unavailable participants: \(labels.joined(separator: ", ")). Refresh and review the selection.", 0)
        }
    }

    private func validateLiveRoomMembersIfKnown(_ members: [RoomMemberCandidate]) throws {
        guard rosterSnapshot != nil else { return }
        try validateLiveRoomMembers(members)
    }

    private func validateLinkedRoomHost(
        gatewayID: GatewayID, members: [RoomMemberCandidate]
    ) async throws -> (any CrossGatewayRoomCommanding, [Route: RoomLinkTargetSnapshot]) {
        guard let home = roomLinkSeam(for: gatewayID) as? any CrossGatewayRoomCommanding else {
            throw RoomCommandFailure.unsupportedMethod("Scoped RoomLink")
        }
        let homeSnapshot = try await home.roomLinkTarget(profile: "default")
        guard homeSnapshot.supportsHome else {
            throw RoomCommandFailure.unsupportedMethod("Compatible hosted Group authority")
        }
        var targets: [Route: RoomLinkTargetSnapshot] = [:]
        for member in members where member.route.gatewayID != gatewayID {
            guard let target = roomLinkSeam(for: member.route.gatewayID) as? any CrossGatewayRoomCommanding else {
                throw RoomCommandFailure.unsupportedMethod("Scoped RoomLink")
            }
            let snapshot = try await target.roomLinkTarget(profile: member.route.profileSlug.rawValue)
            guard snapshot.supportsTarget,
                  snapshot.negotiation.profile == member.route.profileSlug.rawValue,
                  snapshot.negotiation.installationID != homeSnapshot.negotiation.installationID else {
                throw RoomCommandFailure.unsupportedMethod("Compatible profile-scoped RoomLink")
            }
            targets[member.route] = snapshot
        }
        return (home, targets)
    }

    private func retainRoomIfAbsent(_ room: FleetRoom) {
        var rows = roomsByGateway[room.id.gatewayID] ?? []
        if let index = rows.firstIndex(where: { $0.id == room.id }) {
            // A create response is authoritative even when the immediate
            // groups.list refresh is eventually consistent. Enrich an empty
            // advertised row with the verified frozen roster, but never let a
            // thinner response erase an existing transcript or membership.
            if rows[index].members.count < room.members.count {
                rows[index].members = room.members
            }
            if rows[index].hosted == nil, room.hosted != nil {
                rows[index].hosted = room.hosted
            }
            roomsByGateway[room.id.gatewayID] = rows
            return
        }
        rows.append(room)
        roomsByGateway[room.id.gatewayID] = rows
    }

    /// Replays authoritative hosted-room pages into the participating
    /// gateways that advertise the member's exact installation identity.
    /// This uses the stock `groups.replica_state`/`groups.replicate` contract;
    /// it never invents a transcript or promotes a host.
    private func synchronizeKnownHostedRooms() async {
        for room in allRooms where room.id.provenance == .hosted && room.hosted != nil {
            guard room.members.contains(where: { $0.sourceScoped }) else { continue }
            guard let authorityID = await authorityGatewayID(for: room) else { continue }
            var targets: Set<GatewayID> = []
            for gateway in gateways where gateway.id != authorityID {
                guard let link = roomLinkSeam(for: gateway.id),
                      let negotiation = try? await link.negotiate(),
                      room.members.contains(where: {
                          $0.sourceScoped && $0.connectionID == negotiation.installationID
                      }) else { continue }
                targets.insert(gateway.id)
            }
            await replicate(room: room, authorityGatewayID: authorityID, targetGatewayIDs: targets)
        }
    }

    private func authorityGatewayID(for room: FleetRoom) async -> GatewayID? {
        guard let authority = room.hosted?.authorityGatewayID, !authority.isEmpty else { return nil }
        let candidates = [room.id.gatewayID] + gateways.map(\.id).filter { $0 != room.id.gatewayID }
        for id in candidates {
            guard let link = roomLinkSeam(for: id),
                  let negotiation = try? await link.negotiate(),
                  negotiation.installationID == authority else { continue }
            return id
        }
        return nil
    }

    private func replicate(
        room: FleetRoom, authorityGatewayID: GatewayID, targetGatewayIDs: Set<GatewayID>
    ) async {
        // Nothing to replicate (the room's only participant left the fleet) —
        // a previously recorded "history sync pending" warning must clear
        // with it, or the Groups row would claim a pending sync forever.
        guard !targetGatewayIDs.isEmpty else {
            roomSyncWarnings[room.canonicalIdentity] = nil
            return
        }
        guard let authority = roomLinkSeam(for: authorityGatewayID),
              let source = try? await authority.roomReplaySource(roomID: room.id.key) else { return }
        var warning: String?
        for targetID in targetGatewayIDs {
            guard let target = roomLinkSeam(for: targetID),
                  let sink = try? await target.replicateSink() else {
                warning = "Participant replica unavailable; authoritative history remains on the host."
                continue
            }
            do {
                let replica = try await target.replicaState(roomID: room.id.key)
                _ = try await RoomReplicator.replicate(
                    roomID: room.id.key, replica: replica, source: source, sink: sink)
            } catch {
                // Keep error text out of the UI: the underlying RPC may carry
                // endpoint or grant details. The recovery action is stable.
                warning = "Participant replica is not caught up; reconnect the gateway and refresh."
            }
        }
        roomSyncWarnings[room.canonicalIdentity] = warning
    }

    /// Section registries for every gateway (best-effort).
    public func loadAllSections() async {
        for gateway in gateways {
            await botManagement.loadSections(from: gateway.id)
        }
    }

    /// H2: copy the latest connection-health snapshots into the observable
    /// state (the accumulator is fed continuously by the composition root).
    public func refreshHealthStats() async {
        healthStats = await health.snapshot()
    }

    /// Delete device-local cached fleet/session data without removing saved
    /// gateways or their Keychain credentials. This is the user-controlled
    /// privacy escape hatch exposed by Settings.
    public func clearLocalCache() async throws {
        // Stop any live session before deleting its persisted history. The
        // in-memory session objects are then discarded so stale transcript
        // rows cannot reappear in the UI after the user confirms deletion.
        connectionIntent.removeAll()
        await gatewaySessionInvalidatorAll?()
        await disconnectAll()
        try await cache.clearCachedData()
        // ADR-0012 (W7): the launch cache is local disposable data too.
        try? await launchCache.clearLaunchCache()
        isViewingCachedFleet = false
        activeConnections.removeAll()
        conversationSessions.removeAll()
        kanbanWatchers.removeAll()
        managementSeams.removeAll()
        learningSeams.removeAll()
        projectsSeams.removeAll()
        botModeChatSeams.removeAll()
        roomSources.removeAll()
        roomCommands.removeAll()
        roomDriverStatuses.removeAll()
        roomLinks.removeAll()
        connectionStates.removeAll()
        resumingGateways.removeAll()
        cancelAllConnectionRecovery()
        continueIndex.removeAll()
        conversationDrafts.removeAll()
        // Card D: local-data clear also drops observed artifacts + retrieved bytes.
        artifactLibrary.removeAll()
        artifactRetrievers.removeAll()
        artifactImages.removeAll()
        gatewayFormDraft.clear()
        rosterSnapshot = nil
        cachedWatermarkCount = 0
        healthStats = [:]
        cachedBotsByGateway = [:]
        sessionsObservedAt = [:]
        sessionReadGenerations = [:]
        roomsByGateway = [:]
        roomSyncWarnings = [:]
        canCreateRoomsByGateway = [:]
        observedRoomAttention = [:]
        rosterObservedAt = nil
        rosterObservedAtByGateway = [:]
        canonicalLookupRecords = [:]
        sessionsByRoute = [:]
        sessionReadErrors = [:]
        cacheDeletionGeneration &+= 1
    }

    /// Discard retained navigation and its transcript models after deletion.
    public private(set) var cacheDeletionGeneration: UInt64 = 0

    // MARK: Connection lifecycle (runtime-owned, observable)

    /// Connect to a gateway: `connecting` → `connected`, or `failed(status)`.
    /// Idempotent-safe: a connect on an already-connecting OR already-connected
    /// gateway is ignored. (P0-7: the transport's `connect()` is itself now
    /// idempotent from `.open`, but the guard also prevents redundant work and
    /// keeps the observable lifecycle from flapping.)
    public func connect(to id: GatewayID) async {
        guard foregroundRecoveryAllowed, !connectionsSuspended, !Task.isCancelled,
              !gatewayRemovalInProgress.contains(id) else { return }
        // A user-initiated connect (Connect button, reconnect, restore) is an
        // explicit fresh start for the retry budget. The auto-retry task calls
        // `performConnect` directly so it can never reset its own budget.
        if connectionStates[id] != .connecting, connectionStates[id] != .connected {
            resetReconnectBackoff(for: id)
            // #214: a connect after a failure (Retry, restore) is a genuinely
            // fresh attempt — never the failed transport or its session lease.
            // The stale entry is removed before any suspension so a concurrent
            // connect cannot have its new transport dropped here.
            if case .failed = connectionStates[id],
               let stale = activeConnections.removeValue(forKey: id) {
                await stale.disconnect()
                await gatewaySessionInvalidator?(id)
            }
        }
        await performConnect(to: id)
    }

    private func performConnect(to id: GatewayID) async {
        guard connectionStates[id] != .connecting,
              connectionStates[id] != .connected else { return }
        guard let gateway = gateways.first(where: { $0.id == id }) else { return }
        connectionIntent.record(id)
        let generation = (connectionGenerations[id] ?? 0) &+ 1
        connectionGenerations[id] = generation
        activeConnectionAttemptGenerations[id] = generation
        connectionStates[id] = .connecting
        let connection = activeConnections[id] ?? connectionFactory(gateway, nil)
        activeConnections[id] = connection
        startConnectionWatchIfNeeded(for: id)
        do {
            try await connection.connect()
            guard connectionGenerations[id] == generation,
                  foregroundRecoveryAllowed,
                  !connectionsSuspended,
                  !Task.isCancelled,
                  gateways.contains(where: { $0.id == id }) else {
                await retireStaleConnection(connection, gatewayID: id, attemptGeneration: generation)
                if connectionGenerations[id] == generation {
                    if Task.isCancelled && !connectionsSuspended {
                        connectionIntent.clear(id)
                        cancelConnectionRecovery(for: id)
                    }
                    connectionStates[id] = .disconnected
                }
                return
            }
            connectionStates[id] = GatewayConnectionState(status: connection.status)
            localCredentialFailures.remove(id)
            if connectionStates[id] == .connected {
                scheduleRosterSyncAfterConnectionRepair(for: id)
            }
        } catch let error as GatewayConnectivityError {
            guard connectionGenerations[id] == generation, !connectionsSuspended else { return }
            if Task.isCancelled {
                connectionIntent.clear(id)
                cancelConnectionRecovery(for: id)
                await connection.disconnect()
                connectionStates[id] = .disconnected
                return
            }
            let status = GatewayStatus(connectivityError: error)
            if error == .localCredentialUnavailable {
                localCredentialFailures.insert(id)
            } else {
                localCredentialFailures.remove(id)
            }
            connectionStates[id] = .failed(status)
            // P0-A: a failed connect is a recorded fault (one short line —
            // never a raw endpoint, never a secret).
            recordFault(
                category: "Gateway connection", gateway: gateway,
                status: status, detail: error.errorDescription)
            switch status {
            case .authenticationRequired, .unsupported:
                connectionIntent.clear(id)
            default:
                break
            }
        } catch {
            guard connectionGenerations[id] == generation, !connectionsSuspended else { return }
            if Task.isCancelled {
                connectionIntent.clear(id)
                cancelConnectionRecovery(for: id)
                await connection.disconnect()
                connectionStates[id] = .disconnected
                return
            }
            connectionStates[id] = .failed(.offline)
            // P0-A: an unclassified connect failure still gets one honest
            // line (no error payload is echoed).
            recordFault(
                category: "Gateway connection", gateway: gateway,
                status: .offline, detail: nil)
        }
    }

    /// P0.4b: dismiss the one-time "saved gateways couldn't be restored" notice.
    /// The persistent "running without local cache" notice cannot be dismissed
    /// while it is true.
    public func dismissLocalCacheNotice(_ notice: LocalCacheRecoveryReport.Notice) {
        guard notice != .runningWithoutLocalCache else { return }
        localCacheNotices.removeAll { $0 == notice }
    }

    /// P0-A: record ONE short, non-secret fault line for the diagnostics
    /// report. The user-facing cause comes from `GatewayFailureCopy` (which
    /// never echoes a raw endpoint), prefixed with the gateway's name; the
    /// recorder redacts again on the way in.
    private func recordFault(
        category: String,
        gateway: FleetGateway,
        status: GatewayStatus,
        detail: String?
    ) {
        diagnosticsRecorder.record(
            category: category,
            detail: "\(gateway.displayName): \(GatewayFailureCopy.detail(status: status, detail: detail, gatewayName: gateway.displayName))")
    }

    // MARK: Connection auto-recovery (dogfood r2 — sticky failed state)

    /// Start (or keep) the per-gateway recovery watch. Idempotent: a live
    /// task wins. The loop exits only on cancellation (manual disconnect,
    /// gateway removal, environment reset) — a nil'd `activeConnections`
    /// entry is a reconnect in progress, not a stop signal.
    private func startConnectionWatchIfNeeded(for id: GatewayID) {
        if let existing = connectionWatchTasks[id], !existing.isCancelled { return }
        connectionWatchTasks[id] = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.observeConnectionState(for: id)
                try? await Task.sleep(for: .seconds(self.recoveryTiming.watchInterval))
            }
        }
    }

    /// One watch tick: mirror a genuine failure into the observable lifecycle
    /// and schedule a bounded, policy-gated retry. A CLEAN teardown reports
    /// `.normalClosure` (policy: do not reconnect) — the runtime's own
    /// `.disconnected` write stands and no retry is scheduled, so the
    /// background/`disconnectAll` path is untouched.
    private func observeConnectionState(for id: GatewayID) async {
        guard let connection = activeConnections[id] else { return }
        let live = connection.status
        switch live {
        case .online:
            // Online is not "healthy": the retry budget is restored only after
            // `healthyDuration` of continuous uptime, so a peer that accepts a
            // connection and then drops it (e.g. after a rejected frame)
            // cannot regain the base reconnect delay.
            var backoff = reconnectBackoffs[id] ?? ReconnectBackoff(policy: recoveryTiming.backoffPolicy)
            backoff.observeOnline(at: Self.recoveryNow())
            reconnectBackoffs[id] = backoff
            cancelPendingRetry(for: id)
            // FB2: the transport can self-heal (e.g. its own reconnect logic
            // lands on `.online`) WITHOUT ever going through `connect(to:)`'s
            // success branch, which is the only place that used to re-arm the
            // roster. Mirror that repair path here on the genuine
            // failed/idle/connecting → online transition (guarded so a
            // steady-state `.online` tick, observed every watch interval,
            // never re-triggers this or starts a polling loop).
            if connectionStates[id] != .connected {
                connectionStates[id] = .connected
                scheduleRosterSyncIfStaleAfterRepair(for: id)
            }
        case .connecting:
            break
        case .offline, .degraded, .authenticationRequired, .unsupported:
            let reason = await connection.lastDisconnectReason()
            guard !Task.isCancelled else { return }
            // The await above is a suspension point: a retry may have finished
            // meanwhile. Acting on the stale `live` sample would mark a healthy
            // gateway failed and burn a retry attempt; the next tick re-samples.
            guard connection.status == live else { return }
            // A connect already in flight owns the state: do not overwrite its
            // `.connecting` with `.failed` (that would also let a second
            // concurrent connect through).
            guard connectionStates[id] != .connecting else { return }
            reconnectBackoffs[id]?.observeFailure() // restart the stability clock
            let retryable = reason.map {
                ReconnectPolicy.decision(for: $0) == .reconnect
            } ?? false
            if retryable {
                // Never leave the row stale-"Online" over a dead socket.
                if connectionStates[id] != .failed(live) {
                    connectionStates[id] = .failed(live)
                }
                scheduleAutoReconnect(for: id)
            } else if live != .offline {
                // A failed class the runtime may not have recorded (defense;
                // connect() records offline/degraded itself).
                if connectionStates[id] != .failed(live) {
                    connectionStates[id] = .failed(live)
                }
            }
        }
    }

    /// Retry with exponential backoff, gated on connection intent and the spec
    /// §8.6 policy (transient reasons only). After `maxAttempts` a transient
    /// failure is still probed every `steadyProbeInterval` while foregrounded
    /// (#214): a gateway that comes back reconnects without a manual retry.
    private func scheduleAutoReconnect(for id: GatewayID) {
        guard foregroundRecoveryAllowed, !connectionsSuspended else { return }
        guard !gatewayRemovalInProgress.contains(id) else { return }
        guard connectionIntent.isIntended(id) else { return }
        guard reconnectRetryTasks[id] == nil else { return }
        // A connect already in flight owns the outcome; scheduling another
        // retry now would only burn budget (its connect would be dropped).
        guard connectionStates[id] != .connecting else { return }
        var backoff = reconnectBackoffs[id] ?? ReconnectBackoff(policy: recoveryTiming.backoffPolicy)
        let delay = backoff.nextDelay() ?? recoveryTiming.steadyProbeInterval
        reconnectBackoffs[id] = backoff
        reconnectRetryTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.reconnectRetryTasks[id] = nil
            guard self.foregroundRecoveryAllowed,
                  !self.connectionsSuspended,
                  self.connectionIntent.isIntended(id),
                  self.gateways.contains(where: { $0.id == id }) else { return }
            await self.performConnect(to: id)
        }
    }

    /// Monotonic seconds for the stability clock (Swift clock; not a boot-time API).
    private static func recoveryNow() -> TimeInterval {
        let elapsed = ContinuousClock.now - recoveryOrigin
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    /// Restore the full retry budget for one gateway: foreground restore,
    /// manual reconnect, deliberate endpoint change.
    private func resetReconnectBackoff(for id: GatewayID) {
        cancelPendingRetry(for: id)
        reconnectBackoffs[id] = nil
    }

    private func cancelPendingRetry(for id: GatewayID) {
        reconnectRetryTasks[id]?.cancel()
        reconnectRetryTasks[id] = nil
    }

    /// Speed batch: the device's network path changed (Wi-Fi to cellular, a
    /// dead hotspot coming back). A gateway that is waiting out its backoff,
    /// or that already failed, is retried now with a fresh budget instead of
    /// sitting on "Reconnecting" for up to the 30 s steady-probe interval.
    /// Connected gateways are left alone: their transport's liveness watch
    /// already replaces a socket that went quiet. Same gates as every other
    /// recovery path (foreground, not suspended, still intended).
    public func networkPathDidChange() async {
        guard foregroundRecoveryAllowed, !connectionsSuspended, !Task.isCancelled else { return }
        let waiting = gateways.map(\.id).filter { id in
            guard connectionIntent.isIntended(id),
                  !gatewayRemovalInProgress.contains(id) else { return false }
            if reconnectRetryTasks[id] != nil { return true }
            if case .failed = connectionStates[id] { return true }
            return false
        }
        guard !waiting.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for id in waiting {
                group.addTask { await self.connect(to: id) }
            }
        }
    }

    #if DEBUG
    /// Test hook: attempts spent in the current backoff budget.
    public func reconnectAttemptsForTesting(_ id: GatewayID) -> Int { reconnectBackoffs[id]?.attempts ?? 0 }
    public func hasPendingRetryForTesting(_ id: GatewayID) -> Bool { reconnectRetryTasks[id] != nil }
    #endif

    /// Stop all auto-recovery activity for a gateway (manual disconnect,
    /// gateway removal). A later explicit connect() restarts the watch.
    private func cancelConnectionRecovery(for id: GatewayID) {
        connectionWatchTasks[id]?.cancel()
        connectionWatchTasks[id] = nil
        cancelPendingRetry(for: id)
        reconnectBackoffs[id] = nil
    }

    private func cancelAllConnectionRecovery() {
        for id in connectionWatchTasks.keys {
            connectionWatchTasks[id]?.cancel()
        }
        connectionWatchTasks.removeAll()
        for id in reconnectRetryTasks.keys {
            reconnectRetryTasks[id]?.cancel()
        }
        reconnectRetryTasks.removeAll()
        reconnectBackoffs.removeAll()
    }

    /// What screens show for one gateway's connection. The same as
    /// `connectionStates`, except that a gateway the app tore down only
    /// because it went to the background, and will reconnect on return,
    /// reads as `.connecting` rather than `.disconnected` until the foreground
    /// restore settles. Without this the app briefly says "Disconnected" every
    /// time it is reopened. Logic that needs the transport truth (can an
    /// approval be sent, diagnostics) keeps reading `connectionStates`.
    public func displayedConnectionState(for id: GatewayID) -> GatewayConnectionState? {
        let state = connectionStates[id]
        guard resumingGateways.contains(id), connectionIntent.isIntended(id) else { return state }
        switch state {
        case .disconnected, .idle, nil: return .connecting
        default: return state
        }
    }

    /// Disconnect cleanly and safely from every state (spec §31).
    public func disconnect(from id: GatewayID) async {
        invalidateConnectionAttempt(for: id)
        connectionIntent.clear(id)
        resumingGateways.remove(id)
        cancelConnectionRecovery(for: id)
        // Manual Disconnect is transport control, not sign-out. Keep the
        // in-memory authenticated lease so an explicit later Connect mints a
        // fresh single-use ticket without another password-login burst.
        guard let connection = activeConnections[id] else {
            connectionStates[id] = .disconnected
            return
        }
        await connection.disconnect()
        connectionStates[id] = .disconnected
    }

    /// Tear down all live gateway sessions at a lifecycle boundary.
    ///
    /// Conversation sessions own their own connectivity seam, so they are
    /// explicitly disconnected in addition to the base gateway connections.
    /// The app's scene lifecycle invokes this for background teardown; App
    /// Lock separately gates protected presentation until authentication.
    public func disconnectAll() async {
        if connectionsSuspended, let backgroundTeardownTask {
            await backgroundTeardownTask.value
            return
        }
        await performDisconnectAll()
    }

    private func performDisconnectAll() async {
        // A background/lock teardown hands recovery ownership to foreground
        // restore. Cancel observers and retry timers before the first awaited
        // disconnect so a racing watch cannot schedule another connection.
        // Desired connection intent remains untouched.
        conversationDrafts.flush()
        conversationRestoreGeneration &+= 1
        let sessionRoutesToInvalidate = Set(loadingRoutes)
            .union(sessionsByRoute.keys)
            .union(sessionsObservedAt.keys)
            .union(sessionReadGenerations.keys)
        for route in sessionRoutesToInvalidate {
            invalidateSessions(for: route)
        }
        for id in activeConnections.keys {
            invalidateConnectionAttempt(for: id)
        }
        cancelAllConnectionRecovery()

        let connections = Array(activeConnections.values)
        let conversations = Array(conversationSessions.values)
        let kanban = Array(kanbanWatchers.values)
        let management = Array(managementSeams.values)
        let learning = Array(learningSeams.values)
        let projects = Array(projectsSeams.values)
        let botMode = Array(botModeChatSeams.values)
        let rooms = Array(roomSources.values)
        let roomCommandSeams = Array(self.roomCommands.values)
        let roomStatusSeams = Array(roomDriverStatuses.values)
        let roomLinkSeams = Array(self.roomLinks.values)

        for connection in connections {
            await connection.disconnect()
        }
        for conversation in conversations {
            await conversation.disconnect()
        }
        for watcher in kanban {
            await watcher.stop()
        }
        for seam in management {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        for seam in learning {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        for seam in projects {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        for seam in botMode {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        for seam in rooms {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        for seam in roomCommandSeams {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        for seam in roomStatusSeams {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        for seam in roomLinkSeams {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }

        for id in Set(activeConnections.keys)
            .union(conversationSessions.keys)
            .union(kanbanWatchers.keys)
            .union(managementSeams.keys)
            .union(learningSeams.keys)
            .union(projectsSeams.keys)
            .union(botModeChatSeams.keys)
            .union(roomSources.keys)
            .union(self.roomCommands.keys)
            .union(roomDriverStatuses.keys)
            .union(self.roomLinks.keys) {
            connectionStates[id] = .disconnected
        }
    }

    /// Reconnect: tear down cleanly, then reconnect. Observable as
    /// `disconnected` → `connecting` → `connected`/`failed`.
    public func reconnect(to id: GatewayID) async {
        await disconnect(from: id)
        await connect(to: id)
    }

    /// Reconnect only gateways the user explicitly chose to keep connected.
    /// Transport teardown caused by suspension, backgrounding, or app lock
    /// never clears this intent. Each gateway is restored independently;
    /// auth/unsupported failures clear only that gateway's intent, while
    /// transient failures remain retryable.
    public func restoreIntendedConnections() async {
        guard !Task.isCancelled, foregroundRecoveryAllowed, !connectionsSuspended else { return }
        guard !gateways.isEmpty else {
            connectionIntent.prune(to: [])
            return
        }
        // Speed batch: gateways restore side by side instead of one after
        // another, so a fleet of N machines waits for the slowest handshake,
        // not the sum of all of them. Each gateway's restore is independent
        // (its own intent, backoff and generation fence), and the call still
        // returns only once every restore has settled.
        let intended = gateways.map(\.id).filter { connectionIntent.isIntended($0) }
        await withTaskGroup(of: Void.self) { group in
            for id in intended {
                group.addTask { await self.restoreIntendedConnection(id) }
            }
        }
    }

    private func restoreIntendedConnection(_ id: GatewayID) async {
        guard !Task.isCancelled, foregroundRecoveryAllowed, !connectionsSuspended else { return }
        // Once this restore has settled (connected, a classified failure, or
        // nothing to do), screens show the real state again. A restore cut
        // short by going back to the background keeps the gateway marked.
        defer {
            if !connectionsSuspended { resumingGateways.remove(id) }
        }
        guard gateways.contains(where: { $0.id == id }) else { return }
        if connectionStates[id] == .connected || connectionStates[id] == .connecting {
            return
        }
        if let connection = activeConnections[id], !connection.status.isReachable {
            await connection.disconnect()
            activeConnections[id] = nil
        }
        // A foreground restore is an explicit fresh start for the budget.
        resetReconnectBackoff(for: id)
        await connect(to: id)
    }

    /// Background teardown boundary. Drafts are flushed before the protected
    /// file may become unavailable, then connection/recovery ownership is
    /// suspended until an unlocked foreground restore.
    public func suspendForBackground() async {
        inbox.setForeground(false)
        beginBackgroundSuspension()
        if let backgroundTeardownTask {
            await backgroundTeardownTask.value
        }
    }

    /// Synchronously close the reconnect gate before the app schedules async
    /// transport teardown. The scene callback can be followed quickly by an
    /// active/unlock callback.
    public func beginBackgroundSuspension() {
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        connectionsSuspended = true
        foregroundRecoveryAllowed = false
        foregroundResumeTask?.cancel()
        foregroundResumeTask = nil
        // Remember which gateways were up, so reopening the app shows them as
        // reconnecting instead of flashing "Disconnected" (bug from build 104).
        for (id, state) in connectionStates
        where (state == .connected || state == .connecting) && connectionIntent.isIntended(id) {
            resumingGateways.insert(id)
        }
        conversationDrafts.flush()
        cancelAllConnectionRecovery()
        for id in activeConnections.keys {
            invalidateConnectionAttempt(for: id)
        }
        let previousTeardown = backgroundTeardownTask
        backgroundTeardownTask = Task { [weak self] in
            await previousTeardown?.value
            guard let self else { return }
            await self.performDisconnectAll()
            if self.lifecycleGeneration == generation {
                self.backgroundTeardownTask = nil
            }
        }
    }

    /// Foreground work runs only after App Lock permits protected content.
    /// Hydration is shared across simultaneous launch/unlock paths; then the
    /// runtime restores connections and refreshes stale session data.
    public func resumeAfterForeground() async {
        guard !Task.isCancelled else { return }
        guard foregroundRecoveryAllowed else { return }
        if let foregroundResumeTask {
            await foregroundResumeTask.value
            return
        }
        let generation = lifecycleGeneration
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performForegroundResume(generation: generation)
        }
        foregroundResumeTask = task
        await task.value
        if lifecycleGeneration == generation {
            foregroundResumeTask = nil
        }
    }

    private func performForegroundResume(generation: UInt64) async {
        // Speed batch: `foreground.resume` — back on screen to gateways
        // restored and chats refreshed. An early return closes it cancelled.
        let resumeInterval = signposts.begin(.foregroundResume)
        if let backgroundTeardownTask {
            await backgroundTeardownTask.value
        }
        guard !Task.isCancelled, foregroundRecoveryAllowed,
              generation == lifecycleGeneration else { return }
        // Retry a draft write deferred while Complete protection was locked.
        // The conversation may only remount after authentication, so its
        // scene-phase observer alone cannot own this retry.
        conversationDrafts.flush()
        await hydrateIfNeeded()
        guard !Task.isCancelled, foregroundRecoveryAllowed,
              generation == lifecycleGeneration else { return }
        connectionsSuspended = false
        // Cold launch or return from the background: every gateway the user
        // keeps connected is about to be restored, so it reads as connecting
        // (not "Disconnected" or "Not checked") until its restore settles.
        for gateway in gateways where connectionIntent.isIntended(gateway.id) {
            switch connectionStates[gateway.id] {
            case .connected, .connecting, .failed: break
            case .disconnected, .idle, nil: resumingGateways.insert(gateway.id)
            }
        }
        await restoreIntendedConnections()
        guard !Task.isCancelled, foregroundRecoveryAllowed,
              generation == lifecycleGeneration, !connectionsSuspended else { return }
        await restoreConversationSessions(onlyIntendedGateways: true)
        guard !Task.isCancelled, foregroundRecoveryAllowed,
              generation == lifecycleGeneration, !connectionsSuspended else { return }
        await refreshRoster()
        guard !Task.isCancelled, foregroundRecoveryAllowed,
              generation == lifecycleGeneration, !connectionsSuspended else { return }
        let currentRosterRoutes = Set(rosterSnapshot?.roster.allBots.map(\.route) ?? [])
        let cachedRoutes = Set(sessionsByRoute.keys)
        let retainedRoutes = Set(gateways.flatMap { sessionRoutes(on: $0.id) })
        let routes = currentRosterRoutes.union(cachedRoutes).union(retainedRoutes)
            .filter { route in
                gateways.contains(where: { $0.id == route.gatewayID })
                    && connectionIntent.isIntended(route.gatewayID)
            }
        for route in routes {
            guard !Task.isCancelled, foregroundRecoveryAllowed,
                  generation == lifecycleGeneration, !connectionsSuspended else { return }
            invalidateSessions(for: route)
        }
        await refreshSessions(routes: Array(routes), force: true)
        resumeInterval.end(variant: .live)
    }

    private func invalidateConnectionAttempt(for id: GatewayID) {
        connectionGenerations[id] = (connectionGenerations[id] ?? 0) &+ 1
    }

    /// Retire an obsolete transport attempt without disconnecting a newer
    /// attempt that reuses the same connectivity object.
    private func retireStaleConnection(
        _ connection: any GatewayConnectivityProviding,
        gatewayID: GatewayID,
        attemptGeneration: UInt64
    ) async {
        let sameTransportIsOwnedByNewerAttempt =
            activeConnectionAttemptGenerations[gatewayID, default: 0] > attemptGeneration
            && activeConnections[gatewayID].map {
                ObjectIdentifier($0 as AnyObject) == ObjectIdentifier(connection as AnyObject)
            } == true
        if !sameTransportIsOwnedByNewerAttempt {
            await connection.disconnect()
        }
    }

    public func isConnectionIntended(_ id: GatewayID) -> Bool {
        connectionIntent.isIntended(id)
    }

    /// App Lock is owned by the composition root; this narrow gate prevents a
    /// retained conversation view's foreground observer from reopening its
    /// transport before that root authenticates protected content.
    public func setForegroundRecoveryAllowed(_ allowed: Bool) {
        foregroundRecoveryAllowed = allowed
        // Phase B: the periodic inbox reconcile runs exactly while protected
        // content may be shown. Cold launch (after App Lock), resume, and
        // unlock all pass through here, so the reconcile is not resume-only.
        inbox.setForeground(allowed)
        guard !allowed else { return }
        // A lock transition invalidates pending foreground reconciliation
        // without canceling its connect task (which would clear user intent).
        // Generation checks make it stop at the next suspension boundary.
        lifecycleGeneration &+= 1
        foregroundResumeTask = nil
        let routes = Set(loadingRoutes)
            .union(sessionsByRoute.keys)
            .union(sessionsObservedAt.keys)
        for route in routes {
            invalidateSessions(for: route)
        }
    }

    #if DEBUG
    /// Test harness: runs the restore decision over an explicit session list
    /// (the lazily-built `conversationSessions` dictionary is unreachable
    /// without the full environment graph).
    public static func restoreConversationSessionsTestHarness(
        _ sessions: [any ConversationSessionProviding]
    ) async {
        for session in sessions {
            let status = session.status
            if status.isReachable { continue }
            if status == .authenticationRequired { continue }
            try? await session.connect()
        }
    }
    #endif

    /// Foreground heal for lazily-built conversation sessions: any session
    /// whose transport is no longer reachable reconnects. Sessions in
    /// `.authenticationRequired` are surfaced, NOT silently re-authenticated
    /// (M11 — the conversation screen owns the re-auth UX).
    public func restoreConversationSessions(onlyIntendedGateways: Bool = false) async {
        guard !Task.isCancelled, foregroundRecoveryAllowed, !connectionsSuspended else { return }
        let generation = conversationRestoreGeneration
        for (id, session) in conversationSessions {
            guard !Task.isCancelled, foregroundRecoveryAllowed, !connectionsSuspended,
                  generation == conversationRestoreGeneration,
                  gateways.contains(where: { $0.id == id }) else { return }
            if onlyIntendedGateways && !connectionIntent.isIntended(id) { continue }
            let status = session.status
            if status.isReachable { continue }
            if status == .authenticationRequired { continue }
            try? await session.connect()
            guard generation == conversationRestoreGeneration,
                  !Task.isCancelled,
                  foregroundRecoveryAllowed,
                  !connectionsSuspended,
                  gateways.contains(where: { $0.id == id }) else {
                await session.disconnect()
                continue
            }
        }
    }

    // MARK: Roster accessors (for the Bots / Sessions screens)

    /// Bots owned by a gateway from the latest roster snapshot (fail closed:
    /// empty while the gateway is unreachable or the snapshot is stale).
    public func bots(on id: GatewayID) -> [FleetBot] {
        rosterSnapshot?.bots(on: id) ?? []
    }

    /// The single bot for an exact route, or nil (fail closed).
    public func bot(for route: Route) -> FleetBot? {
        rosterSnapshot?.bot(for: route)
    }

    /// FOS-5 (SPEC §9 ghosts): the bot for an exact route from EITHER the
    /// live roster or the offline-ghost cache. A ghost (owning gateway
    /// failed its refresh) retains identity and opens the snapshot inspector
    /// + cached sessions — `nil` here is what made a ghost row dead-end at
    /// "Bot Unavailable". Never a name fallback: the exact Route is required.
    public func botIncludingGhost(for route: Route) -> FleetBot? {
        if let live = rosterSnapshot?.bot(for: route) { return live }
        return cachedBotsByGateway[route.gatewayID]?.first { $0.route == route }
    }

    /// Whether `route` currently resolves ONLY through the ghost cache (the
    /// owning gateway failed its latest refresh) — drives the snapshot
    /// inspector presentation in Bot Detail.
    public func isGhostRoute(_ route: Route) -> Bool {
        guard rosterSnapshot?.bot(for: route) == nil else { return false }
        return cachedBotsByGateway[route.gatewayID]?.contains { $0.route == route } == true
    }

    /// P0-7 multiplexer presence for one bot route, from the latest roster
    /// snapshot (fail closed: no snapshot yet → `.unknown`, which renders
    /// offline-gray — never a fabricated online).
    public func botPresence(for route: Route) -> BotPresence {
        rosterSnapshot?.botPresence(for: route) ?? .unknown
    }

    /// Returns a non-secret explanation when a Bot cannot currently
    /// participate in any supported hosted Group or phone-bridged Group.
    /// This is a capability explanation for the picker only; selected routes
    /// revalidated by `createRoom` immediately before creation.
    public func roomEligibilityMessage(for route: Route) async -> String? {
        switch botPresence(for: route) {
        case .unreachable: return "Gateway offline."
        case .unknown: return "Gateway availability is not confirmed."
        case .reachable: break
        }

        // A local conversation seam is sufficient for the device-local
        // bridge. Otherwise the selected route must either be a viable
        // hosted authority or be reachable through a verified RoomLink target
        // on another viable authority. The final selected set is checked
        // again before create.
        if conversationSession(for: route.gatewayID) != nil {
            return nil
        }
        if canCreateRooms(on: route.gatewayID) {
            return nil
        }

        for host in gateways where host.id != route.gatewayID {
            guard let home = roomLinkSeam(for: host.id) as? any CrossGatewayRoomCommanding,
                  let homeSnapshot = try? await home.roomLinkTarget(profile: "default"),
                  homeSnapshot.supportsHome,
                  let target = roomLinkSeam(for: route.gatewayID) as? any CrossGatewayRoomCommanding,
                  let targetSnapshot = try? await target.roomLinkTarget(profile: route.profileSlug.rawValue),
                  targetSnapshot.supportsTarget,
                  targetSnapshot.negotiation.profile == route.profileSlug.rawValue,
                  targetSnapshot.negotiation.installationID != homeSnapshot.negotiation.installationID else {
                continue
            }
            return nil
        }
        return "Cross-gateway RoomLink is not configured on a connected host."
    }

    /// The registered gateway for an ID, or nil.
    public func gateway(for id: GatewayID) -> FleetGateway? {
        gateways.first { $0.id == id }
    }

    /// Live Ops v1: resolve the source-qualified `Route` that owns a live
    /// operation's `sessionKey`, by matching it against the current fleet
    /// roster's known session identities (latest session id, or the
    /// canonical Bot Chat id/compression-tip). The Live Ops domain itself
    /// carries no profile — this is the same "never guess a route" contract
    /// as `continueDestination(for:)`: no match means Operation Detail's
    /// Open Chat is honestly unavailable, never a fabricated destination.
    public func route(forLiveOperationSessionKey sessionKey: String, gatewayID: GatewayID) -> Route? {
        guard let snapshot = rosterSnapshot else { return nil }
        for bot in snapshot.roster.allBots where bot.route.gatewayID == gatewayID {
            if bot.latestSession?.id == sessionKey { return bot.route }
            if let canonical = bot.canonicalSession,
               canonical.id == sessionKey || canonical.resolvedID == sessionKey {
                return bot.route
            }
        }
        return nil
    }

    // MARK: Registry passthroughs (U2 Gateway management reuses these)

    /// Adopt a phone enrolled through the owner setup flow. The enrollment
    /// service has already saved its device credential through the shared
    /// credential store, so this registers only non-secret metadata and never
    /// writes a second credential item.
    public func adoptOwnerEnrollment(
        metadata: OwnerConnectionMetadata,
        device: OwnerEnrolledDevice
    ) async throws {
        guard metadata.gatewayID == device.gatewayID else {
            throw OwnerEnrollmentError.malformedResponse
        }
        guard Set(metadata.scopes) == ["fleet:operator"],
              Set(device.scopes) == ["fleet:operator"],
              metadata.origin.scheme?.lowercased() == "https" else {
            throw OwnerEnrollmentError.malformedResponse
        }
        guard !gateways.contains(where: {
            $0.id == metadata.gatewayID || $0.endpoint == metadata.origin
        }) else {
            throw GatewayRegistryError.duplicate(metadata.gatewayID)
        }
        let registration = GatewayRegistration(
            id: metadata.gatewayID,
            displayName: device.displayName,
            endpoint: metadata.origin,
            authConfiguration: GatewayAuthConfiguration(
                strategy: .deviceCredential,
                credentialStored: true))
        let gateway = try await registry.addGateway(registration)
        RoomDraftStore.allowWrites(forGateway: gateway.id)
        conversationDrafts.allowWrites(gatewayID: gateway.id)
        await reloadGateways()
        await connect(to: gateway.id)
    }

    public func addGateway(_ registration: GatewayRegistration) async throws -> FleetGateway {
        let gateway = try await registry.addGateway(registration)
        RoomDraftStore.allowWrites(forGateway: gateway.id)
        conversationDrafts.allowWrites(gatewayID: gateway.id)
        await reloadGateways()
        return gateway
    }

    /// Register a gateway and optionally store its credential in one seam
    /// call (U2 add-gateway form). The credential is passed straight to the
    /// registry's Keychain-safe store — it is never held by the view layer
    /// or logged. `nil` credential → registration only.
    ///
    /// A secure (`https`) endpoint requires `tlsReview`: the fingerprint of the
    /// key the endpoint actually presented, confirmed by the user for THIS
    /// endpoint. The review is validated (same endpoint, not stale) BEFORE
    /// anything is registered, and the first-use approval stored from it is
    /// bound to that exact key, so a different key can never pin. The
    /// credential is saved only after trust is recorded.
    public func addGateway(
        _ registration: GatewayRegistration,
        credential: GatewayCredential?,
        tlsReview: TLSKeyReview? = nil
    ) async throws -> FleetGateway {
        let review = try Self.validatedReview(tlsReview, for: registration.endpoint, required: true)
        let gateway = try await registry.addGateway(registration)
        RoomDraftStore.allowWrites(forGateway: gateway.id)
        conversationDrafts.allowWrites(gatewayID: gateway.id)
        if let review {
            do {
                try await tlsApprovalStore?.approveFirstUse(for: gateway.id, boundTo: review.fingerprint)
            } catch {
                // Trust could not be recorded: do not leave a half-configured
                // secure gateway behind.
                try? await registry.removeGateway(gateway.id)
                throw error
            }
        }
        if let credential {
            try await registry.saveCredential(credential, for: gateway.id)
        }
        await reloadGateways()
        return gateway
    }

    private static func sameEndpoint(_ a: URL?, _ b: URL?) -> Bool {
        func key(_ url: URL?) -> String? {
            guard let url, let origin = try? GatewayEndpoint.normalizedOrigin(from: url) else { return nil }
            var text = origin.absoluteString.lowercased()
            if text.hasSuffix("/") { text.removeLast() }
            return text
        }
        return key(a) != nil && key(a) == key(b)
    }

    /// The review to apply for `endpoint`: nil for a non-secure endpoint (no
    /// TLS key to review). For `https` a missing, stale or mismatched review
    /// throws; `required` makes a missing review an error.
    private static func validatedReview(
        _ review: TLSKeyReview?, for endpoint: URL?, required: Bool
    ) throws -> TLSKeyReview? {
        guard let endpoint, endpoint.scheme?.lowercased() == "https" else { return nil }
        guard let review else {
            if required { throw TLSKeyReviewError.required }
            return nil
        }
        try review.validate(for: endpoint)
        return review
    }

    /// Show the user the key a secure endpoint ACTUALLY presents. Nothing but a
    /// TLS handshake is performed — no request, no credentials. The returned
    /// review is bound to this endpoint and key and expires.
    public func reviewTLSKey(for endpoint: URL) async throws -> TLSKeyReview {
        let origin = try GatewayEndpoint.normalizedOrigin(from: endpoint)
        guard origin.scheme?.lowercased() == "https", let tlsKeyProbe else {
            throw TLSKeyReviewError.probeFailed
        }
        let fingerprint = try await tlsKeyProbe.presentedKey(for: origin)
        return TLSKeyReview(endpoint: origin, fingerprint: fingerprint)
    }

    /// Apply a partial edit to a gateway's display name / endpoint / auth
    /// config. Throws `.notFound` / `.invalidEndpoint` from the registry seam.
    ///
    /// Trust belongs to an endpoint. When the endpoint changes, the stored pin
    /// and any first-use approval are cleared, and a secure new endpoint needs
    /// a fresh `tlsReview` (validated BEFORE the edit is applied). On an
    /// unchanged secure endpoint a review is optional: it is how a gateway
    /// whose trust was cleared is re-paired.
    public func updateGateway(
        _ id: GatewayID,
        edits: GatewayEdit,
        tlsReview: TLSKeyReview? = nil
    ) async throws -> FleetGateway {
        let previous = gateways.first(where: { $0.id == id })
        let endpointChanged: Bool = {
            guard let new = edits.endpoint else { return false }
            return !Self.sameEndpoint(previous?.endpoint, new)
        }()
        let review = try Self.validatedReview(
            tlsReview, for: edits.endpoint ?? previous?.endpoint, required: endpointChanged)
        if endpointChanged {
            // A pin or approval for the OLD endpoint must never carry over.
            // Clear trust BEFORE persisting the new endpoint: if Keychain
            // cleanup fails, the old endpoint stays registered and its old
            // trust cannot silently authorize the replacement endpoint.
            try await tlsPinStore?.deletePin(for: id)
            try await tlsApprovalStore?.resetFirstUseApproval(for: id)
        }
        let gateway = try await registry.updateGateway(id, edits: edits)
        if let review {
            try await tlsApprovalStore?.approveFirstUse(for: id, boundTo: review.fingerprint)
        }
        if previous?.endpoint != gateway.endpoint
            || previous?.authConfiguration != gateway.authConfiguration {
            // A deliberate endpoint/auth change is a fresh start: the old
            // endpoint's backoff must not penalize the new one.
            resetReconnectBackoff(for: id)
            await gatewaySessionInvalidator?(id)
        }
        await reloadGateways()
        return gateway
    }

    public func removeGateway(_ id: GatewayID) async throws {
        gatewayRemovalInProgress.insert(id)
        defer { gatewayRemovalInProgress.remove(id) }
        do {
            try await registry.removeGateway(id)
        } catch {
            // Registry removal may fail after a durable-store error. Keep the
            // existing transport and user intent authoritative, and ensure a
            // watcher remains to resume policy-gated recovery once the
            // transient removal fence is lifted.
            if connectionIntent.isIntended(id), !connectionsSuspended {
                startConnectionWatchIfNeeded(for: id)
            }
            throw error
        }
        invalidateConnectionAttempt(for: id)
        cancelConnectionRecovery(for: id)
        connectionIntent.clear(id)
        localCredentialFailures.remove(id)
        terminal?.hostSettings.remove(for: id)
        let removedRoutes = sessionRoutes(on: id)
        for route in removedRoutes {
            invalidateSessions(for: route)
        }
        await gatewaySessionInvalidator?(id)
        // P1-8: retire session resources with the gateway — tear down the
        // live connection (not just drop the reference), release the
        // conversation session, and clear observable lifecycle state.
        if let connection = activeConnections[id] { await connection.disconnect() }
        if let conversation = conversationSessions[id] { await conversation.disconnect() }
        if let watcher = kanbanWatchers.removeValue(forKey: id) { await watcher.stop() }
        sessionSearches.removeValue(forKey: id)
        if let seam = managementSeams[id] {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        if let seam = learningSeams[id] {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        if let seam = projectsSeams[id] {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        if let seam = botModeChatSeams[id] {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        if let seam = roomSources[id] {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        if let seam = roomCommands[id] {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        if let seam = roomDriverStatuses[id] {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        if let seam = roomLinks[id] {
            await (seam as? any GatewaySessionDisconnecting)?.disconnect()
        }
        activeConnections[id] = nil
        conversationSessions[id] = nil
        managementSeams[id] = nil
        learningSeams[id] = nil
        projectsSeams[id] = nil
        botModeChatSeams[id] = nil
        roomSources[id] = nil
        roomCommands[id] = nil
        roomDriverStatuses[id] = nil
        roomLinks[id] = nil
        roomsByGateway[id] = nil
        let liveRoomKeys = Set(allRooms.map(\.canonicalIdentity))
        roomSyncWarnings = roomSyncWarnings.filter { liveRoomKeys.contains($0.key) }
        canCreateRoomsByGateway[id] = nil
        connectionStates[id] = nil
        resumingGateways.remove(id)
        testResults[id] = nil
        testResultObservedAt[id] = nil
        // FOS-4 (SPEC §8 removal): a removed source's saved recent-open
        // entries must not resolve to another gateway — prune the Continue
        // index and the observed room attention for this gateway.
        continueIndex.prune(gatewayID: id)
        conversationDrafts.prune(gatewayID: id)
        // Card D: the removed gateway's observed artifacts and any retrieved
        // bytes must not outlive it (a saved row must never resolve to
        // another gateway).
        artifactLibrary.prune(gatewayID: id)
        artifactRetrievers[id] = nil
        artifactImages.clear(gatewayID: id)
        // ADR-0012 decision 2: the removed gateway's cached bot list and
        // session summaries are orphans the moment it leaves the registry —
        // no read path may serve them again (7-day TTL is not a bound on
        // "removed": the store is pruned on removal, per the FOS-4 precedent).
        try? await launchCache.removeLaunchCache(for: id)
        // P0.3b: the persisted transcript/watermark/epoch/health/Learning/
        // Projects rows, room drafts and bridged rooms of the removed gateway.
        await purgeLocalData(forRemovedGateway: id)
        observedRoomAttention[id] = nil
        summarySourceStates[id] = nil
        // H2: drop the gateway's accumulated + persisted health stats.
        await health.forget(gatewayID: id)
        healthStats = await health.snapshot()
        await reloadGateways()
    }

    /// Retain a retryable cleanup operation when a late enrollment could not
    /// be rolled back. The notice is observable so it remains visible after
    /// the onboarding sheet disappears or the app returns to the foreground.
    public func recordOwnerEnrollmentRecovery(
        message: String,
        retry: @escaping @MainActor () async throws -> Void
    ) {
        ownerEnrollmentRecoveryMessage = message
        ownerEnrollmentRecoveryAction = retry
    }

    public func beginOwnerEnrollmentTransaction() -> UUID? {
        guard ownerEnrollmentTransactionID == nil else { return nil }
        let transactionID = UUID()
        ownerEnrollmentTransactionID = transactionID
        return transactionID
    }

    public func endOwnerEnrollmentTransaction(_ transactionID: UUID) {
        guard ownerEnrollmentTransactionID == transactionID else { return }
        ownerEnrollmentTransactionID = nil
    }

    public func retryOwnerEnrollmentRecovery() async {
        guard let retry = ownerEnrollmentRecoveryAction else { return }
        do {
            try await retry()
            ownerEnrollmentRecoveryAction = nil
            ownerEnrollmentRecoveryMessage = nil
        } catch {
            let currentMessage = ownerEnrollmentRecoveryMessage ?? "Phone cleanup is still pending."
            ownerEnrollmentRecoveryMessage = "\(currentMessage) Try again when the server is reachable."
        }
    }

    /// P0.3b: delete the device-local data a removed gateway leaves behind that
    /// the registry does not own — cached transcripts and per-gateway SwiftData
    /// rows, per-room composer drafts, and phone-bridged rooms with a member on
    /// that gateway. Best-effort by design: a failure is recorded (redacted,
    /// no error payload) in diagnostics and never blocks or reverses the
    /// removal that already happened in the registry.
    private func purgeLocalData(forRemovedGateway id: GatewayID) async {
        let name = gateways.first { $0.id == id }?.displayName ?? "Removed gateway"
        do {
            try await cache.purgeGateway(id)
        } catch {
            diagnosticsRecorder.record(
                category: "Gateway removal",
                detail: "\(name): cached data purge failed (\(Self.purgeFailureSummary(error)))")
        }
        cachedWatermarkCount = (try? await cache.loadWatermarks())?.count ?? 0

        RoomDraftStore.clearAll(
            forGateway: id, otherGatewayIDs: gateways.map(\.id).filter { $0 != id })

        // Bridged rooms live in a device-local store under their own scope, not
        // on any gateway, but a room with a member on this gateway carries that
        // member's replies and can no longer be sent to.
        do {
            let removedRoomKeys = try await bridgedStore.removeRooms(involvingGateway: id)
            for key in removedRoomKeys {
                let roomID = FleetRoomID(provenance: .hosted, gatewayID: BridgedRooms.gatewayScope, key: key)
                RoomDraftStore.purge(for: roomID)
                continueIndex.remove(id: FleetContinueIndexStore.roomID(roomID))
            }
            if !removedRoomKeys.isEmpty { await loadBridgedRooms() }
        } catch {
            diagnosticsRecorder.record(
                category: "Gateway removal",
                detail: "\(name): bridged room cleanup failed (\(Self.purgeFailureSummary(error)))")
        }
    }

    /// Error payloads can contain paths or sensitive values; retain only a type.
    private static func purgeFailureSummary(_ error: Error) -> String {
        return String(describing: type(of: error))
    }

    // MARK: FOS-4 — Continue open recording (SPEC §7/§17)

    /// Record an open of a conversation whose destination actually resolved
    /// (called by ConversationView once the session is live). Never records
    /// a failed link; identity is source-qualified (Route + sessionID).
    public func recordConversationOpen(route: Route, sessionID: String?, canonical: Bool, title: String, subtitle: String) {
        guard let sessionID, !sessionID.isEmpty else { return }
        // DEV14: record the conversation's REAL title + bot/gateway names so
        // Home can tell two conversations with the same bot apart. `title` /
        // `subtitle` passed by the caller are the legacy (slug) labels and are
        // only the fallback for pre-DEV14 readers.
        let gatewayName = gateway(for: route.gatewayID)?.displayName ?? route.gatewayID.rawValue
        let botName = botIncludingGhost(for: route).map { BotRosterPresentation.displayTitle(for: $0) }
            ?? route.profileSlug.rawValue
        let session = sessionsByRoute[route]?.first { $0.id == sessionID }
        let labels = FleetDashboardFormatting.continueLabels(
            session: session, storedSessionTitle: nil, botName: botName, gatewayName: gatewayName)
        continueIndex.recordConversationOpen(
            route: route, sessionID: sessionID, canonical: canonical,
            title: labels.title, subtitle: labels.subtitle,
            sessionTitle: labels.hasRealTitle ? labels.title : nil,
            botName: botName, gatewayName: gatewayName)
        // Opening can mint a new session; stale only the owning route.
        sessionsObservedAt[route] = nil
    }

    /// Record an open of an exact room (called by RoomChatView).
    public func recordRoomOpen(room: FleetRoom, title: String, subtitle: String) {
        continueIndex.recordRoomOpen(room: room.id, title: title, subtitle: subtitle)
    }

    // MARK: Conversation organization — local pins (drawer Pinned section)

    /// Pin an individual conversation by its exact route and session id.
    /// Presentation metadata is updated on an existing pin without changing
    /// its original order.
    public func pinConversation(
        route: Route,
        sessionID: String,
        title: String,
        preview: String = ""
    ) async {
        await pinConversation(
            identity: .individual(route: route, sessionID: sessionID),
            title: title,
            preview: preview,
            authoritativeGatewayID: route.gatewayID,
            avatarKey: route.profileSlug.rawValue
        )
    }

    /// Pin a fleet-wide group using its verified canonical identity. The
    /// display name is metadata only; duplicate advertisements with the same
    /// canonical id collapse into one local pin.
    public func pinGroupConversation(
        canonicalID: String,
        title: String,
        preview: String = "",
        authoritativeGatewayID: GatewayID? = nil,
        avatarKey: String? = nil
    ) async {
        await pinConversation(
            identity: .group(canonicalID: canonicalID),
            title: title,
            preview: preview,
            authoritativeGatewayID: authoritativeGatewayID,
            avatarKey: avatarKey
        )
    }

    public func pinConversation(
        identity: FleetConversationIdentity,
        title: String,
        preview: String = "",
        authoritativeGatewayID: GatewayID? = nil,
        avatarKey: String? = nil
    ) async {
        let existing = pinnedConversations.first { $0.identity == identity }
        let pin = FleetConversationPin(
            identity: identity,
            title: title.isEmpty ? "Untitled conversation" : title,
            preview: preview,
            authoritativeGatewayID: authoritativeGatewayID,
            avatarKey: avatarKey,
            pinnedAt: existing?.pinnedAt ?? Date()
        )
        var updated = pinnedConversations.filter { $0.identity != identity }
        updated.append(pin)
        updated.sort { $0.pinnedAt > $1.pinnedAt }
        await persistPins(updated)
    }

    public func unpinConversation(_ identity: FleetConversationIdentity) async {
        let updated = pinnedConversations.filter { $0.identity != identity }
        await persistPins(updated)
    }

    public func isPinned(_ identity: FleetConversationIdentity) -> Bool {
        pinnedConversations.contains { $0.identity == identity }
    }

    /// Keep local pins when a gateway is removed. Rows become unavailable and
    /// cannot be opened until the exact route/authoritative host is present
    /// again. This policy preserves user intent and prevents unsafe rerouting.
    private func persistPins(_ pins: [FleetConversationPin]) async {
        let previous = pinnedConversations
        pinnedConversations = pins
        do {
            try await conversationPinStore.savePins(pins)
        } catch {
            pinnedConversations = previous
        }
    }

    // MARK: Auth config entry (M7 credential flow — Keychain-safe)

    /// Store a credential for a gateway (Keychain via the registry seam; the
    /// secret never transits the UI model or logs). Marks auth configured.
    public func saveCredential(_ credential: GatewayCredential, for id: GatewayID) async throws {
        try await registry.saveCredential(credential, for: id)
        await gatewaySessionInvalidator?(id)
        await reloadGateways()
    }

    /// Run native browser sign-in and persist its non-secret configured flag.
    public func signInWithNativeOAuth(for id: GatewayID) async throws {
        guard let gateway = gateway(for: id) else { throw GatewayRegistryError.notFound(id) }
        guard let nativeOAuthSignIn else {
            throw NativeOAuthError.internalError("Native sign-in is unavailable")
        }
        try await nativeOAuthSignIn(gateway)
        _ = try await updateGateway(
            id,
            edits: GatewayEdit(authConfiguration: GatewayAuthConfiguration(
                strategy: .oauthNative, credentialStored: true)))
    }

    /// Clear the stored credential for a gateway (no-op when absent).
    public func clearCredential(for id: GatewayID) async throws {
        if gateway(for: id)?.authConfiguration.strategy == .oauthNative {
            guard let nativeOAuthSignOut else {
                throw NativeOAuthError.internalError("Native sign-out is unavailable")
            }
            try await nativeOAuthSignOut(id)
        }
        try await registry.clearCredential(for: id)
        await gatewaySessionInvalidator?(id)
        await reloadGateways()
    }

    /// Whether a credential is currently stored for a gateway (Keychain).
    public func hasCredential(for id: GatewayID) async -> Bool {
        await registry.hasCredential(for: id)
    }

    // MARK: TLS trust lifecycle (T3)

    /// Record the user's confirmation of a reviewed key for an existing
    /// gateway (re-pair after trust was cleared). The review must be for the
    /// gateway's CURRENT endpoint and not stale; the approval is bound to that
    /// exact key, so the transport pins only that key.
    public func approveTLSFirstUse(for id: GatewayID, review: TLSKeyReview) async throws {
        guard let gateway = gateways.first(where: { $0.id == id }) else {
            throw GatewayRegistryError.notFound(id)
        }
        guard let endpoint = gateway.endpoint else { throw TLSKeyReviewError.endpointChanged }
        try review.validate(for: endpoint)
        try await tlsApprovalStore?.approveFirstUse(for: id, boundTo: review.fingerprint)
    }

    /// Clear both the stored SPKI and the first-use decision. The next secure
    /// connection is blocked until the user reviews the gateway again and
    /// explicitly confirms the new certificate (re-pair/rotation flow).
    public func resetTLSTrust(for id: GatewayID) async throws {
        guard gateways.contains(where: { $0.id == id }) else {
            throw GatewayRegistryError.notFound(id)
        }
        try await tlsPinStore?.deletePin(for: id)
        try await tlsApprovalStore?.resetFirstUseApproval(for: id)
    }

    /// Public-key fingerprint currently pinned for a gateway, for the
    /// non-secret trust-status display. The full value is intentionally not
    /// logged; the UI may show the stable abbreviated description.
    public func tlsPin(for id: GatewayID) async -> SPKIFingerprint? {
        try? await tlsPinStore?.loadPin(for: id)
    }

    // MARK: Test connection (§13 reachable/unreachable probe, observable)

    /// Probe a gateway's reachability and capability surface. Observable:
    /// `testingGatewayIDs` while in flight, then `testResults[id]` set to the
    /// classified §13 result. A classified failure (offline / authRequired /
    /// unsupported / degraded) is stored, never thrown to the UI — only an
    /// absent gateway throws (from the registry seam).
    public func testConnection(to id: GatewayID) async throws {
        guard gateways.contains(where: { $0.id == id }) else {
            throw GatewayRegistryError.notFound(id)
        }
        testingGatewayIDs.insert(id)
        defer { testingGatewayIDs.remove(id) }
        let result = try await registry.testConnection(to: id)
        testResults[id] = result
        testResultObservedAt[id] = Date()
        // Reflect the probe into the observable connection lifecycle so the
        // row shows the §13 state without a separate connect attempt.
        let state = GatewayConnectionState(status: result.status)
        connectionStates[id] = state
        // P0-A: a probe that classified the gateway as failed is a recorded
        // fault (the app's own evidence trail).
        if case .failed(let status) = state,
           let gateway = gateways.first(where: { $0.id == id }) {
            recordFault(
                category: "Gateway connection", gateway: gateway,
                status: status, detail: nil)
        }
        // FB2 (TestFlight Build 90 #2): a manual "Test Connection" (the
        // tester's "check status") that finds the gateway reachable again
        // must re-arm the roster the same way an explicit connect repair
        // does — otherwise the probe fixes only this connection chip while
        // Bot Detail keeps showing the last-known failed/ghost presence
        // until an unrelated due-check happens to land.
        if state == .connected {
            scheduleRosterSyncIfStaleAfterRepair(for: id)
        }
    }

    // MARK: Session list (Bot detail — read-only `session.list` seam)

    /// Load a bot's sessions via the read-only `session.list` seam, cached in
    /// the observable `sessionsByRoute`. Fail-closed: a classified read error
    /// is recorded (non-secret) so the UI renders an error state, never a
    /// crash.
    public func loadSessions(for route: Route) async {
        let generation = sessionReadGenerations[route, default: 0]
        guard loadingSessionGenerations[route] != generation else { return }
        loadingSessionGenerations[route] = generation
        loadingRoutes.insert(route)
        defer {
            if loadingSessionGenerations[route] == generation {
                loadingSessionGenerations[route] = nil
                loadingRoutes.remove(route)
            }
        }
        do {
            let sessions = try await sessionList.fetchSessions(for: route, limit: 200)
            guard !Task.isCancelled,
                  sessionReadGenerations[route, default: 0] == generation else { return }
            sessionsByRoute[route] = sessions
            // Dogfood D3/W4: the FIRST observation of a route establishes the
            // device-local baseline — live reads included, not just the launch
            // cache (a fresh install, or any run whose cache is empty/expired,
            // never hydrates; without this every historical session would
            // resolve unread and the badge would light for all of them).
            baselineUnreadStateIfNeeded(route: route, sessions: sessions)
            recomputeUnreadAggregate()
            sessionReadErrors[route] = nil
            sessionsObservedAt[route] = Date()
            // ADR-0012 (W4): write-through the successful read.
            try? await launchCache.saveSessionListCache(
                CachedSessionList(route: route, sessions: sessions))
        } catch let error as RosterError {
            guard !Task.isCancelled,
                  sessionReadGenerations[route, default: 0] == generation else { return }
            sessionReadErrors[route] = Redaction.userFacingErrorDescription(error)
        } catch {
            guard !Task.isCancelled,
                  sessionReadGenerations[route, default: 0] == generation else { return }
            sessionReadErrors[route] = Redaction.userFacingErrorDescription(error)
        }
    }

    // MARK: Dogfood r4 — unread watermarks

    /// First observation of a route establishes the device-local read baseline
    /// for the sessions currently returned by that route. Later session IDs on
    /// an already-baselined route remain unread until the user opens them.
    ///
    /// Two callers, one contract: launch-cache hydration (W5 — dots on first
    /// paint) and the first LIVE session read (`loadSessions`). A route that
    /// was never hydrated baselines on its first live observation.
    private func baselineUnreadStateIfNeeded(route: Route, sessions: [SessionSummary]) {
        #if DEBUG
        // The unread UI suite deliberately starts with an unread fixture so it
        // can exercise both indicators and the clear-on-open path. Production
        // and ordinary tests always use the first-observation baseline.
        if ProcessInfo.processInfo.environment["HERMES_FLEET_UNREAD_FIXTURE"] == "1" {
            return
        }
        #endif
        guard !FleetUnreadStore.isRouteBaselined(route) else { return }
        FleetUnreadStore.baseline(route: route, sessions: sessions)
        readWatermarks = FleetUnreadStore.watermarks()
    }

    /// Decision 1: opening a conversation marks it read. `lastActive` is
    /// the gateway's CURRENT stamp for the session (server clock — device
    /// skew can neither fabricate nor mask unread state).
    public func markConversationRead(route: Route, sessionID: String, lastActive: Double) {
        guard lastActive > 0 else { return }
        FleetUnreadStore.markRead(route: route, sessionID: sessionID, lastActive: lastActive)
        readWatermarks["\(route.id)/\(sessionID)"] = lastActive
        recomputeUnreadAggregate()
    }

    public func isConversationUnread(route: Route, session: SessionSummary) -> Bool {
        guard session.lastActive > 0 else { return false }
        let mark = readWatermarks["\(route.id)/\(session.id)"] ?? 0
        return session.lastActive > mark
    }

    private func recomputeUnreadAggregate() {
        anyUnreadSessions = sessionsByRoute.contains { route, sessions in
            sessions.contains { isConversationUnread(route: route, session: $0) }
        }
    }

    /// UI-test hygiene (HERMES_FLEET_NAV_RESET): clears BOTH the persisted
    /// store and the observable mirror (the in-memory dict outlives the
    /// store reset — a stale dict suppresses dots in later suites).
    public func resetUnreadStateForUITests() {
        FleetUnreadStore.resetForUITests()
        readWatermarks = [:]
        recomputeUnreadAggregate()
    }

    // MARK: Chats session freshness

    /// When this route's sessions were last successfully observed.
    public func sessionsLastObserved(_ route: Route) -> Date? {
        sessionsObservedAt[route]
    }

    /// Missing or never-successfully-read routes are stale. A failed read
    /// retains the old timestamp (or nil), so stale data cannot be laundered
    /// as fresh.
    public func needsSessionRefresh(_ route: Route, now: Date = Date()) -> Bool {
        guard sessionsByRoute[route] != nil else { return true }
        guard let observed = sessionsObservedAt[route] else { return true }
        return now.timeIntervalSince(observed) >= Self.sessionFreshnessTTL
    }

    /// Narrowly invalidate one route's cached observation.
    public func invalidateSessions(for route: Route) {
        sessionReadGenerations[route, default: 0] += 1
        sessionsObservedAt[route] = nil
        loadingSessionGenerations[route] = nil
        loadingRoutes.remove(route)
    }

    /// Narrowly invalidate observations owned by one gateway.
    public func invalidateSessions(on gatewayID: GatewayID) {
        let routes = sessionRoutes(on: gatewayID)
        for route in routes {
            invalidateSessions(for: route)
        }
    }

    /// All session routes with any retained cache, freshness, or generation
    /// state. A successful first read may have freshness state without a
    /// generation entry, so gateway-scoped invalidation must include all
    /// three stores.
    private func sessionRoutes(on gatewayID: GatewayID) -> Set<Route> {
        Set(sessionReadGenerations.keys)
            .union(sessionsObservedAt.keys)
            .union(sessionsByRoute.keys)
            .union(loadingRoutes)
            .filter { $0.gatewayID == gatewayID }
    }

    /// Refresh missing/stale routes with an explicit bounded concurrency
    /// window. `force` is reserved for explicit pull-to-refresh behavior.
    public func refreshSessions(
        routes: [Route],
        force: Bool = false,
        concurrencyLimit: Int = 4,
        now: Date = Date()
    ) async {
        var byGateway: [GatewayID: [Route]] = [:]
        var gatewayOrder: [GatewayID] = []
        for route in routes where force || needsSessionRefresh(route, now: now) {
            if byGateway[route.gatewayID] == nil { gatewayOrder.append(route.gatewayID) }
            byGateway[route.gatewayID, default: []].append(route)
        }

        var ordered: [Route] = []
        var remaining = !gatewayOrder.isEmpty
        while remaining {
            remaining = false
            for gateway in gatewayOrder {
                guard var list = byGateway[gateway], !list.isEmpty else { continue }
                ordered.append(list.removeFirst())
                byGateway[gateway] = list
                remaining = true
            }
        }
        guard !ordered.isEmpty else { return }

        let bound = max(1, concurrencyLimit)
        await withTaskGroup(of: Void.self) { group in
            var iterator = ordered.makeIterator()
            var inFlight = 0
            func addNext() {
                while inFlight < bound, let route = iterator.next() {
                    inFlight += 1
                    group.addTask { await self.loadSessions(for: route) }
                }
            }
            addNext()
            for await _ in group {
                inFlight -= 1
                addNext()
            }
        }
    }

    /// Sessions for a route, or `nil` when never fetched.
    public func sessions(for route: Route) -> [SessionSummary]? {
        sessionsByRoute[route]
    }

    // MARK: U3 — conversation sessions (per-gateway, lazily built)

    /// The conversation session for a gateway, building it on first use via
    /// the injected `FleetConversationFactory` (one per gateway; survives view
    /// teardowns so a reconnect mid-conversation stays on the same transport).
    /// Returns `nil` when the factory is not wired or the gateway is absent
    /// (fail closed).
    public func conversationSession(for gatewayID: GatewayID) -> (any ConversationSessionProviding)? {
        if let existing = conversationSessions[gatewayID] { return existing }
        guard let factory = conversationFactory,
              let gateway = gateways.first(where: { $0.id == gatewayID }) else { return nil }
        let session = factory(gateway, nil)
        conversationSessions[gatewayID] = session
        return session
    }

    /// Build the U3 Conversation view model for a route (nil when the gateway
    /// has no conversation session wired — the screen renders an unavailable
    /// state, fail closed). R10-T4: the shared voice engine rides along
    /// (fail-closed default inside the VM when nil).
    public func makeConversationViewModel(
        route: Route, sessionID: String?, newChatTitle: String? = nil
    ) -> ConversationViewModel? {
        guard let session = conversationSession(for: route.gatewayID) else { return nil }
        let model = ConversationViewModel(
            session: session,
            cache: cache,
            route: route,
            sessionID: sessionID,
            newChatTitle: newChatTitle,
            biometrics: biometrics,
            voice: voiceEngineFactory?(),
            voiceNotes: voiceNoteRecorderFactory?(),
            prepareForegroundRecovery: { [weak self] in
                guard let self,
                      self.foregroundRecoveryAllowed,
                      self.connectionIntent.isIntended(route.gatewayID) else { return false }
                await self.resumeAfterForeground()
        return !self.connectionsSuspended
                    && self.foregroundRecoveryAllowed
                    && self.connectionIntent.isIntended(route.gatewayID)
                    && self.gateways.contains(where: { $0.id == route.gatewayID })
            },
            inbox: inbox
        )
        model.diagnostics = diagnosticsRecorder
        model.prepareBotDraft = { [weak self] text, openedID in
            guard let self else { return BotConversationDraft(text: text) }
            let canonical = self.isCanonicalBotChat(route: route, sessionID: openedID)
                || sessionID.map { self.isCanonicalBotChat(route: route, sessionID: $0) } == true
            let protected = BotConversationDraft.protectingCanonical(text, isCanonical: canonical)
            if protected.notice != nil { return protected }
            return BotConversationMentions.prepare(text: text, roster: self.mentionCandidates(), current: route,
                gatewayLabel: { self.gateway(for: $0)?.displayName ?? $0.rawValue })
        }
        // Card D: observed generated-image artifacts land in the device-local
        // library (upsert by gateway+path — replayed frames never duplicate).
        model.onArtifactObserved = { [weak self] reference, sourceTitle, sourceProfile in
            self?.recordObservedArtifact(
                reference,
                sourceTitle: sourceTitle,
                sourceSubtitle: sourceProfile)
        }
        return model
    }

    // MARK: Kanban board (t_3b321b7b)

    /// Build a kanban board watcher for a gateway. Nil when no factory is
    /// wired (the screen renders its unavailable state, fail closed).
    public func makeKanbanWatcher(for gateway: FleetGateway) -> (any KanbanBoardWatching)? {
        if let existing = kanbanWatchers[gateway.id] { return existing }
        guard let watcher = kanbanWatcherFactory?(gateway) else { return nil }
        kanbanWatchers[gateway.id] = watcher
        return watcher
    }

    /// Build 41: the mutation-capable board operator for a gateway. Nil
    /// when the watcher does not conform to `KanbanBoardOperating` (the
    /// board renders read-only, fail closed).
    public func makeKanbanOperator(for gateway: FleetGateway) -> (any KanbanBoardOperating)? {
        makeKanbanWatcher(for: gateway) as? any KanbanBoardOperating
    }

    // MARK: Management panes (R9-T5/T6 — cron + skills)

    /// Build the management seam for a gateway. Nil when no factory is
    /// wired (the panes render their unavailable state, fail closed).
    public func makeManagementSeam(for gatewayID: GatewayID) -> (any GatewayManagementProviding)? {
        if let existing = managementSeams[gatewayID] { return existing }
        guard let factory = managementSeamFactory,
              let gateway = gateways.first(where: { $0.id == gatewayID }) else { return nil }
        let seam = factory(gateway)
        managementSeams[gatewayID] = seam
        return seam
    }

    // MARK: Cron destination (Card B — dashboard REST surface)

    /// Build the dashboard cron seam for a gateway. Nil when no factory is
    /// wired (the Cron destination renders its unavailable state, fail
    /// closed).
    public func makeCronDashboard(for gatewayID: GatewayID) -> (any CronDashboardProviding)? {
        if let existing = cronDashboards[gatewayID] { return existing }
        guard let factory = cronDashboardFactory,
              let gateway = gateways.first(where: { $0.id == gatewayID }) else { return nil }
        let seam = factory(gateway)
        cronDashboards[gatewayID] = seam
        return seam
    }

    // MARK: Conversation search across gateways

    /// True when this build can search conversations on the gateways.
    public var canSearchGateways: Bool { sessionSearchFactory != nil }

    /// The conversation search for a gateway, or nil when none is wired or
    /// the gateway has no REST endpoint.
    public func makeSessionSearch(for gatewayID: GatewayID) -> (any SessionSearching)? {
        if let existing = sessionSearches[gatewayID] { return existing }
        guard let factory = sessionSearchFactory,
              let gateway = gateways.first(where: { $0.id == gatewayID }),
              let search = factory(gateway) else { return nil }
        sessionSearches[gatewayID] = search
        return search
    }

    /// Every gateway's search, in roster order. Gateways with no search are
    /// still counted in `total`, so the screen can say how many answered.
    public func sessionSearchTargets() -> (targets: [(GatewayID, any SessionSearching)], total: Int) {
        let ids = gateways.map(\.id)
        let targets = ids.compactMap { id in makeSessionSearch(for: id).map { (id, $0) } }
        return (targets, ids.count)
    }

    // MARK: True Bots Mode — canonical Bot Chat

    /// Build the Bot Mode chat seam for a gateway. Nil when no factory is
    /// wired (the tap falls back to the sessions list, fail closed).
    public func makeBotModeChat(for gatewayID: GatewayID) -> (any BotModeChatProviding)? {
        if let existing = botModeChatSeams[gatewayID] { return existing }
        guard let factory = botModeChatFactory,
              let gateway = gateways.first(where: { $0.id == gatewayID }) else { return nil }
        let seam = factory(gateway)
        botModeChatSeams[gatewayID] = seam
        return seam
    }

    // MARK: Read-only Main chat state (Apple Watch bridge)

    /// What the phone knows about a bot's Main ("Bot Chat") chat, from sources it
    /// actually observed. Read-only: nothing here creates, opens or resumes a chat.
    public enum MainChatState: Equatable, Sendable {
        /// Roster `canonical_session`, a verified registry row, or a chat this
        /// phone opened as the canonical chat. Carries every known id.
        case established(ids: [String])
        /// A successful registry lookup found no row AND the roster reports none.
        /// The only state that means "not set up".
        case notSetUp
        /// Not looked up yet, or the lookup could not be completed. NOT absence.
        case unknown(diagnostic: String?)
    }

    private struct CanonicalLookupRecord {
        var state: MainChatState
        var observedAt: Date
    }
    @ObservationIgnored private var canonicalLookupRecords: [Route: CanonicalLookupRecord] = [:]

    /// Main chat state for a bot from the roster, an earlier registry lookup and
    /// canonical opens — never from recency and never by inventing an id.
    public func mainChatState(for bot: FleetBot) -> MainChatState {
        var ids: [String] = []
        if let canonical = bot.canonicalSession {
            ids += [canonical.id, canonical.resolvedID].compactMap { $0 }
        }
        if let opened = canonicalOpenIDs[bot.route] { ids.append(opened) }
        if case .established(let found)? = canonicalLookupRecords[bot.route]?.state { ids += found }
        var seen = Set<String>()
        ids = ids.filter { !$0.isEmpty && seen.insert($0).inserted }
        if !ids.isEmpty { return .established(ids: ids) }
        return canonicalLookupRecords[bot.route]?.state ?? .unknown(diagnostic: nil)
    }

    /// Looks up (read-only `session.list` title-exact) the Main chat of bots the
    /// roster reports none for, so a chat that exists in the registry resolves the
    /// same way the iPhone's own Bot Chat does. Fail closed: a lookup error is
    /// `.unknown`, an empty success with no roster id is `.notSetUp`. NEVER creates.
    public func refreshMainChatLookups(for bots: [FleetBot], maxAge: TimeInterval = 120, now: Date = Date()) async {
        for bot in bots where bot.canonicalSession == nil {
            if let record = canonicalLookupRecords[bot.route], now.timeIntervalSince(record.observedAt) < maxAge,
               case .established = record.state { continue }
            if let record = canonicalLookupRecords[bot.route], now.timeIntervalSince(record.observedAt) < 20 { continue }
            guard connectionStates[bot.route.gatewayID] == .connected,
                  let seam = makeBotModeChat(for: bot.route.gatewayID) else {
                canonicalLookupRecords[bot.route] = CanonicalLookupRecord(
                    state: .unknown(diagnostic: "seamUnavailable"), observedAt: now)
                continue
            }
            do {
                let lookup = try await seam.lookupCanonicalChat(profile: bot.route.profileSlug.rawValue)
                let ids = lookup.rows
                    .filter { $0.title == BotModeContract.canonicalChatTitle }
                    .compactMap { $0.openID }
                canonicalLookupRecords[bot.route] = CanonicalLookupRecord(
                    state: ids.isEmpty ? .notSetUp : .established(ids: ids), observedAt: Date())
            } catch {
                canonicalLookupRecords[bot.route] = CanonicalLookupRecord(
                    state: .unknown(diagnostic: "lookup: \(SafeErrorCategory.of(error))"), observedAt: Date())
            }
        }
    }

    /// Resolve the canonical Bot Chat open target for a bot tap, applying
    /// the fail-closed contract (see `CanonicalChatResolver`). Recency never
    /// selects the target — `latestSession` is never substituted.
    ///
    /// Returns the session id to open, or a retryable error message. NEVER
    /// creates a chat on an unconfirmed lookup (no transient fork).
    public func resolveCanonicalChatTarget(for bot: FleetBot) async -> Result<String, BotChatUnavailable> {
        // The roster-reported canonical_session is authoritative identity
        // info; the tap still verifies against a live title-exact lookup so
        // a stale roster can't open a dead id blindly.
        guard let seam = makeBotModeChat(for: bot.route.gatewayID) else {
            return .failure(BotChatUnavailable(
                message: "Bot Chat is unavailable on this gateway", stage: .seamUnavailable))
        }
        let rosterID = bot.canonicalSession?.id
        let profile = bot.route.profileSlug.rawValue
        // Stage 1: registry lookup. A failure here is NEVER absence and never
        // proceeds to creation.
        let lookup: CanonicalLookup
        do {
            lookup = try await seam.lookupCanonicalChat(profile: profile)
        } catch {
            #if DEBUG
            print("canonical chat lookup failed for \(bot.route.id): \(SafeErrorCategory.of(error))")
            #endif
            return .failure(BotChatUnavailable(
                message: "Couldn't check the Bot Chat registry — not starting a new chat",
                stage: .lookup, errorCategory: SafeErrorCategory.of(error)))
        }
        let rows = lookup.rows.map {
            SessionSummary(id: $0.id, title: $0.title, preview: $0.preview, messageCount: $0.messageCount)
        }
        // resolved_id (compression tip) travels as the row id on the
        // exact-title wire; attach it so the resolver prefers the tip.
        let resolution: CanonicalChatResolution
        if let first = lookup.rows.first, let tip = first.openID, tip != first.id {
            resolution = CanonicalChatResolver.resolve(
                lookupRows: [SessionSummary(id: first.id, title: first.title,
                                            preview: first.preview, messageCount: first.messageCount)],
                rosterCanonicalID: rosterID,
                lookupError: nil)
            // The tip (already validated non-empty by openID) wins.
            if case .existing = resolution { return .success(tip) }
        } else {
            resolution = CanonicalChatResolver.resolve(
                lookupRows: rows, rosterCanonicalID: rosterID, lookupError: nil)
        }
        switch BotChatPlanner.plan(from: resolution) {
        case .openCanonical(let ref):
            if let id = ref.openID { return .success(id) }
            return .failure(BotChatUnavailable(
                message: "Bot Chat registry returned a malformed id — not starting a new chat",
                stage: .malformedRegistry))
        case .createThenOpen:
            // Stage 2: confirmed miss only — safe hidden creation with eager title.
            do {
                return .success(try await seam.createCanonicalChat(profile: profile))
            } catch {
                #if DEBUG
                print("canonical chat creation failed for \(bot.route.id): \(SafeErrorCategory.of(error))")
                #endif
                return .failure(BotChatUnavailable(
                    message: "Couldn't create the Bot Chat — try again",
                    stage: .create, errorCategory: SafeErrorCategory.of(error)))
            }
        case .unavailable(let message):
            return .failure(BotChatUnavailable(message: message, stage: .unconfirmed))
        }
    }

    // MARK: Memory graph (R9-T7 — learning star map)

    /// Build the learning seam for a gateway. Nil when no factory is wired
    /// (the pane renders its unavailable state, fail closed).
    public func makeLearningSeam(for gatewayID: GatewayID) -> (any GatewayLearningProviding)? {
        if let existing = learningSeams[gatewayID] { return existing }
        guard let factory = learningSeamFactory,
              let gateway = gateways.first(where: { $0.id == gatewayID }) else { return nil }
        let seam = factory(gateway)
        learningSeams[gatewayID] = seam
        return seam
    }

    /// The learning-graph snapshot store (offline browse), when wired.
    public var learningSnapshotStore: (any LearningGraphSnapshotStoring)? {
        learningSnapshotStore_
    }

    // MARK: Projects browser (R10-T3 — remote file browser)

    /// Build the projects seam for a gateway. Nil when no factory is
    /// wired (the browser renders its unavailable state, fail closed).
    public func makeProjectsSeam(for gatewayID: GatewayID) -> (any GatewayProjectsProviding)? {
        if let existing = projectsSeams[gatewayID] { return existing }
        guard let factory = projectsSeamFactory,
              let gateway = gateways.first(where: { $0.id == gatewayID }) else { return nil }
        let seam = factory(gateway)
        projectsSeams[gatewayID] = seam
        return seam
    }

    /// The projects-tree snapshot store (offline browse), when wired.
    public var projectsSnapshotStore: (any ProjectsSnapshotStoring)? {
        projectsSnapshotStore_
    }
}

// MARK: - Invitation enrollment (ongoing authentication remains DeviceLogin)
extension AppEnvironment: PairingHosting {
    public func existingGateway(forPairedInstance instanceID: String, origin: URL) -> FleetGateway? {
        let stableID = GatewayID(pairedInstanceID: instanceID)
        return gateways.first { gateway in
            gateway.id == stableID || gateway.endpoint.flatMap { try? GatewayEndpoint.normalizedOrigin(from: $0) } == origin
        }
    }

    public var pairingDeviceName: String {
        #if canImport(UIKit)
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "iPhone" : String(name.prefix(80))
        #else
        return "Phone"
        #endif
    }

    /// The hardware model identifier (`iPhone17,1`), shown to the owner when approving.
    public var pairingDeviceModel: String {
        #if canImport(UIKit)
        var info = utsname()
        uname(&info)
        let model = withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        // The simulator reports the host architecture; the model it emulates is in the environment.
        let resolved = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? model
        return resolved.isEmpty ? "iPhone" : String(resolved.prefix(64))
        #else
        return "Phone"
        #endif
    }

    public func addPairedGateway(_ grant: PairingGrant) async throws -> FleetGateway {
        guard let id = GatewayID(pairedInstanceID: grant.gateway.instanceID) else { throw PairingFailure.malformedResponse }
        guard existingGateway(forPairedInstance: grant.gateway.instanceID, origin: grant.gateway.origin) == nil else {
            throw GatewayRegistryError.duplicate(id)
        }
        guard let pairedRegistry = registry as? any GatewayPairingRegistering else { throw PairingFailure.pairingUnavailable }
        let gateway: FleetGateway
        do { gateway = try await pairedRegistry.registerPairedGateway(grant) }
        catch {
            // Attempt secure local cleanup immediately; the coordinator retries
            // any failed cleanup together with pinned remote revocation.
            try? await pairedRegistry.discardUncommittedPairing(grant)
            throw error
        }
        RoomDraftStore.allowWrites(forGateway: id)
        conversationDrafts.allowWrites(gatewayID: id)
        await reloadGateways()
        await connect(to: id)
        return gateways.first { $0.id == id } ?? gateway
    }

    public func revokeUnsavedDevice(_ grant: PairingGrant) async -> PairingRevocationOutcome {
        let outcome = await pairingService?.revoke(
            origin: grant.gateway.origin, credential: grant.credential, expecting: grant.tlsFingerprint) ?? .failed
        if let pairedRegistry = registry as? any GatewayPairingRegistering {
            do { try await pairedRegistry.discardUncommittedPairing(grant) }
            catch { return .failed }
        }
        return outcome
    }
}
