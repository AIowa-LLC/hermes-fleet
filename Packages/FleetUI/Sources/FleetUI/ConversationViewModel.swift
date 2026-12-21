import Foundation
import Observation
import UIKit
import FleetCore

/// One rendered row in the conversation transcript (U3).
///
/// Pure presentation value derived from `SessionMessage` (persisted/cold-start
/// history) and `ConversationEvent` (streamed turns). `isStreaming` marks an
/// assistant row still accumulating `message.delta` frames; `isFailed` marks a
/// turn whose `message.complete` reported `status == "error"`.
public struct ConversationRow: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case user
        case assistant
        case tool
        case status
        case system
        case error
    }

    /// Stable identity for SwiftUI list rendering: the durable `row_id` when
    /// one exists, else a monotonic client-assigned id. Never content-derived.
    public let id: String
    public var kind: Kind
    public var text: String
    /// Secondary detail (tool name/context, status kind, thinking text).
    public var detail: String?
    /// Display-only authoring time (Unix seconds) carried through from the
    /// persisted/streamed `SessionMessage` when the gateway stamped one
    /// (U6: timestamp styling under the bubbles). Nil for live rows the
    /// gateway has not stamped yet — no time is fabricated.
    public var timestamp: Double?
    public var isStreaming: Bool
    public var isFailed: Bool
    /// R10-T2: the durable gateway `row_id` this row was decoded from, when
    /// present — the reaction write target. Live rows (streamed this
    /// session) carry nil and react via `newest_role`.
    public var rowID: String?
    /// R10-T2: reactions rendered under this bubble (a live view over the
    /// VM's `reactionsByRowID`, updated by the view). Nil = none.
    public var reactions: [MessageReaction]?
    /// Card D: generated-image artifacts this row CITED (a tool row whose
    /// `image_generate` result named retrievable media). Provenance-bound —
    /// each reference carries its gateway + session. Nil/empty = none. The
    /// view retrieves bytes through the shared `ArtifactImageStore`.
    public var artifacts: [ArtifactReference]?
    /// Card E: the in-flight `image_generate` lifecycle for THIS tool row,
    /// derived from verified wire frames only (`ImageGenerationRules`). Nil =
    /// no generation observed on the row. `.generating` renders the branded
    /// indeterminate animation; the terminal states render nothing (the
    /// artifact slot / tool chip already tells the outcome) — so the
    /// animation can never overlap a delivered image.
    public var generationActivity: ImageGenerationActivity?
    /// FB5 (compact tool activity, Build 90 feedback #5): whether a `.tool`
    /// row is still running — the VM's own ground truth, set true on
    /// `tool.start`/`tool.generating`/`tool.progress` and false on
    /// `tool.complete` (`updateLastTool`). `ToolActivityGrouping` never
    /// folds an in-flight row into a compact group — a working session must
    /// never read as idle. Always false for a row rebuilt from persisted
    /// history (a reload can never observe mid-flight work).
    public var toolIsInFlight: Bool = false
    /// `tool.output_risk`: the gateway flagged this tool row's OUTPUT as
    /// risky (possible prompt injection or a leaked secret). Nil = not
    /// flagged. Only the level is kept, never the finding text. A flagged
    /// row never folds into a compact tool group, so the warning stays seen.
    public var toolRisk: ToolOutputRisk?

    public init(
        id: String,
        kind: Kind,
        text: String,
        detail: String? = nil,
        timestamp: Double? = nil,
        isStreaming: Bool = false,
        isFailed: Bool = false,
        rowID: String? = nil,
        toolIsInFlight: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.detail = detail
        self.timestamp = timestamp
        self.isStreaming = isStreaming
        self.isFailed = isFailed
        self.rowID = rowID
        self.toolIsInFlight = toolIsInFlight
    }

    // MARK: VoiceOver semantics (P2-7)

    /// A11y label identifying who produced this row + its content. Gives
    /// assistive-tech users the speaker (User / Assistant / Tool / Status /
    /// System / Error) that the combined bubble otherwise hides. Content is
    /// omitted when empty (e.g. an assistant row still streaming its first
    /// delta), so VoiceOver never announces a bare dangling comma.
    public var accessibilityLabel: String {
        let speaker: String
        let content: String
        switch kind {
        case .user:
            speaker = "User"
            content = text
        case .assistant:
            speaker = "Assistant"
            content = text
        case .tool:
            speaker = "Tool"
            // Tool rows carry the tool name as `text` and context as `detail`.
            content = [text, detail, toolRisk?.accessibilityPhrase]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        case .status:
            speaker = "Status"
            content = text
        case .system:
            speaker = "System"
            content = text
        case .error:
            speaker = "Error"
            content = text
        }
        return content.isEmpty ? speaker : speaker + ", " + content
    }

    /// A11y value describing live row state: "Streaming" while a turn is still
    /// accumulating, "Failed" for an errored turn, otherwise "".
    public var accessibilityValue: String {
        if isFailed { return "Failed" }
        if isStreaming { return "Streaming" }
        return ""
    }
}

/// The conversation screen view model (U3) — observable so SwiftUI renders the
/// full loop: open/create a session (session.create/resume), submit prompts
/// (prompt.submit), render streamed events incrementally (M5), complete a turn
/// (message.complete), interrupt; on reconnect show replay hydration (M6
/// replay-hold → flush seq-gated) and re-auth UX on 4401 (M11: no silent
/// retry). Persisted history via `CacheStoring` (M10) for cold-start.
///
/// FleetUI depends ONLY on the FleetCore seams (`ConversationSessionProviding`,
/// `CacheStoring`) — never on the transport module (M0 guard). The concrete
/// bundle is injected by the composition root.
@MainActor
@Observable
public final class ConversationViewModel {
    /// The conversation screen phase — drives the banner/composer states.
    public enum Phase: Equatable, Sendable {
        /// No work started.
        case idle
        /// Connecting the gateway socket.
        case connecting
        /// session.create / session.resume in flight.
        case opening
        /// Ready to accept a prompt (turn idle or completed).
        case ready
        /// A turn is streaming (message.start → deltas → message.complete).
        case streaming
        /// The socket dropped mid-stream / mid-session; awaiting a reconnect.
        case disconnected
        /// Reconnect + replay hydration in flight.
        case reconnecting
        /// 4401 — authentication required; re-auth is EXPLICIT (no silent
        /// retry, M11).
        case authRequired
        /// A classified failure (non-secret description).
        case failed(String)
        /// The gateway reports another client (typically the desktop app)
        /// holds this session. Recoverable: "Wait and retry" re-runs the open.
        case sessionOwnedElsewhere
    }

    // MARK: Injected seams (composition root)

    private let session: any ConversationSessionProviding
    private let cache: any CacheStoring
    public let route: Route
    /// The stored/list session id to resume, or nil to create a new conversation.
    public let sessionID: String?
    /// #228: the `/new <title>` name for a fresh conversation's
    /// `session.create` (nil for an existing chat or an untitled new one).
    private let newChatTitle: String?

    /// r9 toolbelt: apply a `session.cwd.set` readback — refreshes the
    /// working-folder chip (and any derived header state) after a change.
    public func refreshCWD(_ info: SessionCWDInfo) {
        sessionCWD = info.cwd
    }
    /// R9-T1/T2/T3 — biometric seam for the approval gate (FaceID-gated
    /// approve, confirmed YOLO enable). Injected by the composition root;
    /// defaults to the app-lock provider's seam.
    private let biometrics: any AppLockBiometricAuth
    /// Phase B: the app-level approvals inbox this conversation keeps in step
    /// with (nil when none is wired, e.g. in tests).
    private let inbox: InboxStore?
    /// Dismisses a banner when the inbox resolves its request elsewhere.
    /// `nonisolated(unsafe)`: only canceled from `deinit`.
    nonisolated(unsafe) private var inboxResolutionTask: Task<Void, Never>?
    /// This conversation's registration with the inbox (events are recorded
    /// under it). `nonisolated(unsafe)`: read in `deinit` to unregister.
    nonisolated(unsafe) private var inboxSourceID: UUID?

    // MARK: Observable state (SwiftUI renders these)

    public private(set) var phase: Phase = .idle
    /// The DISPLAY window the view renders — capped at `maxDisplayRows` so a
    /// long-lived session never grows the in-memory array unboundedly (P2-8).
    /// The authoritative, full history lives in `allRows` (and the persisted
    /// cache), so capping the window never loses history.
    public var transcript: [ConversationRow] {
        // Speed batch: the view reads `transcript` ~20 times per SwiftUI pass
        // (grouping, rhythm, follow, find, per-bubble action policies), and a
        // streamed token used to pay for every one of those projections. The
        // projection is now built once per change of its inputs and cached.
        // Reading the tracked inputs first keeps SwiftUI observing them, so a
        // cache hit still invalidates the view exactly as before.
        _ = allRows.count
        _ = isPagedHistory
        _ = reactionsByRowID.count
        if let transcriptCache { return transcriptCache }
        let rows = buildTranscript()
        transcriptCache = rows
        return rows
    }

    /// Cached `transcript` projection. Cleared whenever an input changes
    /// (`allRows`, `isPagedHistory`, `reactionsByRowID`, `citationsByRowID`).
    @ObservationIgnored private var transcriptCache: [ConversationRow]?

    private func buildTranscript() -> [ConversationRow] {
        // #188: a paged transcript shows everything the user has loaded. The
        // cap would otherwise trim the older pages they just asked for (and
        // any live rows appended after them); the loaded set is bounded by
        // the user's own paging.
        var rows = Array(allRows.suffix(isPagedHistory ? allRows.count : maxDisplayRows))
        // Offset of the display window inside the authoritative array (the
        // window is a suffix, so allRows index = offset + row index).
        let offset = allRows.count - rows.count
        // R10-T2: project the reaction state onto each row for rendering
        // (durable-keyed; a live row reads its in-flight optimistic state
        // under the live-* key).
        for index in rows.indices {
            let key = rows[index].rowID ?? Self.liveRowKey(kind: rows[index].kind)
            rows[index].reactions = reactionsByRowID[key]?.reactions
            // Card D: an assistant row of a turn whose tool rows cited a
            // generated image renders the agent's PROSE only — the artifact
            // itself presents through the citing tool row, so the model's
            // restated path/URL is stripped (desktop-verified de-dupe).
            if rows[index].kind == .assistant {
                let sources = turnEchoSources(beforeAssistantAt: offset + index)
                if !sources.isEmpty {
                    rows[index].text = GeneratedImageRules.strippingEchoes(in: rows[index].text, sources: sources)
                }
            }
        }
        return rows
    }
    public private(set) var isStreaming = false
    /// Turn clock (Hermes parity): when the in-flight turn started — set at
    /// prompt submit, cleared at message.complete / turn error / interrupt.
    /// Drives the "Working for Ns" indicator; covers the WHOLE turn
    /// (tool runs, reasoning, streaming), not just the streaming phase.
    public private(set) var turnStartedAt: Date?
    /// True while a turn is in flight (any phase). The honest full-turn
    /// signal — `isStreaming` alone misses the pre-message.start window.
    public var isWorking: Bool { turnStartedAt != nil }
    /// R10-T2: reactions per transcript row id — rendered under the bubbles.
    /// Sources: history-carried `display_metadata.reactions` (durable rows)
    /// and post-`message.react` server truth / optimistic updates.
    public private(set) var reactionsByRowID: [String: MessageReactionsSnapshot] = [:] {
        didSet { transcriptCache = nil }
    }

    // MARK: Card D — generated-image artifacts (inline media)

    /// Citations declared by each TOOL row (row id → citations). Drives the
    /// prose-echo de-dupe for the row's turn: once a generation succeeded the
    /// model's restated path/URL is a duplicate of the artifact slot.
    @ObservationIgnored private var citationsByRowID: [String: [GeneratedImageCitation]] = [:] {
        didSet { transcriptCache = nil }
    }
    /// Observed-artifact sink (composition root wires the device-local
    /// library). Called once per NEW (gateway, path) citation — replayed
    /// frames never re-record the same identity.
    public var onArtifactObserved: ((ArtifactReference, _ sourceTitle: String?, _ sourceProfile: String?) -> Void)?
    public private(set) var replayNotice: String?
    /// t_8401d3c3 — non-secret stream-integrity notice shown when a gap was
    /// detected on the live event stream (recovered via targeted replay, or
    /// unrecoverable → authoritative history refetch). Never silent loss.
    public private(set) var integrityNotice: String?
    /// True from the moment the transport reports (or the cursor detects) that
    /// live events may have been lost until authoritative history has been
    /// refetched successfully. Stays true — with a persistent notice — when
    /// automatic recovery is rate-limited, so a stale transcript never looks
    /// current.
    public private(set) var historyMayBeIncomplete = false
    /// Non-secret error / auth surface text.
    public private(set) var errorMessage: String?
    /// Slash-command parity — live command suggestions (built-ins, quick
    /// commands, plugins, skills) for the composer palette.
    public private(set) var commandSuggestions: [SlashCommandSuggestion] = []
    /// The last full catalog fetch (route/session-scoped, ephemeral — never
    /// persisted, never shared across gateways).
    public private(set) var commandCatalog: HermesCommandCatalog?
    /// True while a catalog/completion request is in flight.
    public private(set) var isLoadingCommandSuggestions = false
    /// Non-secret discovery/dispatch compatibility or stale-command error.
    /// The composer keeps the text editable while this is shown.
    public private(set) var commandSuggestionError: String?
    /// Whether the composer is currently editing slash-prefixed input. This
    /// remains true for an empty catalog so the palette can honestly render
    /// its "No commands available" state.
    public private(set) var isSlashInputActive = false
    /// Whether the slash palette should render above the input.
    public var isSlashPaletteVisible: Bool {
        isSlashInputActive || isLoadingCommandSuggestions || !commandSuggestions.isEmpty || commandSuggestionError != nil
    }
    /// R9-T1 — the approval banner state (pending request + YOLO readback).
    /// Lazily built once the session opens; nil when the concrete session
    /// exposes no approvals seam (fail-soft feature detection).
    public private(set) var approvalViewModel: ApprovalViewModel?
    /// P0.2a — the origin header for approval cards, assembled from this
    /// conversation's own context (never the wire payload). Unknown values
    /// stay unknown and render as such.
    public func approvalOrigin(gatewayLabel: String?, botLabel: String?) -> ApprovalOrigin {
        ApprovalOrigin(
            gateway: gatewayLabel,
            bot: botLabel ?? route.profileSlug.rawValue,
            cwd: sessionCWD,
            session: ApprovalOrigin.sessionLabel(title: sessionTitle, id: resolvedSessionID),
            gatewayID: route.gatewayID)
    }

    /// P0.1 — clarify / sudo / secret prompts raised as server→client
    /// requests. Built with the approval VM when the session exposes the
    /// server-prompt seam; nil otherwise.
    public private(set) var serverPromptViewModel: ServerPromptViewModel?

    /// Dogfood r8: reasoning (thinking level) VM — session-scoped
    /// config.get/set `reasoning`. nil until the session opens with a
    /// reasoning seam (chip hidden, fail-closed absence).
    public private(set) var reasoningViewModel: ReasoningViewModel?
    /// R9-T2/T3/T4 — the conversation-tooling state (sticky model pick,
    /// live context meter, steer/rename/fork). Lazily built once the
    /// session opens; nil when the concrete session exposes no tooling seam.
    public private(set) var toolingViewModel: ConversationToolingViewModel?
    /// R9-T4 — a successfully forked session awaiting navigation. The view
    /// observes this, replaces the open conversation, and clears it
    /// (`consumeForkedSession()`).
    public private(set) var forkedSession: ConversationSession?

    /// Assistant-reply toolbar action state. Errors are non-secret and are
    /// rendered in the conversation rather than silently discarded.
    public private(set) var replyActionError: String?
    public private(set) var replyActionInFlight = false
    /// Non-nil only while the selected reply's web-search prompt is being
    /// submitted; the normal conversation working indicator covers streaming.
    public private(set) var searchingWebRowID: String?

    /// r9 toolbelt: adopt a branch created from the dossier sheet (the
    /// existing view routing consumes it identically).
    public func adoptFork(_ branch: ConversationSession) {
        forkedSession = branch
    }
    /// True when the current transcript was hydrated from the persisted cache
    /// (M10 cold-start) rather than a live server fetch.
    public private(set) var hydratedFromCache = false
    /// H1 (t_01c9d411) — true from cold-start of an EXISTING session until
    /// history actually lands (cache rows, the resume projection, or the
    /// authoritative fetch) or an authoritative fetch confirms the session
    /// is empty. While armed and the transcript is still empty, the view
    /// renders the history-loading placeholder instead of a new-chat blank
    /// slate. A FAILED authoritative fetch NEVER clears it via the empty
    /// path — cached rows survive untouched and an honest error surfaces.
    public private(set) var isHistoryHydrationInProgress = false
    /// True when the placeholder should render right now: hydration is in
    /// flight AND no row has landed yet.
    public var showsHistoryLoadingPlaceholder: Bool {
        isHistoryHydrationInProgress && allRows.isEmpty
    }
    /// H1 (t_01c9d411) — non-secret notice shown when the authoritative
    /// history fetch failed. Cached rows (if any) stay rendered; a retry
    /// rides the next reconnect/replay hydration.
    public private(set) var historyLoadError: String?
    /// #188: the transcript is PAGED (newest-first over REST) because the chat
    /// is too long for `session.history`. Stays true for the open session;
    /// every authoritative refetch then goes through the pager.
    public private(set) var isPagedHistory = false {
        didSet { transcriptCache = nil }
    }
    /// #188: older rows exist beyond the loaded window (paged mode only).
    public private(set) var hasOlderHistory = false
    /// #188: an older-page request is in flight (guards concurrent loads).
    public private(set) var isLoadingOlderHistory = false
    /// #188: non-secret reason the last "Load earlier messages" failed.
    public private(set) var olderHistoryError: String?
    /// #188: calm, non-secret note shown while paged loading is active.
    public private(set) var pagedHistoryNotice: String?
    /// Best-effort session metadata from session.info.
    public private(set) var sessionTitle: String?
    /// The session's working directory (session.info `cwd`; the opened
    /// session projection does not carry it). Drives the header's project
    /// folder chip; nil hides the chip honestly.
    public private(set) var sessionCWD: String?
    /// The effective profile for this conversation (session.info
    /// `profile_name`; falls back to the route's slug). Header profile chip.
    public private(set) var sessionProfileName: String?
    public private(set) var sessionModel: String?

    // MARK: R10-T1 — attachment staging (composer tray)

    /// The attachment seam — fail-closed `UnsupportedAttachmentStaging` until
    /// the concrete session exposes one (`AttachmentStagingCapable`), so the
    /// composer's attach affordances surface an honest error instead of
    /// pretending the gateway staged the file.
    private let attachments: any AttachmentStagingProviding
    /// Pending attachments staged on the gateway, awaiting the next send.
    /// Identified by a local UUID — STAGING IS NOT IDEMPOTENT on the wire
    /// (every attach call writes a new gateway-side file), so `Task.cancel`
    /// mid-upload is surfaced as an error rather than retried blind.
    public private(set) var pendingAttachments: [PendingAttachment] = []
    /// True while an attachment upload is in flight (chip spinner).
    public private(set) var isUploadingAttachment = false
    /// Non-secret composer attachment error banner text (never silent).
    public private(set) var attachmentError: String?

    // MARK: Voice notes (recorded audio attachment)

    /// Where a voice note stands in the composer.
    public enum VoiceNotePhase: Equatable, Sendable {
        case idle
        /// Recording since the given time.
        case recording(startedAt: Date)
        /// Stopped; transcribing on the device and staging the audio.
        case finishing
    }

    /// The voice-note recorder — fail-closed `UnsupportedVoiceNoteRecorder`
    /// when none is injected, which hides Voice Note in the Add menu.
    private let voiceNotes: any VoiceNoteRecording
    /// True when a real recorder is wired (drives the Add menu item).
    public var isVoiceNoteAvailable: Bool {
        !(voiceNotes is UnsupportedVoiceNoteRecorder)
    }
    /// The current voice-note step (the sheet renders from it).
    public private(set) var voiceNotePhase: VoiceNotePhase = .idle

    // MARK: R10-T2 — message reactions (Tapback)

    /// The reaction seam — fail-closed `UnsupportedReactionProviding` until
    /// the concrete session exposes one (`ReactionCapable`), so the
    /// long-press menu surfaces an honest error instead of pretending.
    private let reactionSeam: any ReactionProviding
    /// Issue #4 slash seam — fail-closed for older/scripted sessions that do
    /// not advertise Hermes' canonical slash RPCs.
    private let slashCommands: any SlashCommandProviding
    /// Non-secret reaction error banner text (never silent).
    public private(set) var reactionError: String?

    // MARK: R10-T4 — voice (client-side STT/TTS, documented deviation)

    /// The voice seam — fail-closed `UnsupportedVoiceTranscriber` when the
    /// composition root wires no engine, so the mic affordances hide entirely
    /// instead of pretending. DEVIATION: hermes-agent 0.21 has NO client-audio
    /// WS upload (`/voice` listens on the GATEWAY's local mic,
    /// `full_duplex_listen` server.py:17334) — iOS transcribes on-device via
    /// the Speech framework and submits TEXT through `prompt.submit`; replies
    /// are spoken locally via AVSpeechSynthesizer. See docs/R10.
    private let voice: any VoiceTranscribing
    /// R10-T5: serializes TTS chunks. Each streaming delta used to spawn its
    /// own unstructured Task, so two chunks could reach the synthesizer OUT
    /// OF ORDER (spoken audio garbled; caught as a gate flake —
    /// speakCalls ["fleet", "Hello "]). An actor queue preserves arrival
    /// order across awaits.
    private let speechQueue = SpeechQueue()
    /// True when a real voice engine is wired (drives affordance visibility).
    public var isVoiceAvailable: Bool {
        if voice is UnsupportedVoiceTranscriber { return false }
        return true
    }
    /// True while mic capture is running (mic button shows stop).
    public private(set) var isListening = false
    /// Honest authorization-denied state for the gate UI (Settings deep link).
    public private(set) var isVoiceDenied = false
    /// The latest transcript, landed for composer REVIEW (review-first).
    public private(set) var latestVoiceTranscript: VoiceTranscript?
    /// Voice mode: assistant replies are spoken (TTS). User-toggled.
    public var isVoiceModeEnabled = false
    /// Optional: auto-submit a FINAL transcript (submit-on-silence).
    /// Default OFF — review-first. A PARTIAL (manual-stop) transcript is
    /// NEVER auto-submitted.
    public var isSubmitOnSilenceEnabled = false

    /// Hands-free voice mode: where the listen, send, speak loop stands.
    public enum HandsFreePhase: Equatable, Sendable {
        /// Hands-free is off.
        case off
        /// Capturing the user's next turn (on-device recognition).
        case listening
        /// The turn was sent; waiting for the reply to start.
        case thinking
        /// The reply is being spoken. A tap cuts in.
        case speaking
    }
    /// Hands-free voice mode loops listen, send, speak, listen again until
    /// the user ends it. Replies are spoken in whole sentences.
    public private(set) var handsFreePhase: HandsFreePhase = .off
    /// True while hands-free voice mode is running.
    public var isHandsFreeActive: Bool { handsFreePhase != .off }
    /// Consecutive listens that heard nothing; hands-free pauses at the limit
    /// instead of listening forever.
    private var handsFreeSilentTurns = 0
    static let handsFreeSilenceLimit = 3
    /// Reply speech setting to restore when hands-free ends.
    private var voiceModeBeforeHandsFree = false
    /// The hands-free listen or wait-for-speech step. `nonisolated(unsafe)`:
    /// only canceled from `deinit`; all creation happens on the main actor.
    nonisolated(unsafe) private var handsFreeTask: Task<Void, Never>?
    /// Cuts streamed reply text into whole sentences for speech.
    private var speechChunker = SentenceChunker()
    /// Speech chunks handed to a Task but not yet in `speechQueue`.
    private var pendingSpeechTasks = 0

    /// Non-secret voice error banner text (never silent).
    public private(set) var voiceError: String?
    /// The mic capture task. `nonisolated(unsafe)`: only canceled from
    /// `deinit` (the established eventTask/statusWatcher pattern); all
    /// creation/nil-out happens on the main actor.
    nonisolated(unsafe) private var micTask: Task<Void, Never>?
    /// Polls the shared speech seam for its natural completion callback. The
    /// seam intentionally stays small, so the monitor clears footer state when
    /// AVSpeechSynthesizer reports that the utterance has finished.
    nonisolated(unsafe) private var readAloudCompletionTask: Task<Void, Never>?

