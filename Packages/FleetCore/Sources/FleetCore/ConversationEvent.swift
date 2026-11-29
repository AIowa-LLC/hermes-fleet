import Foundation

/// One streamed conversation event from a Hermes gateway turn.
///
/// Wire shape (verified in `tui_gateway/server.py` `_emit` / `_event_frame`):
/// every event arrives as
/// `{"jsonrpc":"2.0","method":"event","params":{"type":T,"session_id":sid,"seq":N,"payload":{...}}}`
/// and the payload fields below are extracted by the transport client
/// (`GatewayConversationClient` in FleetNetworking). FleetCore owns only the
/// typed vocabulary — the JSON→domain extraction needs `JSONValue` and lives
/// in the networking layer (spec §5.5 tolerant decoding: an unknown event
/// type is preserved as `.unknown`, never fatal).
///
/// Last-Event-ID (t_8401d3c3): the gateway stamps every per-session event
/// with a monotonic `seq` (`event_replay.py` — one counter per session id,
/// assigned under a lock at emit time). `event.seq` carries that stamp into
/// the conversation domain so the client can (a) track its last applied
/// event id per stream, (b) validate continuity, and (c) resume exactly
/// where it stopped via `session.events.since(last_seen)`. `nil` seq (a
/// session-less or fixture event) is tolerated — continuity tracking simply
/// ignores it (last-event-id semantics are only defined for stamped events).
public enum ConversationEvent: Hashable, Sendable {
    /// `message.start` — a new assistant turn began. No payload on the wire.
    case messageStart(sessionID: String, seq: Int? = nil)
    /// `message.delta` — one streamed chunk of the assistant's answer
    /// (`{text, rendered?}`).
    case messageDelta(sessionID: String, text: String, rendered: String?, seq: Int? = nil)
    /// `message.interim` — sealed interim assistant text emitted alongside
    /// tool calls (`{text, already_streamed?}`).
    case messageInterim(sessionID: String, text: String, alreadyStreamed: Bool, seq: Int? = nil)
    /// `message.complete` — the turn's terminal frame
    /// (`{text, status?, error?, recoverable?, ...}`). `status == "error"`
    /// marks a failed turn; `error` carries the classified failure message.
    case messageComplete(sessionID: String, text: String, status: String?, error: String?, seq: Int? = nil)
    /// `thinking.delta` — ambient/thinking text (`{text}`).
    case thinkingDelta(sessionID: String, text: String, seq: Int? = nil)
    /// `reasoning.delta` — disclosed reasoning tokens (`{text, verbose?}`).
    case reasoningDelta(sessionID: String, text: String, seq: Int? = nil)
    /// `reasoning.available` — reasoning snapshot available (`{text}`).
    case reasoningAvailable(sessionID: String, text: String, seq: Int? = nil)
    /// `status.update` — lifecycle status line (`{kind, text}`).
    case statusUpdate(sessionID: String, kind: String, text: String, seq: Int? = nil)
    /// `tool.start` — a tool call began (`{tool_id, name, context?, args?}`).
    case toolStart(sessionID: String, toolID: String, name: String, context: String?, argsText: String?, seq: Int? = nil)
    /// `tool.generating` — a tool is actively generating (`{name}`).
    case toolGenerating(sessionID: String, name: String, seq: Int? = nil)
    /// `tool.progress` — in-flight tool progress (spec §8 supported event;
    /// payload is config-gated upstream, tolerated as a typed case).
    case toolProgress(sessionID: String, toolID: String?, name: String?, text: String?, seq: Int? = nil)
    /// `tool.complete` — a tool call finished
    /// (`{tool_id, name, args, result?, summary?, ...}`). Card D: `resultText`
    /// carries the compact JSON of the tool RESULT (the gateway parses it
    /// before emitting: `tui_gateway/tool_progress.py:_on_tool_complete`) —
    /// the only live source of a generated-image artifact path
    /// (`image_generate` summaries are nil upstream).
    case toolComplete(sessionID: String, toolID: String, name: String, summary: String?, resultText: String? = nil, seq: Int? = nil)
    /// `background.complete` — a background turn finished (`{task_id, text}`).
    case backgroundComplete(sessionID: String, taskID: String?, text: String?, seq: Int? = nil)
    /// `session.info` — end-of-turn session metadata
    /// (`{model, provider, title?, cwd?, profile_name?, ...}`). R9-T1 adds
    /// the approval-bypass readback fields `yolo` / `approval_mode`
    /// (tui_gateway/server.py:7758 — the same three sources the guard ORs
    /// together, so the toggle reflects effective state, not just the flag).
    case sessionInfo(sessionID: String, model: String?, provider: String?, title: String?, cwd: String?, profileName: String?, yolo: Bool? = nil, approvalMode: String? = nil, seq: Int? = nil)
    /// `approval.request` — a dangerous command is blocked awaiting the
    /// user's decision (R9-T1; tui_gateway/server.py:3102). Not
    /// turn-terminal: the turn keeps streaming while the agent thread parks.
    case approvalRequested(sessionID: String, requestID: String, command: String, detail: String?, choices: [String], seq: Int? = nil)
    /// `session.usage` — a mid-turn usage/context snapshot tick (R9-T3;
    /// tui_gateway/server.py:13133 `_emit("session.usage", sid, {"usage":
    /// _get_usage(agent)})`, ~1s while a turn runs so the context meter
    /// tracks live growth). Not turn-terminal.
    case usageUpdate(sessionID: String, usage: SessionUsageSnapshot, seq: Int? = nil)
    /// `error` — a turn-level error event (`{message, ...}`).
    case error(sessionID: String?, message: String, seq: Int? = nil)
    /// `session.title` — the gateway titled/renamed the session
    /// (`{session_id, title}`; methods_session.py:1427). Arrives shortly
    /// after a new chat's first turn; the conversation header adopts it.
    case sessionTitleUpdate(sessionID: String, title: String, seq: Int? = nil)
    /// P0.1 — a server→client JSON-RPC request (`approval`, `clarify`,
    /// `sudo`, `secret`) awaiting the user. Not a gateway event: it arrives
    /// as a request frame (or via `open_requests` on resume / `events.since`)
    /// and carries no `seq`. Answered with a JSON-RPC response to
    /// `ServerRequest.id`.
    case serverRequest(ServerRequest)
    /// P0.1 — `request.cancel {id, method, reason}`: the gateway withdrew an
    /// open server→client request (timeout, interrupt, answered from another
    /// surface). Dismiss the matching prompt ONLY — a withdrawal is never a
    /// denial and must not send any answer.
    case requestCancelled(sessionID: String?, requestID: String, method: String, reason: String, seq: Int? = nil)
    /// `tool.output_risk` — the gateway classified a tool's OUTPUT as risky
    /// (possible prompt injection or a leaked secret in what the tool read):
    /// `{tool_id, name, risk: low|medium|high, findings: [...]}`. Gated
    /// upstream by `display.tool_progress`. Not turn-terminal; the transcript
    /// marks the matching tool row instead of printing a line.
    case toolOutputRisk(sessionID: String, toolID: String?, name: String?, risk: ToolOutputRisk, findingCount: Int, seq: Int? = nil)
    /// Any event type this client does not model — preserved with its raw
    /// wire type so a newer gateway's event is never dropped (spec §5.5).
    case unknown(sessionID: String?, rawType: String, seq: Int? = nil)
}