    // MARK: Internal state

    private var openedSessionID: String?
    private var openedStoredSessionID: String?
    /// Prompt lifecycle events for a replacement runtime may arrive inside
    /// `session.resume` before its result tells us which runtime ID to adopt.
    /// Keep that small, bounded slice until the identity switch completes.
    @ObservationIgnored private var runtimeResumeToken: Int?
    @ObservationIgnored private var runtimeResumeTargetSessionID: String?
    @ObservationIgnored private var runtimeResumePromptEvents: [ConversationEvent] = []
    @ObservationIgnored private var runtimeResumePromptEventBytes = 0
    @ObservationIgnored private var runtimeResumePromptEventCountsBySession: [String: Int] = [:]
    @ObservationIgnored private var runtimeResumePromptEventBytesBySession: [String: Int] = [:]
    @ObservationIgnored private var runtimeResumePromptOverflowedSessionIDs: Set<String> = []
    /// FOS-4: the durable session id the Continue index and device-local
    /// unread state may record. The transport's runtime id is intentionally
    /// kept separate: `session.resume` returns both identities.
    /// Exposed read-only so ConversationView records the open only after
    /// the destination actually resolved (SPEC §17).
    public var resolvedSessionID: String? {
        openedStoredSessionID ?? sessionID ?? openedSessionID
    }

    static func durableSessionID(
        listedSessionID: String?, opened: ConversationSession
    ) -> String? {
        listedSessionID ?? opened.storedSessionID ?? opened.sessionID
    }
    /// t_8401d3c3 — the client's last APPLIED event id for the open session's
    /// stream (the "last event id" of Last-Event-ID semantics). Advances only
    /// when an event is actually rendered into the transcript; sent as
    /// `last_seen` on session.resume (subscribe) and used as the resume
    /// cursor for targeted gap replay. Distinct from the transport watermark
    /// (highest observed): applying is what matters for lossless rendering.
    private var lastAppliedEventID: Int?
    private var rowCounter = 0
    /// #188: the paged-history seam (nil when the session cannot page).
    @ObservationIgnored private var historyPager: (any SessionHistoryPaging)?
    /// #188: rows from the top (newest) down to the OLDEST loaded row,
    /// inclusive. This is the next older page's `offset`. It is built from RAW
    /// `returned` counts. New tip rows only make it stale-low, which overlaps
    /// already-loaded rows (dedupe handles that); it never skips rows.
    @ObservationIgnored private var pagedNextOffset = 0
    /// #188: count of older pages applied since paged mode began.
    @ObservationIgnored private var pagedOlderPageCount = 0
    /// #188: bumped by every applied newest-page merge and by entering paged
    /// mode. An older page that started before a bump is discarded, because
    /// its offset was computed against the older state.
    @ObservationIgnored private var pagedGeneration = 0
    /// #188: a stream gap reported an oversized (refused) inbound frame. When
    /// an authoritative refetch then fails, the chat pages instead.
    @ObservationIgnored private var oversizedFrameSeen = false
    /// #230: paged mode was entered from the omit-messages skeleton and no
    /// REST page has been fetched yet. While true, a paging failure falls
    /// back to `session.history` (the pre-#230 path) instead of failing.
    @ObservationIgnored private var pagedProbeFallbackAllowed = false
    /// #188: page size for both the newest page and older pages.
    static let pagedHistoryPageSize = 200
    /// #230: no `session.history` fallback at or above the gateway's default
    /// `sessions.max_resume_messages`; that frame would be refused anyway.
    static let pagedProbeFallbackLimit = 20_000
    /// P0-8: reasoning/thinking deltas that arrive BEFORE this turn's
    /// `message.start` (live wire order: reasoning streams first). Buffered
    /// here instead of attaching to the PREVIOUS turn's completed assistant
    /// row, and flushed into the row when this turn's assistant row is
    /// created (`message.start`, or the first `message.delta` minting one).
    private var pendingReasoning: String?
    /// R10-T4 TTS: whether any assistant chunk was spoken for the current
    /// turn (guards the exactly-once complete-text fallback).
    private var spokenThisTurn = false
    /// `nonisolated(unsafe)`: the event task is only ever CANCELED from
    /// `deinit` (a nonisolated context); cancel is thread-safe. All mutation
    /// (creation, nil-out) happens on the main actor.
    nonisolated(unsafe) private var eventTask: Task<Void, Never>?
    /// `nonisolated(unsafe)`: same pattern — only canceled in `deinit`.
    nonisolated(unsafe) private var statusWatcher: Task<Void, Never>?
    /// Stream-gap watcher and the single coalesced recovery task (cancelled
    /// in `deinit`, same pattern as `eventTask`).
    nonisolated(unsafe) private var gapTask: Task<Void, Never>?
    nonisolated(unsafe) private var gapRecoveryTask: Task<Void, Never>?
    /// Build 104 bug 5: the single coalesced hole check (cancelled in
    /// `deinit`, same pattern as `gapRecoveryTask`).
    nonisolated(unsafe) private var holeCheckTask: Task<Void, Never>?
    /// Sequence holes seen while targeted recovery was rate-limited, waiting
    /// for one coalesced check against the gateway's replay ring.
    @ObservationIgnored private var pendingHoles: [ClosedRange<Int>] = []
    /// Most holes held for one check; past this the old behavior (flag the
    /// transcript, refetch history) takes over.
    static let maxPendingHoles = 64
    /// Wait before a hole check so a burst of holes costs one replay request.
    static let holeCheckDelay: TimeInterval = 1.5
    /// Where gap reasons are noted for Report a Problem (no session IDs, no
    /// transcript text). Nil in tests and previews.
    @ObservationIgnored public var diagnostics: DiagnosticsRecorder?
    /// Each gap reason is noted once per open chat so a long run cannot fill
    /// the report's ring.
    @ObservationIgnored private var notedGapReasons: Set<String> = []
    @ObservationIgnored private var gapRecoveryPending = false
    @ObservationIgnored private var gapGeneration = 0
    @ObservationIgnored private var refetchSequence = 0
    /// Bumped each time an authoritative snapshot replaces the transcript. A
    /// gap replay that started before a snapshot was applied is covered by it.
    @ObservationIgnored private var snapshotGeneration = 0
    /// Gap replays currently suspended in `resumeEvents`. A history snapshot is
    /// never applied meanwhile: the replay may be the only source of events the
    /// snapshot lacks (the in-flight turn is persisted at completion).
    @ObservationIgnored private var gapReplaysInFlight = 0
    @ObservationIgnored private var settleRefreshArmed = false
    /// Rate limit for automatic recovery (retry-storm guard).
    @ObservationIgnored var gapGovernor = GapRecoveryGovernor()
    /// Injectable time/sleep so tests drive recovery deterministically.
    @ObservationIgnored var gapClock: @MainActor () -> TimeInterval = {
        // Monotonic seconds from the Swift clock (not a boot-time API).
        let elapsed = ContinuousClock.now - ConversationViewModel.gapClockOrigin
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }
    private static let gapClockOrigin = ContinuousClock.now
    @ObservationIgnored var gapSleep: @Sendable (TimeInterval) async -> Void = { seconds in
        try? await Task.sleep(for: .seconds(seconds))
    }
    private var hasStarted = false
    /// F0: `transcript.open` — route open to first rows rendered (or settled
    /// empty). Ends exactly once; a VM released first closes it as cancelled.
    @ObservationIgnored public var signposts: FleetSignposts = .shared
    @ObservationIgnored private var transcriptOpenInterval: FleetSignpostToken?
    /// Speed batch: `stream.first-token` — prompt submitted to the first reply
    /// text on screen. Ends at the first delta (or the turn settling).
    @ObservationIgnored private var firstTokenInterval: FleetSignpostToken?
    /// Generation of the newest conversation recovery operation
    /// (t_e77c614c). Bumped when `reconnect()` / `reauthenticate()` /
    /// `recoverGap()` starts; an in-flight operation whose captured token no
    /// longer matches is STALE and its completion is dropped (the
    /// `OnboardingViewModel.beginOperation()` fencing pattern).
    @ObservationIgnored private var operationGeneration = 0
    /// Generation fence for live slash completion requests. A slow response
    /// from an older query must never overwrite the newest composer state.
    @ObservationIgnored private var slashSuggestionGeneration = 0
    /// Canceled from `deinit`; all creation and replacement happens on the
    /// main actor while the VM is alive.
    nonisolated(unsafe) private var slashSuggestionTask: Task<Void, Never>?
    /// Status poll cadence (short in tests; production uses the default).
    private let statusInterval: Duration
    /// Bound on how long an open (connect → resume → history) may stay
    /// unanswered before the screen offers Retry / Reopen instead of spinning.
    /// Injectable so tests shorten it.
    public static let defaultOpenTimeout: Duration = .seconds(15)
    private let openTimeout: Duration
    /// Set by `openWatchdog` when `openTimeout` elapses. Only meaningful while
    /// the session is still unopened or its history is still loading; see
    /// `isOpenTimedOut`.
    private(set) var openTimeoutFired = false
    /// Timer for `openTimeout`. Re-armed on every open attempt; cancelled in
    /// `deinit` and `teardown()`.
    nonisolated(unsafe) private var openWatchdog: Task<Void, Never>?
    /// Authoritative transcript history — unbounded, persisted to the cache
    /// (P2-8). The public `transcript` is a capped display window over this.
    private var allRows: [ConversationRow] = [] {
        didSet { transcriptCache = nil }
    }
    /// Changes whenever a new local or streamed transcript row lands. An
    /// empty history snapshot that was already in flight must not erase rows
    /// submitted/streamed after that snapshot began.
    private var transcriptMutationRevision: UInt64 = 0
    /// Maximum rows kept in the in-memory display window (P2-8 retention
    /// policy). Older rows remain in the persisted authoritative history.
    private let maxDisplayRows: Int

    public init(
        session: any ConversationSessionProviding,
        cache: any CacheStoring,
        route: Route,
        sessionID: String?,
        newChatTitle: String? = nil,
        biometrics: any AppLockBiometricAuth = NeverLockBiometricAuth(),
        statusInterval: Duration = .milliseconds(400),
        openTimeout: Duration = ConversationViewModel.defaultOpenTimeout,
        maxDisplayRows: Int = 200,
        voice: (any VoiceTranscribing)? = nil,
        voiceNotes: (any VoiceNoteRecording)? = nil,
        prepareForegroundRecovery: (@MainActor () async -> Bool)? = nil,
        inbox: InboxStore? = nil
    ) {
        self.session = session
        self.cache = cache
        self.route = route
        self.sessionID = sessionID
        self.newChatTitle = newChatTitle
        self.biometrics = biometrics
        self.statusInterval = statusInterval
        self.openTimeout = openTimeout
        self.maxDisplayRows = maxDisplayRows
        self.prepareForegroundRecovery = prepareForegroundRecovery
        self.inbox = inbox
        // R10-T4: fail-closed voice default when no engine is injected.
        self.voice = voice ?? UnsupportedVoiceTranscriber()
        self.voiceNotes = voiceNotes ?? UnsupportedVoiceNoteRecorder()
        // Stage 1: the footer's Read Aloud renders only where a real engine
        // was injected (the fail-closed default throws on every speak).
        self.voiceCanSpeak = !(self.voice is UnsupportedVoiceTranscriber)
        // R10-T1: one cast at build time (the ApprovalsCapable discipline).
        if let capable = session as? AttachmentStagingCapable {
            self.attachments = capable.attachments
        } else {
            self.attachments = UnsupportedAttachmentStaging()
        }
        // R10-T2: same one-cast discipline for the reaction seam.
        if let capable = session as? ReactionCapable {
            self.reactionSeam = capable.reactions
        } else {
            self.reactionSeam = UnsupportedReactionProviding()
        }
        // Issue #4: same one-cast/fail-closed discipline for slash commands.
        if let capable = session as? SlashCommandCapable {
            self.slashCommands = capable.slashCommands
        } else {
            self.slashCommands = UnsupportedSlashCommandProviding()
        }
        // #188: the paged-history seam, same one-cast discipline. Nil means
        // a too-long chat can still open, but cannot page its transcript.
        if let capable = session as? SessionHistoryPagingCapable {
            self.historyPager = capable.historyPager
        }
        if let inbox {
            // Phase B: this conversation's transport is a source the inbox can
            // record from and answer through. Registered at init so requests
            // replayed on subscribe are not lost.
            let gatewayID = route.gatewayID
            if let approvalCapable = session as? ApprovalsCapable {
                let prompts = (session as? ServerPromptCapable)?.serverPrompts
                inboxSourceID = inbox.registerSource(
                    InboxConversationSource(gatewayID: gatewayID, approvals: approvalCapable.approvals, prompts: prompts),
                    label: nil)
            }
            // When the inbox settles a request this conversation shows (decided
            // on another surface, or expired/cancelled), dismiss it. Nothing is
            // sent: a resolution is never a denial.
            let stream = inbox.resolutions()
            inboxResolutionTask = Task { @MainActor [weak self] in
                for await resolution in stream {
                    guard resolution.gatewayID == gatewayID,
                          resolution.sessionID == self?.openedSessionID else { continue }
                    if resolution.kind == .approval {
                        self?.approvalViewModel?.resolvedElsewhere(requestID: resolution.requestID)
                    } else {
                        self?.serverPromptViewModel?.cancel(requestID: resolution.requestID)
                    }
                }
            }
        }
    }

    /// P2-3: when the VM is permanently released (the conversation screen is
    /// popped for good), stop the one-time event subscription so its task does
    /// not linger holding the session. Temporary disappearances do NOT reach
    /// here — the VM survives push/pop, so the live event stream is retained
    /// (single-subscriber: it cannot be re-created after cancellation).
    deinit {
        eventTask?.cancel()
        gapTask?.cancel()
        gapRecoveryTask?.cancel()
        holeCheckTask?.cancel()
        statusWatcher?.cancel()
        micTask?.cancel()
        handsFreeTask?.cancel()
        readAloudCompletionTask?.cancel()
        slashSuggestionTask?.cancel()
        openWatchdog?.cancel()
        // Parity with `teardown()`: a VM released without ever disappearing
        // (a parent path that skips `onDisappear`, a programmatic owner) must
        // not leave the notification-listening loop or the delayed retry
        // running after its owner is gone.
        foregroundObserver?.cancel()
        foregroundRetryTask?.cancel()
        inboxResolutionTask?.cancel()
        if let inbox, let sourceID = inboxSourceID {
            Task { @MainActor in inbox.unregisterSource(sourceID) }
        }
    }

    // MARK: Lifecycle

    /// Connect → open the session (resume existing or create new) → subscribe
    /// to streamed events → hydrate persisted history for cold-start.
    /// Idempotent: repeated calls while already live are no-ops; a failed
    /// initial open can be retried (P1-5).
    ///
    /// P2-3: one-time init (hasStarted + cold-start hydrate + the event
    /// subscription) is separate from the RESTARTABLE status watcher. The
    /// client's `events` is a single-subscriber `AsyncStream` that cannot be
    /// re-iterated after its consumer is cancelled (verified empirically), so
    /// the event task is created ONCE and kept alive for the VM's lifetime —
    /// `teardown()` never cancels it. A re-appear after a temporary
    /// disappearance therefore only needs to restart the status watcher; the
    /// live event subscription is untouched, so the screen is never left
    /// without monitoring.
    public func start() async {
        // Arm before ANY await in the open path (the cache read included), so
        // a hang anywhere before the session is open surfaces as a timeout.
        if openedSessionID == nil { armOpenWatchdog() }
        if !hasStarted {
            hasStarted = true
            transcriptOpenInterval = signposts.begin(.transcriptOpen)
            // M10 cold-start: render persisted history immediately while the
            // socket opens, so an offline/relaunch shows the last transcript.
            if let sessionID, transcript.isEmpty {
                // H1 (t_01c9d411): opening an EXISTING chat must never look
                // like a fresh new-chat slate while history is still in
                // flight. Arm the hydration placeholder BEFORE the (possibly
                // empty) cache read; it is cleared only by rows actually
                // landing or by an authoritative empty confirmation — never
                // by a failed fetch (cache rows survive, M10 contract).
                isHistoryHydrationInProgress = true
                await hydrateFromCache(sessionID: sessionID)
            }
        }
        // If a session is already open, this is a re-appear after a temporary
        // disappearance: the connection + session + event subscription are
        // still valid. Restart the RESTARTABLE status watcher (P2-3); do NOT
        // re-create the event task — the stream cannot be re-iterated, and
        // cancelling it would leave the screen permanently unsubscribed.
        if openedSessionID != nil {
            startStatusWatcher()
            return
        }
        // Operation fence: a Retry (or any later recovery) supersedes this open,
        // so a late completion of THIS attempt can never overwrite its state.
        // A failed open that is still the current attempt ends the transcript
        // signpost as failed (a superseded attempt leaves it to the newer one).
        let token = beginOperation()
        guard await connectAndOpen(fencedBy: token) else {
            if isCurrent(token) { transcriptOpenInterval?.end(.failed) }
            return
        }
        // Adopt the gateway's replay epoch on first open so a LATER reconnect
        // actually replays (M6: the engine adopts on its first call and
        // replays on the next after a reconnect). Nothing is watermarked yet,
        // so this surfaces no notice on a normal open.
        do {
            let outcomes = try await session.replay.replayAfterReconnect()
            guard isCurrent(token) else { return }
            if let notice = Self.replayNotice(outcomes, openSessionID: openedSessionID) {
                replayNotice = notice
            }
        } catch {
            // Non-fatal: if the first adoption fails (e.g. transient drop
            // during open), the next reconnect will retry it.
        }
    }

    /// Connect the socket, then ensure the session is open and the event +
    /// status subscriptions are live. Returns true only when a session is open
    /// AND subscriptions exist — `.ready` is NEVER set without them (P1-5).
    /// Shared by `start()` (initial open) and `reconnect()`/`reauthenticate()`
    /// (recovery), so an initially-failed-open conversation recovers to a
    /// WORKING composer instead of an enabled-but-dead one.
    private func connectAndOpen(fencedBy token: Int) async -> Bool {
        phase = .connecting
        let connectStartedAt = ContinuousClock.now
        SessionLifecycleLog.openStarted()
        do {
            try await session.connect()
        } catch {
            guard isCurrent(token) else { return false }
            SessionLifecycleLog.openFailed(
                SessionLifecycleLog.failureKind(for: error),
                durationMs: SessionLifecycleLog.milliseconds(since: connectStartedAt))
            classifyConnectFailure(error)
            return false
        }
        guard isCurrent(token) else { return false }
        return await ensureOpenAndSubscribed(fencedBy: token)
    }

    // MARK: Open timeout (TestFlight: infinite spinner on resume)

    /// True when the open has been pending past `openTimeout`: the session is
    /// still not open, or its history is still loading with nothing rendered.
    /// Derived, so a late success clears it without any extra bookkeeping.
    /// Terminal failures win in the banner selector.
    public var isOpenTimedOut: Bool {
        openTimeoutFired && (openedSessionID == nil || showsHistoryLoadingPlaceholder)
    }

    /// True once the durable session is open on the gateway.
    public var hasOpenedSession: Bool { openedSessionID != nil }

    /// (Re)start the open-timeout timer. Clears any previous fired state.
    private func armOpenWatchdog() {
        openWatchdog?.cancel()
        openTimeoutFired = false
        let timeout = openTimeout
        let armedAt = ContinuousClock.now
        openWatchdog = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled, let self else { return }
            self.openTimeoutFired = true
            // Still pending past the bound: this open is a timeout failure.
            // The transcript-open signpost ends as failed (first end wins, so
            // a later success does not re-record it) and the lifecycle log
            // gets the closed `timeout` kind.
            guard self.isOpenTimedOut else { return }
            self.transcriptOpenInterval?.end(.failed)
            SessionLifecycleLog.openFailed(
                .timeout, durationMs: SessionLifecycleLog.milliseconds(since: armedAt))
        }
    }

    /// Retry after a timed-out or failed open. Starts a NEW operation (which
    /// fences any still-parked earlier attempt) and re-runs the open against
    /// the current state: connect + resume when the session was never opened,
    /// or the authoritative history refetch when the open landed but history
    /// is still loading. Ends in `.ready` or an actionable phase, never a
    /// silent loading state.
    public func retryOpen() async {
        armOpenWatchdog()
        await reconnect()
    }

    /// Idempotent open + subscribe: open (create/resume) the session if none
    /// is open, and start the event + status subscriptions. Returns true only
    /// when both are live; on failure classifies and returns false.
    ///
    /// t_e77c614c: when fenced by a recovery operation's token, a superseded
    /// open never applies its session result or flips `.ready` — the newer
    /// operation owns the screen state. `nil` (initial `start()`) fences
    /// nothing, matching the pre-existing behavior.
    private func ensureOpenAndSubscribed(fencedBy token: Int? = nil) async -> Bool {
        if openedSessionID == nil {
            phase = .opening
            let openStartedAt = ContinuousClock.now
            do {
                if let sessionID {
                    // t_8401d3c3: declare the client's last applied event id on
                    // every (re)subscribe so the resume point travels with the
                    // subscription itself. #230: every chat opens from the
                    // omit-messages skeleton and the first REST page.
                    let (resumed, paged) = try await resumeOpeningSession(
                        sessionID: sessionID, lastEventID: lastAppliedEventID)
                    guard isCurrent(token) else { return false }
                    if paged {
                        enterPagedHistory(fromSkeleton: true, skeletonMessageCount: resumed.messageCount)
                    }
                    settleRefreshArmed = false
                    openedSessionID = resumed.sessionID
                    openedStoredSessionID = Self.durableSessionID(
                        listedSessionID: sessionID, opened: resumed)
                    applyOpenedSession(resumed)
                } else {
                    // R9-T2: ride the sticky per-device model pick on
                    // session.create — the ONLY wire path for a picker
                    // selection (per-session override,
                    // methods_session.py:50-53). Never config.set.
                    let modelParams = toolingViewModel?.createModelParams
                        ?? (model: nil as String?, provider: nil as String?)
                    let created = try await session.conversation.createSession(
                        title: newChatTitle,
                        profile: route.profileSlug.rawValue,
                        model: modelParams.model,
                        provider: modelParams.provider,
                        cols: nil
                    )
                    guard isCurrent(token) else { return false }
                    settleRefreshArmed = false
                    openedSessionID = created.sessionID
                    openedStoredSessionID = Self.durableSessionID(
                        listedSessionID: nil, opened: created)
                    applyOpenedSession(created)
                }
            } catch {
                guard isCurrent(token) else { return false }
                SessionLifecycleLog.openFailed(
                    SessionLifecycleLog.failureKind(for: error),
                    durationMs: SessionLifecycleLog.milliseconds(since: openStartedAt))
                classifyOpenFailure(error)
                return false
            }
            SessionLifecycleLog.openSucceeded(
                durationMs: SessionLifecycleLog.milliseconds(since: openStartedAt))
        }
        startEventSubscription()
        startStatusWatcher()
        // R9-T1 rework: reconnect-restore — after (re)opening + subscribing,
        // pull `approval.pending` so a banner whose push event was missed
        // while detached is restored (fail-soft inside the VM; deduped
        // against any banner that did arrive).
        // Capture only the approval child: an unanswered `approval.pending`
        // read must not keep a popped conversation alive.
        let approvals = approvalViewModel
        Task { await approvals?.restorePendingApprovals() }
        phase = .ready
        if sessionID == nil { transcriptOpenInterval?.end(variant: .empty) } // new chat: nothing to render
        return true
    }

    /// #188 / #230: `session.resume` for the open. With a pager, the resume
    /// always asks for the `omit_messages` skeleton (a few KB, no display
    /// history), so a chat whose full frame runs to megabytes never races the
    /// open watchdog. A skeleton without rows always opens paged
    /// (`paged == true`): the first REST page decides whether older rows exist
    /// ("Load earlier"). The skeleton's `message_count` is not trusted for that
    /// decision, because Hermes counts only the newest compression segment
    /// there. If that first page fails, the chat falls back to
    /// `session.history` (see `refetchHistoryOnce`). A gateway that ignores the
    /// flag returns its rows, which apply exactly as before. The caller applies
    /// paged mode only after its fence check.
    /// Without a pager the full resume is unchanged, and a 4130 rethrows and
    /// surfaces the long-chat open message.
    private func resumeOpeningSession(
        sessionID: String,
        lastEventID: Int?
    ) async throws -> (session: ConversationSession, paged: Bool) {
        guard historyPager != nil else {
            let resumed = try await session.conversation.resumeSession(
                sessionID: sessionID,
                lastEventID: lastEventID,
                profile: route.profileSlug.rawValue
            )
            return (resumed, false)
        }
        let resumed = try await session.conversation.resumeSession(
            sessionID: sessionID,
            lastEventID: lastEventID,
            profile: route.profileSlug.rawValue,
            omitMessages: true
        )
        let paged = resumed.messages.isEmpty
        return (resumed, paged)
    }

    /// Re-adopt the runtime session id after the transport reconnects. The
    /// stored id identifies the durable conversation; the runtime id returned
    /// by `session.resume` is what subsequent RPCs must use. Keep the current
    /// transcript intact while refreshing that transport identity.
    private func resumeOpenedSession(fencedBy token: Int) async -> Bool? {
        guard isCurrent(token) else { return nil }
        guard let durableID = resolvedSessionID else {
            classifyOpenFailure(ConversationError.sessionNotFound("missing durable session id"))
            return nil
        }
        // A newer recovery takes ownership of any lifecycle events already
        // consumed by an in-flight recovery. The old operation is fenced from
        // applying them, and `session.resume` may suppress duplicate open
        // requests, so resetting here would lose prompts permanently.
        if runtimeResumeToken == nil {
            runtimeResumePromptEvents.removeAll(keepingCapacity: true)
            runtimeResumePromptEventBytes = 0
            runtimeResumePromptEventCountsBySession.removeAll(keepingCapacity: true)
            runtimeResumePromptEventBytesBySession.removeAll(keepingCapacity: true)
            runtimeResumePromptOverflowedSessionIDs.removeAll(keepingCapacity: true)
        }
        runtimeResumeToken = token
        runtimeResumeTargetSessionID = nil
        do {
            // A runtime id may have been reaped since the last connection.
            // Its event sequence is not safe to send as the new resume cursor.
            let (resumed, paged) = try await resumeOpeningSession(
                sessionID: durableID, lastEventID: nil)
            guard isCurrent(token) else {
                clearRuntimeResumePromptBuffer(ownedBy: token)
                return nil
            }
            let previousRuntimeID = openedSessionID
            let runtimeIDChanged = previousRuntimeID != resumed.sessionID
            if runtimeIDChanged, runtimeResumeToken == token {
                runtimeResumeTargetSessionID = resumed.sessionID
            }
            if runtimeIDChanged { lastAppliedEventID = nil }
            if paged && !isPagedHistory {
                enterPagedHistory(fromSkeleton: true, skeletonMessageCount: resumed.messageCount)
            }
            // Adopt the new runtime identity before the actor hop below. The
            // existing event stream remains live, and `apply(_:)` filters by
            // this ID; updating first prevents new-runtime events from being
            // consumed while the view model still accepts only the old ID.
            openedSessionID = resumed.sessionID
            openedStoredSessionID = Self.durableSessionID(
                listedSessionID: durableID, opened: resumed)
            bindSessionScopedViewModels(to: resumed.sessionID)
            startStatusWatcher()
            if runtimeIDChanged {
                let staleRuntimeIDs = Set([previousRuntimeID, resumed.sessionID].compactMap { $0 })
                await session.replay.clearWatermarks(for: staleRuntimeIDs)
                guard isCurrent(token) else {
                    clearRuntimeResumePromptBuffer(ownedBy: token)
                    return nil
                }
            }
            let (bufferedPromptEvents, promptBufferOverflowed) = takeRuntimeResumePromptEvents(ownedBy: token)
            for event in bufferedPromptEvents where event.sessionID == resumed.sessionID {
                apply(event)
            }
            if promptBufferOverflowed {
                integrityNotice = "A gateway prompt arrived during reconnect but could not be retained. Reconnect again to check for pending requests."
            }
            return runtimeIDChanged || paged
        } catch {
            clearRuntimeResumePromptBuffer(ownedBy: token)
            guard isCurrent(token) else { return nil }
            classifyOpenFailure(error)
            return nil
        }
    }

    private static let maxRuntimeResumePromptEvents = 64
    private static let maxRuntimeResumePromptEventBytes = 2 << 20
    // Traffic from another chat must not consume the entire reconnect slice.
    // A target session can still use the full global budget when its lifecycle
    // events arrive in one burst.
    private static let maxRuntimeResumePromptEventsPerSession = 16
    private static let maxRuntimeResumePromptEventBytesPerSession = 512 << 10

    private func isRuntimeResumePromptLifecycleEvent(_ event: ConversationEvent) -> Bool {
        switch event {
        case .serverRequest, .approvalRequested, .requestCancelled:
            return true
        default:
            return false
        }
    }

    private func clearRuntimeResumePromptBuffer(ownedBy token: Int) {
        guard runtimeResumeToken == token else { return }
        runtimeResumeToken = nil
        runtimeResumeTargetSessionID = nil
        runtimeResumePromptEvents.removeAll(keepingCapacity: true)
        runtimeResumePromptEventBytes = 0
        runtimeResumePromptEventCountsBySession.removeAll(keepingCapacity: true)
        runtimeResumePromptEventBytesBySession.removeAll(keepingCapacity: true)
        runtimeResumePromptOverflowedSessionIDs.removeAll(keepingCapacity: true)
    }

    private func takeRuntimeResumePromptEvents(ownedBy token: Int) -> ([ConversationEvent], Bool) {
        guard runtimeResumeToken == token else { return ([], false) }
        let targetSessionID = runtimeResumeTargetSessionID
        let overflowed = targetSessionID.map(runtimeResumePromptOverflowedSessionIDs.contains) ?? false
        // Never apply a partial lifecycle prefix. If this session overflowed,
        // dropping the whole slice avoids leaving a request visible after its
        // cancellation was discarded.
        let events = overflowed ? [] : runtimeResumePromptEvents
        runtimeResumeToken = nil
        runtimeResumeTargetSessionID = nil
        runtimeResumePromptEvents.removeAll(keepingCapacity: true)
        runtimeResumePromptEventBytes = 0
        runtimeResumePromptEventCountsBySession.removeAll(keepingCapacity: true)
        runtimeResumePromptEventBytesBySession.removeAll(keepingCapacity: true)
        runtimeResumePromptOverflowedSessionIDs.removeAll(keepingCapacity: true)
        return (events, overflowed)
    }

    private func bufferRuntimeResumePromptEvent(_ event: ConversationEvent) {
        guard let sessionID = event.sessionID,
              !runtimeResumePromptOverflowedSessionIDs.contains(sessionID) else { return }
        let byteCount = String(reflecting: event).utf8.count
        let sessionEventCount = runtimeResumePromptEventCountsBySession[sessionID, default: 0]
        let sessionByteCount = runtimeResumePromptEventBytesBySession[sessionID, default: 0]
        guard runtimeResumePromptEvents.count < Self.maxRuntimeResumePromptEvents,
              byteCount <= Self.maxRuntimeResumePromptEventBytes,
              runtimeResumePromptEventBytes <= Self.maxRuntimeResumePromptEventBytes - byteCount,
              sessionEventCount < Self.maxRuntimeResumePromptEventsPerSession,
              byteCount <= Self.maxRuntimeResumePromptEventBytesPerSession,
              sessionByteCount <= Self.maxRuntimeResumePromptEventBytesPerSession - byteCount else {
            runtimeResumePromptOverflowedSessionIDs.insert(sessionID)
            return
        }
        runtimeResumePromptEvents.append(event)
        runtimeResumePromptEventBytes += byteCount
        runtimeResumePromptEventCountsBySession[sessionID] = sessionEventCount + 1
        runtimeResumePromptEventBytesBySession[sessionID] = sessionByteCount + byteCount
    }

    /// #188: switch the transcript to paged loading. Resets the paging cursor
    /// and the older-page state; the caller's next authoritative refetch
    /// loads the newest page through the pager. #230: `fromSkeleton` marks an
    /// open from the omit-messages skeleton. Its long-chat notice waits for the
    /// first page to prove older rows exist, and a paging failure may fall back
    /// to `session.history` unless the skeleton reports at least
    /// `pagedProbeFallbackLimit` rows.
    private func enterPagedHistory(fromSkeleton: Bool = false, skeletonMessageCount: Int = 0) {
        guard historyPager != nil else { return }
        isPagedHistory = true
        pagedNextOffset = 0
        pagedOlderPageCount = 0
        pagedGeneration &+= 1
        hasOlderHistory = false
        olderHistoryError = nil
        oversizedFrameSeen = false
        // #230: a skeleton open shows the long-chat notice only once the
        // first page proves older rows exist (see refetchHistoryOnce).
        pagedHistoryNotice = fromSkeleton ? nil : Self.pagedHistoryNoticeCopy
        pagedProbeFallbackAllowed = fromSkeleton && skeletonMessageCount < Self.pagedProbeFallbackLimit
    }

    /// #230: leave paged mode after the skeleton's first REST page failed,
    /// so the next authoritative refetch reads `session.history` as before.
    private func leavePagedHistory() {
        isPagedHistory = false
        pagedProbeFallbackAllowed = false
        pagedNextOffset = 0
        pagedOlderPageCount = 0
        pagedGeneration &+= 1
        hasOlderHistory = false
        olderHistoryError = nil
        pagedHistoryNotice = nil
    }

    /// #188: the session's durable id for the REST path. Mirrors
    /// `durableSessionID` (listed ?? stored ?? runtime); the open session already
    /// resolved it into `openedStoredSessionID`.
    private func pagedSessionKey(runtimeID: String) -> String {
        openedStoredSessionID ?? runtimeID
    }

    /// t_e77c614c — whether `token` still names the newest operation. A `nil`
    /// token (unfenced caller, e.g. the initial `start()`) is always current.
    private func isCurrent(_ token: Int?) -> Bool {
        guard let token else { return true }
        return token == operationGeneration
    }

    // MARK: Operation fencing (t_e77c614c)

    /// Begins a tracked async recovery operation and returns its generation
    /// token used to fence settlement against newer overlapping operations.
    /// Mirrors `OnboardingViewModel.beginOperation()`.
    private func beginOperation() -> Int {
        operationGeneration += 1
        return operationGeneration
    }

    /// Explicit user action: reconnect after a transient drop, then run the M6
    /// replay hydration. The UI calls this from the reconnect banner.
    ///
    /// P1-5: a reconnect after an INITIAL connect/open failure must actually
    /// (re)open the session + (re)start subscriptions before it can be called
    /// ready — never set `.ready` with no session and a dead composer. When a
    /// session IS already open (mid-stream drop), resume its durable identity
    /// before replay so a gateway replacement runtime ID is adopted without
    /// replacing the transcript or restarting the single-subscriber event task.
    ///
    /// t_e77c614c: generation-fenced — a superseded recovery (user retapped
    /// reconnect, or re-auth started while a reconnect was in flight) never
    /// settles observable state; its stale completion is silently dropped.
    public func reconnect() async {
        let token = beginOperation()
        phase = .reconnecting
        SessionLifecycleLog.reconnectStarted()
        do {
            try await session.connect()
        } catch {
            SessionLifecycleLog.reconnectFailed(SessionLifecycleLog.failureKind(for: error))
            guard token == operationGeneration else { return }
            phase = .disconnected
            errorMessage = Self.nonSecret(error)
            return
        }
        guard isCurrent(token) else { return }
        SessionLifecycleLog.reconnectStep(.connected)
        var refreshHistoryAfterRecovery = false
        var resumedExistingSession = false
        if openedSessionID == nil {
            // Initial connect/open failure recovery (P1-5): the session was
            // never opened and subscriptions never started — open + subscribe
            // before the connection can be called ready.
            guard await ensureOpenAndSubscribed(fencedBy: token) else { return }
        } else {
            // A reconnect can replace the gateway's runtime session id. Resume
            // the durable conversation before replay or any later prompt RPC.
            guard let refresh = await resumeOpenedSession(fencedBy: token) else { return }
            refreshHistoryAfterRecovery = refresh
            resumedExistingSession = true
        }
        SessionLifecycleLog.reconnectStep(.resumed)
        await runReplayHydration(fencedBy: token)
        guard token == operationGeneration else { return }
        SessionLifecycleLog.reconnectStep(.replayed)
        if refreshHistoryAfterRecovery, let sessionID = openedSessionID {
            await refetchAuthoritativeHistory(sessionID: sessionID, fencedBy: token)
            guard token == operationGeneration else { return }
        }
        if resumedExistingSession {
            await approvalViewModel?.restorePendingApprovals()
            guard token == operationGeneration else { return }
        }
        phase = .ready
        SessionLifecycleLog.reconnectStep(.ready)
    }

    /// Explicit user action after a 4401 close (M11 — NEVER silent retry).
    /// Re-authenticates with a fresh ticket, resumes the durable chat identity,
    /// then replays and refreshes history as needed.
    ///
    /// t_e77c614c: generation-fenced (same semantics as `reconnect()`).
    public func reauthenticate() async {
        let token = beginOperation()
        phase = .reconnecting
        do {
            try await session.reauthenticate()
        } catch {
            guard token == operationGeneration else { return }
            phase = .authRequired
            errorMessage = Self.nonSecret(error)
            return
        }
        guard isCurrent(token) else { return }
        var refreshHistoryAfterRecovery = false
        var resumedExistingSession = false
        if openedSessionID == nil {
            guard await ensureOpenAndSubscribed(fencedBy: token) else { return }
        } else {
            // Re-authentication issues a fresh transport ticket, so refresh
            // the runtime session id before replaying or accepting new turns.
            guard let refresh = await resumeOpenedSession(fencedBy: token) else { return }
            refreshHistoryAfterRecovery = refresh
            resumedExistingSession = true
        }
        await runReplayHydration(fencedBy: token)
        guard token == operationGeneration else { return }
        if refreshHistoryAfterRecovery, let sessionID = openedSessionID {
            await refetchAuthoritativeHistory(sessionID: sessionID, fencedBy: token)
            guard token == operationGeneration else { return }
        }
        if resumedExistingSession {
            await approvalViewModel?.restorePendingApprovals()
            guard token == operationGeneration else { return }
        }
        phase = .ready
    }

    /// Submit a prompt. Requires an open session and no in-flight turn.
    /// R10-T1: pending attachments were staged on the gateway at PICK time
    /// (`stageAttachment` — the wire attach calls run before submit, exactly
    /// the gateway's designed order since `image.attach_bytes`/`pdf.attach`
    /// queue onto the session for the NEXT `prompt.submit`,
    /// methods_prompt.py:1163+); submit carries the composed text with the
    /// staged refs appended. Attach-only sends (empty text) are valid.
    /// R10-T4: a NEW user turn cuts any spoken reply first — the client-side
    /// mirror of `mark_speech_interrupted` (server.py:17191: the gateway cuts
    /// its own TTS when a new user turn arrives; here the iOS TTS is local,
    /// so the cut is local too).
    /// Canonical Bot Chat/mention preparation hook supplied by AppEnvironment.
    /// Ordinary chat keeps this behavior; skill dispatch runs the expanded
    /// model-facing text through the same preparation boundary.
    public var prepareBotDraft: ((String, String) -> BotConversationDraft)?
    public private(set) var botDraftNotice: String?

    ///
    /// Slash-command parity: a leading slash is routed through the Fleet
    /// command router (native action / picker / rpc / backend exec), never
    /// submitted as ordinary chat. Failed or unavailable commands leave the
    /// draft editable.
    @discardableResult
    public func send(_ text: String) async -> Bool {
        if isVoiceModeEnabled {
            await voice.stopSpeaking()
            await speechQueue.drain()
            speechChunker.reset()
        }
        guard let sid = openedSessionID,
              !isStreaming,
              phase == .ready || phase == .streaming else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !pendingAttachments.isEmpty else { return false }

        // A leading slash is a deliberate command invocation.
        if let invocation = Self.parseSlashInvocation(in: text) {
            return await routeCommand(
                name: invocation.name,
                argument: invocation.argument,
                sessionID: sid)
        }
        if Self.isSlashPrefixed(text) {
            commandSuggestionError = "Enter a command after /, or remove / to send ordinary chat."
            return false
        }

        return await sendPrepared(modelText: trimmed, displayText: trimmed, sessionID: sid)
    }

    // MARK: - Hermes command routing (slash parity)

    /// Where the composer should navigate after a command produced a new
    /// session (used by /new, /branch, /fork).
    public private(set) var commandNavigation: CommandNavigation?
    public enum CommandNavigation: Equatable, Sendable {
        /// Push a fresh conversation (same route). It creates its own session
        /// on open, like Fleet's New Chat; `title` rides on `session.create`.
        case newConversation(title: String?)
        /// Open Fleet's native model picker.
        case modelPicker
        /// Open Fleet's native sessions list (Chats tab).
        case sessionsList
    }

    /// Text the composer should adopt (prefill directives). Editable; never
    /// auto-submitted.
    public private(set) var prefillText: String?

    /// Render a command result row into the transcript as a system/output
    /// row (used by exec output, status output, notices).
    private func appendCommandRow(_ text: String) {
        appendRow(.init(id: nextRowID(), kind: .system, text: text))
    }

    /// Route one parsed slash invocation through the fulfillment rule:
    /// native Fleet action → picker → dedicated RPC → backend exec.
    private func routeCommand(name: String, argument: String, sessionID sid: String) async -> Bool {
        await routeCommandRouted(name: name, argument: argument, sessionID: sid, aliasDepth: 0)
    }

    private func routeCommandRouted(name: String, argument: String, sessionID sid: String, aliasDepth: Int) async -> Bool {
        commandSuggestionError = nil
        prefillText = nil
        // The gateway is the source of truth for existence/aliases/disposition.
        // Fetch the catalog once per session if the composer has not already
        // loaded it (fail-soft: routing falls back to the typed token).
        if commandCatalog == nil {
            commandCatalog = try? await slashCommands.catalog(sessionID: sid)
        }
        let typedKey = "/" + name.lowercased()
        let canonicalToken = commandCatalog?.canonicalForm(of: typedKey) ?? typedKey
        let canonicalName = String(canonicalToken.dropFirst())
        // Disposition lives on the catalog rows (folded from the wire
        // commands map at decode time) — resolve via canonical, then typed.
        let disposition = commandCatalog?.commands
            .first { $0.text.lowercased() == canonicalToken.lowercased() }?.desktopDisposition
            ?? commandCatalog?.commands
            .first { $0.text.lowercased() == typedKey }?.desktopDisposition
        let surface = FleetCommandRouter.surface(
            for: canonicalName,
            desktopDisposition: disposition)
        switch surface {
        case .action(let action):
            return await runNativeAction(action, argument: argument, sessionID: sid)
        case .picker(let picker):
            return await runPicker(picker, argument: argument, sessionID: sid)
        case .rpc(let rpc):
            return await runRPC(rpc, argument: argument, sessionID: sid)
        case .exec:
            return await runBackendCommand(
                name: name,
                canonicalName: canonicalName,
                argument: argument,
                sessionID: sid,
                aliasDepth: aliasDepth)
        case .unavailable(let reason):
            let slash = "/" + canonicalName
            commandSuggestionError = "\(slash) \(reason.message)"
            return false
        }
    }

    /// /new, /steer, /stop, /title, /branch, /help.
    private func runNativeAction(_ action: FleetCommandAction, argument: String, sessionID sid: String) async -> Bool {
        switch action {
        case .new:
            // A new chat must feel exactly like Fleet's own New Chat: push a
            // fresh conversation that creates a genuinely new Hermes session
            // in its own open (with Hermes' optional naming semantics via
            // `title`), never submit "/new" as model text. #228: it carries
            // no session id, so it never resumes one — a session that is gone
            // from the gateway cannot dead-end the new chat, and its Retry
            // can only create again.
            commandNavigation = .newConversation(title: argument.isEmpty ? nil : argument)
            return true
        case .steer:
            let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                commandSuggestionError = "Usage: /steer <guidance> — injects guidance after the next tool call."
                return false
            }
            // The tooling seam is authoritative: session.steer on the exact
            // active session; no new user turn, no duplicate RPC client.
            guard let tooling = toolingViewModel else {
                commandSuggestionError = "Steering is not available on this session."
                return false
            }
            await tooling.steer(text: trimmed)
            commandNavigation = nil
            return true
        case .stop:
            // Desktop semantics: interrupt the active turn, then clean up
            // background processes (process.stop). No fake success when one
            // half fails; safe when nothing is running.
            var lines: [String] = []
            if isStreaming {
                do {
                    let result = try await session.conversation.interrupt(sessionID: sid)
                    if result.isInterrupted {
                        finalizeStreamingRow()
                        isStreaming = false
                        phase = .ready
                        await persistTranscript()
                        lines.append("Stopped the active turn.")
                    } else {
                        lines.append("No active turn to stop.")
                    }
                } catch {
                    lines.append("Could not stop the active turn: \(Self.nonSecret(error))")
                }
            } else {
                lines.append("No active turn to stop.")
            }
            do {
                let stopped = try await slashCommands.stopProcesses(sessionID: sid)
                if stopped > 0 {
                    lines.append("Stopped \(stopped) background process\(stopped == 1 ? "" : "es").")
                }
            } catch SlashCommandError.unsupportedCapability {
                // Older gateway without process.stop — honest partial state.
                lines.append("Background process cleanup is unavailable on this gateway.")
            } catch {
                lines.append("Could not stop background processes: \(Self.nonSecret(error))")
            }
            appendCommandRow(lines.joined(separator: "\n"))
            return true
        case .title:
            let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                commandSuggestionError = "Usage: /title <name> — renames the current session."
                return false
            }
            if let resolved = await toolingViewModel?.rename(title: trimmed) {
                sessionTitle = resolved
                return true
            }
            commandSuggestionError = "Could not rename this session."
            return false
        case .branch:
            guard let branch = await toolingViewModel?.fork(name: argument.isEmpty ? nil : argument) else {
                commandSuggestionError = "Could not branch this session."
                return false
            }
            forkedSession = branch
            return true
        case .help:
            appendCommandRow(commandHelpText)
            return true
        }
    }

    /// `/model`, `/resume`, `/sessions`, `/switch`.
    private func runPicker(_ picker: FleetCommandPicker, argument: String, sessionID sid: String) async -> Bool {
        switch picker {
        case .model:
            // Typed arguments are honored when the exact model id matches a
            // live choice; otherwise Fleet's native picker stays the surface.
            // The sticky-local rule is preserved: `select` persists per-device
            // and rides the NEXT session.create — never a config write.
            let trimmed = argument.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let tooling = toolingViewModel {
                var choices = tooling.modelChoices ?? []
                if choices.isEmpty {
                    choices = (try? await tooling.liveModelChoices(sessionID: sid)) ?? []
                }
                if let match = choices.first(where: { $0.model.lowercased() == trimmed.lowercased() }) {
                    tooling.select(match)
                    appendCommandRow(Self.modelPickConfirmation(match.model, currentModel: sessionModel))
                    return true
                }
                commandSuggestionError = "No model named \"\(trimmed)\" — opening the model picker."
                commandNavigation = .modelPicker
                return true
            }
            commandNavigation = .modelPicker
            return true
        case .sessions:
            commandNavigation = .sessionsList
            return true
        }
    }

    /// What `/model <name>` says. The pick applies to new chats started on
    /// this phone; Hermes keeps an existing chat on its own model, so the old
    /// "for this session" wording promised a switch that never happened.
    static func modelPickConfirmation(_ model: String, currentModel: String?) -> String {
        let current = currentModel?
            .split(separator: "·").first
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .flatMap { $0.isEmpty ? nil : $0 }
        if let current {
            return "New chats on this phone will use \(model). This chat stays on \(current)."
        }
        return "New chats on this phone will use \(model). This chat keeps its own model."
    }

    /// `/status` — session.status via the history seam (structured output,
    /// never raw JSON).
    private func runRPC(_ rpc: FleetCommandRPC, argument: String, sessionID sid: String) async -> Bool {
        switch rpc {
        case .status:
            do {
                let status = try await session.history.fetchSessionStatus(sessionID: sid)
                appendCommandRow(status.rawOutput)
                return true
            } catch {
                commandSuggestionError = "Could not read session status: \(Self.nonSecret(error))"
                return false
            }
        }
    }

    /// Backend-owned execution: `slash.exec` → `command.dispatch` fallback
    /// (the Desktop-verified flow), interpreted by the shared dispatch
    /// interpreter with alias redispatch and cycle protection.
    private func runBackendCommand(name: String, canonicalName: String, argument: String, sessionID sid: String, aliasDepth: Int) async -> Bool {
        let execution: HermesSlashExecution
        do {
            execution = try await slashCommands.execute(
                sessionID: sid,
                command: "/\(name) \(argument)".trimmingCharacters(in: .whitespaces))
        } catch SlashCommandError.unknownDispatchType(let type) {
            let message = SlashCommandError.unknownDispatchType(type).errorDescription ?? "Unknown response."
            commandSuggestionError = message
            appendCommandRow(message)
            return true
        } catch SlashCommandError.commandUnavailable {
            commandSuggestionError = "/\(name) is no longer available on this gateway. Refresh and try again."
            return false
        } catch {
            // command.dispatch fallback (Desktop: slash.exec timeout/route-noise
            // falls back to command.dispatch; keep the worker error when the
            // fallback adds nothing).
            do {
                let dispatch = try await slashCommands.dispatch(
                    sessionID: sid,
                    name: name,
                    argument: argument)
                return await interpret(dispatch: dispatch, name: name, canonicalName: canonicalName, argument: argument, sessionID: sid, aliasDepth: aliasDepth)
            } catch SlashCommandError.unknownDispatchType(let type) {
                let message = "This Hermes command returned a response this version of Fleet does not understand (type \(type))."
                commandSuggestionError = message
                appendCommandRow(message)
                return true
            } catch let error as SlashCommandError {
                commandSuggestionError = Self.nonSecret(error)
                return false
            } catch {
                commandSuggestionError = "Command failed: \(Self.nonSecret(error))"
                return false
            }
        }
        return await interpret(execution: execution, name: name, canonicalName: canonicalName, argument: argument, sessionID: sid, aliasDepth: aliasDepth)
    }

    /// The shared dispatch interpreter for structured directives (alias /
    /// exec / plugin / send / skill / prefill), with alias cycle protection.
    private func interpret(
        execution: HermesSlashExecution? = nil,
        dispatch: HermesCommandDispatch? = nil,
        name: String,
        canonicalName: String,
        argument: String,
        sessionID sid: String,
        aliasDepth: Int = 0
    ) async -> Bool {
        // Normalize: slash.exec may embed a dispatch.
        guard let directive = dispatch ?? execution?.dispatch else {
            // Plain worker output.
            let out = execution?.output ?? "(no output)"
            let warning = execution?.warning
            appendCommandRow(warning.map { "warning: \($0)\n\(out)" } ?? out)
            return true
        }
        return await interpretDirective(directive, name: name, canonicalName: canonicalName, argument: argument, sessionID: sid, aliasDepth: aliasDepth)
    }

    private func interpretDirective(
        _ directive: HermesCommandDispatch,
        name: String,
        canonicalName: String,
        argument: String,
        sessionID sid: String,
        aliasDepth: Int = 0
    ) async -> Bool {
        switch directive {
        case .exec(let output, let warning):
            let out = output ?? "(no output)"
            appendCommandRow(warning.map { "warning: \($0)\n\(out)" } ?? out)
            return true
        case .plugin(let output):
            appendCommandRow(output ?? "(no output)")
            return true
        case .alias(let target):
            // Resolve/redispatch safely with cycle/depth protection.
            guard aliasDepth < 5 else {
                appendCommandRow("/\(name): alias chain too deep — refusing to continue.")
                return true
            }
            let targetName = target.hasPrefix("/") ? String(target.dropFirst()) : target
            return await routeCommandRouted(
                name: targetName,
                argument: argument,
                sessionID: sid,
                aliasDepth: aliasDepth + 1)
        case .send(let message, let display, let notice):
            if let notice, !notice.isEmpty {
                appendCommandRow(notice)
            }
            return await sendPrepared(
                modelText: message,
                displayText: display ?? "/" + name + (argument.isEmpty ? "" : " " + argument),
                sessionID: sid)
        case .skill(let message, let display):
            return await sendPrepared(
                modelText: message,
                displayText: display ?? "/" + name + (argument.isEmpty ? "" : " " + argument),
                sessionID: sid)
        case .prefill(let message, let notice):
            if let notice, !notice.isEmpty {
                appendCommandRow(notice)
            }
            prefillText = message
            return true
        }
    }

    /// `/help` content: the live Fleet-compatible Hermes catalog, never a
    /// hard-coded help string.
    private var commandHelpText: String {
        guard let catalog = commandCatalog else {
            return "Commands are still loading — try again in a moment."
        }
        var lines: [String] = ["Commands"]
        let suggestible = catalog.commands.filter {
            FleetCommandRouter.isSuggestible($0, canon: catalog.canon)
        }
        for row in suggestible where row.kind != .skill {
            lines.append("\(row.text)\(row.description.isEmpty ? "" : " — \(row.description)")")
        }
        let skills = suggestible.filter { $0.kind == .skill }
        if !skills.isEmpty {
            lines.append("")
            lines.append("Skills")
            for row in skills {
                lines.append("\(row.text)\(row.description.isEmpty ? "" : " — \(row.description)")")
            }
        }
        return lines.joined(separator: "\n")
    }


    /// The shared send path for ordinary messages and expanded skill
    /// invocations. Attachments are appended to both representations so the
    /// transcript remains honest while the model receives the staged refs.
    private func sendPrepared(
        modelText: String,
        displayText: String,
        sessionID sid: String,
        includeAttachments: Bool = true
    ) async -> Bool {
        guard !isStreaming,
              phase == .ready || phase == .streaming else { return false }
        let refTexts = includeAttachments ? pendingAttachments.map(\.refText) : []
        let prepared = prepareBotDraft?(modelText, sid) ?? BotConversationDraft(text: modelText)
        botDraftNotice = prepared.notice
        let modelPayload = AttachmentStagingRules.promptAppending(refs: refTexts, to: prepared.text)
        // Ordinary chat uses one representation, so Bot Chat draft preparation
        // remains visible exactly as it was before slash support. Skill turns
        // keep Hermes' compact dispatch display separate from the expanded
        // (and possibly bot-prepared) model text.
        let visibleText = modelText == displayText ? prepared.text : displayText
        let displayPayload = AttachmentStagingRules.promptAppending(refs: refTexts, to: visibleText)
        guard !modelPayload.isEmpty else { return false }
        let submittedAttachmentIDs = includeAttachments
            ? Set(pendingAttachments.map(\.id))
            : []

        appendRow(.init(id: nextRowID(), kind: .user, text: displayPayload))
        // Turn clock: starts at submit — the user waits from HERE, through
        // tools/reasoning, until the turn completes.
        turnStartedAt = Date()
        firstTokenInterval?.end(.cancelled)
        firstTokenInterval = signposts.begin(.firstToken)
        let sendStartedAt = ContinuousClock.now
        SessionLifecycleLog.sendStarted()
        do {
            let submission = try await session.conversation.submitPrompt(sessionID: sid, text: modelPayload)
            SessionLifecycleLog.sendAcknowledged(
                streaming: submission.isStreaming,
                durationMs: SessionLifecycleLog.milliseconds(since: sendStartedAt))
            // The refs were staged successfully at pick time. Keep them in
            // the tray until submit succeeds so a rejected prompt remains
            // retryable with the same attachment references. An upload staged
            // while submitPrompt was in flight belongs to the next draft.
            pendingAttachments.removeAll { submittedAttachmentIDs.contains($0.id) }
            guard submission.isStreaming else {
                // The gateway accepted the prompt without a stream, so no
                // `message.complete` / `.error` will ever arrive for this
                // turn: the clock must settle HERE. Leaving it set pins
                // `isWorking == true` forever (Working-for-Ns spins with no
                // Stop affordance once `phase` is `.ready`, and every action
                // gated on `!isWorking` stays disabled).
                turnStartedAt = nil
                phase = .ready
                firstTokenInterval?.end(.cancelled)
                firstTokenInterval = nil
                return true
            }
        } catch {
            // Same non-completing path for a rejected submission: the event
            // stream carries no terminal frame for a prompt that never
            // started, so classifyTurnFailure alone would leave the turn
            // clock running.
            SessionLifecycleLog.sendFailed(
                SessionLifecycleLog.failureKind(for: error),
                durationMs: SessionLifecycleLog.milliseconds(since: sendStartedAt))
            classifyTurnFailure(error)
            turnStartedAt = nil
            firstTokenInterval?.end(after: error)
            firstTokenInterval = nil
            return false
        }
        return true
    }

    // MARK: Slash-command parity — discovery/composer state

    /// Update the palette for a composer edit. Bare `/` uses the catalog
    /// (filtered to Fleet-suggestible rows, commands ranked ahead of skills
    /// with browsing-usage ordering inside each group); every other
    /// slash-prefixed value uses Hermes' live completer (backend ranking
    /// preserved, query matches never hidden). Requests are canceled and
    /// generation-fenced so an older response can never replace a newer
    /// query's results.
    public func updateSlashSuggestions(for text: String) {
        slashSuggestionTask?.cancel()
        slashSuggestionGeneration += 1
        let generation = slashSuggestionGeneration
        guard let slashText = Self.normalizedSlashInput(text) else {
            isSlashInputActive = false
            commandSuggestions = []
            commandSuggestionError = nil
            isLoadingCommandSuggestions = false
            return
        }
        isSlashInputActive = true
        guard let sessionID = openedSessionID else {
            commandSuggestions = []
            commandSuggestionError = nil
            isLoadingCommandSuggestions = false
            return
        }

        commandSuggestions = []
        commandSuggestionError = nil
        isLoadingCommandSuggestions = true
        let provider = slashCommands
        slashSuggestionTask = Task { [weak self] in
            do {
                var suggestions: [SlashCommandSuggestion]
                if slashText == "/" {
                    let catalog = try await provider.catalog(sessionID: sessionID)
                    guard !Task.isCancelled, let self,
                          generation == self.slashSuggestionGeneration else { return }
                    self.commandCatalog = catalog
                    suggestions = catalog.commands
                        .filter { FleetCommandRouter.isSuggestible($0, canon: catalog.canon) }
                    // Browsing rank: Commands group first, Skills ranked by
                    // live usage (most-used first) within their group — a
                    // browsing-only ordering; a typed query keeps backend
                    // ranking untouched.
                    suggestions = Self.browsingOrdered(suggestions)
                } else {
                    let raw = try await provider.complete(sessionID: sessionID, text: slashText)
                    guard !Task.isCancelled, let self,
                          generation == self.slashSuggestionGeneration else { return }
                    // Typed query = search: keep backend ranking, drop only
                    // aliases and genuinely unavailable rows.
                    let canon = self.commandCatalog?.canon ?? [:]
                    suggestions = raw.filter { FleetCommandRouter.isSuggestible($0, canon: canon) }
                    // Fold catalog metadata (dispositions/argument modes) into
                    // completion rows so the router sees the same picture.
                    if let catalog = self.commandCatalog {
                        suggestions = suggestions.map { row in
                            Self.row(row, enrichedWith: catalog)
                        }
                    }
                }
                guard !Task.isCancelled, let self,
                      generation == self.slashSuggestionGeneration else { return }
                self.commandSuggestions = suggestions
                self.isLoadingCommandSuggestions = false
            } catch is CancellationError {
                // A newer keystroke owns the palette state.
            } catch {
                guard !Task.isCancelled, let self,
                      generation == self.slashSuggestionGeneration else { return }
                self.commandSuggestions = []
                self.commandSuggestionError = Self.nonSecret(error)
                self.isLoadingCommandSuggestions = false
            }
        }
    }

    /// Browsing order for a bare `/`: commands (incl. extensions) first in
    /// backend order, then skills by live usage (desc), A–Z tiebreak —
    /// mirroring Desktop's `rankSkillCommands` browsing behavior.
    private static func browsingOrdered(_ rows: [SlashCommandSuggestion]) -> [SlashCommandSuggestion] {
        let commands = rows.filter { $0.kind != .skill }
        let skills = rows
            .filter { $0.kind == .skill }
            .sorted { lhs, rhs in
                if lhs.usage != rhs.usage { return lhs.usage > rhs.usage }
                return lhs.text.localizedStandardCompare(rhs.text) == .orderedAscending
            }
        return commands + skills
    }

    /// Fold catalog metadata into a completion row (dispositions and
    /// argument modes live only in the catalog's `commands` map).
    private static func row(
        _ row: SlashCommandSuggestion,
        enrichedWith catalog: HermesCommandCatalog
    ) -> SlashCommandSuggestion {
        let key = row.text.lowercased()
        let canonicalKey = catalog.canon[key] ?? key
        guard let meta = catalog.commandMeta[canonicalKey] ?? catalog.commandMeta[key] else { return row }
        return SlashCommandSuggestion(
            text: row.text,
            display: row.display,
            description: row.description,
            kind: row.kind,
            argumentMode: meta.argumentMode ?? row.argumentMode,
            canonical: row.canonical,
            desktopDisposition: meta.desktopDisposition ?? row.desktopDisposition,
            usage: row.usage)
    }

    /// Insert a selected command token while retaining any argument suffix
    /// already typed. The view restores focus after calling this. Selection
    /// never auto-executes: the token lands in the composer for argument
    /// entry.
    public func selectedCommandText(_ suggestion: SlashCommandSuggestion, replacing text: String) -> String {
        let leading = String(text.prefix(while: { $0.isWhitespace }))
        let body = String(text.dropFirst(leading.count))
        guard body.first == "/" else { return text }
        let suffix = body.drop(while: { !$0.isWhitespace })
        return leading + suggestion.text + (suffix.isEmpty ? " " : String(suffix))
    }

    /// Dismiss the slash palette without touching the composer text.
    public func clearSlashSuggestions() {
        slashSuggestionTask?.cancel()
        slashSuggestionGeneration += 1
        commandSuggestions = []
        commandSuggestionError = nil
        isLoadingCommandSuggestions = false
        isSlashInputActive = false
    }

    private struct SlashInvocation {
        let name: String
        let argument: String
    }

    private static func normalizedSlashInput(_ text: String) -> String? {
        let leading = text.drop(while: { $0.isWhitespace })
        guard leading.first == "/" else { return nil }
        return String(leading)
    }

    private static func isSlashPrefixed(_ text: String) -> Bool {
        normalizedSlashInput(text) != nil
    }

    /// Parses only the first command token. The syntactic separator is
    /// removed, while intentional internal/trailing argument whitespace is
    /// preserved, so Hermes receives the user's argument text exactly.
    private static func parseSlashInvocation(in text: String) -> SlashInvocation? {
        guard let normalized = normalizedSlashInput(text), normalized.count > 1 else { return nil }
        let afterSlash = normalized.dropFirst()
        let boundary = afterSlash.firstIndex(where: { $0.isWhitespace })
        let rawName: String
        let argument: String
        if let boundary {
            rawName = String(afterSlash[..<boundary])
            // The whitespace separating the command token from its argument
            // is syntax, not part of `arg`; preserve everything after it.
            argument = String(afterSlash[boundary...].drop(while: { $0.isWhitespace }))
        } else {
            rawName = String(afterSlash)
            argument = ""
        }
        guard !rawName.isEmpty, RoutingGuard.isValidRouteComponent(rawName) else { return nil }
        return SlashInvocation(name: rawName, argument: argument)
    }

    // MARK: R10-T1 — attachment staging (composer tray)

    /// One pending composer attachment: staged on the gateway, awaiting the
    /// next send. `refText` is the cite-form appended to the prompt
    /// (an `@file:` ref for generic files, the gateway's attachment marker
    /// for vision-tile images, a pages summary for PDFs).
    ///
    /// `previewBytes` / `mimeType` exist ONLY so the composer can preview what
    /// was staged (`AttachmentPreviewSheet`): the bytes are already in hand at
    /// stage time and stay bounded by
    /// `AttachmentStagingRules.clientCapBytes`, and they are released with the
    /// chip on send or remove. Nothing here is re-uploaded or persisted.
    public struct PendingAttachment: Identifiable, Equatable, Sendable {
        public let id: String
        public let displayName: String
        public let byteCount: Int
        public let refText: String
        /// The MIME the picker reported, when it reported one. Only a
        /// classification fallback for names that carry no extension.
        public let mimeType: String?
        /// The exact bytes staged on the gateway, retained for the preview
        /// sheet (nil when the caller staged no bytes).
        public let previewBytes: Data?

        public init(
            id: String,
            displayName: String,
            byteCount: Int,
            refText: String,
            mimeType: String? = nil,
            previewBytes: Data? = nil
        ) {
            self.id = id
            self.displayName = displayName
            self.byteCount = byteCount
            self.refText = refText
            self.mimeType = mimeType
            self.previewBytes = previewBytes
        }

        /// Chip caption: name + human-readable size.
        public var caption: String {
            "\(displayName) · \(ByteCountFormatter.string(fromByteCount: Int64(byteCount), countStyle: .file))"
        }

        /// What kind of preview the app can honestly offer for this file.
        public var previewKind: AttachmentPreviewKind {
            AttachmentPreviewRules.kind(displayName: displayName, mimeType: mimeType)
        }

        /// Identity + wire fields. The retained preview payload is content,
        /// not identity: comparing it would walk up to 10 MB per diff on every
        /// SwiftUI update for no behavioural gain.
        public static func == (lhs: PendingAttachment, rhs: PendingAttachment) -> Bool {
            lhs.id == rhs.id
                && lhs.displayName == rhs.displayName
                && lhs.byteCount == rhs.byteCount
                && lhs.refText == rhs.refText
                && lhs.mimeType == rhs.mimeType
        }
    }

    /// Stage one local file on the gateway now (the "+" pickers call this).
    /// The honest pre-upload guards (10 MB client cap, image-extension
    /// allowlist) fire BEFORE any upload; wire failures surface in the
    /// composer banner, never silently. On success the chip lands in
    /// `pendingAttachments` awaiting the next send.
    public func stageAttachment(name: String, mime: String?, byteCount: Int, loadBytes: @escaping @Sendable () throws -> Data) async {
        guard let sid = openedSessionID else {
            attachmentError = "Attachment needs an open session"
            return
        }
        guard byteCount <= AttachmentStagingRules.clientCapBytes else {
            setAttachmentError(AttachmentStagingError.fileTooLarge(
                name: name, sizeBytes: byteCount, capBytes: AttachmentStagingRules.clientCapBytes))
            return
        }
        guard !isUploadingAttachment else {
            attachmentError = "An attachment is already being added — try again when it finishes"
            return
        }
        isUploadingAttachment = true
        defer { isUploadingAttachment = false }
        do {
            let bytes = try loadBytes()
            guard bytes.count <= AttachmentStagingRules.clientCapBytes else {
                setAttachmentError(AttachmentStagingError.fileTooLarge(
                    name: name, sizeBytes: bytes.count, capBytes: AttachmentStagingRules.clientCapBytes))
                return
            }
            let safeName = AttachmentStagingRules.sanitizedFilename(name)
            let lower = (safeName as NSString).pathExtension.lowercased()
            let refText: String
            // The MIME that travels with the staged chip: a classification
            // fallback only (the extension decides whenever there is one), so
            // an extension-less pick still classifies honestly.
            let stagedMIMEType: String?
            if AttachmentStagingRules.imageExtensions.contains(lower) {
                // Vision-tile path: bytes queue as an attached image the NEXT
                // prompt.submit consumes (server.py `_queue_attached_image`).
                // The prompt cites the gateway's own attachment marker form.
                guard case .success(let dataURL) = AttachmentStagingRules.imageDataURL(filename: safeName, bytes: bytes) else {
                    if case .failure(let error) = AttachmentStagingRules.imageDataURL(filename: safeName, bytes: bytes) {
                        setAttachmentError(error)
                    }
                    return
                }
                let image = try await attachments.attachImageBytes(
                    sessionID: sid, filename: safeName, dataURL: dataURL)
                refText = "[User attached image: \(image.name ?? safeName)]"
                stagedMIMEType = AttachmentStagingRules.imageMIME(forExtension: lower)
            } else if lower == "pdf" {
                guard case .success(let dataURL) = AttachmentStagingRules.pdfDataURL(filename: safeName, bytes: bytes) else {
                    if case .failure(let error) = AttachmentStagingRules.pdfDataURL(filename: safeName, bytes: bytes) {
                        setAttachmentError(error)
                    }
                    return
                }
                let pdf = try await attachments.attachPDF(sessionID: sid, filename: safeName, dataURL: dataURL)
                refText = "[User attached PDF: \(pdf.filename) (\(pdf.pagesAttached) page(s))]"
                stagedMIMEType = "application/pdf"
            } else {
                // Generic artifact: the `@file:` ref the agent's file tools
                // read (file.attach methods_prompt.py:1350).
                let resolvedMime = mime ?? "application/octet-stream"
                guard case .success(let dataURL) = AttachmentStagingRules.fileDataURL(filename: safeName, mime: resolvedMime, bytes: bytes) else {
                    if case .failure(let error) = AttachmentStagingRules.fileDataURL(filename: safeName, mime: resolvedMime, bytes: bytes) {
                        setAttachmentError(error)
                    }
                    return
                }
                let file = try await attachments.attachFile(sessionID: sid, name: safeName, dataURL: dataURL)
                refText = file.refText
                stagedMIMEType = resolvedMime
            }
            pendingAttachments.append(PendingAttachment(
                id: UUID().uuidString,
                displayName: safeName,
                byteCount: bytes.count,
                refText: refText,
                mimeType: stagedMIMEType,
                previewBytes: bytes))
            attachmentError = nil
        } catch let error as AttachmentStagingError {
            setAttachmentError(error)
        } catch is CancellationError {
            setAttachmentError(AttachmentStagingError.rpcFailed("upload cancelled — re-attach the file"))
        } catch {
            setAttachmentError(AttachmentStagingError.rpcFailed(Self.nonSecret(error)))
        }
    }

    /// Remove a pending attachment. Image/PDF bytes are already queued on
    /// the gateway session — the ref simply stops being cited on send (the
    /// harmless residue matches `image.detach` semantics without a second
    /// wire call).
    public func removePendingAttachment(_ id: String) {
        pendingAttachments.removeAll { $0.id == id }
    }

    /// Dismiss the composer attachment error banner.
    public func clearAttachmentError() {
        attachmentError = nil
    }

    /// Show a non-secret note in the composer's attachment banner, for a
    /// capture flow that attached less than the user captured (for example a
    /// scan longer than one PDF can carry).
    public func reportAttachmentNotice(_ message: String) {
        attachmentError = Redaction.safeText(message)
    }

    // MARK: Voice notes

    /// Start recording a voice note. Stops any reply being read aloud first,
    /// and refuses while dictation or hands-free voice holds the microphone.
    /// Returns true when recording started.
    @discardableResult
    public func startVoiceNote() async -> Bool {
        guard isVoiceNoteAvailable, voiceNotePhase == .idle else { return false }
        guard openedSessionID != nil else {
            attachmentError = "Voice note needs an open session"
            return false
        }
        guard !isListening, !isHandsFreeActive else {
            attachmentError = "Stop voice input before recording a voice note"
            return false
        }
        guard !isUploadingAttachment else {
            attachmentError = "An attachment is already being added — try again when it finishes"
            return false
        }
        let status = await voiceNotes.requestAuthorization()
        guard status == .authorized else {
            attachmentError = status == .denied
                ? "Microphone access is off for Hermes Fleet. Turn it on in Settings to record a voice note."
                : "Voice note needs microphone access"
            return false
        }
        await voice.stopSpeaking()
        do {
            try await voiceNotes.startRecording()
        } catch {
            attachmentError = Redaction.safeText(Self.voiceNoteFailure(error))
            return false
        }
        attachmentError = nil
        voiceNotePhase = .recording(startedAt: Date())
        return true
    }

    /// Stop recording, stage the audio as a file attachment, and return the
    /// on-device transcript for the composer (nil when there is none). The
    /// chip lands in `pendingAttachments` like any other attachment, so the
    /// user can remove it before sending.
    public func finishVoiceNote() async -> String? {
        guard case .recording = voiceNotePhase else { return nil }
        voiceNotePhase = .finishing
        defer { voiceNotePhase = .idle }
        let clip: VoiceNoteClip
        do {
            clip = try await voiceNotes.finishRecording()
        } catch {
            attachmentError = Redaction.safeText(Self.voiceNoteFailure(error))
            return nil
        }
        guard !clip.audio.isEmpty else {
            attachmentError = "The voice note was empty — try recording again"
            return nil
        }
        let audio = clip.audio
        await stageAttachment(
            name: CapturedAttachmentRules.voiceNoteFilename(at: Date()),
            mime: CapturedAttachmentRules.voiceNoteMIME,
            byteCount: audio.count,
            loadBytes: { audio })
        // A failed upload already shows its banner; the transcript is still
        // the user's words, so it goes to the composer either way.
        return clip.transcript
    }

    /// Stop recording and discard the audio.
    public func cancelVoiceNote() async {
        guard case .recording = voiceNotePhase else { return }
        await voiceNotes.cancelRecording()
        voiceNotePhase = .idle
    }

    private static func voiceNoteFailure(_ error: any Error) -> String {
        if let voiceError = error as? VoiceError { return voiceError.description }
        return "Voice note failed (\(nonSecret(error)))"
    }

    /// Dismiss a non-secret assistant-reply action error.
    public func clearReplyActionError() {
        replyActionError = nil
    }

    private func setAttachmentError(_ error: AttachmentStagingError) {
        attachmentError = Redaction.safeText(error.description)
    }

    /// Interrupt a running turn (session.interrupt).
    public func interrupt() async {
        guard let sid = openedSessionID, isStreaming else { return }
        do {
            let result = try await session.conversation.interrupt(sessionID: sid)
            if result.isInterrupted {
                finalizeStreamingRow()
                isStreaming = false
                turnStartedAt = nil
                phase = .ready
                // Card E: the user cancelled the turn — the generation
                // animation stops with it.
                stopInFlightImageGenerations(reason: .cancelled)
                await persistTranscript()
            }
        } catch {
            // A failed interrupt does not prove that the gateway stopped the
            // turn. Keep the streaming state and partial row intact so Stop
            // remains retryable and the UI never claims the turn is ready.
            errorMessage = Self.nonSecret(error)
        }
    }

    // MARK: R10-T4 — voice (client-side STT/TTS; see the seam's deviation note)

    /// Toggle mic capture. First tap authorizes (system sheets); a DENIED
    /// state surfaces honestly (`isVoiceDenied`) and never captures. While
    /// listening, a second tap stops and takes the best PARTIAL (never
    /// auto-submitted). A settled FINAL transcript lands in
    /// `latestVoiceTranscript` for composer review — and auto-submits ONLY
    /// when the user opted into submit-on-silence.
    public func toggleMic() async {
        if isHandsFreeActive {
            await handsFreeTap()
            return
        }
        guard isVoiceAvailable else {
            voiceError = VoiceError.unsupported.description
            return
        }
        guard !isListening else {
            // Manual stop: the in-flight transcribe() returns the best
            // partial (isFinal == false ⇒ review-only, never auto-submit).
            await voice.stopTranscribing()
            return
        }
        // Speed batch: `voice.listen-ready` — mic tap to capture starting.
        let listenReady = signposts.begin(.voiceListenReady)
        let status = await voice.requestAuthorization()
        isVoiceDenied = (status == .denied)
        guard status == .authorized else {
            listenReady.end(.cancelled)
            return
        }
        voiceError = nil
        isListening = true
        listenReady.end(variant: .live)
        micTask = Task { [weak self] in
            guard let self else { return }
            do {
                let transcript = try await self.voice.transcribe()
                await MainActor.run {
                    self.isListening = false
                    guard let transcript, !transcript.text.isEmpty else { return }
                    self.latestVoiceTranscript = transcript
                    if transcript.isFinal && self.isSubmitOnSilenceEnabled {
                        Task { await self.send(transcript.text) }
                    }
                }
            } catch is CancellationError {
                await MainActor.run { self.isListening = false }
            } catch let error as VoiceError {
                await MainActor.run {
                    self.isListening = false
                    self.voiceError = Redaction.safeText(error.description)
                }
            } catch {
                await MainActor.run {
                    self.isListening = false
                    self.voiceError = VoiceError.captureFailed(Self.nonSecret(error)).description
                }
            }
        }
    }

    /// Voice mode toggle: turning OFF cuts any in-flight speech immediately
    /// (never talks over the user reading).
    public func setVoiceMode(_ enabled: Bool) async {
        guard !enabled || voiceCanSpeak else {
            isVoiceModeEnabled = false
            voiceError = VoiceError.unsupported.description
            return
        }
        if !enabled && isHandsFreeActive {
            voiceModeBeforeHandsFree = false
            await endHandsFree()
        }
        isVoiceModeEnabled = enabled
        voiceError = nil
        if !enabled {
            speechChunker.reset()
            readAloudCompletionTask?.cancel()
            readAloudCompletionTask = nil
            await voice.stopSpeaking()
            await speechQueue.drain()
            readAloudRowID = nil
        }
    }

    /// Dismiss the never-silent voice error banner.
    public func clearVoiceError() {
        voiceError = nil
    }

    /// Clear the pending transcript review chip (used/discard/edit paths).
    public func discardTranscript() {
        latestVoiceTranscript = nil
    }

    /// R10-T4 TTS: speak one assistant text chunk (a streaming delta or a
    /// complete text — see `render` for the exactly-once discipline).
    /// Chunks are NOT trimmed (trimming would concatenate "Hello "+"fleet"
    /// into "Hellofleet"); whitespace-only chunks are skipped.
    private func speakAssistant(_ text: String) {
        // Speech never reads markdown aloud (no "asterisk", no code blocks).
        let spoken = SpokenText.plain(fromMarkdown: text)
        guard !spoken.isEmpty else { return }
        let voice = self.voice
        if handsFreePhase == .thinking {
            handsFreePhase = .speaking
        }
        pendingSpeechTasks += 1
        Task {
            await speechQueue.enqueue {
                try? await voice.speak(text: spoken)
            }
            self.pendingSpeechTasks -= 1
        }
    }

    /// Speak streamed reply text sentence by sentence: each delta feeds the
    /// chunker and only completed sentences are spoken.
    private func speakStreamedText(_ text: String) {
        for segment in speechChunker.append(text) {
            speakAssistant(segment)
            spokenThisTurn = true
        }
    }

    /// End of a reply: speak what the stream left unspoken. When no sentence
    /// was spoken yet, the complete text is authoritative and is spoken once,
    /// sentence by sentence; otherwise only the unspoken tail is.
    private func speakReplyCompletion(_ text: String) {
        if spokenThisTurn {
            if let tail = speechChunker.flush() {
                speakAssistant(tail)
            }
            return
        }
        speechChunker.reset()
        guard !text.isEmpty else { return }
        var whole = SentenceChunker()
        for segment in whole.append(text) {
            speakAssistant(segment)
        }
        if let tail = whole.flush() {
            speakAssistant(tail)
        }
    }

    // MARK: Hands-free voice mode

    /// Start hands-free voice mode: listen, send what was heard, speak the
    /// reply, then listen again. Asks for mic and speech access first and
    /// turns reply speech on for the duration.
    public func startHandsFree() async {
        guard isVoiceAvailable, voiceCanSpeak else {
            voiceError = VoiceError.unsupported.description
            return
        }
        guard !isHandsFreeActive else { return }
        if isListening {
            // A manual capture is in flight: let it finish first (its text
            // lands for review as usual).
            await voice.stopTranscribing()
            await micTask?.value
        }
        let listenReady = signposts.begin(.voiceListenReady)
        let status = await voice.requestAuthorization()
        isVoiceDenied = (status == .denied)
        guard status == .authorized else {
            listenReady.end(.cancelled)
            return
        }
        defer { listenReady.end(variant: .live) }
        voiceError = nil
        voiceModeBeforeHandsFree = isVoiceModeEnabled
        isVoiceModeEnabled = true
        handsFreeSilentTurns = 0
        handsFreePhase = .listening
        await voice.beginConversation()
        beginHandsFreeListening()
    }

    /// End hands-free voice mode: stop listening and speaking, restore the
    /// reply-speech setting, and release the audio session.
    public func endHandsFree() async {
        guard isHandsFreeActive else { return }
        handsFreePhase = .off
        handsFreeTask?.cancel()
        handsFreeTask = nil
        if isListening {
            await voice.stopTranscribing()
        }
        await voice.stopSpeaking()
        await speechQueue.drain()
        speechChunker.reset()
        isVoiceModeEnabled = voiceModeBeforeHandsFree
        await voice.endConversation()
    }

    /// The hands-free tap target. Listening: "I'm done talking", so what was
    /// heard is sent. Speaking: cut the reply (and stop the turn if it is
    /// still streaming), then listen. Thinking: nothing to cut yet.
    public func handsFreeTap() async {
        switch handsFreePhase {
        case .off, .thinking:
            return
        case .listening:
            await voice.stopTranscribing()
        case .speaking:
            handsFreeTask?.cancel()
            handsFreeTask = nil
            await voice.stopSpeaking()
            await speechQueue.drain()
            speechChunker.reset()
            if isStreaming {
                await interrupt()
            }
            guard isHandsFreeActive else { return }
            handsFreeSilentTurns = 0
            beginHandsFreeListening()
        }
    }

    private func beginHandsFreeListening() {
        handsFreeTask?.cancel()
        handsFreePhase = .listening
        isListening = true
        let voice = self.voice
        handsFreeTask = Task { [weak self] in
            let transcript: VoiceTranscript?
            do {
                transcript = try await voice.transcribe()
            } catch is CancellationError {
                self?.isListening = false
                return
            } catch let error as VoiceError {
                self?.isListening = false
                await self?.pauseHandsFree(Redaction.safeText(error.description))
                return
            } catch {
                self?.isListening = false
                await self?.pauseHandsFree(VoiceError.captureFailed(Self.nonSecret(error)).description)
                return
            }
            guard let self else { return }
            self.isListening = false
            guard self.handsFreePhase == .listening, !Task.isCancelled else { return }
            let text = transcript?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty else {
                self.handsFreeSilentTurns += 1
                if self.handsFreeSilentTurns >= Self.handsFreeSilenceLimit {
                    await self.pauseHandsFree("Hands-free paused because nothing was heard.")
                } else {
                    self.beginHandsFreeListening()
                }
                return
            }
            self.handsFreeSilentTurns = 0
            self.handsFreePhase = .thinking
            let sent = await self.send(text)
            if !sent {
                await self.pauseHandsFree("Hands-free paused because the message could not be sent.")
            }
        }
    }

    /// After a reply completes: wait until every queued sentence has been
    /// spoken, then listen for the next turn.
    private func continueHandsFreeAfterReply() {
        guard handsFreePhase == .thinking || handsFreePhase == .speaking else { return }
        handsFreeTask?.cancel()
        handsFreeTask = Task { [weak self] in
            // Let sentence Tasks reach the queue before checking it.
            try? await Task.sleep(for: .milliseconds(150))
            while !Task.isCancelled {
                guard let model = self, model.isHandsFreeActive else { return }
                if model.pendingSpeechTasks == 0, await model.speechQueue.isIdle {
                    guard !Task.isCancelled, model.handsFreePhase != .listening else { return }
                    model.beginHandsFreeListening()
                    return
                }
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    /// Stop hands-free and say why (never silent).
    private func pauseHandsFree(_ message: String) async {
        await endHandsFree()
        voiceError = message
    }

    // MARK: Stage 1 — assistant-reply footer actions (read aloud)

    /// Row id currently being spoken by an explicit Read Aloud tap (footer
    /// toggling). Nil = idle. Streaming voice-mode speech does not set this
    /// (it is not footer-addressable while in flight).
    public private(set) var readAloudRowID: String?

    /// True when the shared engine has an utterance in flight (footer state
    /// and the ellipsis Stop affordance read this — ONE source of truth).
    public var isReadingAloud: Bool { voice.isSpeaking }

    /// Speak one completed assistant reply through the EXISTING R10 engine
    /// (same SpeechQueue + AVSpeechSynthesizer path as voice mode — no new
    /// TTS). Re-tapping the same row stops it (toggle); tapping another row
    /// cuts the old utterance first (mark_speech_interrupted semantics).
    /// Returns false when no engine can speak (fail-closed wiring).
    @discardableResult
    public func readReplyAloud(rowID: String, text: String) async -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard voiceCanSpeak else { return false }
        if readAloudRowID == rowID {
            await stopReadingReply()
            return true
        }
        // Do not send a spurious stop to an idle engine on the first tap.
        // When another row (or voice mode) owns the synthesizer, cut it before
        // replacing the queued utterance. The explicit footer path awaits the
        // shared queue so the state and tests do not race a fire-and-forget
        // streaming TTS task.
        if readAloudRowID != nil || voice.isSpeaking {
            await voice.stopSpeaking()
            await speechQueue.drain()
        } else {
            await speechQueue.drain()
        }
        readAloudRowID = rowID
        let voice = self.voice
        await speechQueue.enqueue {
            try? await voice.speak(text: text)
        }
        startReadAloudCompletionMonitor(rowID: rowID)
        return true
    }

    /// Stop the in-flight Read Aloud utterance and drop queued chunks.
    public func stopReadingReply() async {
        readAloudCompletionTask?.cancel()
        readAloudCompletionTask = nil
        await voice.stopSpeaking()
        await speechQueue.drain()
        readAloudRowID = nil
    }

    private func startReadAloudCompletionMonitor(rowID: String) {
        readAloudCompletionTask?.cancel()
        let voice = self.voice
        readAloudCompletionTask = Task { [weak self] in
            var observedSpeaking = false
            for tick in 0..<20 where !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                let speaking = voice.isSpeaking
                observedSpeaking = observedSpeaking || speaking
                // A short grace period handles engines whose speak() returns
                // before the synthesizer flips its speaking flag; after that,
                // a false flag is an honest natural-completion signal.
                if (!speaking && (observedSpeaking || tick >= 3)) {
                    await MainActor.run {
                        guard let self, self.readAloudRowID == rowID else { return }
                        self.readAloudRowID = nil
                        self.readAloudCompletionTask = nil
                    }
                    return
                }
            }
        }
    }

    /// Fail-closed probe: the fail-closed default engine cannot speak; an
    /// injected real engine can. Memoized at init (one cast, no repeated
    /// protocol existential checks per row).
    private let voiceCanSpeak: Bool

    /// Stage 1 footer visibility probe (read-aloud ellipsis renders only
    /// where a real voice engine was wired).
    public var voiceCanSpeakFooter: Bool { voiceCanSpeak }

    // MARK: R9-T2/T3/T4 — tooling actions (steer/rename/fork/usage)

    /// Steer the running turn via the tooling seam (see-through to the
    /// tooling VM; kept here so the view has ONE entry point).
    public func steer(_ text: String) async {
        await toolingViewModel?.steer(text: text)
    }

    /// Rename the open session; adopts the server-resolved title into the
    /// header state on success.
    public func renameSession(title: String) async {
        if let resolved = await toolingViewModel?.rename(title: title) {
            sessionTitle = resolved
        }
    }

    /// Fork the open session (`session.branch`). On success the new session
    /// lands in `forkedSession` for the view to navigate to (the view calls
    /// `consumeForkedSession()` after routing).
    public func forkSession() async {
        guard let branch = await toolingViewModel?.fork(name: nil) else { return }
        forkedSession = branch
    }

    /// Whether the selected completed reply can be branched with the gateway's
    /// count-aware `session.branch` operation.
    public func canBranchReply(rowID: String) -> Bool {
        !isWorking && !replyActionInFlight && toolingViewModel != nil
            && AssistantReplyActionPolicy.branchMessageCount(rows: allRows, selectedRowID: rowID) != nil
            && (toolingViewModel?.supportsMessageBranching ?? false)
    }

    /// Branch the exact visible history prefix through one assistant reply.
    /// The original session is untouched; the view navigates to the returned
    /// distinct session through the existing forked-session route.
    @discardableResult
    public func branchReply(rowID: String) async -> Bool {
        guard canBranchReply(rowID: rowID),
              let count = AssistantReplyActionPolicy.branchMessageCount(
                rows: allRows, selectedRowID: rowID),
              let toolingViewModel else { return false }
        replyActionError = nil
        replyActionInFlight = true
        defer { replyActionInFlight = false }
        guard let branch = await toolingViewModel.fork(name: nil, messageCount: count) else {
            return false
        }
        forkedSession = branch
        return true
    }

    /// `/retry` is the gateway-owned regeneration path. It rewinds the latest
    /// completed user turn, returns the authoritative original prompt, then
    /// submits that prompt once through the normal send path.
    public func canRetryReply(rowID: String) -> Bool {
        !isWorking && !replyActionInFlight
            && AssistantReplyActionPolicy.canRetry(
                rows: allRows, selectedRowID: rowID, isStreaming: isStreaming)
    }

    @discardableResult
    public func retryReply(rowID: String) async -> Bool {
        guard canRetryReply(rowID: rowID) else {
            replyActionError = "Retry is available only for the latest completed assistant reply."
            return false
        }
        guard pendingAttachments.isEmpty else {
            replyActionError = "Retry is unavailable while an attachment is staged. Send or remove the attachment first."
            return false
        }
        guard let sid = openedSessionID,
              let selectedIndex = allRows.firstIndex(where: { $0.id == rowID }),
              let userIndex = allRows[..<selectedIndex].lastIndex(where: { $0.kind == .user }) else {
            replyActionError = "The original user turn could not be recovered for retry."
            return false
        }

        replyActionError = nil
        replyActionInFlight = true
        defer { replyActionInFlight = false }
        let prompt: String
        do {
            // Use one mutating RPC. Falling back to slash.exec after an
            // ambiguous transport response can rewind the gateway twice.
            let dispatch = try await slashCommands.dispatch(
                sessionID: sid, name: "retry", argument: "")
            prompt = try Self.retryPrompt(from: dispatch)
        } catch {
            // The command may have committed its rewind before the transport
            // reported an error. Never restore stale local rows; reconcile
            // from the authoritative session history instead.
            await refetchAuthoritativeHistory(sessionID: sid)
            replyActionError = Self.nonSecret(error)
            return false
        }

        // The gateway has already rewound its durable history. Mirror that
        // prefix locally before appending the one new user row, so the old
        // user/assistant pair is never displayed twice.
        allRows.removeSubrange(userIndex...)
        transcriptMutationRevision &+= 1
        let sent = await sendPrepared(
            modelText: prompt,
            displayText: prompt,
            sessionID: sid,
            includeAttachments: false)
        if !sent {
            await refetchAuthoritativeHistory(sessionID: sid)
            replyActionError = replyActionError ?? "Retry could not be submitted."
        }
        return sent
    }

    /// Search through the real Hermes agent turn/tool path. The prompt asks
    /// the gateway to use its configured `web_search` tool and to say plainly
    /// when that tool is unavailable; Fleet never fabricates search results.
    @discardableResult
    public func searchWebReply(rowID: String, text: String) async -> Bool {
        guard !isWorking, !replyActionInFlight,
              phase == .ready,
              let sid = openedSessionID,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        replyActionError = nil
        replyActionInFlight = true
        searchingWebRowID = rowID
        defer {
            replyActionInFlight = false
            searchingWebRowID = nil
        }
        let prompt = """
        Use Hermes's configured web_search tool to verify or expand the assistant response below. Return current search results with source URLs. If web_search is unavailable, say that plainly instead of answering from memory.

        Assistant response to verify:
        \(text)
        """
        let display = "Search the Web: \(String(text.prefix(80)))"
        let sent = await sendPrepared(
            modelText: prompt,
            displayText: display,
            sessionID: sid,
            includeAttachments: false)
        if !sent {
            replyActionError = replyActionError ?? "Web search could not be submitted."
        }
        return sent
    }

    private static func retryPrompt(from dispatch: HermesCommandDispatch) throws -> String {
        guard case .send(let message, _, _) = dispatch,
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SlashCommandError.malformedResponse("retry did not return a user prompt")
        }
        return message
    }

    /// Clear the pending fork navigation target (view consumed it).
    public func consumeForkedSession() {
        forkedSession = nil
    }

    /// Clear the pending command navigation (view consumed it). Resetting to
    /// nil lets a SECOND identical command (/model twice) re-fire onChange.
    public func consumeCommandNavigation() {
        commandNavigation = nil
    }

    /// Hand the pending prefill to the view and clear it. Called synchronously
    /// by the composer's submit path AFTER send() returns, so the composer
    /// adopts the draft deterministically instead of racing an onChange
    /// against its own post-submit clear.
    public func consumePrefill() -> String? {
        defer { prefillText = nil }
        return prefillText
    }

    /// Refresh the context meter after a completed turn (the streamed ticks
    /// stop at message.complete; the RPC read is the settling figure).
    public func refreshUsageSnapshot() async {
        await toolingViewModel?.refreshUsage()
    }

    /// Cancel background tasks (view disappear). Idempotent.
    ///
    /// P2-3: cancels ONLY the RESTARTABLE status watcher. The event
    /// subscription is one-time (single-subscriber `AsyncStream` — cannot be
    /// re-created after cancellation), so it is left running and dies with the
    /// VM; a re-appear restarts the status watcher via `start()`.
    public func teardown() {
        openWatchdog?.cancel()
        openWatchdog = nil
        // Leaving the conversation ends hands-free voice (the mic must not
        // keep listening for a screen that is gone).
        if isHandsFreeActive {
            Task { await endHandsFree() }
        }
        readAloudCompletionTask?.cancel()
        readAloudCompletionTask = nil
        statusWatcher?.cancel()
        statusWatcher = nil
        foregroundObserver?.cancel()
        foregroundObserver = nil
        foregroundRetryTask?.cancel()
        foregroundRetryTask = nil
    }

    // MARK: Foreground auto-heal (dogfood: stale connection on app return)

    /// Reacts to scene activation: a conversation left `.disconnected` by a
    /// suspension kill reconnects WITHOUT the manual banner tap. Bounded (one
    /// immediate attempt + one 2s-delayed retry) and fenced by the normal
    /// operation generation. `.authRequired` is DELIBERATELY untouched — M11:
    /// re-authentication is never silent.
    /// `nonisolated(unsafe)`: both are only ever CANCELED from `deinit` (the
    /// established eventTask/statusWatcher pattern); all creation/nil-out
    /// happens on the main actor.
    nonisolated(unsafe) private var foregroundObserver: Task<Void, Never>?
    nonisolated(unsafe) private var foregroundRetryTask: Task<Void, Never>?
    private var isHealingFromForeground = false
    /// Optional app-level foreground recovery gate. The composition root uses
    /// this to wait for shared resume/lock policy before a conversation may
    /// reconnect; independent view-model users keep the historical default.
    private let prepareForegroundRecovery: (@MainActor () async -> Bool)?

    public func appBecameActive() async {
        guard phase == .disconnected, !isHealingFromForeground else { return }
        isHealingFromForeground = true
        defer { isHealingFromForeground = false }
        if let prepareForegroundRecovery {
            let mayReconnect = await prepareForegroundRecovery()
            guard !Task.isCancelled, mayReconnect, phase == .disconnected else { return }
        }
        await reconnect()
        guard phase == .disconnected else { return }
        // One bounded retry after a short grace period — never a loop (F1's
        // login rate-limit lesson: user-paced attempts, not a polling pump).
        foregroundRetryTask?.cancel()
        foregroundRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, self.phase == .disconnected else { return }
            if let prepareForegroundRecovery = self.prepareForegroundRecovery {
                let mayReconnect = await prepareForegroundRecovery()
                guard !Task.isCancelled, mayReconnect, self.phase == .disconnected else { return }
            }
            // Keep the retry inside its stored task so teardown/deinit can
            // cancel the reconnect itself, not just an abandoned launcher.
            await self.reconnect()
        }
    }

    /// Starts the foreground observer (called from the view's onAppear so
    /// only live conversation screens auto-heal).
    #if DEBUG
    /// Test hooks: place the VM in the watcher's post-drop states without a
    /// real transport kill (the scripted seam's status is polled, not pushed).
    public func forceDisconnectedForTesting() {
        phase = .disconnected
    }

    public func forceAuthRequiredForTesting() {
        phase = .authRequired
    }
    #endif

    public func startForegroundHealing() {
        guard foregroundObserver == nil else { return }
        foregroundObserver = Task { [weak self] in
            let notifications = NotificationCenter.default
            while !Task.isCancelled {
                for await _ in NotificationCenter.default.notifications(
                    named: UIApplication.didBecomeActiveNotification) {
                    guard !Task.isCancelled else { break }
                    await self?.appBecameActive()
                }
            }
        }
    }

    // MARK: Cold-start hydration (M10)

    private func hydrateFromCache(sessionID: String) async {
        guard let cached = try? await cache.loadHistory(sessionID: sessionID, for: route.gatewayID),
              !cached.messages.isEmpty else { return }
        allRows = cached.messages.map { Self.row(from: $0, id: nextRowID()) }
        adoptHistoryReactions(into: allRows, from: cached.messages)
        hydratedFromCache = true
        transcriptOpenInterval?.end(variant: .cached)
        // H1: cached rows landed — the placeholder is no longer needed (rows
        // render immediately). The authoritative fetch still runs to settle
        // the transcript, but the screen already shows real content.
        isHistoryHydrationInProgress = false
        phase = .ready
    }

    /// Replace the cache-hydrated transcript with the authoritative session
    /// projection returned by create/resume (when non-empty).
    private func applyOpenedSession(_ opened: ConversationSession) {
        if !opened.messages.isEmpty {
            // H1 flash-free swap: when the cache already rendered the same
            // history, merge by PRESERVING row ids (the durable gateway
            // row_id, else the existing id) so SwiftUI's ForEach sees the
            // same identities and does not tear down/recreate every bubble
            // — the cache→authoritative handoff must not visibly jump.
            let authoritative = opened.messages
            let previousRows = allRows
            if hydratedFromCache {
                allRows = Self.mergePreservingIDs(
                    existing: allRows, authoritative: authoritative,
                    nextRowID: { nextRowID() }
                )
                // Cards D+E: a preserved row identity keeps its cited
                // artifacts (the wire's history projection carries no tool
                // results) and any in-flight generation animation.
                carryDerivedRowState(into: &allRows, from: previousRows)
            } else {
                allRows = authoritative.map { Self.row(from: $0, id: nextRowID()) }
            }
            snapshotGeneration &+= 1
            adoptHistoryReactions(into: allRows, from: opened.messages)
            transcriptOpenInterval?.end(variant: .live)
            hydratedFromCache = false
            isHistoryHydrationInProgress = false
            historyLoadError = nil
        } else if sessionID != nil {
            // H1: the resume projection carried NO messages (the gateway
            // suppresses seeds on resume — verified wire shape), so it is
            // NOT an authoritative "session is empty" — the history state is
            // simply UNKNOWN. Fetch it NOW via the read-only seam, racing
            // the full subscribe pipeline, so populated history renders as
            // soon as the socket is up instead of after the whole stack
            // settles. Whether the cache already rendered rows or not, this
            // is what settles the transcript authoritatively (and swaps
            // ids-preserving when the cache is showing).
            // Capture the transcript revision at open time, before the
            // unstructured task is scheduled. If the resume projection is
            // empty and live rows arrive first, a late empty history response
            // must not treat those newer rows as part of its initial snapshot.
            let openingRevision = transcriptMutationRevision
            let openingTranscriptWasEmpty = allRows.isEmpty
            // The history fetch is another unbounded wait that shows a spinner:
            // re-arm the timeout so a hung fetch surfaces Retry as well.
            armOpenWatchdog()
            Task {
                await refetchAuthoritativeHistory(
                    sessionID: opened.sessionID,
                    originRevision: openingRevision,
                    originWasEmpty: openingTranscriptWasEmpty)
            }
        }
        sessionTitle = opened.profileName
        sessionProfileName = opened.profileName ?? route.profileSlug.rawValue
        if let model = opened.model, let provider = opened.provider {
            sessionModel = "\(model) · \(provider)"
        } else if let model = opened.model {
            sessionModel = model
        }
        bindSessionScopedViewModels(to: opened.sessionID)
    }

    /// Rebind per-session controls whenever a resume changes or confirms the
    /// active runtime ID. These view models intentionally filter requests and
    /// actions to the runtime session they were bound to.
    private func bindSessionScopedViewModels(to sessionID: String) {
        // R9-T1: the session is open — build the approval banner VM over the
        // session's approvals seam (nil on sessions without one). One cast at
        // build time avoids the same-named extension-property recursion.
        if approvalViewModel == nil {
            if let capable = session as? ApprovalsCapable {
                let vm = ApprovalViewModel(
                    approvals: capable.approvals,
                    biometrics: biometrics,
                    initialYolo: nil
                )
                vm.bind(sessionID: sessionID)
                // Phase B: a banner decision the gateway accepted settles the
                // same request in the app-level inbox (dedupe by request id).
                let gatewayID = route.gatewayID
                vm.onDecided = { [weak inbox] request, decision in
                    inbox?.noteConversationDecision(
                        gatewayID: gatewayID,
                        sessionID: request.sessionID,
                        requestID: request.requestID,
                        decision: decision)
                }
                approvalViewModel = vm
            }
        } else {
            approvalViewModel?.bind(sessionID: sessionID)
        }
        // P0.1: clarify / sudo / secret prompts (server→client requests) —
        // same one-cast build. Requests that arrived before this point are
        // replayed by the transport when the event subscription starts.
        if serverPromptViewModel == nil {
            if let capable = session as? ServerPromptCapable {
                let vm = ServerPromptViewModel(prompts: capable.serverPrompts, biometrics: biometrics)
                vm.bind(sessionID: sessionID)
                // Phase B: an accepted clarify / sudo / secret answer settles the
                // same request in the app-level inbox.
                let gatewayID = route.gatewayID
                vm.onAnswered = { [weak inbox] request, decision in
                    inbox?.noteConversationDecision(
                        gatewayID: gatewayID,
                        sessionID: request.sessionID,
                        requestID: request.id,
                        decision: decision)
                }
                serverPromptViewModel = vm
            }
        } else {
            serverPromptViewModel?.bind(sessionID: sessionID)
        }
        // R9-T2/T3/T4: same one-cast build for the tooling seam (sticky
        // model pick, context meter, steer/rename/fork).
        if toolingViewModel == nil {
            if let capable = session as? ConversationToolingCapable {
                let vm = ConversationToolingViewModel(tooling: capable.tooling, gatewayID: route.gatewayID)
                vm.bind(sessionID: sessionID)
                toolingViewModel = vm
            }
        } else {
            toolingViewModel?.bind(sessionID: sessionID)
        }
        // Dogfood r8: same one-cast build for the reasoning seam (thinking
        // level slider — config.get/set reasoning, session-scoped).
        if reasoningViewModel == nil {
            if let capable = session as? ReasoningCapable {
                let vm = ReasoningViewModel(reasoning: capable.reasoning)
                vm.bind(sessionID: sessionID)
                reasoningViewModel = vm
            }
        } else {
            reasoningViewModel?.bind(sessionID: sessionID)
        }
        // Slash parity: a different session may expose a different command
        // surface — invalidate the cached catalog so the next `/` refetches
        // against THIS session's gateway/profile route. (Catalog state is
        // ephemeral and per-VM; a VM instance is bound to exactly one route,
        // so cross-gateway leakage is structurally impossible.)
        commandCatalog = nil
        Task { await persistTranscript() }
    }

    // MARK: Event subscription (M5 streaming render)

    private func startEventSubscription() {
        eventTask?.cancel()
        // P2-3: the conversation client's `events` is a SINGLE-SUBSCRIBER
        // AsyncStream — once this task is cancelled, the stream cannot be
        // re-iterated to receive new events (verified empirically). So the
        // event subscription is created ONCE and kept alive for the VM's
        // lifetime; `teardown()` never cancels it. The task holds the VM
        // WEAKLY (per-iteration check, not a strong `guard let self` spanning
        // the whole loop), so it dies naturally with the VM — no leak — and
        // the stream continues to be consumed while the view is temporarily
        // off-screen (no missed events, no dropped reconnect/auth monitoring).
        eventTask = Task { [weak self] in
            guard let session = self?.session else { return }
            let events = session.conversation.events
            for await event in events {
                guard let self, !Task.isCancelled else { break }
                await self.apply(event)
            }
        }
        // Live gaps from the transport (backlog overflow, refused frame,
        // evicted watermark): the stream may have lost events even though the
        // cursor saw no later event to compare against.
        gapTask?.cancel()
        gapTask = Task { [weak self] in
            guard let session = self?.session else { return }
            for await gap in session.replay.subscribeToGaps() {
                guard let self, !Task.isCancelled else { break }
                await self.handleStreamGap(gap)
            }
        }
    }

    // MARK: Stream-gap recovery (bounded, never silent)

    /// Flag the transcript incomplete. The generation fences "recovered": a
    /// refetch that STARTED before this gap can never clear the flag.
    @MainActor
    private func markHistoryGap() {
        gapGeneration += 1
        historyMayBeIncomplete = true
        integrityNotice = "Some live updates were skipped — refreshing history."
    }

    @MainActor
    func handleStreamGap(_ gap: EventGap) {
        guard let sid = openedSessionID else { return }
        if let gapSession = gap.sessionID, gapSession != sid { return }
        // #188: a refused oversized frame is the signal that a full-history
        // refetch cannot succeed for this chat (see refetchHistoryOnce).
        if gap.reason == .oversizedFrame { oversizedFrameSeen = true }
        noteGapReason("Live updates skipped: \(Self.gapReasonDescription(gap.reason))")
        markHistoryGap()
        scheduleGapRecovery()
    }

    /// One coalesced recovery at a time. Gaps arriving meanwhile set a flag
    /// that earns at most one more governed pass, never a queue of refetches.
    @MainActor
    private func scheduleGapRecovery() {
        if gapRecoveryTask != nil { gapRecoveryPending = true; return }
        gapRecoveryTask = Task { [weak self] in
            await self?.runGapRecovery()
        }
    }

    @MainActor
    private func runGapRecovery() async {
        defer { gapRecoveryTask = nil }
        repeat {
            gapRecoveryPending = false
            var decision = gapGovernor.request(at: gapClock())
            while case .deferUntil(let when) = decision {
                await gapSleep(max(0, when - gapClock()))
                guard !Task.isCancelled else { return }
                decision = gapGovernor.request(at: gapClock())
            }
            switch decision {
            case .recoverNow:
                guard let sid = openedSessionID else { return }
                switch await refetchAuthoritativeHistory(sessionID: sid) {
                case .applied:
                    if historyLoadError == nil, !historyMayBeIncomplete {
                        integrityNotice = "Skipped live updates were recovered — history refreshed."
                    }
                    // else: a newer gap arrived meanwhile; its pass is pending.
                case .failed:
                    if !settleRefreshArmed {
                        integrityNotice = "History may be incomplete — refresh failed. Reopen the conversation to retry."
                    }
                case .rejectedStale:
                    break // notice + settle refresh armed inside the refetch
                case .superseded, .cancelled:
                    break
                }
            case .suppressed:
                integrityNotice = "History may be incomplete — updates were skipped faster than they could be recovered. Reopen the conversation to refresh."
                return
            case .deferUntil:
                return // unreachable: the loop above only exits on non-deferral
            }
        } while gapRecoveryPending && !Task.isCancelled
    }

    @MainActor
    private func apply(_ event: ConversationEvent) {
        // Phase B: forward inbox-relevant events for EVERY session this
        // transport carries, before the per-session render filter below.
        if let inbox, let sourceID = inboxSourceID,
           let mapped = InboxFeedEvent(conversationEvent: event) {
            inbox.record(mapped, sourceID: sourceID)
        }
        if runtimeResumeToken != nil,
           isRuntimeResumePromptLifecycleEvent(event),
           let sid = event.sessionID,
           (sid != openedSessionID || sid == runtimeResumeTargetSessionID) {
            // `session.resume` can deliver open_requests before returning the
            // replacement runtime ID. Also hold matching requests until the
            // pre-result slice is drained so a later cancellation cannot be
            // applied ahead of its request.
            bufferRuntimeResumePromptEvent(event)
            return
        }
        // Only render events for THIS session (the transport may carry other
        // sessions' events on the same gateway).
        if let sid = event.sessionID, sid != openedSessionID { return }

        // t_8401d3c3 — Last-Event-ID continuity gate: classify the inbound
        // event against the client's own last APPLIED event id before
        // rendering anything. This is the client-side no-gap validation that
        // composes with (not replaces) the transport watermark / RT1
        // replay-hold: it sees exactly what reaches the transcript.
        switch classifyContinuity(event) {
        case .duplicate:
            // Already applied (replayed overlap / duplicate frame) — drop.
            // This is what makes RT1's injected replay batches and the live
            // tail compose without double renders.
            return
        case .gap(let after, let before):
            // Events after `after` and before `before` were never applied.
            // Recover them via targeted last-event-id replay; if the ring no
            // longer holds them, surface the loss explicitly (never silent).
            // Rate-limited: past the governor's budget the targeted replay is
            // replaced by ONE coalesced authoritative-history refetch, and the
            // transcript is flagged incomplete meanwhile.
            switch gapGovernor.request(at: gapClock()) {
            case .recoverNow:
                Task { await recoverGap(after: after, before: before, triggering: event) }
                // Do NOT apply the triggering event yet — recovery re-applies
                // it in order (it will be contiguous then). If recovery fails,
                // the unrecoverable path refetches authoritative history.
                return
            case .deferUntil, .suppressed:
                // Recovery is rate-limited. Freezing the stream until it runs
                // would drop every later event against a stale cursor, so the
                // live tail keeps rendering (cursor advances past the hole).
                // Build 104 bug 5: a skipped number is not always a lost
                // update (the gateway numbers some frames that never come to
                // this phone), so ONE coalesced check asks the replay ring
                // what the hole held before the transcript is flagged.
                noteSequenceHole(after: after, before: before)
                applyRendered(event)
                return
            }
        case .contiguous, .unknown:
            break
        }

        applyRendered(event)
    }

    /// Continuity classification for one inbound event (t_8401d3c3).
    /// Unstamped events (no seq) and pre-cursor events are `.unknown` — they
    /// apply unconditionally, matching the pre-gate behavior for fixtures
    /// and session-less events; a stamped event after the first establishes
    /// the cursor.
    @MainActor
    private func classifyContinuity(_ event: ConversationEvent) -> EventContinuity {
        guard let sid = event.sessionID, sid == openedSessionID,
              let eventSeq = event.seq else { return .unknown }
        guard let cursor = lastAppliedEventID else {
            return .unknown // first stamped event — establishes the cursor
        }
        if eventSeq <= cursor { return .duplicate }
        if eventSeq == cursor + 1 { return .contiguous }
        return .gap(after: cursor, before: eventSeq)
    }

    // MARK: Sequence-hole check (build 104 bug 5)

    /// Hold a hole for the coalesced check. Past the bound, fall back to the
    /// old behavior at once: flag the transcript and refetch history.
    @MainActor
    private func noteSequenceHole(after: Int, before: Int) {
        guard before > after + 1 else { return }
        guard pendingHoles.count < Self.maxPendingHoles else {
            pendingHoles.removeAll()
            noteGapReason("Live updates skipped: too many numbering holes to check")
            markHistoryGap()
            scheduleGapRecovery()
            return
        }
        pendingHoles.append((after + 1)...(before - 1))
        scheduleHoleCheck()
    }

    @MainActor
    private func scheduleHoleCheck() {
        guard holeCheckTask == nil else { return }
        let sleep = gapSleep
        holeCheckTask = Task { [weak self] in
            await sleep(ConversationViewModel.holeCheckDelay)
            guard !Task.isCancelled else { return }
            await self?.runHoleCheck()
        }
    }

    /// Ask the replay ring what the held holes contained. A hole is benign
    /// only when the ring returned every number in it and none of those
    /// events would have changed this chat. Anything else (an empty or
    /// partial answer, a truncated ring, a failed request, or a missed event
    /// for this chat) keeps the old, honest path: flag and refetch.
    @MainActor
    private func runHoleCheck() async {
        defer {
            holeCheckTask = nil
            if !pendingHoles.isEmpty { scheduleHoleCheck() }
        }
        let holes = pendingHoles
        pendingHoles.removeAll()
        guard let first = holes.map(\.lowerBound).min(), let sid = openedSessionID else { return }
        let token = operationGeneration
        let snapshotAtStart = snapshotGeneration
        let replayed: [ConversationEvent]
        do {
            replayed = try await session.conversation.resumeEvents(since: first - 1, sessionID: sid)
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(token), snapshotGeneration == snapshotAtStart else { return }
            noteGapReason("Live updates skipped: the gateway could not say what was missed")
            markHistoryGap()
            scheduleGapRecovery()
            return
        }
        // A newer open, reconnect or history snapshot already covers these.
        guard isCurrent(token), snapshotGeneration == snapshotAtStart, openedSessionID == sid else { return }
        switch Self.classifyHoles(holes, replayed: replayed, openedSessionID: sid) {
        case .benign:
            noteGapReason("Skipped update numbers were for other screens; nothing was missed")
        case .missedThisChat:
            noteGapReason("Live updates skipped: updates for this chat did not arrive live")
            markHistoryGap()
            scheduleGapRecovery()
        case .unknown:
            noteGapReason("Live updates skipped: the gateway no longer had them")
            markHistoryGap()
            scheduleGapRecovery()
        }
    }

    enum HoleVerdict: Equatable {
        /// Every skipped number was accounted for and none was for this chat.
        case benign
        /// At least one skipped event would have changed this chat.
        case missedThisChat
        /// The replay did not cover every skipped number.
        case unknown
    }

    /// Pure verdict for a set of holes against a replay batch.
    nonisolated static func classifyHoles(
        _ holes: [ClosedRange<Int>], replayed: [ConversationEvent], openedSessionID: String
    ) -> HoleVerdict {
        var bySeq: [Int: ConversationEvent] = [:]
        for event in replayed {
            if let seq = event.seq { bySeq[seq] = event }
        }
        var missed = false
        for hole in holes {
            for seq in hole {
                guard let event = bySeq[seq] else { return .unknown }
                if affectsChat(event, openedSessionID: openedSessionID) { missed = true }
            }
        }
        return missed ? .missedThisChat : .benign
    }

    /// Whether a missed event would have changed the open chat. An event for
    /// another session never renders here (see `apply`); an unrecognized
    /// event type has nothing to render either.
    nonisolated static func affectsChat(_ event: ConversationEvent, openedSessionID: String) -> Bool {
        guard let sid = event.sessionID, sid == openedSessionID else { return false }
        if case .unknown = event { return false }
        return true
    }

    /// Plain words for a transport gap reason (diagnostics only).
    nonisolated static func gapReasonDescription(_ reason: EventGap.Reason) -> String {
        switch reason {
        case .subscriberOverflow: return "this screen fell behind the stream"
        case .aggregateOverflow: return "open screens together fell behind the stream"
        case .replayHoldOverflow: return "too many updates arrived during a catch-up"
        case .oversizedFrame: return "an update was larger than the 1 MB limit"
        case .watermarkEvicted: return "too many chats were being tracked"
        case .gapBacklogOverflow: return "too many skips to track one by one"
        }
    }

    @MainActor
    private func noteGapReason(_ text: String) {
        guard notedGapReasons.insert(text).inserted else { return }
        diagnostics?.record(category: "Live updates", detail: text)
    }

    /// Apply one event to the transcript and advance the last-applied cursor.
    @MainActor
    private func applyRendered(_ event: ConversationEvent) {
        if let seq = event.seq, event.sessionID == openedSessionID {
            lastAppliedEventID = max(lastAppliedEventID ?? 0, seq)
        }
        // Any live event can touch the transcript (appends, streamed text,
        // tool rows): an in-flight history snapshot predates it.
        transcriptMutationRevision &+= 1
        render(event)
        if settleRefreshArmed, !isStreaming {
            settleRefreshArmed = false
            scheduleGapRecovery()
        }
    }

    /// t_8401d3c3 — gap recovery: fetch the missed tail from the gateway's
    /// replay ring starting at the client's cursor (`session.events.since`),
    /// re-apply it in order, then let the live tail resume contiguously.
    /// Unrecoverable gaps (ring evicted / replay failed) surface an explicit
    /// integrity notice and refetch authoritative history — never silent loss.
    ///
    /// t_e77c614c: generation-fenced — the recovery captures the CURRENT
    /// generation at start (without bumping), so a reconnect / re-auth that
    /// starts while the replay fetch is in flight supersedes it; the stale
    /// recovery never re-applies events, surfaces a notice, or overwrites the
    /// transcript. It deliberately does NOT bump the counter: a background
    /// recovery must never supersede a user recovery (that would drop the
    /// reconnect's `phase = .ready` settlement and strand the screen in
    /// `.reconnecting`).
    private func recoverGap(after: Int, before: Int, triggering: ConversationEvent) async {
        let token = operationGeneration
        guard let sid = openedSessionID else { return }
        let snapshotAtStart = snapshotGeneration
        do {
            gapReplaysInFlight += 1
            let missed: [ConversationEvent]
            do {
                missed = try await session.conversation.resumeEvents(since: after, sessionID: sid)
                gapReplaysInFlight -= 1
            } catch {
                gapReplaysInFlight -= 1
                throw error
            }
            guard isCurrent(token) else { return }
            // A history snapshot was applied while the replay was in flight: it
            // already contains these events and reset the continuity cursor, so
            // re-applying them would duplicate text and rows. Discard the replay.
            guard snapshotGeneration == snapshotAtStart else { return }
            // Re-apply in seq order, cursor-gated: replayed overlap drops,
            // the missed events + triggering event apply contiguously.
            for event in missed {
                await apply(event)
            }
            // The triggering event was fetched too (seq < before ⇒ replayed);
            // if the ring somehow omitted it, apply it now so the live tail
            // stays contiguous.
            if let tseq = triggering.seq, (lastAppliedEventID ?? 0) < tseq {
                applyRendered(triggering)
            }
            // Build 104 bug 5: count only the replayed events that were for
            // this chat. Numbers spent on other screens' frames were never
            // missing from this one, so they earn no notice.
            let ownMissed = missed.filter {
                guard let seq = $0.seq, seq > after, seq < before else { return false }
                return Self.affectsChat($0, openedSessionID: sid)
            }.count
            if ownMissed > 0 {
                integrityNotice = "Stream gap recovered — \(ownMissed) missed event\(ownMissed == 1 ? "" : "s") replayed."
            }
        } catch ConversationError.gapUnrecoverable(let gsid, let gAfter) {
            guard isCurrent(token) else { return }
            integrityNotice = "Some events after #\(gAfter) are no longer retained — reloading full history."
            await refetchAuthoritativeHistory(sessionID: gsid, fencedBy: token, allowDuringStream: true)
        } catch {
            guard isCurrent(token) else { return }
            // Replay attempt failed (transport-level): surface it explicitly
            // and rehydrate from history rather than rendering a hole.
            integrityNotice = "Stream gap could not be recovered — reloading full history."
            await refetchAuthoritativeHistory(sessionID: sid, fencedBy: token, allowDuringStream: true)
        }
    }

    /// Authoritative transcript refetch (already the M6 truncation path).
    ///
    /// t_e77c614c: when fenced, a superseded refetch (a newer reconnect /
    /// re-auth / gap recovery already refetched or owns the screen) never
    /// replaces the transcript. `nil` keeps the pre-existing unconditional
    /// behavior for unfenced callers.
    /// Result of an authoritative-history refetch (see `refetchAuthoritativeHistory`).
    enum HistoryRefetchOutcome: Equatable {
        /// The snapshot replaced the transcript.
        case applied
        /// Live events / streaming / a user mutation landed while the request
        /// was in flight, on every allowed attempt: the snapshot was NOT
        /// applied and the transcript stays flagged incomplete.
        case rejectedStale
        /// A newer request, a newer recovery operation or a session change
        /// owns the transcript; this response was discarded.
        case superseded
        case failed
        case cancelled
    }

    /// Attempts per call before giving up on a quiet moment.
    static let maxRefetchAttempts = 3

    /// Authoritative refetch that can never overwrite newer local state.
    ///
    /// A response is applied only if, since its request began: no live event
    /// or local mutation touched the transcript (`transcriptMutationRevision`),
    /// no newer refetch started (`refetchSequence`,
    /// which rejects out-of-order responses), the opened session is unchanged,
    /// the recovery token is still current and the task was not cancelled.
    /// A stale response is retried (bounded by `maxRefetchAttempts`). If every attempt is stale
    /// the transcript is flagged incomplete and one more refresh is armed for
    /// the next quiet moment (turn completion), still governed by
    /// `GapRecoveryGovernor`.
    @discardableResult
    func refetchAuthoritativeHistory(
        sessionID: String,
        fencedBy token: Int? = nil,
        allowDuringStream: Bool = false,
        originRevision: UInt64? = nil,
        originWasEmpty: Bool? = nil
    ) async -> HistoryRefetchOutcome {
        let requestOriginRevision = originRevision ?? transcriptMutationRevision
        let requestOriginWasEmpty = originWasEmpty ?? allRows.isEmpty
        for _ in 0..<Self.maxRefetchAttempts {
            guard !Task.isCancelled else { return .cancelled }
            // A turn is streaming: the snapshot may lack the in-progress reply
            // and later deltas would attach to the wrong row. Do not fetch;
            // flag and re-arm for turn completion. The unrecoverable-gap path
            // opts out: its stream is already broken and history IS the repair.
            if isStreaming, !allowDuringStream { break }
            let outcome = await refetchHistoryOnce(
                sessionID: sessionID, fencedBy: token, originRevision: requestOriginRevision,
                originWasEmpty: requestOriginWasEmpty,
                allowDuringStream: allowDuringStream)
            if outcome == .failed, historyMayBeIncomplete {
                // A failed refresh (possibly the newer request that superseded
                // an earlier valid one) must not leave "refreshing…" with no
                // pending pass: keep the honest notice and re-arm one governed
                // refresh for the next quiet moment.
                integrityNotice = "History may be incomplete — refresh failed. It will retry when the conversation next updates."
                settleRefreshArmed = true
            }
            if outcome != .rejectedStale { return outcome }
        }
        // Busy conversation: do not claim recovery.
        gapGeneration += 1
        historyMayBeIncomplete = true
        integrityNotice = "History may be incomplete — the conversation was busy while refreshing. It will refresh when it settles."
        settleRefreshArmed = true
        return .rejectedStale
    }

    @MainActor
    private func refetchHistoryOnce(
        sessionID: String,
        fencedBy token: Int?,
        originRevision: UInt64,
        originWasEmpty: Bool,
        allowDuringStream: Bool
    ) async -> HistoryRefetchOutcome {
        refetchSequence += 1
        let sequence = refetchSequence
        let revisionAtRequest = transcriptMutationRevision
        let gapGenerationAtRequest = gapGeneration
        let sessionAtRequest = openedSessionID
        // H1: a failed fetch must NEVER wipe the transcript. Cached/projection
        // rows stay rendered, an honest non-secret error surfaces, and the
        // placeholder stays armed only if nothing ever landed (still loading,
        // not failed-slate) — retry rides the next reconnect/replay hydration.
        do {
            // #188: paged mode reads the newest page over REST, never the
            // whole-lineage session.history frame.
            let fetched = try await fetchAuthoritativeSnapshot(sessionID: sessionID)
            // #230: a page arrived, so the skeleton probe is settled.
            if fetched.latestPage != nil { pagedProbeFallbackAllowed = false }
            let messages = fetched.messages
            if Task.isCancelled { return .cancelled }
            guard isCurrent(token) else { return .superseded }
            guard sequence == refetchSequence else { return .superseded }
            guard openedSessionID == sessionAtRequest,
                  openedSessionID == nil || openedSessionID == sessionID else { return .superseded }
            guard transcriptMutationRevision == revisionAtRequest else { return .rejectedStale }
            // A gap replay is in flight and may carry events this snapshot lacks.
            guard gapReplaysInFlight == 0 else { return .rejectedStale }
            // A turn that began in flight is already covered by the revision
            // (messageStart bumps it); one still open now must not be replaced.
            if isStreaming, !allowDuringStream { return .rejectedStale }
            if messages.isEmpty {
                // An empty snapshot can settle an already-empty transcript.
                // It cannot erase existing cache/live rows: a successful send
                // may not have reached durable history yet, and the empty
                // server response is not proof that the local transcript was
                // removed. Also reject an opening fetch if rows arrived since
                // its request was scheduled.
                guard originWasEmpty, transcriptMutationRevision == originRevision else {
                    hydratedFromCache = false
                    isHistoryHydrationInProgress = false
                    historyLoadError = nil
                    // Not proven: the server may simply not have persisted the
                    // live rows yet. Treat as stale so the incomplete flag and
                    // the armed refresh stay accurate.
                    return .rejectedStale
                }
                // Authoritative empty (session.history always carries the
                // persisted rows) — the session genuinely has no messages.
                allRows = []
                transcriptOpenInterval?.end(variant: .empty)
                if gapGeneration == gapGenerationAtRequest { historyMayBeIncomplete = false }
                hydratedFromCache = false
                isHistoryHydrationInProgress = false
                historyLoadError = nil
                snapshotGeneration &+= 1
                return .applied
            }
            if isPagedHistory {
                // #188: the newest page replaces only the tail; older pages
                // the user already loaded stay (see mergeLatestPage).
                let previousRows = allRows
                allRows = Self.mergeLatestPage(
                    existing: allRows, latest: messages,
                    preserveOlder: pagedOlderPageCount > 0,
                    nextRowID: { nextRowID() }
                )
                carryDerivedRowState(into: &allRows, from: previousRows)
                adoptHistoryReactions(into: Array(allRows.suffix(messages.count)), from: messages)
                if let page = fetched.latestPage {
                    pagedGeneration &+= 1
                    // Older pages are counted from the top; until one loads,
                    // the newest page alone defines the next offset.
                    if pagedOlderPageCount == 0 {
                        pagedNextOffset = page.returned
                        hasOlderHistory = page.hasOlder
                    }
                    // #230: the long-chat notice appears only for a chat that
                    // really has older rows.
                    if page.hasOlder, pagedHistoryNotice == nil {
                        pagedHistoryNotice = Self.pagedHistoryNoticeCopy
                    }
                }
            } else if hydratedFromCache {
                // H1 flash-free swap (see applyOpenedSession): preserve row
                // identities across the cache→authoritative handoff.
                let previousRows = allRows
                allRows = Self.mergePreservingIDs(
                    existing: allRows, authoritative: messages,
                    nextRowID: { nextRowID() }
                )
                // Cards D+E: preserved row identities keep their cited
                // artifacts (the wire's history projection carries no tool
                // results) and any in-flight generation animation.
                carryDerivedRowState(into: &allRows, from: previousRows)
                adoptHistoryReactions(into: allRows, from: messages)
            } else {
                allRows = messages.map { Self.row(from: $0, id: nextRowID()) }
                adoptHistoryReactions(into: allRows, from: messages)
            }
            transcriptOpenInterval?.end(variant: .live)
            if gapGeneration == gapGenerationAtRequest { historyMayBeIncomplete = false }
            hydratedFromCache = false
            isHistoryHydrationInProgress = false
            historyLoadError = nil
            // History is snapshot-authoritative, not event-id tagged: drop the
            // cursor so the next stamped live event re-establishes continuity
            // from the freshest server state instead of false-gap-firing against
            // a stale cursor.
            lastAppliedEventID = nil
            snapshotGeneration &+= 1
            Task { await persistTranscript() }
            return .applied
        } catch {
            if Task.isCancelled || error is CancellationError { return .cancelled }
            guard isCurrent(token) else { return .superseded }
            // #230: the skeleton's first page failed (route missing, dashboard
            // unreachable, unpersisted session…). Fall back to the pre-#230
            // `session.history` load instead of leaving the chat without history.
            if isPagedHistory, pagedProbeFallbackAllowed, error is SessionHistoryPagingError {
                leavePagedHistory()
                return await refetchHistoryOnce(
                    sessionID: sessionID, fencedBy: token,
                    originRevision: originRevision, originWasEmpty: originWasEmpty,
                    allowDuringStream: allowDuringStream)
            }
            // #188: a chat whose full history cannot cross the frame cap pages
            // from now on. The refetch repeats through the pager.
            if !isPagedHistory, oversizedFrameSeen, historyPager != nil {
                enterPagedHistory()
                return await refetchHistoryOnce(
                    sessionID: sessionID, fencedBy: token,
                    originRevision: originRevision, originWasEmpty: originWasEmpty,
                    allowDuringStream: allowDuringStream)
            }
            if let paging = error as? SessionHistoryPagingError {
                if case .unsupported = paging {
                    // Chat stays open, composer stays usable; the cache rows
                    // (if any) remain on screen. Clear the loading placeholder
                    // so the honest notice is what the user sees.
                    historyLoadError = Self.pagingUnsupportedCopy
                    if allRows.isEmpty { isHistoryHydrationInProgress = false }
                } else {
                    historyLoadError = "History unavailable — \(Self.nonSecret(error))"
                }
                return .failed
            }
            historyLoadError = "History unavailable — \(Self.nonSecret(error))"
            return .failed
        }
    }

    /// #188: the authoritative snapshot for an authoritative refetch. Paged
    /// mode reads the newest page over REST and never the whole-lineage
    /// `session.history` frame; the page's raw counts travel with the messages
    /// so bookkeeping applies only when the snapshot is applied.
    private struct AuthoritativeSnapshot {
        let messages: [SessionMessage]
        let latestPage: SessionHistoryPage?
    }

    private func fetchAuthoritativeSnapshot(sessionID: String) async throws -> AuthoritativeSnapshot {
        guard isPagedHistory, let pager = historyPager else {
            let history = try await session.history.fetchSessionHistory(sessionID: sessionID)
            return AuthoritativeSnapshot(messages: history.messages, latestPage: nil)
        }
        let page = try await pager.fetchLatestPage(
            sessionID: pagedSessionKey(runtimeID: sessionID),
            profile: route.profileSlug.rawValue,
            offset: 0,
            limit: Self.pagedHistoryPageSize
        )
        return AuthoritativeSnapshot(messages: page.messages, latestPage: page)
    }

    /// #188: explicit user action — load the next OLDER page of a paged chat.
    ///
    /// Offsets count the RAW newest-first rows already covered, so the next
    /// page starts exactly where the loaded window ends. Rows whose durable id
    /// is already loaded are skipped. New tip rows that arrived since the last
    /// page only shift offsets toward overlap, never toward a gap, so dedupe
    /// covers them. Concurrent calls are ignored (one request in flight).
    public func loadOlderHistory() async {
        guard isPagedHistory, hasOlderHistory, !isLoadingOlderHistory,
              let pager = historyPager, let runtimeID = openedSessionID else { return }
        isLoadingOlderHistory = true
        olderHistoryError = nil
        defer { isLoadingOlderHistory = false }
        let generation = pagedGeneration
        let offset = pagedNextOffset
        do {
            let page = try await pager.fetchLatestPage(
                sessionID: pagedSessionKey(runtimeID: runtimeID),
                profile: route.profileSlug.rawValue,
                offset: offset,
                limit: Self.pagedHistoryPageSize
            )
            // A newer tip merge, a re-entered paged mode, or a different open
            // session makes this page's offset stale: discard it, and the next
            // tap requests again from the current cursor.
            guard isPagedHistory, generation == pagedGeneration,
                  openedSessionID == runtimeID else { return }
            prependOlderPage(page)
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            guard isPagedHistory, openedSessionID == runtimeID else { return }
            olderHistoryError = "Earlier messages did not load — \(Self.nonSecret(error))"
        }
    }

    /// #188: prepend one older page. Rows already loaded (by durable row id)
    /// and rows at or above the oldest loaded id are skipped, so the transcript
    /// never duplicates or reorders. Prepended rows keep the ascending numeric
    /// row id order.
    private func prependOlderPage(_ page: SessionHistoryPage) {
        // The page covers raw rows [offset, offset + returned) from the top.
        pagedNextOffset = page.offset + page.returned
        hasOlderHistory = page.hasOlder
        pagedOlderPageCount += 1
        let loadedIDs = Set(allRows.compactMap(\.rowID))
        let oldestLoaded = allRows.compactMap { $0.rowID.flatMap { Int($0) } }.min()
        let fresh: [(id: Int, message: SessionMessage)] = page.messages.compactMap { message in
            guard let rowID = message.rowID, let numeric = Int(rowID),
                  !loadedIDs.contains(rowID) else { return nil }
            if let oldestLoaded, numeric >= oldestLoaded { return nil }
            return (numeric, message)
        }
        .sorted { $0.id < $1.id }
        guard !fresh.isEmpty else {
            olderHistoryError = nil
            return
        }
        let messages = fresh.map(\.message)
        let rows = messages.map { Self.row(from: $0, id: nextRowID()) }
        allRows = rows + allRows
        adoptHistoryReactions(into: rows, from: messages)
        Task { await persistTranscript() }
    }

    /// The transcript-mutating rendering switch (the former `apply` body).
    private func render(_ event: ConversationEvent) {
        switch event {
        case .messageStart:
            appendRow(.init(id: nextRowID(), kind: .assistant, text: "", isStreaming: true))
            flushPendingReasoning()
            isStreaming = true
            phase = .streaming
            spokenThisTurn = false
            speechChunker.reset()

        case .messageDelta(_, let text, _, _):
            appendToAssistant(text)
            if let firstTokenInterval {
                firstTokenInterval.end(variant: .live)
                self.firstTokenInterval = nil
            }
            if isVoiceModeEnabled && handsFreePhase != .listening {
                // Speak the reply as it streams, one whole sentence at a
                // time (never word fragments, never markdown symbols).
                speakStreamedText(text)
            }
            if !isStreaming {
                isStreaming = true
                phase = .streaming
            }

        case .messageInterim(_, let text, let alreadyStreamed, _):
            if !alreadyStreamed {
                appendToAssistant(text)
                if isVoiceModeEnabled && handsFreePhase != .listening {
                    // Not streamed as a delta: feed it through the same
                    // sentence chunker.
                    speakStreamedText(text)
                }
            }

        case .messageComplete(_, let text, let status, let error, _):
            let isError = status == "error" || error != nil
            // A reply that arrived whole (no deltas) still ends the interval.
            firstTokenInterval?.end(isError ? .failed : .completed, variant: .live)
            firstTokenInterval = nil
            if let idx = lastAssistantIndex {
                allRows[idx].text = text.isEmpty ? allRows[idx].text : text
                allRows[idx].isStreaming = false
                allRows[idx].isFailed = isError
            }
            if isVoiceModeEnabled && !isError && handsFreePhase != .listening {
                // Exactly once: the unspoken tail after streamed sentences,
                // or the whole complete text when nothing was spoken yet.
                speakReplyCompletion(text)
            } else {
                speechChunker.reset()
            }
            spokenThisTurn = false
            continueHandsFreeAfterReply()
            isStreaming = false
            turnStartedAt = nil
            phase = .ready
            // P0-8: a completed turn must not carry buffered reasoning into
            // the next one (e.g. an errored turn that never minted a row).
            pendingReasoning = nil
            // R9-T3: settle the context meter with the authoritative RPC
            // figure (the streamed ticks stop at this frame).
            Task { await refreshUsageSnapshot() }
            if isError, let error {
                errorMessage = error
            }
            // Card E: the turn settled — a generation that never reported its
            // own result is over (failed when the turn failed, cut short
            // otherwise). The animation never outlives its turn.
            stopInFlightImageGenerations(reason: isError ? .failed : .cancelled)
            Task { await persistTranscript() }

        case .thinkingDelta(_, let text, _),
             .reasoningDelta(_, let text, _),
             .reasoningAvailable(_, let text, _):
            appendThinking(text)

        case .statusUpdate(_, let kind, let text, _):
            appendRow(.init(id: nextRowID(), kind: .status, text: text, detail: kind))

        case .toolStart(_, _, let name, let context, _, _):
            // P0-8: on the live wire `tool.generating` can arrive BEFORE
            // `tool.start` (probe seq 66 vs 68) and mints a placeholder tool
            // row via updateLastTool. Adopt that row instead of appending a
            // second one — tool names must render as a single chip, never
            // duplicated inline. (Search scoped to the current turn, matching
            // updateLastTool's geometry.)
            let lowerBound = (lastAssistantIndex ?? -1) + 1
            let rowIndex: Int
            if let idx = allRows[lowerBound...].lastIndex(where: { $0.kind == .tool && $0.text == name }) {
                if let context, !context.isEmpty {
                    allRows[idx].detail = context
                }
                allRows[idx].toolIsInFlight = true
                rowIndex = idx
            } else {
                appendRow(.init(id: nextRowID(), kind: .tool, text: name, detail: context, toolIsInFlight: true))
                rowIndex = allRows.count - 1
            }
            // Card E: a verified generation start (by tool name) begins the
            // branded animation on this row.
            applyGenerationTransition(triggeredBy: event, onRowAt: rowIndex)

        case .toolGenerating(_, let name, _):
            applyGenerationTransition(triggeredBy: event, onRowAt: updateLastTool(name, generating: true))

        case .toolProgress(_, _, let name, let text, _):
            if let name {
                applyGenerationTransition(
                    triggeredBy: event,
                    onRowAt: updateLastTool(name, generating: true, progress: text))
            }

        case .toolComplete(_, _, let name, let summary, let resultText, _):
            let rowIndex = updateLastTool(name, generating: false, progress: summary)
            // Card D: a completed generation result becomes an inline artifact
            // on THIS row (dedupe by reference identity across replay/reconnect).
            if let rowIndex {
                // Card E: settle the animation FIRST — delivered (result) or
                // stopped (explicit failure) — so it hands straight over to
                // the artifact slot and can never overlap the image.
                applyGenerationTransition(triggeredBy: event, onRowAt: rowIndex)
                attachGeneratedImageCitations(toolName: name, resultText: resultText, toRowAt: rowIndex)
            }

        case .backgroundComplete(_, _, let text, _):
            appendRow(.init(id: nextRowID(), kind: .system, text: text ?? "Background task complete"))

        case .sessionInfo(_, let model, let provider, let title, let cwd, let profileName, let yolo, let approvalMode, _):
            if let model, let provider {
                sessionModel = "\(model) · \(provider)"
            } else if let model {
                sessionModel = model
            }
            sessionTitle = title ?? sessionTitle
            // Top chip bar: retain the working folder + profile so the
            // header chips stay live (nil keeps the previous value — the
            // gateway only re-sends fields that changed).
            if let cwd { sessionCWD = cwd }
            if let profileName { sessionProfileName = profileName }
            // R9-T3: adopt the approval-bypass readback (effective OR of
            // config mode / env / session flag — server.py:7758).
            approvalViewModel?.applySessionInfo(yolo: yolo, approvalMode: approvalMode)

        case .usageUpdate(_, let snapshot, _):
            // R9-T3: live context meter tick (server.py:13133) — applies to
            // the tooling VM only; the transcript is untouched.
            toolingViewModel?.applyUsage(snapshot)

        case .approvalRequested(let sid, let requestID, let command, let detail, let choices, _):
            // R9-T1: surface the blocked dangerous command in the banner.
            // The session filter above already dropped other sessions'
            // approvals; the redaction pass lives in the approval VM.
            approvalViewModel?.handleApprovalRequest(
                ApprovalRequest(
                    requestID: requestID,
                    sessionID: sid,
                    command: command,
                    detail: detail,
                    choices: choices
                )
            )

        case .serverRequest(let request):
            // P0.1: approval / clarify / sudo / secret raised as a JSON-RPC
            // request (live, or re-delivered by `open_requests` on resume).
            // The legacy `approval.request` event above keeps working for
            // gateways that predate server requests.
            switch request.kind {
            case .approval(let approval):
                approvalViewModel?.handleApprovalRequest(approval)
            case .clarify, .sudo, .secret:
                serverPromptViewModel?.handle(request)
            }

        case .requestCancelled(_, let requestID, _, _, _):
            // P0.1: `request.cancel` — the gateway withdrew the request.
            // Dismiss the matching prompt only; a withdrawal is never a
            // denial, so nothing is sent.
            approvalViewModel?.cancelServerRequest(id: requestID)
            serverPromptViewModel?.cancel(requestID: requestID)

        case .error(_, let message, _):
            appendRow(.init(id: nextRowID(), kind: .error, text: message, isFailed: true))
            isStreaming = false
            turnStartedAt = nil
            phase = .ready
            errorMessage = message
            // Card E: a turn-level error ends any in-flight generation.
            stopInFlightImageGenerations(reason: .failed)

        case .sessionTitleUpdate(_, let title, _):
            // The gateway auto-titled the session (methods_session.py:1427).
            // Adopt into the header state; the transcript stays clean.
            sessionTitle = title

        case .toolOutputRisk(_, _, let name, let risk, _, _):
            markToolRisk(risk, toolName: name)

        case .unknown:
            // A newer gateway's event this build doesn't model stays out of
            // the transcript: a raw wire name ("Unknown event: x.y") means
            // nothing to the reader. The decoder still preserves it.
            break
        }
    }

    // MARK: Status watcher — detect mid-stream drop / 4401

    private func startStatusWatcher() {
        statusWatcher?.cancel()
        statusWatcher = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: self.statusInterval)
                guard !Task.isCancelled else { break }
                // Read the cached connection state even after a recent frame.
                // Freshness is historical evidence, not permission to ignore
                // a confirmed disconnect or authentication failure. This is a
                // local status read, not a network probe; transport heartbeat
                // scheduling and its freshness optimization remain unchanged.
                let status = self.session.status
                await self.handleStatusChange(status)
            }
        }
    }

    @MainActor
    private func handleStatusChange(_ status: GatewayStatus) {
        switch status {
        case .offline, .unsupported:
            if phase == .streaming || phase == .ready {
                finalizeStreamingRow()
                isStreaming = false
                phase = .disconnected
                errorMessage = nil
            }
            // Card E: the transport dropped — an in-flight generation can no
            // longer report, so the animation stops (never spins forever).
            stopInFlightImageGenerations(reason: .disconnected)
        case .authenticationRequired:
            // M11: 4401 → surface re-auth UX, NEVER a silent retry.
            if phase == .streaming || phase == .ready {
                finalizeStreamingRow()
                isStreaming = false
            }
            phase = .authRequired
            errorMessage = "Authentication required — re-authenticate to continue."
            stopInFlightImageGenerations(reason: .disconnected)
        case .online, .degraded, .connecting:
            break
        }
    }

    // MARK: Replay hydration (M6)

    /// t_e77c614c: when fenced by a recovery token, a superseded hydration
    /// (a newer reconnect / re-auth owns the screen) never surfaces its
    /// notice, refetches history, or settles state.
    private func runReplayHydration(fencedBy token: Int) async {
        do {
            let outcomes = try await session.replay.replayAfterReconnect()
            guard isCurrent(token) else { return }
            replayNotice = Self.replayNotice(outcomes, openSessionID: openedSessionID)
            // If the epoch changed or replay was truncated, the authoritative
            // transcript must be refetched (spec §9.5/§9.6). All three paths
            // route through refetchAuthoritativeHistory so the conversation
            // cursor is DROPPED with the snapshot (t_8401d3c3 round 1): the
            // gateway's per-session seq is in-memory, so after a process
            // restart (epoch change) live events restart at seq 1 while the
            // client may hold a high-watermark cursor — a kept cursor would
            // classify the entire next turn as duplicates and drop it
            // silently (the exact loss this card forbids).
            for outcome in outcomes {
                switch outcome {
                case .truncated(let sid), .failed(let sid, _):
                    // DEV14: outcomes now span every watermarked session; only
                    // the open session's transcript may be refetched here.
                    guard openedSessionID == nil || sid == openedSessionID else { break }
                    await refetchAuthoritativeHistory(sessionID: sid, fencedBy: token)
                case .epochChanged, .historyIncomplete:
                    if let sid = openedSessionID {
                        await refetchAuthoritativeHistory(sessionID: sid, fencedBy: token)
                    }
                default:
                    break
                }
            }
        } catch {
            guard isCurrent(token) else { return }
            replayNotice = "Replay unavailable after reconnect."
        }
    }

    // MARK: Transcript mutation helpers

    private var lastAssistantIndex: Int? {
        allRows.lastIndex { $0.kind == .assistant }
    }

    private func appendToAssistant(_ text: String) {
        if let idx = lastAssistantIndex {
            allRows[idx].text += text
            allRows[idx].isStreaming = true
        } else {
            appendRow(.init(id: nextRowID(), kind: .assistant, text: text, isStreaming: true))
            flushPendingReasoning()
        }
    }

    /// P0-8: reasoning/thinking text accumulates in `pendingReasoning` until
    /// THIS turn's assistant row exists. It is never appended to a previous,
    /// completed assistant row — that leaked the previous turn's reasoning
    /// into the new turn's bubble (and, across a resume, foreign session
    /// content into the transcript).
    private func appendThinking(_ text: String) {
        if let idx = lastAssistantIndex, isStreaming {
            allRows[idx].detail = (allRows[idx].detail ?? "") + text
        } else {
            pendingReasoning = (pendingReasoning ?? "") + text
        }
    }

    /// Attach any buffered pre-start reasoning to the freshly created
    /// assistant row and clear the buffer.
    private func flushPendingReasoning() {
        guard let buffered = pendingReasoning, !buffered.isEmpty else { return }
        pendingReasoning = nil
        if let idx = lastAssistantIndex {
            allRows[idx].detail = (allRows[idx].detail ?? "") + buffered
        }
    }

    private func finalizeStreamingRow() {
        guard let idx = lastAssistantIndex else { return }
        allRows[idx].isStreaming = false
    }

    /// `tool.output_risk`: badge the flagged tool row in the CURRENT turn —
    /// the newest row with that tool name, else the newest tool row when the
    /// frame names none. A row flagged twice keeps the higher level. A frame
    /// with no tool row to attach to adds a tool row of its own, so the
    /// warning is never silently lost.
    private func markToolRisk(_ risk: ToolOutputRisk, toolName: String?) {
        let lowerBound = (lastAssistantIndex ?? -1) + 1
        let name = toolName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let index: Int?
        if !name.isEmpty {
            index = allRows[lowerBound...].lastIndex(where: { $0.kind == .tool && $0.text == name })
        } else {
            index = allRows[lowerBound...].lastIndex(where: { $0.kind == .tool })
        }
        if let index {
            allRows[index].toolRisk = max(allRows[index].toolRisk ?? risk, risk)
        } else {
            var row = ConversationRow(id: nextRowID(), kind: .tool, text: name.isEmpty ? "Tool output" : name)
            row.toolRisk = risk
            appendRow(row)
        }
    }

    private func updateLastTool(_ name: String, generating: Bool, progress: String? = nil) -> Int? {
        // P0-8: match within the CURRENT turn only. A turn's tool rows arrive
        // AFTER the previous assistant reply (user → reasoning → tools →
        // message.start), so the search range starts past the last assistant
        // row; before any assistant row exists, the whole transcript is the
        // current turn. Without this, a repeated tool name in a later turn
        // resurrected a finished chip in an earlier one.
        let lowerBound = (lastAssistantIndex ?? -1) + 1
        if let idx = allRows[lowerBound...].lastIndex(where: { $0.kind == .tool && $0.text == name }) {
            if let progress, !progress.isEmpty {
                allRows[idx].detail = progress
            } else {
                allRows[idx].detail = generating ? "Generating…" : allRows[idx].detail
            }
            // FB5: ground truth for the compact-group fold — set from THIS
            // frame's own `generating` flag, never inferred from the detail
            // string (a `tool.complete` with no summary leaves the prior
            // "Generating…" text in place; the in-flight flag must still
            // clear so the row can fold once it truly completes).
            allRows[idx].toolIsInFlight = generating
            return idx
        } else {
            appendRow(.init(id: nextRowID(), kind: .tool, text: name, detail: generating ? "Generating…" : nil, toolIsInFlight: generating))
            return allRows.count - 1
        }
    }

    // MARK: Card E — image-generation animation lifecycle

    /// Apply one frame to a tool row's generation activity. The pure rule
    /// owns what counts as a verified start/terminal frame; the VM only
    /// routes frames to the row the frame addressed.
    private func applyGenerationTransition(triggeredBy event: ConversationEvent, onRowAt index: Int?) {
        guard let index, allRows.indices.contains(index) else { return }
        guard let next = ImageGenerationRules.transition(
            current: allRows[index].generationActivity, event: event) else { return }
        allRows[index].generationActivity = next
    }

    /// Stop every in-flight generation when the turn/transport settles
    /// without the tool's own terminal frame (turn error, turn end without a
    /// result, interrupt, disconnect). The animation is a claim about work in
    /// flight — it must never outlive the work.
    private func stopInFlightImageGenerations(reason: ImageGenerationStop) {
        for index in allRows.indices {
            guard let next = ImageGenerationRules.stopped(
                allRows[index].generationActivity, reason: reason) else { continue }
            allRows[index].generationActivity = next
        }
    }

    // MARK: Card D — generated-image artifact capture

    /// Record an `image_generate` citation on the TOOL row that cited it (the
    /// "correct bubble" is the row whose result named the artifact — never a
    /// positional guess). Replayed/re-delivered frames hit the same row and
    /// the same reference identity, so nothing duplicates; the echo-strip set
    /// is recorded even when no gateway-local path is retrievable (URL-only
    /// results still de-dupe prose).
    private func attachGeneratedImageCitations(toolName: String, resultText: String?, toRowAt index: Int) {
        guard allRows.indices.contains(index),
              let citation = GeneratedImageRules.citation(toolName: toolName, resultJSON: resultText) else { return }
        let rowID = allRows[index].id
        if !(citationsByRowID[rowID]?.contains(citation) ?? false) {
            citationsByRowID[rowID, default: []].append(citation)
        }
        guard let reference = GeneratedImageRules.artifactReference(
            for: citation,
            gatewayID: route.gatewayID,
            sessionID: openedSessionID ?? sessionID,
            profile: route.profileSlug.rawValue) else { return }
        var artifacts = allRows[index].artifacts ?? []
        guard !artifacts.contains(reference) else { return }
        artifacts.append(reference)
        allRows[index].artifacts = artifacts
        onArtifactObserved?(reference, sessionTitle, route.profileSlug.rawValue)
    }

    /// The de-dupe set for the assistant row at `index`: citations declared by
    /// the tool rows of THAT turn (between the previous assistant row and this
    /// one). Turn-scoped by construction — an earlier or later turn's artifact
    /// never scrubs prose it did not cite.
    private func turnEchoSources(beforeAssistantAt index: Int) -> [String] {
        guard allRows.indices.contains(index), allRows[index].kind == .assistant else { return [] }
        var cursor = index - 1
        while cursor >= 0, allRows[cursor].kind != .assistant { cursor -= 1 }
        let lower = cursor + 1
        guard lower < index else { return [] }
        var sources: [String] = []
        for rowIndex in lower..<index {
            if let citations = citationsByRowID[allRows[rowIndex].id] {
                sources.append(contentsOf: citations.flatMap(\.echoSources))
            }
        }
        return sources
    }

    /// Carry derived row state the wire does not re-deliver across a
    /// transcript rebuild that preserved row identities (the
    /// cache→authoritative swap): cited artifact references (card D — the
    /// history projection carries no tool results) and the image-generation
    /// activity of an in-flight call (card E — the projection cannot know a
    /// tool is still running). The row identity is what keeps both attached
    /// to the bubble they belong to.
    private func carryDerivedRowState(into rows: inout [ConversationRow], from previous: [ConversationRow]) {
        var artifactsByID: [String: [ArtifactReference]] = [:]
        var activityByID: [String: ImageGenerationActivity] = [:]
        for row in previous {
            if !(row.artifacts ?? []).isEmpty {
                artifactsByID[row.id] = row.artifacts
            }
            if let activity = row.generationActivity {
                activityByID[row.id] = activity
            }
        }
        guard !artifactsByID.isEmpty || !activityByID.isEmpty else { return }
        for index in rows.indices {
            if let carried = artifactsByID[rows[index].id], rows[index].artifacts == nil {
                rows[index].artifacts = carried
            }
            if let carried = activityByID[rows[index].id], rows[index].generationActivity == nil {
                rows[index].generationActivity = carried
            }
        }
    }

    private func appendRow(_ row: ConversationRow) {
        allRows.append(row)
        transcriptMutationRevision &+= 1
    }

    private func nextRowID() -> String {
        rowCounter += 1
        return "row-\(rowCounter)"
    }

    // MARK: Persistence (M10 — cold-start history)

    private func persistTranscript() async {
        guard let sid = openedSessionID else { return }
        // P2-8: persist the AUTHORITATIVE history (`allRows`), never the capped
        // display window — so retention never loses history from the cache.
        let messages = allRows.compactMap { Self.sessionMessage(from: $0) }
        try? await cache.saveHistory(
            SessionHistory(sessionID: sid, count: messages.count, messages: messages),
            for: route.gatewayID
        )
    }

    // MARK: R10-T2 — message reactions (Tapback)

    /// React to (or toggle) one transcript row's message via `message.react`.
    ///
    /// Target resolution: the row's durable `row_id` when it has one; a live
    /// row (streamed this session, not yet round-tripped through a resume)
    /// addresses `newest_role` — the newest persisted row of that role,
    /// which is the message the user just reacted to
    /// (methods_session.py:1576-1579). Re-sending the same emoji is a
    /// server-side RETRACT (hermes_state.py:13008) — the client toggles by
    /// sending again. Optimistic update with rollback on error; server truth
    /// (the post-write reaction list) settles the row.
    public func react(rowID: String?, kind: ConversationRow.Kind = .user, emoji: String) async {
        reactionError = nil
        guard let sid = openedSessionID else {
            reactionError = "Reactions need an open session"
            return
        }
        if reactionSeam is UnsupportedReactionProviding {
            reactionError = "Reactions aren't supported by this gateway"
            return
        }
        // Resolve the wire target.
        let target: MessageReactionTarget
        if let rowID {
            target = .durable(rowID: rowID)
        } else {
            guard let role = Self.wireRole(for: kind),
                  let live = MessageReactionTarget(liveRole: role) else {
                reactionError = "This message can't be reacted to yet"
                return
            }
            target = live
        }
        // Optimistic update keyed on the ROW id the UI addressed (durable id
        // when present, else the transcript row id).
        let displayKey = rowID ?? Self.liveRowKey(kind: kind)
        let prior = reactionsByRowID[displayKey] ?? .empty
        let optimistic = prior.applyingOwnReaction(emoji)
        reactionsByRowID[displayKey] = optimistic
        do {
            let result = try await reactionSeam.react(sessionID: sid, target: target, emoji: emoji)
            // Server truth settles — keyed on the durable id the write
            // landed on. On the live path (newest_role) the addressed row
            // is PROMOTED to that durable id, so it projects through this
            // key and the chip survives the settle (QA round-1 defect: the
            // settle used to drop the live-* key while the row still
            // projected through it — the chip vanished exactly when the
            // server confirmed it).
            let snapshot = MessageReactionsSnapshot(result)
            if snapshot.reactions.isEmpty {
                reactionsByRowID.removeValue(forKey: result.rowID)
            } else {
                reactionsByRowID[result.rowID] = snapshot
            }
            settleReactionKeys(wireTarget: target, displayKey: displayKey, resultRowID: result.rowID)
        } catch {
            // Rollback: restore the pre-optimistic state (absent = none).
            if prior.reactions.isEmpty {
                reactionsByRowID.removeValue(forKey: displayKey)
            } else {
                reactionsByRowID[displayKey] = prior
            }
            reactionError = Self.nonSecret(error)
        }
    }

    /// Clear the local user's reaction on a row (`emoji: null`).
    public func clearReaction(rowID: String?, kind: ConversationRow.Kind = .user) async {
        reactionError = nil
        guard let sid = openedSessionID else {
            reactionError = "Reactions need an open session"
            return
        }
        if reactionSeam is UnsupportedReactionProviding {
            reactionError = "Reactions aren't supported by this gateway"
            return
        }
        let target: MessageReactionTarget
        if let rowID {
            target = .durable(rowID: rowID)
        } else {
            guard let role = Self.wireRole(for: kind),
                  let live = MessageReactionTarget(liveRole: role) else {
                reactionError = "This message can't be reacted to yet"
                return
            }
            target = live
        }
        let displayKey = rowID ?? Self.liveRowKey(kind: kind)
        let prior = reactionsByRowID[displayKey] ?? .empty
        let optimistic = prior.clearingOwnReaction()
        if optimistic.reactions.isEmpty {
            reactionsByRowID.removeValue(forKey: displayKey)
        } else {
            reactionsByRowID[displayKey] = optimistic
        }
        do {
            let result = try await reactionSeam.react(sessionID: sid, target: target, emoji: nil)
            if result.reactions.isEmpty {
                reactionsByRowID.removeValue(forKey: result.rowID)
            } else {
                reactionsByRowID[result.rowID] = MessageReactionsSnapshot(result)
            }
            settleReactionKeys(wireTarget: target, displayKey: displayKey, resultRowID: result.rowID)
        } catch {
            if prior.reactions.isEmpty {
                reactionsByRowID.removeValue(forKey: displayKey)
            } else {
                reactionsByRowID[displayKey] = prior
            }
            reactionError = Self.nonSecret(error)
        }
    }

    /// Dismiss the reaction error banner.
    public func clearReactionError() {
        reactionError = nil
    }

    /// The wire role a live row maps to (only user/assistant rows are
    /// reactable via newest_role; tool/status/system rows are not).
    static func wireRole(for kind: ConversationRow.Kind) -> String? {
        switch kind {
        case .user: return "user"
        case .assistant: return "assistant"
        default: return nil
        }
    }

    /// Stable in-flight key for a live (row_id-less) row awaiting its
    /// durable id from the server.
    static func liveRowKey(kind: ConversationRow.Kind) -> String {
        "live-\(kind == .user ? "user" : "assistant")"
    }

    /// Post-settle key reconciliation for a reaction write (QA round-1
    /// defect fix). The optimistic update keyed under `displayKey` (durable
    /// id or live-* key); server truth lands under `resultRowID`.
    /// - Durable path: the keys match, nothing to reconcile.
    /// - Live path (newest_role): the newest LIVE row of that kind is
    ///   PROMOTED to `resultRowID` — it now projects through the durable
    ///   key, so the settled chip stays visible and Clear Reaction remains
    ///   reachable — and the in-flight live-* entry is dropped.
    private func settleReactionKeys(
        wireTarget: MessageReactionTarget,
        displayKey: String,
        resultRowID: String
    ) {
        if wireTarget.rowID != nil {
            // Durable write: server truth settled under the same key the
            // optimistic update used. Nothing to reconcile.
            return
        }
        guard let role = wireTarget.newestRole else { return }
        let kind: ConversationRow.Kind = role == "user" ? .user : .assistant
        // Promote the newest live row of this kind to the durable id the
        // server assigned. Skip when no live row addresses it (e.g. the row
        // already round-tripped through a resume — then a durable row
        // carries the same id and no live-* key exists to reconcile).
        if let idx = allRows.lastIndex(where: {
            $0.kind == kind && $0.rowID == nil
        }) {
            allRows[idx].rowID = resultRowID
            transcriptMutationRevision &+= 1
        }
        // Drop the in-flight live-* entry (the promoted row now reads the
        // durable key; a next live write optimistically starts fresh).
        if displayKey != resultRowID {
            reactionsByRowID.removeValue(forKey: displayKey)
        }
    }

    /// Adopt history-carried reactions when rows (re)load (durable rows
    /// only — live rows never carry them on the wire). Rows without a
    /// durable row_id cannot be keyed — their reactions (if any ever appear)
    /// are ignored.
    private func adoptHistoryReactions(into rows: [ConversationRow], from messages: [SessionMessage]) {
        for (row, message) in zip(rows, messages) {
            guard let durableID = row.rowID else { continue }
            if let reactions = message.reactions {
                if reactions.isEmpty {
                    reactionsByRowID.removeValue(forKey: durableID)
                } else {
                    reactionsByRowID[durableID] = MessageReactionsSnapshot(reactions: reactions)
                }
            }
        }
    }

    // MARK: Failure classification

    private func classifyConnectFailure(_ error: any Error) {
        switch error {
        case let connectivity as GatewayConnectivityError:
            switch connectivity {
            case .authenticationRequired:
                phase = .authRequired
                errorMessage = "Authentication required — re-authenticate to continue."
            default:
                phase = .failed(Self.nonSecret(error))
            }
        default:
            phase = .failed(Self.nonSecret(error))
        }
    }

    private func classifyOpenFailure(_ error: any Error) {
        switch error {
        case let conversation as ConversationError:
            switch conversation {
            case .sessionNotFound(let detail):
                phase = .failed("Session not found: \(detail). Start a new conversation.")
            case .sessionTooLongToReload(let count):
                // #188: the chat cannot be reloaded in one piece and this
                // gateway could not page it either.
                phase = .failed(Self.longChatOpenCopy(messageCount: count))
            case .sessionOwnedElsewhere:
                phase = .sessionOwnedElsewhere
            default:
                phase = .failed(Self.nonSecret(error))
            }
        default:
            phase = .failed(Self.nonSecret(error))
        }
    }

    private func classifyTurnFailure(_ error: any Error) {
        switch error {
        case let conversation as ConversationError:
            if case .sessionNotFound(let detail) = conversation {
                phase = .failed("Session not found: \(detail). Start a new conversation.")
            } else {
                errorMessage = Self.nonSecret(error)
                phase = .ready
            }
        default:
            errorMessage = Self.nonSecret(error)
            phase = .ready
        }
    }

    // MARK: Static mapping helpers

    /// H1 (t_01c9d411) — flash-free cache→authoritative swap. Rebuilds rows
    /// from the authoritative messages while PRESERVING identity where the
    /// cache already rendered the same content: a durable gateway `row_id`
    /// match, else an exact content match (kind+text+detail+timestamp) at
    /// the same list position. Unmatched messages get fresh ids. Same
    /// identity ⇒ SwiftUI's ForEach updates bubbles in place instead of
    /// tearing the transcript down and re-popping every row.
    static public func mergePreservingIDs(
        existing: [ConversationRow],
        authoritative: [SessionMessage],
        nextRowID: () -> String
    ) -> [ConversationRow] {
        var byDurableID: [String: String] = [:] // row_id -> rendered row id
        for row in existing {
            if let durable = row.rowID {
                byDurableID[durable] = row.id
            }
        }
        var merged: [ConversationRow] = []
        merged.reserveCapacity(authoritative.count)
        for message in authoritative {
            // Resolve the identity FIRST (id is a let on ConversationRow).
            var id: String
            if let durable = message.rowID, let preserved = byDurableID[durable] {
                id = preserved
            } else if message.rowID == nil,
                      let preserved = contentMatchID(at: merged.count, in: existing, for: message) {
                id = preserved
            } else {
                id = nextRowID()
            }
            merged.append(Self.row(from: message, id: id))
        }
        return merged
    }

    /// Content-match fallback for messages without a durable row_id: the
    /// cached and authoritative lists are both transcript-ordered, so an
    /// exact kind+text+detail+timestamp match at the same position keeps
    /// its rendered id.
    private static func contentMatchID(
        at index: Int, in existing: [ConversationRow], for message: SessionMessage
    ) -> String? {
        guard index < existing.count, existing[index].rowID == nil else { return nil }
        let candidate = Self.row(from: message, id: existing[index].id)
        return existing[index].kind == candidate.kind
            && existing[index].text == candidate.text
            && existing[index].detail == candidate.detail
            && existing[index].timestamp == candidate.timestamp
            ? existing[index].id : nil
    }

    /// Map a persisted `SessionMessage` (history projection) onto a rendered row.
    /// R10-T2: the durable `row_id` rides onto the row (the reaction write
    /// target); history-carried reactions seed `reactionsByRowID` via
    /// `adoptHistoryReactions`.
    static func row(from message: SessionMessage, id: String) -> ConversationRow {
        switch message.role {
        case .user:
            return .init(id: id, kind: .user, text: message.text, timestamp: message.timestamp, rowID: message.rowID)
        case .assistant:
            return .init(id: id, kind: .assistant, text: message.text, detail: message.reasoning, timestamp: message.timestamp, rowID: message.rowID)
        case .tool:
            return .init(id: id, kind: .tool, text: message.toolName ?? message.text, detail: message.toolContext, timestamp: message.timestamp, rowID: message.rowID)
        case .system:
            return .init(id: id, kind: .system, text: message.text, timestamp: message.timestamp, rowID: message.rowID)
        case .unknown:
            return .init(id: id, kind: .system, text: message.text, timestamp: message.timestamp, rowID: message.rowID)
        }
    }

    /// Reverse-map a rendered row onto a persisted `SessionMessage` (M10).
    /// U6: the display-only timestamp round-trips so a cached transcript keeps
    /// its stamped times across re-persists (rows without one stay unstamped).
    static func sessionMessage(from row: ConversationRow) -> SessionMessage? {
        switch row.kind {
        case .user:
            return .init(role: .user, text: row.text, timestamp: row.timestamp)
        case .assistant:
            return .init(role: .assistant, text: row.text, timestamp: row.timestamp, reasoning: row.detail)
        case .tool:
            return .init(role: .tool, text: row.text, timestamp: row.timestamp, toolName: row.text, toolContext: row.detail)
        case .status, .system:
            return .init(role: .system, text: row.text, timestamp: row.timestamp, toolName: row.detail)
        case .error:
            return nil // errors are transient UI state, not persisted history
        }
    }

    static func nonSecret(_ error: any Error) -> String {
        Redaction.userFacingErrorDescription(error)
    }

    /// #188: merge the NEWEST page into the transcript. Older loaded rows
    /// (durable id numerically below the page's oldest row) are kept as they
    /// are. The page's rows replace the tail, with `mergePreservingIDs`
    /// keeping the identities of rows already on screen.
    static func mergeLatestPage(
        existing: [ConversationRow],
        latest: [SessionMessage],
        preserveOlder: Bool,
        nextRowID: () -> String
    ) -> [ConversationRow] {
        guard preserveOlder else {
            return mergePreservingIDs(existing: existing, authoritative: latest, nextRowID: nextRowID)
        }
        let numericIDs = latest.compactMap { $0.rowID.flatMap { Int($0) } }
        guard let oldestLatest = numericIDs.min() else {
            return mergePreservingIDs(existing: existing, authoritative: latest, nextRowID: nextRowID)
        }
        let older = existing.filter { row in
            guard let rowID = row.rowID, let numeric = Int(rowID) else { return false }
            return numeric < oldestLatest
        }
        let tail = mergePreservingIDs(existing: existing, authoritative: latest, nextRowID: nextRowID)
        return older + tail
    }

    static let pagedHistoryNoticeCopy =
        "This is a long chat. The newest messages load first."

    static let pagingUnsupportedCopy =
        "This chat is too long to load all at once, and this gateway can't send it in pages. New messages still work here. To see earlier history, update Hermes on the gateway or open the chat in Hermes Desktop."

    static func longChatOpenCopy(messageCount: Int?) -> String {
        if let messageCount {
            return "This chat is too long to open on this gateway (\(messageCount) messages). Update Hermes on the gateway, or start a new chat with this bot."
        }
        return "This chat is too long to open on this gateway. Update Hermes on the gateway, or start a new chat with this bot."
    }

    /// Human-readable replay hydration notice (non-secret; spec §30 answers
    /// "what happened" without leaking credentials).
    ///
    /// DEV14: the transport watermarks every session it has ever seen, so one
    /// reconnect yields one outcome per session. The conversation banner only
    /// describes the OPEN session (plus gateway-wide epoch changes), collapses
    /// duplicates, and returns `nil` when nothing changed — a routine
    /// background/foreground recovery must not read as a failure.
    /// `.nothingToReplay` carries no session id and is never surfaced.
    public static func replayNotice(_ outcomes: [ReplayOutcome], openSessionID: String?) -> String? {
        var parts: [String] = []
        func add(_ part: String) {
            if !parts.contains(part) { parts.append(part) }
        }
        for outcome in outcomes {
            switch outcome {
            case .replayed(let sid, let count):
                guard openSessionID == nil || sid == openSessionID else { continue }
                add("replayed \(count) missed event\(count == 1 ? "" : "s")")
            case .truncated(let sid):
                guard openSessionID == nil || sid == openSessionID else { continue }
                add("history refreshed")
            case .epochChanged:
                add("gateway restarted — history refreshed")
            case .failed(let sid, let detail):
                guard openSessionID == nil || sid == openSessionID else { continue }
                add("replay failed: \(detail)")
            case .nothingToReplay:
                continue
            case .historyIncomplete:
                add("history refreshed")
            }
        }
        guard !parts.isEmpty else { return nil }
        return "Reconnected · " + parts.joined(separator: ", ")
    }
}