/// How risky the gateway judged a tool's output (`tool.output_risk`'s
/// `risk`). Ordered so a row flagged twice keeps the higher level; an
/// unrecognised wire value reads as `.medium` (flagged, level unknown).
public enum ToolOutputRisk: String, Comparable, CaseIterable, Sendable {
    case low
    case medium
    case high

    /// Tolerant decode: case-insensitive, unknown/missing values fall back
    /// to `.medium` so a flagged output is never shown as harmless.
    public init(wireValue: String?) {
        let value = wireValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        self = ToolOutputRisk(rawValue: value) ?? .medium
    }

    private var rank: Int {
        switch self {
        case .low: return 0
        case .medium: return 1
        case .high: return 2
        }
    }

    public static func < (lhs: ToolOutputRisk, rhs: ToolOutputRisk) -> Bool {
        lhs.rank < rhs.rank
    }

    /// Short badge word ("Low risk", "Medium risk", "High risk").
    public var badgeTitle: String {
        switch self {
        case .low: return "Low risk"
        case .medium: return "Medium risk"
        case .high: return "High risk"
        }
    }

    /// VoiceOver phrase appended to the tool row's label.
    public var accessibilityPhrase: String {
        "output flagged as \(rawValue) risk"
    }
}

extension ConversationEvent {
    /// The session this event belongs to (nil only for session-less events:
    /// a turn-level `error` or an `unknown` event without a session id).
    public var sessionID: String? {
        switch self {
        case .messageStart(let sid, _): return sid
        case .messageDelta(let sid, _, _, _): return sid
        case .messageInterim(let sid, _, _, _): return sid
        case .messageComplete(let sid, _, _, _, _): return sid
        case .thinkingDelta(let sid, _, _): return sid
        case .reasoningDelta(let sid, _, _): return sid
        case .reasoningAvailable(let sid, _, _): return sid
        case .statusUpdate(let sid, _, _, _): return sid
        case .toolStart(let sid, _, _, _, _, _): return sid
        case .toolGenerating(let sid, _, _): return sid
        case .toolProgress(let sid, _, _, _, _): return sid
        case .toolComplete(let sid, _, _, _, _, _): return sid
        case .backgroundComplete(let sid, _, _, _): return sid
        case .sessionInfo(let sid, _, _, _, _, _, _, _, _): return sid
        case .approvalRequested(let sid, _, _, _, _, _): return sid
        case .usageUpdate(let sid, _, _): return sid
        case .sessionTitleUpdate(let sid, _, _): return sid
        case .serverRequest(let request): return request.sessionID
        case .requestCancelled(let sid, _, _, _, _): return sid
        case .toolOutputRisk(let sid, _, _, _, _, _): return sid
        case .error(let sid, _, _): return sid
        case .unknown(let sid, _, _): return sid
        }
    }