// MARK: - R9-T1 default biometric seam

/// Default `AppLockBiometricAuth` when the composition root injects none:
/// treats every evaluation as failed — the approval banner's APPROVE path
/// fails CLOSED (the command stays blocked) instead of crashing or silently
/// approving. Production injects the real `LocalAuthenticationBiometricAuth`
/// (or the scripted H1 provider in DEBUG).
public struct NeverLockBiometricAuth: AppLockBiometricAuth {
    public init() {}

    public func canEvaluateBiometrics() -> Bool { false }

    public func evaluateBiometrics(reason: String) async -> AppLockAuthResult {
        .unavailable
    }

    public func evaluateDevicePasscode(reason: String) async -> Bool { false }
}

// MARK: - R10-T5 TTS ordering

/// Serializes TTS chunk speaks: streaming deltas arrive sequentially through
/// the VM's event consumer, but each speak is an async call — without a
/// queue, two chunks could reach the synthesizer out of order (spoken audio
/// garbled). An actor runs the closures strictly in enqueue order.
actor SpeechQueue {
    private var pending: [@Sendable () async -> Void] = []
    private var isDraining = false

    func enqueue(_ work: @escaping @Sendable () async -> Void) async {
        pending.append(work)
        guard !isDraining else { return }
        isDraining = true
        while !pending.isEmpty {
            let next = pending.removeFirst()
            await next()
        }
        isDraining = false
    }

    /// Drop queued (not yet spoken) chunks — called when speech is cut
    /// (new user turn / voice mode off): a stale chunk must never play
    /// after the cut.
    func drain() {
        pending.removeAll()
    }

    /// True when nothing is speaking or waiting to speak.
    var isIdle: Bool {
        !isDraining && pending.isEmpty
    }
}