    /// The gateway-stamped monotonic per-session event id (`event_replay.py`
    /// `seq`). Nil for session-less / unstamped fixture events — continuity
    /// tracking ignores those (last-event-id semantics require a stamp).
    public var seq: Int? {
        switch self {
        case .messageStart(_, let seq),
             .messageDelta(_, _, _, let seq),
             .messageInterim(_, _, _, let seq),
             .messageComplete(_, _, _, _, let seq),
             .thinkingDelta(_, _, let seq),
             .reasoningDelta(_, _, let seq),
             .reasoningAvailable(_, _, let seq),
             .statusUpdate(_, _, _, let seq),
             .toolStart(_, _, _, _, _, let seq),
             .toolGenerating(_, _, let seq),
             .toolProgress(_, _, _, _, let seq),
             .toolComplete(_, _, _, _, _, let seq),
             .backgroundComplete(_, _, _, let seq),
             .sessionInfo(_, _, _, _, _, _, _, _, let seq),
             .approvalRequested(_, _, _, _, _, let seq),
             .sessionTitleUpdate(_, _, let seq),
             .requestCancelled(_, _, _, _, let seq),
             .toolOutputRisk(_, _, _, _, _, let seq),
             .usageUpdate(_, _, let seq),
             .error(_, _, let seq),
             .unknown(_, _, let seq):
            return seq
        case .serverRequest:
            // A request frame is not a gateway event: no replay-ring seq.
            return nil
        }
    }

    /// Whether this event is the turn-terminal frame (spec §31: a turn ends
    /// with `message.complete` — success or `status == "error"` — or a
    /// turn-level `error`).
    public var isTurnTerminal: Bool {
        switch self {
        case .messageComplete, .error: return true
        default: return false
        }
    }
}

/// Continuity verdict for one inbound event against the client's per-session
/// last-applied event id (t_8401d3c3 — client-side no-gap validation).
///
/// The gateway stamps a monotonic per-session `seq` on every event; the
/// conversation layer compares each inbound event's `seq` against its own
/// cursor and classifies the result. This is the CLIENT half of the
/// last-event-id contract: the server half (gap replay from a bounded ring
/// via `session.events.since(last_seen)`) already exists in the gateway.
public enum EventContinuity: Hashable, Sendable, Equatable {
    /// The event's seq is exactly cursor + 1 — perfectly continuous.
    case contiguous
    /// The event's seq ≤ cursor — already applied (replayed overlap or a
    /// duplicate frame); the caller must DROP it (no double render).
    case duplicate
    /// The event's seq > cursor + 1 — at least one event was never applied;
    /// the caller must recover the gap (targeted
    /// `session.events.since(cursor)`) or surface unrecoverable loss.
    case gap(after: Int, before: Int)
    /// The event carries no seq (session-less or unstamped) or no cursor was
    /// recorded yet for the session — continuity is undefined; apply the
    /// event and (when stamped) establish the cursor.
    case unknown

    public var debugDescription: String {
        switch self {
        case .contiguous: return "contiguous"
        case .duplicate: return "duplicate (seq ≤ cursor)"
        case .gap(let after, let before): return "gap: missing \(after + 1)...\(before - 1)"
        case .unknown: return "unknown (unstamped / no cursor)"
        }
    }
}

/// Client-side per-stream event cursor (t_8401d3c3): the last APPLIED event
/// id for one session's stream — the value sent as `last_seen` on
/// subscribe/resume and on reconnect replay.
///
/// Distinct from the transport watermark (highest OBSERVED seq): the cursor
/// advances only when an event is actually applied to the conversation, so a
/// gap detected at apply time is recoverable from exactly the right point
/// even if later events were observed meanwhile.
public struct ConversationEventCursor: Hashable, Sendable, Equatable {
    /// The runtime session id whose stream this cursor tracks.
    public let sessionID: String
    /// The last applied event seq (nil before the first stamped event).
    public let lastEventID: Int?

    public init(sessionID: String, lastEventID: Int?) {
        self.sessionID = sessionID
        self.lastEventID = lastEventID
    }

    /// Classify an inbound event against this cursor.
    public func classify(_ event: ConversationEvent) -> EventContinuity {
        guard let eventSeq = event.seq else { return .unknown }
        guard event.sessionID == sessionID else { return .unknown }
        guard let cursor = lastEventID else { return .unknown }
        if eventSeq <= cursor { return .duplicate }
        if eventSeq == cursor + 1 { return .contiguous }
        return .gap(after: cursor, before: eventSeq)
    }
}
