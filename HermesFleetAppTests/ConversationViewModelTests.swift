import XCTest
import FleetCore
import FleetNetworking
import FleetPersistence
import FleetUI
@testable import FleetUI

/// U3 hosted tests — the `ConversationViewModel` (FleetUI) over SCRIPTED
/// FleetCore seams: full create/resume → prompt.submit → incremental streaming
/// render → message.complete → interrupt loop, cold-start persisted history
/// (M10), replay hydration on reconnect (M6) and the 4401 re-auth UX (M11 — no
/// silent retry). Deterministic: no network, no in-process server here (that
/// suite lives in `ConversationFixtureLoopTests`). The view model depends only
/// on FleetCore seams, so the scripted session fully controls status, events
/// and replay outcomes.
@MainActor
final class ConversationViewModelTests: XCTestCase {

    // MARK: - Scripted conversation session double

    /// A controllable `ConversationSessionProviding` implementing every
    /// sub-seam directly (conversation / replay / history), with a pushable
    /// event stream and scripted connect/status/replay outcomes. All access is
    /// main-actor-confined (the tests are `@MainActor`), matching how the view
    /// model drives it.
    private final class ScriptedSession:
        ConversationSessionProviding,
        ConversationProviding,
        ReplayProviding,
        SessionHistoryProviding,
        ApprovalsCapable,
        ConversationToolingCapable,
        ServerPromptCapable,
        SlashCommandCapable,
        AttachmentStagingCapable,
        @unchecked Sendable
    {
        let gatewayID = GatewayID(rawValue: "workstation")

        // connectivity
        var statusValue: GatewayStatus = .online
        var livenessValue: ConnectionLivenessSnapshot?
        var connectError: GatewayConnectivityError?
        var connectCount = 0
        var reauthenticateCount = 0

        // conversation
        var createResult: Result<ConversationSession, ConversationError> =
            .success(ConversationSession(sessionID: "s-1", profileName: "default"))
        var resumeResult: Result<ConversationSession, ConversationError> =
            .success(ConversationSession(sessionID: "s-1", profileName: "default"))
        var createCallCount = 0
        var resumeCallCount = 0
        var resumeGate: OneShotGate?
        var resumeParkedCount = 0
        var resumedProfiles: [String?] = []
        var resumedSessionIDs: [String] = []
        var resumedEventIDs: [Int?] = []
        var clearedWatermarkSessionIDs: [String] = []
        var watermarkClearGate: OneShotGate?
        var submittedTexts: [String] = []
        var submittedSessionIDs: [String] = []
        var submitError: ConversationError?
        /// The `prompt.submit` status the seam answers with. Non-streaming
        /// ("accepted") reproduces the path with NO terminal event frame.
        var submissionStatus = "streaming"
        var interruptError: ConversationError?
        let attachmentDouble = ScriptedAttachmentStaging()
        let toolingBox = ScriptedConversationTooling()

        // event stream
        private let streamPair: (AsyncStream<ConversationEvent>, AsyncStream<ConversationEvent>.Continuation)

        // replay
        var replayOutcomes: Result<[ReplayOutcome], ReplayError> = .success([.nothingToReplay])
        /// t_e77c614c — one-shot gate for holding the replay RPC in flight.
        var replayGate: OneShotGate?
        var replayCallCount = 0
        /// Incremented when a call PARKS on the gate (its scripted result is
        /// already captured) — lets tests deterministically observe that an
        /// RPC is truly held in flight.
        var replayParkedCount = 0

        // history
        var historyResult: Result<SessionHistory, SessionHistoryError> =
            .success(SessionHistory(sessionID: "s-1", count: 0, messages: []))
        /// t_e77c614c — one-shot gate: when armed, the FIRST history fetch
        /// suspends until `open()` (subsequent fetches pass through). Lets a
        /// test hold one in-flight refetch while a newer operation runs.
        var historyGate: OneShotGate?
        var historyCallCount = 0
        /// Incremented when a fetch PARKS on the gate — deterministic
        /// in-flight observation (see replayParkedCount).
        var historyParkedCount = 0

        // slash commands
        let slashBox = ScriptedSlashCommands()

        init() {
            self.streamPair = AsyncStream.makeStream()
        }

        // MARK: GatewayConnectivityProviding
        var status: GatewayStatus { statusValue }
        var liveness: ConnectionLivenessSnapshot? { livenessValue }
        func adoptedReady() async -> GatewayReadyAdoption? {
            GatewayReadyAdoption(replayEpoch: "epoch-1", heartbeatEnabled: true, changeEventsEnabled: true)
        }
        func connect() async throws {
            connectCount += 1
            if let connectError { throw connectError }
        }
        func disconnect() async {}
        func currentGateway() async -> FleetGateway {
            FleetGateway(id: gatewayID, displayName: "MacBook")
        }

        // MARK: ConversationSessionProviding
        var conversation: any ConversationProviding { self }
        var replay: any ReplayProviding { self }
        var history: any SessionHistoryProviding { self }
        // MARK: ApprovalsCapable (R9-T1 rework: approval.pending restore)
        var approvals: any ApprovalsProviding { approvalsBox }
        let approvalsBox = ScriptedPendingApprovals()
        var tooling: any ConversationToolingProviding { toolingBox }
        // P0.1: clarify / sudo / secret answers
        var serverPrompts: any ServerPromptResponding { serverPromptsBox }
        let serverPromptsBox = ScriptedServerPrompts()
        var slashCommands: any SlashCommandProviding { slashBox }
        var attachments: any AttachmentStagingProviding { attachmentDouble }
        func reauthenticate() async throws {
            reauthenticateCount += 1
            if let connectError { throw connectError }
        }

        // MARK: ConversationProviding
        func createSession(title: String?, profile: String?, model: String?, provider: String?, cols: Int?) async throws -> ConversationSession {
            createCallCount += 1
            return try createResult.get()
        }
        func resumeSession(sessionID: String, lastEventID: Int? = nil, profile: String? = nil) async throws -> ConversationSession {
            resumeCallCount += 1
            resumedSessionIDs.append(sessionID)
            resumedEventIDs.append(lastEventID)
            resumedProfiles.append(profile)
            let gate = resumeGate
            resumeGate = nil
            if let gate {
                resumeParkedCount += 1
                await gate.wait()
            }
            return try resumeResult.get()
        }
        /// t_8401d3c3 — captured gap-recovery requests + scripted responses.
        var resumeEventsResult: Result<[ConversationEvent], ConversationError> = .success([])
        var resumeEventsRequests: [(lastEventID: Int, sessionID: String)] = []
        func resumeEvents(since lastEventID: Int, sessionID: String) async throws -> [ConversationEvent] {
            resumeEventsRequests.append((lastEventID, sessionID))
            return try resumeEventsResult.get()
        }
        func submitPrompt(sessionID: String, text: String) async throws -> PromptSubmission {
            submittedSessionIDs.append(sessionID)
            submittedTexts.append(text)
            if let submitError { throw submitError }
            return PromptSubmission(status: submissionStatus)
        }
        func interrupt(sessionID: String) async throws -> InterruptResult {
            if let interruptError { throw interruptError }
            return InterruptResult(status: "interrupted")
        }
        var events: AsyncStream<ConversationEvent> { streamPair.0 }

        // MARK: ReplayProviding
        func watermarks() async -> [SessionEventWatermark] { [] }
        func clearWatermarks(for sessionIDs: Set<String>) async {
            clearedWatermarkSessionIDs.append(contentsOf: sessionIDs)
            let gate = watermarkClearGate
            watermarkClearGate = nil
            if let gate { await gate.wait() }
        }
        func replayAfterReconnect() async throws -> [ReplayOutcome] {
            replayCallCount += 1
            // Capture the scripted result at CALL time: a gated (in-flight)
            // RPC must return the state it was issued against, not whatever
            // the test scripted later — otherwise stale-result tests can't
            // distinguish stale from new.
            let result = replayOutcomes
            if let replayGate {
                replayParkedCount += 1
                await replayGate.wait()
            }
            return try result.get()
        }

        // MARK: SessionHistoryProviding
        func fetchSessionHistory(sessionID: String) async throws -> SessionHistory {
            historyCallCount += 1
            // Captured at CALL time — see replayAfterReconnect.
            let result = historyResult
            if let historyGate {
                historyParkedCount += 1
                await historyGate.wait()
            }
            return try result.get()
        }
        func fetchSessionStatus(sessionID: String) async throws -> SessionStatus {
            SessionStatus.parse(output: "Session ID: \(sessionID)")
        }

        // MARK: event pushing
        func push(_ event: ConversationEvent) {
            streamPair.1.yield(event)
        }
    }

    /// Voice-note recorder double: scripted authorization, clip and failures,
    /// with call counts so tests can prove what ran.
    private final class ScriptedVoiceNoteRecorder: VoiceNoteRecording, @unchecked Sendable {
        private let lock = NSLock()
        private var _authorization: VoiceAuthorization = .authorized
        private var _clip = VoiceNoteClip(audio: Data("m4a-bytes".utf8), duration: 4, transcript: "check the deploy logs")
        private var _finishError: VoiceError?
        private var _startCount = 0
        private var _finishCount = 0
        private var _cancelCount = 0

        var authorization: VoiceAuthorization {
            get { lock.lock(); defer { lock.unlock() }; return _authorization }
            set { lock.lock(); _authorization = newValue; lock.unlock() }
        }
        var clip: VoiceNoteClip {
            get { lock.lock(); defer { lock.unlock() }; return _clip }
            set { lock.lock(); _clip = newValue; lock.unlock() }
        }
        var finishError: VoiceError? {
            get { lock.lock(); defer { lock.unlock() }; return _finishError }
            set { lock.lock(); _finishError = newValue; lock.unlock() }
        }
        var startCount: Int { lock.lock(); defer { lock.unlock() }; return _startCount }
        var finishCount: Int { lock.lock(); defer { lock.unlock() }; return _finishCount }
        var cancelCount: Int { lock.lock(); defer { lock.unlock() }; return _cancelCount }

        func requestAuthorization() async -> VoiceAuthorization { authorization }
        func startRecording() async throws {
            lock.lock(); _startCount += 1; lock.unlock()
        }
        func finishRecording() async throws -> VoiceNoteClip {
            lock.lock(); _finishCount += 1; lock.unlock()
            if let finishError { throw finishError }
            return clip
        }
        func cancelRecording() async {
            lock.lock(); _cancelCount += 1; lock.unlock()
        }
    }

    private final class ScriptedAttachmentStaging: AttachmentStagingProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var _imageSessionIDs: [String] = []
        var imageSessionIDs: [String] {
            lock.lock(); defer { lock.unlock() }
            return _imageSessionIDs
        }
        private func recordImageSession(_ sessionID: String) {
            lock.lock(); defer { lock.unlock() }
            _imageSessionIDs.append(sessionID)
        }

        func attachFile(sessionID: String, name: String, dataURL: String) async throws -> StagedFileAttachment {
            StagedFileAttachment(
                name: name,
                path: "fixture/\(name)",
                refPath: "attachments/\(name)",
                refText: "@file:attachments/\(name)",
                uploaded: true)
        }

        func attachImageBytes(sessionID: String, filename: String, dataURL: String) async throws -> StagedImageAttachment {
            recordImageSession(sessionID)
            return StagedImageAttachment(path: "fixture/\(filename)", name: filename, count: 1)
        }

        func attachPDF(sessionID: String, filename: String, dataURL: String) async throws -> StagedPDFAttachment {
            StagedPDFAttachment(filename: filename, pagesAttached: 1, pages: [
                StagedPDFPage(path: "fixture/\(filename)-1.png", pageNumber: 1)
            ], count: 1)
        }

        func detachImage(sessionID: String, path: String) async throws -> DetachedImageState {
            DetachedImageState(detached: true, count: 0)
        }
    }

    private final class ScriptedConversationTooling: ConversationToolingProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var _usageSessionIDs: [String] = []
        var usageSessionIDs: [String] {
            lock.lock(); defer { lock.unlock() }
            return _usageSessionIDs
        }
        private func recordUsageSession(_ sessionID: String) {
            lock.lock(); defer { lock.unlock() }
            _usageSessionIDs.append(sessionID)
        }

        func modelChoices(sessionID: String?) async throws -> [ModelChoice] { [] }
        func usage(sessionID: String) async throws -> SessionUsageSnapshot {
            recordUsageSession(sessionID)
            return SessionUsageSnapshot(model: "fixture", input: 1, output: 1, total: 2, calls: 1)
        }
        func contextBreakdown(sessionID: String) async throws -> ContextBreakdown {
            ContextBreakdown(categories: [])
        }
        func steer(sessionID: String, text: String) async throws -> Bool { true }
        func renameSession(sessionID: String, title: String) async throws -> String { title }
        func branchSession(sessionID: String, name: String?) async throws -> ConversationSession {
            ConversationSession(sessionID: "branch-\(sessionID)")
        }
        func setCWD(sessionID: String, cwd: String) async throws -> SessionCWDInfo {
            SessionCWDInfo(cwd: cwd, branch: nil, project: nil)
        }
    }

    /// Let the (MainActor) event/status tasks consume yields before asserting.
    private func flush() async {
        try? await Task.sleep(for: .milliseconds(25))
    }

    /// Wait for a specific state change when an AsyncStream consumer is still
    /// draining scripted events. Keep the final state assertion separate so
    /// a missing event still fails instead of being converted to a skip.
    private func waitUntil(
        timeout: Duration,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }

    /// Wait until the view model has applied every event pushed so far. The
    /// scripted stream is ordered and drained by the view model's own event
    /// task, so a fixed `flush()` can return before the last event lands on
    /// a busy runner. A title marker pushed last is applied only after every
    /// earlier event; once the header shows it, the earlier ones are in. The
    /// title never adds a transcript row, so it cannot change what a caller
    /// asserts about the transcript.
    private func drainEvents(
        _ scripted: ScriptedSession,
        _ viewModel: ConversationViewModel,
        timeout: Duration = .seconds(5)
    ) async {
        let marker = "drain-\(UUID().uuidString)"
        scripted.push(.sessionTitleUpdate(sessionID: "s-1", title: marker))
        let drained = await waitUntil(timeout: timeout) { viewModel.sessionTitle == marker }
        XCTAssertTrue(drained, "the view model must apply every pushed event")
    }

    /// t_e77c614c — one-shot async gate for holding a scripted call in flight.
    final class OneShotGate: @unchecked Sendable {
        private let lock = NSLock()
        private var opened = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { continuation in
                lock.lock()
                if opened {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(continuation)
                    lock.unlock()
                }
            }
        }

        func open() {
            lock.lock()
            opened = true
            let resumed = waiters
            waiters = []
            lock.unlock()
            resumed.forEach { $0.resume() }
        }
    }

    // MARK: - Scripted approvals double (R9-T1 rework)

    /// Thread-safe scripted `ApprovalsProviding` — the ConversationViewModel
    /// wiring test only needs `pendingApprovals` (respond/yolo fail closed).
    private final class ScriptedPendingApprovals: ApprovalsProviding, @unchecked Sendable {
        private let lock = NSLock()
        private var _pendingCalls: [String] = []
        var pendingCalls: [String] {
            lock.lock(); defer { lock.unlock() }
            return _pendingCalls
        }
        /// P0.1: false leaves `approval.pending` empty so a test can drive the
        /// banner purely through pushed events.
        var returnsRestoredApproval = true
        /// Delay applied inside pendingApprovals before returning, letting a
        /// test hold the restore in flight (fencing observation).
        var pendingGate: OneShotGate?
        private func recordPendingAndTakeGate(_ sessionID: String) -> OneShotGate? {
            lock.lock(); defer { lock.unlock() }
            _pendingCalls.append(sessionID)
            return pendingGate
        }

        private var _respondCount = 0
        private var _respondedSessionIDs: [String] = []
        var respondedSessionIDs: [String] {
            lock.lock(); defer { lock.unlock() }
            return _respondedSessionIDs
        }
        /// P0.1: how many times anything tried to answer an approval.
        var respondCount: Int {
            lock.lock(); defer { lock.unlock() }
            return _respondCount
        }
        private func recordRespond(sessionID: String) {
            lock.lock(); defer { lock.unlock() }
            _respondCount += 1
            _respondedSessionIDs.append(sessionID)
        }

        func respond(sessionID: String, requestID: String, choice: ApprovalChoice, all: Bool) async throws -> Int {
            recordRespond(sessionID: sessionID)
            throw ConversationError.notConnected
        }

        func setSessionYolo(_ enabled: Bool, sessionID: String) async throws -> Bool {
            throw ConversationError.notConnected
        }

        func pendingApprovals(sessionID: String) async throws -> [ApprovalRequest] {
            let gate = recordPendingAndTakeGate(sessionID)
            if let gate { await gate.wait() }
            guard returnsRestoredApproval else { return [] }
            return [
                ApprovalRequest(
                    requestID: "req-restore-1",
                    sessionID: sessionID,
                    command: "printf 'fixture approval'",
                    detail: "Force push",
                    choices: ["once", "deny"]
                )
            ]
        }
    }

    /// P0.1: records every attempt to answer a clarify / sudo / secret
    /// request. A `request.cancel` must leave this empty.
    private final class ScriptedServerPrompts: ServerPromptResponding, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [String] = []
        var calls: [String] {
            lock.lock(); defer { lock.unlock() }
            return _calls
        }
        private func record(_ call: String) {
            lock.lock(); defer { lock.unlock() }
            _calls.append(call)
        }
        func answerClarify(requestID: String, answer: String) async throws { record("answer:\(requestID)") }
        func lockClarifyAnswer(requestID: String, questionID: String, answer: String) async throws -> ClarifyLockStatus {
            record("lock:\(requestID)")
            return .locked(remaining: [])
        }
        func cancelClarify(requestID: String) async throws { record("cancel:\(requestID)") }
        func answerValue(requestID: String, value: String) async throws { record("value:\(requestID)") }
    }

    private final class ScriptedSlashCommands: SlashCommandProviding, @unchecked Sendable {
        private let catalogRows = [
            SlashCommandSuggestion(
                text: "/hermes-change-review",
                description: "Review a change",
                kind: .skill),
            SlashCommandSuggestion(
                text: "/hermes-plan",
                description: "Plan a change",
                kind: .skill),
        ]
        var completionTexts: [String] = []
        var dispatchError: SlashCommandError?

        private var catalogPayload: HermesCommandCatalog {
            HermesCommandCatalog(
                commands: catalogRows,
                canon: [:],
                commandMeta: [:],
                skills: Dictionary(
                    uniqueKeysWithValues: catalogRows.map {
                        ($0.text, HermesCommandCatalog.SkillEntry(usage: 0, origin: "local"))
                    }))
        }

        func catalog(sessionID: String?) async throws -> HermesCommandCatalog {
            catalogPayload
        }

        func complete(sessionID: String?, text: String) async throws -> [SlashCommandSuggestion] {
            completionTexts.append(text)
            let query = text.dropFirst().lowercased()
            return catalogRows.filter { $0.text.dropFirst().lowercased().hasPrefix(query) }
        }

        func dispatch(sessionID: String, name: String, argument: String) async throws -> HermesCommandDispatch {
            if let dispatchError { throw dispatchError }
            return .skill(
                message: "<expanded skill instructions>\(argument.isEmpty ? "" : " \(argument)")",
                display: "/\(name)\(argument.isEmpty ? "" : " \(argument)")")
        }

        func execute(sessionID: String, command: String) async throws -> HermesSlashExecution {
            HermesSlashExecution(
                output: nil,
                warning: nil,
                dispatch: try await dispatch(
                    sessionID: sessionID,
                    name: String(command.drop(while: { $0 == "/" }).prefix(while: { !$0.isWhitespace })),
                    argument: command.contains(" ") ? String(command.split(separator: " ", maxSplits: 1)[1]) : ""))
        }

        func stopProcesses(sessionID: String) async throws -> Int { 0 }
    }

    // MARK: - Fixture

    private var cache: SwiftDataCacheStore!

    private func makeFixture(
        sessionID: String? = nil,
        biometrics: any AppLockBiometricAuth = NeverLockBiometricAuth(),
        prepareForegroundRecovery: (@MainActor () async -> Bool)? = nil,
        openTimeout: Duration = ConversationViewModel.defaultOpenTimeout,
        inbox: InboxStore? = nil,
        voiceNotes: (any VoiceNoteRecording)? = nil
    ) async throws -> (ScriptedSession, ConversationViewModel) {
        let scripted = ScriptedSession()
        cache = try SwiftDataCacheStore.makeInMemory()
        let route = Route(
            gatewayID: GatewayID(rawValue: "workstation"),
            profileSlug: ProfileSlug(rawValue: "default")
        )
        let viewModel = ConversationViewModel(
            session: scripted,
            cache: cache,
            route: route,
            sessionID: sessionID,
            biometrics: biometrics,
            statusInterval: .milliseconds(10),
            openTimeout: openTimeout,
            voiceNotes: voiceNotes,
            prepareForegroundRecovery: prepareForegroundRecovery,
            inbox: inbox
        )
        return (scripted, viewModel)
    }

    // MARK: - Open/create/resume

    /// `session.title` (methods_session.py:1427): the gateway auto-titles a
    /// new chat mid/after the first turn — the header adopts it and NOTHING
    /// renders in the transcript (the pre-fix bug printed "Unknown event:
    /// session.title" rows into the chat).
    func testSessionTitleEventAdoptsHeaderWithoutTranscriptRow() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()
        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.sessionTitleUpdate(sessionID: "s-1", title: "Good morning brother"))
        await flush()
        XCTAssertEqual(viewModel.sessionTitle, "Good morning brother",
                       "the header must adopt the auto-title")
        XCTAssertFalse(
            viewModel.transcript.contains { $0.text.contains("Unknown event") },
            "session.title must never surface as an Unknown-event transcript row")
        XCTAssertFalse(
            viewModel.transcript.contains { $0.text.contains("session.title") },
            "no raw event name may leak into the transcript")
    }

    /// Top chip bar: session.info's cwd + profile_name are retained (the
    /// folder/profile chips' data); nil fields keep the previous values.
    func testSessionInfoRetainsCWDAndProfile() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()
        scripted.push(.sessionInfo(
            sessionID: "s-1", model: "glm-4.6-flash", provider: "zai",
            title: "T", cwd: "/home/dev/hermes-fleet", profileName: "default"))
        await flush()
        XCTAssertEqual(viewModel.sessionCWD, "/home/dev/hermes-fleet")
        XCTAssertEqual(viewModel.sessionProfileName, "default")
        // A later frame omitting both fields keeps the previous values.
        scripted.push(.sessionInfo(
            sessionID: "s-1", model: nil, provider: nil, title: nil,
            cwd: nil, profileName: nil))
        await flush()
        XCTAssertEqual(viewModel.sessionCWD, "/home/dev/hermes-fleet")
        XCTAssertEqual(viewModel.sessionProfileName, "default")
    }

    /// Turn clock (Hermes-parity working indicator): starts at submit,
    /// cleared at message.complete and at interrupt; isWorking is the
    /// full-turn signal (independent of the streaming phase).
    func testTurnClockLifecycle() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()

        XCTAssertNil(viewModel.turnStartedAt, "idle: no clock")
        XCTAssertFalse(viewModel.isWorking)

        _ = await sendOrIgnore(viewModel, text: "hello")
        XCTAssertNotNil(viewModel.turnStartedAt, "submit starts the clock")
        XCTAssertTrue(viewModel.isWorking, "isWorking covers the pre-streaming window")

        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.messageComplete(sessionID: "s-1", text: "done", status: nil, error: nil))
        await flush()
        XCTAssertNil(viewModel.turnStartedAt, "complete clears the clock")
        XCTAssertFalse(viewModel.isWorking)
    }

    /// Helper: send() guards on state — tolerate the scripted seam's
    /// non-streaming submission answer (clock behavior is under test).
    private func sendOrIgnore(_ viewModel: ConversationViewModel, text: String) async -> Bool {
        await viewModel.send(text)
    }

    /// OCR review t_ba85b063 (HIGH): the turn clock is started at submit, so
    /// the two paths that produce NO terminal event-stream frame must settle
    /// it themselves — a non-streaming accepted submission ...
    func testTurnClockClearsOnNonStreamingSubmission() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()
        scripted.submissionStatus = "accepted"

        let didSend = await viewModel.send("hello")

        XCTAssertTrue(didSend, "the non-streaming seam still accepts the prompt")
        XCTAssertNil(
            viewModel.turnStartedAt,
            "a submission with no stream has no message.complete to clear the clock")
        XCTAssertFalse(
            viewModel.isWorking,
            "isWorking must not spin forever (reply actions gate on it)")
        XCTAssertEqual(viewModel.phase, .ready)
    }

    /// ... and a REJECTED submission (the catch path). Both used to leave
    /// `isWorking == true` permanently: the phase is already `.ready`, so no
    /// Stop affordance exists and `canBranchReply` / `canRetryReply` /
    /// `searchWebReply` stay disabled until some later streaming turn.
    func testTurnClockClearsWhenSubmitFails() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()
        scripted.submitError = .rpcFailed("temporary submit failure")

        let didSend = await viewModel.send("hello")

        XCTAssertFalse(didSend)
        XCTAssertNil(
            viewModel.turnStartedAt,
            "a rejected submission never completes on the stream — the clock must settle here")
        XCTAssertFalse(viewModel.isWorking)
        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertNotNil(viewModel.errorMessage, "the failure stays surfaced, never silent")
    }

    /// Foreground auto-heal: a `.disconnected` conversation reconnects on
    /// activation (no manual banner tap); `.authRequired` stays manual (M11).
    func testAppBecameActiveHealsDisconnectedNotAuthRequired() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()
        let baseline = scripted.connectCount
        XCTAssertEqual(viewModel.phase, .ready)

        // A drop flips the VM to .disconnected (the status watcher's honest
        // signal). Activation then heals it.
        scripted.statusValue = .offline
        await viewModel.appBecameActive()
        // .ready sessions don't need healing — connectCount unchanged by the
        // active-guard itself; force the disconnected phase and retry.
        scripted.statusValue = .online
        // Simulate the watcher's disconnected verdict directly:
        await viewModel.appBecameActive()  // no-op while ready
        XCTAssertEqual(scripted.connectCount, baseline, "ready sessions don't heal")

        // Force .disconnected (as the watcher would after a suspension kill):
        scripted.statusValue = .offline
        await viewModel.forceDisconnectedForTesting()
        await viewModel.appBecameActive()
        XCTAssertGreaterThanOrEqual(scripted.connectCount, baseline + 1,
                                    "activation must attempt a reconnect when disconnected")

        // Auth-required is NEVER silently healed (M11).
        scripted.statusValue = .authenticationRequired
        await viewModel.forceAuthRequiredForTesting()
        let before = scripted.connectCount
        await viewModel.appBecameActive()
        XCTAssertEqual(scripted.connectCount, before,
                       "authRequired must not auto-reconnect")
    }

    func testForegroundRecoveryGateFalsePreventsReconnect() async throws {
        let (scripted, viewModel) = try await makeFixture(
            sessionID: "s-1",
            prepareForegroundRecovery: { false })
        await viewModel.start()
        scripted.statusValue = .offline
        await viewModel.forceDisconnectedForTesting()
        let before = scripted.connectCount

        await viewModel.appBecameActive()

        XCTAssertEqual(scripted.connectCount, before,
                       "a foreground gate refusal must preserve manual recovery intent")
    }

    func testCanceledForegroundRecoveryGateDoesNotReconnect() async throws {
        let gate = OneShotGate()
        var enteredGate = false
        let (scripted, viewModel) = try await makeFixture(
            sessionID: "s-1",
            prepareForegroundRecovery: {
                enteredGate = true
                await gate.wait()
                return true
            })
        await viewModel.start()
        scripted.statusValue = .offline
        await viewModel.forceDisconnectedForTesting()
        let before = scripted.connectCount

        let activation = Task { await viewModel.appBecameActive() }
        while !enteredGate { await Task.yield() }
        activation.cancel()
        gate.open()
        await activation.value

        XCTAssertEqual(scripted.connectCount, before,
                       "cancellation while app-level recovery is suspended must fence reconnect")
    }

    func testStartConnectsAndCreatesSession() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: nil)
        XCTAssertEqual(viewModel.phase, .idle)

        await viewModel.start()

        XCTAssertEqual(scripted.connectCount, 1)
        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertEqual(viewModel.sessionTitle, "default")
    }

    func testSkillSendUsesHumanDisplayAndExpandedModelMessage() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()

        let didSend = await viewModel.send("/hermes-change-review Review this PR against the issue")

        XCTAssertTrue(didSend)
        XCTAssertEqual(
            scripted.submittedTexts,
            ["<expanded skill instructions> Review this PR against the issue"])
        XCTAssertEqual(
            viewModel.transcript.last?.text,
            "/hermes-change-review Review this PR against the issue")
    }

    func testSlashSuggestionsUseCatalogThenLiveCompletion() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()

        viewModel.updateSlashSuggestions(for: "/")
        for _ in 0..<100 where viewModel.isLoadingCommandSuggestions {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(viewModel.commandSuggestions.map(\.text), ["/hermes-change-review", "/hermes-plan"])

        viewModel.updateSlashSuggestions(for: "/hermes-c")
        for _ in 0..<100 where viewModel.isLoadingCommandSuggestions {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(viewModel.commandSuggestions.map(\.text), ["/hermes-change-review"])
        XCTAssertEqual(scripted.slashBox.completionTexts, ["/hermes-c"])
    }

    func testUnknownSlashCommandStaysEditableAndDoesNotSubmit() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        scripted.slashBox.dispatchError = .commandUnavailable("does-not-exist")

        let didSend = await viewModel.send("/does-not-exist keep this text")

        XCTAssertFalse(didSend)
        XCTAssertTrue(scripted.submittedTexts.isEmpty)
        XCTAssertEqual(
            viewModel.commandSuggestionError,
            "/does-not-exist is no longer available on this gateway. Refresh and try again.")
        XCTAssertTrue(viewModel.transcript.isEmpty)
    }

    /// R9-T1 rework: opening a session pulls `approval.pending` and restores
    /// a banner whose push event was missed while detached.
    func testStartRestoresPendingApprovalsAfterOpen() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: nil)

        await viewModel.start()

        XCTAssertEqual(scripted.connectCount, 1)
        XCTAssertEqual(viewModel.phase, .ready)
        // The restore rides a post-open Task — poll for it (bounded).
        for _ in 0..<200 where viewModel.approvalViewModel?.pending == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(
            scripted.approvalsBox.pendingCalls, ["s-1"],
            "open must pull approval.pending for the bound runtime session"
        )
        XCTAssertEqual(viewModel.approvalViewModel?.pending?.requestID, "req-restore-1")
        XCTAssertEqual(viewModel.approvalViewModel?.state, .pending)
    }

    func testStartConnectsAndResumesExistingSession() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-9")
        scripted.resumeResult = .success(ConversationSession(sessionID: "s-9", messages: [
            SessionMessage(role: .user, text: "earlier"),
        ]))

        await viewModel.start()

        XCTAssertEqual(scripted.connectCount, 1)
        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertEqual(scripted.resumedProfiles, ["default"], "existing-session resume must preserve the route profile")
        // Authoritative resume messages supersede cache.
        XCTAssertEqual(viewModel.transcript.count, 1)
        XCTAssertEqual(viewModel.transcript.first?.kind, .user)
        XCTAssertEqual(viewModel.transcript.first?.text, "earlier")
    }

    func testStartConnectFailureClassifies() async throws {
        let (scripted, viewModel) = try await makeFixture()
        scripted.connectError = .unreachable

        await viewModel.start()

        XCTAssertEqual(viewModel.phase, .failed("gateway unreachable"))
    }

    // MARK: - Open timeout (TestFlight: infinite spinner on resume)

    /// A gateway that accepts the socket but never answers `session.resume`
    /// must not leave the conversation spinning forever: once the open timeout
    /// elapses the screen reports "taking too long" with a recovery path.
    func testOpenThatNeverRespondsTimesOutWithRecoveryState() async throws {
        let (scripted, viewModel) = try await makeFixture(
            sessionID: "s-1", openTimeout: .milliseconds(40))
        let parked = OneShotGate()
        scripted.resumeGate = parked

        let open = Task { await viewModel.start() }
        let timedOut = await waitUntil(timeout: .seconds(5)) { viewModel.isOpenTimedOut }

        XCTAssertTrue(timedOut, "an unanswered open must trip the timeout state")
        XCTAssertEqual(scripted.resumeParkedCount, 1, "the resume RPC must really be parked")
        XCTAssertFalse(viewModel.hasOpenedSession)
        XCTAssertEqual(viewModel.phase, .opening, "still in flight; the timeout is the only terminal-ish signal")

        // Release the parked RPC so the test task finishes; the stale open is
        // fenced by the timeout's retry in the next test, here it simply lands.
        parked.open()
        await open.value
    }

    /// After a timeout, Retry starts a fresh attempt that reaches `.ready`.
    /// The superseded attempt, when it finally returns, must not overwrite it.
    func testRetryAfterTimeoutReachesLoadedAndFencesStaleOpen() async throws {
        let (scripted, viewModel) = try await makeFixture(
            sessionID: "s-1", openTimeout: .milliseconds(40))
        let parked = OneShotGate()
        scripted.resumeGate = parked

        let staleOpen = Task { await viewModel.start() }
        let timedOut = await waitUntil(timeout: .seconds(5)) { viewModel.isOpenTimedOut }
        XCTAssertTrue(timedOut)

        // The gate was one-shot: the retry's resume answers immediately.
        await viewModel.retryOpen()

        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertTrue(viewModel.hasOpenedSession)
        XCTAssertFalse(viewModel.isOpenTimedOut, "a loaded session is never reported as timed out")
        XCTAssertEqual(scripted.resumeCallCount, 2)

        // Now the superseded open completes. It must be dropped by the fence.
        parked.open()
        await staleOpen.value
        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertTrue(viewModel.hasOpenedSession)
        XCTAssertFalse(viewModel.isOpenTimedOut)
    }

    /// A late success after the timeout tripped clears the timeout state on its
    /// own; nothing stays stuck in the "taking too long" surface.
    func testLateSuccessAfterTimeoutClearsTimedOutState() async throws {
        let (scripted, viewModel) = try await makeFixture(
            sessionID: "s-1", openTimeout: .milliseconds(40))
        let parked = OneShotGate()
        scripted.resumeGate = parked

        let open = Task { await viewModel.start() }
        let timedOut = await waitUntil(timeout: .seconds(5)) { viewModel.isOpenTimedOut }
        XCTAssertTrue(timedOut)

        parked.open()
        await open.value

        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertFalse(viewModel.isOpenTimedOut)
    }

    /// Restoring the composer draft is a synchronous, per-session lookup that
    /// is never awaited by the open: while the open is parked the saved draft
    /// is already readable, and the open still runs to `.ready` on its own.
    func testDraftLookupIsIndependentOfOpenState() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        let draftURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-timeout-drafts-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: draftURL) }
        let drafts = ConversationDraftStore(url: draftURL, debounce: 60)
        let route = Route(
            gatewayID: GatewayID(rawValue: "workstation"),
            profileSlug: ProfileSlug(rawValue: "default"))
        drafts.scheduleSave("yesterday's draft", route: route, sessionID: "s-1")
        drafts.flush()

        let parked = OneShotGate()
        scripted.resumeGate = parked
        let open = Task { await viewModel.start() }
        let parkedNow = await waitUntil(timeout: .seconds(5)) { scripted.resumeParkedCount == 1 }
        XCTAssertTrue(parkedNow)

        XCTAssertEqual(drafts.draft(route: route, sessionID: "s-1"), "yesterday's draft",
                       "the draft is readable while the open is still pending")
        XCTAssertEqual(viewModel.phase, .opening, "the draft does not change or gate the open")

        parked.open()
        await open.value
        XCTAssertEqual(viewModel.phase, .ready)
    }

    // MARK: - P0.1 server→client requests

    private func clarifyRequest(id: String = "srq-clarify1", sessionID: String = "s-1") -> ServerRequest {
        ServerRequest(
            id: id, sessionID: sessionID,
            kind: .clarify(ClarifyPrompt(
                sessionID: sessionID,
                questions: [ClarifyQuestion(qid: "", question: "Which branch?", choices: ["main", "dev"])],
                isBatch: false)))
    }

    private func approvalServerRequest(
        id: String = "srq-approval1", requestID: String = "req-a1", sessionID: String = "s-1"
    ) -> ServerRequest {
        ServerRequest(
            id: id, sessionID: sessionID,
            kind: .approval(ApprovalRequest(
                requestID: requestID, sessionID: sessionID, command: "printf 'fixture'",
                choices: ["once", "deny"], serverRequestID: id)))
    }

    func testServerRequestsRouteToTheApprovalAndPromptViewModels() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        scripted.approvalsBox.returnsRestoredApproval = false
        await viewModel.start()

        scripted.push(.serverRequest(clarifyRequest()))
        scripted.push(.serverRequest(approvalServerRequest()))
        await flush()

        XCTAssertEqual(viewModel.serverPromptViewModel?.pending?.id, "srq-clarify1")
        XCTAssertEqual(viewModel.approvalViewModel?.pending?.serverRequestID, "srq-approval1")
    }

    func testServerRequestForAnotherSessionIsIgnored() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()

        scripted.push(.serverRequest(clarifyRequest(sessionID: "s-other")))
        await flush()

        XCTAssertNil(viewModel.serverPromptViewModel?.pending)
    }

    func testInboxResolutionWithReusedIDDoesNotDismissAnotherSessionsPrompts() async throws {
        let inbox = InboxStore(history: InMemoryInboxHistoryStore(), biometrics: NeverLockBiometricAuth())
        await inbox.awaitLoaded()
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1", inbox: inbox)
        defer { viewModel.teardown() }
        scripted.approvalsBox.returnsRestoredApproval = false
        await viewModel.start()
        scripted.push(.serverRequest(approvalServerRequest()))
        scripted.push(.serverRequest(clarifyRequest()))
        scripted.push(.serverRequest(approvalServerRequest(sessionID: "s-other")))
        scripted.push(.serverRequest(clarifyRequest(sessionID: "s-other")))
        // A queued request in the active session provides an observable fence
        // after the other session's two resolutions in the same stream.
        scripted.push(.serverRequest(approvalServerRequest(id: "srq-fence", requestID: "req-fence")))
        let ready = await waitUntil(timeout: .seconds(5)) {
            inbox.items.count == 5 && viewModel.approvalViewModel?.queued.contains { $0.requestID == "req-fence" } == true
        }
        XCTAssertTrue(ready)
        let gateway = GatewayID(rawValue: "workstation")
        inbox.noteConversationDecision(gatewayID: gateway, sessionID: "s-other", requestID: "req-a1", decision: .deny)
        inbox.noteConversationDecision(gatewayID: gateway, sessionID: "s-other", requestID: "srq-clarify1", decision: .skip)
        inbox.noteConversationDecision(gatewayID: gateway, sessionID: "s-1", requestID: "req-fence", decision: .deny)
        let fenced = await waitUntil(timeout: .seconds(5)) {
            viewModel.approvalViewModel?.queued.isEmpty == true && viewModel.approvalViewModel?.pending?.requestID != "req-fence"
        }
        XCTAssertTrue(fenced)
        XCTAssertEqual(viewModel.approvalViewModel?.pending?.requestID, "req-a1")
        XCTAssertEqual(viewModel.serverPromptViewModel?.pending?.id, "srq-clarify1")

        inbox.noteConversationDecision(gatewayID: gateway, sessionID: "s-1", requestID: "req-a1", decision: .deny)
        inbox.noteConversationDecision(gatewayID: gateway, sessionID: "s-1", requestID: "srq-clarify1", decision: .skip)
        let resolved = await waitUntil(timeout: .seconds(5)) {
            viewModel.approvalViewModel?.pending == nil && viewModel.serverPromptViewModel?.pending == nil
        }
        XCTAssertTrue(resolved, "The active session's own resolutions still dismiss its prompts")
        XCTAssertTrue(scripted.serverPromptsBox.calls.isEmpty)
    }

    /// A withdrawal dismisses the prompt and NEVER answers: no deny, no
    /// empty clarify answer, no declined secret.
    func testRequestCancelDismissesPromptsWithoutAnyAnswer() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        scripted.approvalsBox.returnsRestoredApproval = false
        await viewModel.start()
        scripted.push(.serverRequest(clarifyRequest()))
        scripted.push(.serverRequest(approvalServerRequest()))
        await flush()
        XCTAssertNotNil(viewModel.serverPromptViewModel?.pending)
        XCTAssertNotNil(viewModel.approvalViewModel?.pending)
        let respondCountBefore = scripted.approvalsBox.respondCount

        scripted.push(.requestCancelled(
            sessionID: "s-1", requestID: "srq-clarify1", method: "clarify", reason: "timeout"))
        scripted.push(.requestCancelled(
            sessionID: "s-1", requestID: "srq-approval1", method: "approval", reason: "interrupted"))
        await flush()

        XCTAssertNil(viewModel.serverPromptViewModel?.pending)
        XCTAssertNil(viewModel.approvalViewModel?.pending)
        XCTAssertEqual(viewModel.approvalViewModel?.state, .idle)
        XCTAssertTrue(scripted.serverPromptsBox.calls.isEmpty, "a withdrawal is never an answer")
        XCTAssertEqual(scripted.approvalsBox.respondCount, respondCountBefore, "a withdrawal is never a denial")
    }

    /// `request.cancel` rides the replay ring with a seq: it must keep the
    /// continuity cursor contiguous like any other event.
    func testRequestCancelAdvancesTheContinuityCursor() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()
        scripted.push(.messageStart(sessionID: "s-1", seq: 1))
        scripted.push(.serverRequest(clarifyRequest()))
        scripted.push(.requestCancelled(
            sessionID: "s-1", requestID: "srq-clarify1", method: "clarify", reason: "timeout", seq: 2))
        scripted.push(.messageDelta(sessionID: "s-1", text: "hi", rendered: nil, seq: 3))
        // Events apply in order, so once seq 3's text is on screen the cancel
        // at seq 2 has been handled too. A fixed sleep raced CI load.
        let drained = await waitUntil(timeout: .seconds(5)) {
            viewModel.transcript.contains { $0.text.contains("hi") }
        }
        XCTAssertTrue(drained, "the scripted events through seq 3 must apply")

        XCTAssertTrue(scripted.resumeEventsRequests.isEmpty, "seq 1,2,3 is contiguous: no gap recovery")
        XCTAssertNil(viewModel.serverPromptViewModel?.pending)
    }

    private struct ScriptedBiometricSuccess: AppLockBiometricAuth {
        func canEvaluateBiometrics() -> Bool { true }
        func evaluateBiometrics(reason: String) async -> AppLockAuthResult { .success }
        func evaluateDevicePasscode(reason: String) async -> Bool { false }
    }

    /// The Face ID gate is wired through the integrated path: with the default
    /// (unavailable) biometrics nothing can be entered or sent.
    func testSecretEntryStaysGatedThroughTheConversationViewModel() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()
        scripted.push(.serverRequest(ServerRequest(
            id: "srq-secret1", sessionID: "s-1",
            kind: .secret(SecretPrompt(sessionID: "s-1", envVar: "FIXTURE_TOKEN", prompt: "Token?")))))
        await flush()
        let prompts = try XCTUnwrap(viewModel.serverPromptViewModel)
        XCTAssertNotNil(prompts.pending)

        await prompts.unlockInput()
        await prompts.submitValue("typed-without-unlock")

        XCTAssertEqual(prompts.state, .biometricFailed)
        XCTAssertFalse(prompts.isInputUnlocked)
        XCTAssertTrue(scripted.serverPromptsBox.calls.isEmpty)
    }

    /// The typed secret never reaches transcript rows or any view-model state.
    func testSecretValueNeverEntersTranscriptOrConversationState() async throws {
        let (scripted, viewModel) = try await makeFixture(
            sessionID: "s-1", biometrics: ScriptedBiometricSuccess())
        await viewModel.start()
        scripted.push(.serverRequest(ServerRequest(
            id: "srq-secret1", sessionID: "s-1",
            kind: .secret(SecretPrompt(sessionID: "s-1", envVar: "FIXTURE_TOKEN", prompt: "Token?")))))
        await flush()
        let prompts = try XCTUnwrap(viewModel.serverPromptViewModel)
        await prompts.unlockInput()
        XCTAssertTrue(prompts.isInputUnlocked)

        let fixtureValue = ["fixture", "conversation", "probe"].joined(separator: "-")
        await prompts.submitValue(fixtureValue)
        await flush()

        XCTAssertEqual(scripted.serverPromptsBox.calls, ["value:srq-secret1"])
        XCTAssertNil(prompts.pending)
        for row in viewModel.transcript {
            XCTAssertFalse(row.text.contains(fixtureValue))
            XCTAssertFalse((row.detail ?? "").contains(fixtureValue))
        }
        var reflected = ""
        dump(viewModel, to: &reflected)
        XCTAssertFalse(reflected.contains(fixtureValue))
    }

    func testLegacyApprovalRequestedEventStillSurfacesTheBanner() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        scripted.approvalsBox.returnsRestoredApproval = false
        await viewModel.start()

        scripted.push(.approvalRequested(
            sessionID: "s-1", requestID: "req-legacy", command: "printf 'fixture'",
            detail: nil, choices: ["once", "deny"]))
        await flush()

        XCTAssertEqual(viewModel.approvalViewModel?.pending?.requestID, "req-legacy")
        XCTAssertNil(viewModel.approvalViewModel?.pending?.serverRequestID)
    }


    // MARK: - Streaming render (M5)

    func testSendStreamsDeltasIncrementallyAndCompletes() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()

        await viewModel.send("hello")
        XCTAssertEqual(viewModel.transcript.count, 1) // user row
        XCTAssertEqual(viewModel.transcript.first?.kind, .user)
        XCTAssertEqual(viewModel.transcript.first?.text, "hello")

        // Streamed turn arrives incrementally.
        scripted.push(.messageStart(sessionID: "s-1"))
        await flush()
        XCTAssertEqual(viewModel.phase, .streaming)
        XCTAssertTrue(viewModel.isStreaming)

        scripted.push(.messageDelta(sessionID: "s-1", text: "Hel", rendered: nil))
        scripted.push(.messageDelta(sessionID: "s-1", text: "lo", rendered: nil))
        await flush()
        XCTAssertEqual(viewModel.transcript.last?.kind, .assistant)
        XCTAssertEqual(viewModel.transcript.last?.text, "Hello")
        XCTAssertTrue(viewModel.transcript.last?.isStreaming == true)

        scripted.push(.messageComplete(sessionID: "s-1", text: "Hello world", status: nil, error: nil))
        await flush()
        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertFalse(viewModel.isStreaming)
        XCTAssertEqual(viewModel.transcript.last?.text, "Hello world")
        XCTAssertFalse(viewModel.transcript.last?.isStreaming == true)
    }

    func testFailedTurnMarkedError() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        await viewModel.send("go")
        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.messageComplete(sessionID: "s-1", text: "Error: provider rejected", status: "error", error: "provider rejected"))
        await flush()

        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertEqual(viewModel.transcript.last?.kind, .assistant)
        XCTAssertTrue(viewModel.transcript.last?.isFailed == true)
        XCTAssertEqual(viewModel.errorMessage, "provider rejected")
    }

    func testFailedSubmitReturnsFalseAndPreservesStagedAttachmentsForRetry() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        let payload = Data("fixture".utf8)
        await viewModel.stageAttachment(
            name: "notes.md",
            mime: "text/markdown",
            byteCount: payload.count,
            loadBytes: { payload })
        scripted.submitError = .rpcFailed("temporary submit failure")

        let didSend = await viewModel.send("retry this")

        XCTAssertFalse(didSend, "the composer must retain its draft after a rejected submission")
        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertEqual(viewModel.pendingAttachments.count, 1)
        XCTAssertEqual(viewModel.pendingAttachments.first?.refText, "@file:attachments/notes.md")
        XCTAssertEqual(viewModel.transcript.last?.kind, .user)
        XCTAssertEqual(viewModel.transcript.last?.text, "retry this\n@file:attachments/notes.md")
        XCTAssertNotNil(viewModel.errorMessage)
    }

    // MARK: - Voice notes

    func testVoiceNoteIsHiddenWithoutARecorder() async throws {
        let (_, viewModel) = try await makeFixture()
        await viewModel.start()
        XCTAssertFalse(viewModel.isVoiceNoteAvailable, "no recorder wired means no Voice Note in the Add menu")
        let started = await viewModel.startVoiceNote()
        XCTAssertFalse(started)
        XCTAssertEqual(viewModel.voiceNotePhase, .idle)
    }

    func testVoiceNoteAttachesTheRecordingAndHandsBackTheTranscript() async throws {
        let recorder = ScriptedVoiceNoteRecorder()
        let (_, viewModel) = try await makeFixture(voiceNotes: recorder)
        await viewModel.start()
        XCTAssertTrue(viewModel.isVoiceNoteAvailable)

        let started = await viewModel.startVoiceNote()
        XCTAssertTrue(started)
        guard case .recording = viewModel.voiceNotePhase else {
            return XCTFail("recording must be under way, got \(viewModel.voiceNotePhase)")
        }

        let transcript = await viewModel.finishVoiceNote()

        XCTAssertEqual(transcript, "check the deploy logs", "the on-device transcript goes back to the composer")
        XCTAssertEqual(viewModel.voiceNotePhase, .idle)
        XCTAssertEqual(recorder.startCount, 1)
        XCTAssertEqual(recorder.finishCount, 1)
        XCTAssertEqual(viewModel.pendingAttachments.count, 1)
        let chip = try XCTUnwrap(viewModel.pendingAttachments.first)
        XCTAssertTrue(chip.displayName.hasPrefix("voice-note-"), chip.displayName)
        XCTAssertTrue(chip.displayName.hasSuffix(".m4a"), chip.displayName)
        XCTAssertEqual(chip.mimeType, "audio/mp4")
        XCTAssertEqual(chip.refText, "@file:attachments/\(chip.displayName)",
                       "a voice note is staged as a file the agent can open")
        XCTAssertEqual(chip.previewBytes, Data("m4a-bytes".utf8), "the staged bytes are exactly the recording")
        XCTAssertNil(viewModel.attachmentError)
    }

    func testVoiceNoteWithoutATranscriptStillAttachesTheAudio() async throws {
        let recorder = ScriptedVoiceNoteRecorder()
        recorder.clip = VoiceNoteClip(audio: Data("quiet".utf8), duration: 2, transcript: nil)
        let (_, viewModel) = try await makeFixture(voiceNotes: recorder)
        await viewModel.start()

        await viewModel.startVoiceNote()
        let transcript = await viewModel.finishVoiceNote()

        XCTAssertNil(transcript)
        XCTAssertEqual(viewModel.pendingAttachments.count, 1, "speech recognition being off must not drop the recording")
    }

    func testCancelledVoiceNoteAttachesNothing() async throws {
        let recorder = ScriptedVoiceNoteRecorder()
        let (_, viewModel) = try await makeFixture(voiceNotes: recorder)
        await viewModel.start()

        await viewModel.startVoiceNote()
        await viewModel.cancelVoiceNote()

        XCTAssertEqual(recorder.cancelCount, 1)
        XCTAssertEqual(recorder.finishCount, 0)
        XCTAssertEqual(viewModel.voiceNotePhase, .idle)
        XCTAssertTrue(viewModel.pendingAttachments.isEmpty)
        let late = await viewModel.finishVoiceNote()
        XCTAssertNil(late, "finishing after a cancel must not attach anything")
        XCTAssertTrue(viewModel.pendingAttachments.isEmpty)
    }

    func testDeniedMicrophoneExplainsAndNeverRecords() async throws {
        let recorder = ScriptedVoiceNoteRecorder()
        recorder.authorization = .denied
        let (_, viewModel) = try await makeFixture(voiceNotes: recorder)
        await viewModel.start()

        let started = await viewModel.startVoiceNote()

        XCTAssertFalse(started)
        XCTAssertEqual(recorder.startCount, 0)
        XCTAssertEqual(viewModel.voiceNotePhase, .idle)
        XCTAssertTrue(viewModel.attachmentError?.contains("Settings") ?? false,
                      "a denied microphone must say where to turn it on, got \(viewModel.attachmentError ?? "nil")")
    }

    func testRecorderFailureShowsInTheBannerAndAttachesNothing() async throws {
        let recorder = ScriptedVoiceNoteRecorder()
        recorder.finishError = .captureFailed("the recording could not be read")
        let (_, viewModel) = try await makeFixture(voiceNotes: recorder)
        await viewModel.start()

        await viewModel.startVoiceNote()
        let transcript = await viewModel.finishVoiceNote()

        XCTAssertNil(transcript)
        XCTAssertTrue(viewModel.pendingAttachments.isEmpty)
        XCTAssertEqual(viewModel.voiceNotePhase, .idle)
        XCTAssertTrue(viewModel.attachmentError?.contains("could not be read") ?? false,
                      "a failed recording is never silent, got \(viewModel.attachmentError ?? "nil")")
    }

    func testCaptureNoticeShowsInTheAttachmentBanner() async throws {
        let (_, viewModel) = try await makeFixture()
        let notice = try XCTUnwrap(CapturedAttachmentRules.scanLimitNotice(captured: 30))
        viewModel.reportAttachmentNotice(notice)
        XCTAssertEqual(viewModel.attachmentError, notice)
        viewModel.clearAttachmentError()
        XCTAssertNil(viewModel.attachmentError)
    }

    // MARK: - P0-8 event taxonomy + turn isolation

    /// P0-8 (2)/(3): live wire order is reasoning deltas FIRST, then
    /// tool.generating (seq 66) BEFORE tool.start (seq 68), then the assistant
    /// message. Reasoning must land on THIS turn's assistant row (not the
    /// previous turn's), and a tool name must render as exactly ONE row —
    /// never a duplicated chip.
    func testReasoningBeforeMessageStartAttachesToNewTurnNotPrevious() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()

        // Turn 1 completes normally.
        let sentFirst = await viewModel.send("first")
        XCTAssertTrue(sentFirst)
        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.messageDelta(sessionID: "s-1", text: "one", rendered: nil))
        scripted.push(.messageComplete(sessionID: "s-1", text: "one", status: nil, error: nil))
        // Wait for turn 1's own assistant row to finish. Right after send()
        // the view model is not streaming yet (message.start has not been
        // consumed), and after the delta it streams until message.complete;
        // send() refuses a second turn while the first still streams. A busy
        // runner can take longer than one short flush for either.
        let firstTurnEnded = await waitUntil(timeout: .seconds(10)) {
            viewModel.transcript.last?.kind == .assistant
                && viewModel.transcript.last?.text == "one"
                && viewModel.transcript.last?.isStreaming == false
                && !viewModel.isStreaming && viewModel.phase == .ready
        }
        XCTAssertTrue(firstTurnEnded, "turn 1 should finish streaming")
        XCTAssertEqual(viewModel.transcript.last?.kind, .assistant)
        XCTAssertEqual(viewModel.transcript.last?.text, "one")
        XCTAssertNil(viewModel.transcript.last?.detail)

        // Turn 2: reasoning arrives BEFORE message.start (live wire order).
        let sentSecond = await viewModel.send("second")
        XCTAssertTrue(sentSecond, "turn 2 should be accepted once turn 1 has ended")
        scripted.push(.reasoningDelta(sessionID: "s-1", text: "thinking "))
        scripted.push(.reasoningDelta(sessionID: "s-1", text: "hard"))
        await flush()
        // No assistant row exists yet — reasoning is buffered, NOT attached to
        // turn 1's completed row.
        XCTAssertEqual(viewModel.transcript.last?.kind, .user)
        XCTAssertNil(viewModel.transcript.first { $0.kind == .assistant }?.detail)

        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.messageDelta(sessionID: "s-1", text: "two", rendered: nil))
        scripted.push(.messageComplete(sessionID: "s-1", text: "two", status: nil, error: nil))
        let secondTurnEnded = await waitUntil(timeout: .seconds(10)) {
            viewModel.transcript.last?.kind == .assistant
                && viewModel.transcript.last?.text == "two"
                && viewModel.transcript.last?.isStreaming == false
                && !viewModel.isStreaming && viewModel.phase == .ready
        }
        XCTAssertTrue(secondTurnEnded, "turn 2 should finish streaming")

        // Turn 2's assistant row carries the reasoning; turn 1's does not.
        let assistants = viewModel.transcript.filter { $0.kind == .assistant }
        XCTAssertEqual(assistants.count, 2)
        XCTAssertEqual(assistants[0].text, "one")
        XCTAssertNil(assistants[0].detail, "turn 1 must not inherit turn 2's reasoning")
        XCTAssertEqual(assistants[1].text, "two")
        XCTAssertEqual(assistants[1].detail, "thinking hard")
    }

    /// P0-8 (3): tool.generating arriving BEFORE tool.start must not mint a
    /// duplicate tool row — one tool name, one chip.
    func testToolGeneratingBeforeToolStartDoesNotDuplicateChip() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()

        await viewModel.send("use a tool")
        // Live wire order (probe seq 66 < 68): generating first, then start.
        scripted.push(.toolGenerating(sessionID: "s-1", name: "web_search"))
        await flush()
        scripted.push(.toolStart(sessionID: "s-1", toolID: "t1", name: "web_search", context: "query", argsText: nil))
        await flush()
        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.messageComplete(sessionID: "s-1", text: "done", status: nil, error: nil))
        await flush()

        let toolRows = viewModel.transcript.filter { $0.kind == .tool }
        XCTAssertEqual(toolRows.count, 1, "tool name must render as exactly one chip, got \(toolRows.count)")
        XCTAssertEqual(toolRows.first?.text, "web_search")
        XCTAssertEqual(toolRows.first?.detail, "query")
    }

    /// P0-8: a repeated tool name in a LATER turn updates that turn's chip,
    /// never resurrects the earlier turn's finished chip.
    func testRepeatedToolNameAcrossTurnsDoesNotResurrectOldChip() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()

        // Turn 1: tool + reply.
        await viewModel.send("one")
        scripted.push(.toolStart(sessionID: "s-1", toolID: "t1", name: "read_file", context: "a.swift", argsText: nil))
        scripted.push(.toolComplete(sessionID: "s-1", toolID: "t1", name: "read_file", summary: "read a.swift"))
        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.messageComplete(sessionID: "s-1", text: "one done", status: nil, error: nil))
        await flush()

        // Turn 2: same tool name.
        await viewModel.send("two")
        scripted.push(.toolGenerating(sessionID: "s-1", name: "read_file"))
        await flush()

        let toolRows = viewModel.transcript.filter { $0.kind == .tool }
        XCTAssertEqual(toolRows.count, 2, "each turn gets its own chip")
        XCTAssertEqual(toolRows[0].detail, "read a.swift", "turn 1's finished chip must keep its final context")
    }

    /// `tool.output_risk` badges the matching tool row in place: no new row,
    /// no raw wire name in the transcript.
    func testToolOutputRiskBadgesTheMatchingToolRow() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()
        scripted.push(.toolStart(sessionID: "s-1", toolID: "t1", name: "web_fetch", context: "https://example.com", argsText: nil))
        scripted.push(.toolComplete(sessionID: "s-1", toolID: "t1", name: "web_fetch", summary: "fetched"))
        scripted.push(.toolOutputRisk(sessionID: "s-1", toolID: "t1", name: "web_fetch", risk: .high, findingCount: 2))
        await drainEvents(scripted, viewModel)

        let toolRows = viewModel.transcript.filter { $0.kind == .tool && $0.text == "web_fetch" }
        XCTAssertEqual(toolRows.count, 1, "the risk must badge the existing chip, not add one")
        XCTAssertEqual(toolRows.first?.toolRisk, .high)
        XCTAssertFalse(
            viewModel.transcript.contains { $0.text.contains("tool.output_risk") || $0.text.contains("Unknown event") },
            "tool.output_risk must never surface as a raw transcript row")
    }

    /// A later, lower flag on the same tool never downgrades the warning.
    func testToolOutputRiskKeepsTheHigherLevel() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()
        scripted.push(.toolStart(sessionID: "s-1", toolID: "t1", name: "web_fetch", context: "https://example.com", argsText: nil))
        scripted.push(.toolComplete(sessionID: "s-1", toolID: "t1", name: "web_fetch", summary: "fetched"))
        scripted.push(.toolOutputRisk(sessionID: "s-1", toolID: "t1", name: "web_fetch", risk: .high, findingCount: 2))
        scripted.push(.toolOutputRisk(sessionID: "s-1", toolID: "t1", name: "web_fetch", risk: .low, findingCount: 1))
        await drainEvents(scripted, viewModel)

        let row = viewModel.transcript.first { $0.kind == .tool && $0.text == "web_fetch" }
        XCTAssertEqual(row?.toolRisk, .high, "a later low flag must not lower the level")
    }

    /// A flag with no tool row to attach to adds a tool row of its own, so
    /// the warning is never silently lost.
    func testToolOutputRiskWithoutAToolRowAddsOneSoTheWarningIsSeen() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()
        scripted.push(.toolOutputRisk(sessionID: "s-1", toolID: nil, name: "browser_snapshot", risk: .medium, findingCount: 1))
        await drainEvents(scripted, viewModel)

        let row = viewModel.transcript.first { $0.kind == .tool && $0.text == "browser_snapshot" }
        XCTAssertNotNil(row, "an unmatched risk flag must add its own tool row")
        XCTAssertEqual(row?.toolRisk, .medium)
    }

    /// A newer gateway's unmodelled event is preserved by the decoder but
    /// adds no transcript row (it used to print "Unknown event: <raw>").
    func testUnknownEventAddsNoTranscriptRow() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()
        let countBefore = viewModel.transcript.count
        scripted.push(.unknown(sessionID: "s-1", rawType: "moa.reference"))
        await drainEvents(scripted, viewModel)

        XCTAssertEqual(viewModel.transcript.count, countBefore,
                       "an unknown event must not append a transcript row")
        XCTAssertFalse(
            viewModel.transcript.contains { $0.text.contains("Unknown event") || $0.text.contains("moa.reference") },
            "no raw wire type may leak into the transcript")
    }

    /// The risk badge is announced as part of the tool row's VoiceOver label.
    func testFlaggedToolRowAnnouncesTheRiskToVoiceOver() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()
        scripted.push(.toolStart(sessionID: "s-1", toolID: "t1", name: "web_fetch", context: "https://example.com", argsText: nil))
        scripted.push(.toolComplete(sessionID: "s-1", toolID: "t1", name: "web_fetch", summary: "fetched"))
        scripted.push(.toolOutputRisk(sessionID: "s-1", toolID: "t1", name: "web_fetch", risk: .high, findingCount: 2))
        await drainEvents(scripted, viewModel)

        let row = viewModel.transcript.first { $0.kind == .tool && $0.text == "web_fetch" }
        XCTAssertTrue(row?.accessibilityLabel.contains("output flagged as high risk") ?? false,
                      "VoiceOver must hear the risk, got \(row?.accessibilityLabel ?? "nil")")
    }

    /// P0-8 (1): entering chat with sessionID nil CREATES a fresh session —
    /// the app never silently resumes the profile's most recent session.
    func testNilSessionIDCreatesFreshSessionNeverResumes() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: nil)
        await viewModel.start()
        XCTAssertEqual(scripted.createCallCount, 1, "nil sessionID must take the createSession path")
        XCTAssertEqual(scripted.resumeCallCount, 0, "nil sessionID must NEVER call resumeSession")
    }

    /// DEV14 issue 5: ONE turn-level pending signal (`isWorking`, which the
    /// view renders as the single "Working" indicator) spans waiting,
    /// reasoning, streaming; Stop (`phase == .streaming || isStreaming`)
    /// clears with it on completion, failure, and cancel.
    func testWorkingSignalAndStopStateAcrossTurnPhases() async throws {
        func stopShown(_ vm: ConversationViewModel) -> Bool { vm.phase == .streaming || vm.isStreaming }

        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()

        // Completion path: waiting -> reasoning -> streaming -> done.
        await viewModel.send("one")
        XCTAssertTrue(viewModel.isWorking, "waiting")
        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.reasoningDelta(sessionID: "s-1", text: "thinking"))
        await flush()
        XCTAssertTrue(viewModel.isWorking, "reasoning")
        XCTAssertTrue(stopShown(viewModel))
        XCTAssertEqual(viewModel.transcript.last?.detail, "thinking")
        XCTAssertTrue(viewModel.transcript.last?.text.isEmpty == true)
        scripted.push(.messageDelta(sessionID: "s-1", text: "hi", rendered: nil))
        await flush()
        XCTAssertTrue(viewModel.isWorking, "streaming")
        scripted.push(.messageComplete(sessionID: "s-1", text: "hi", status: nil, error: nil))
        await flush()
        XCTAssertFalse(viewModel.isWorking, "completion clears the indicator")
        XCTAssertFalse(stopShown(viewModel), "completion clears Stop")

        // Cancel path.
        await viewModel.send("two")
        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.reasoningDelta(sessionID: "s-1", text: "again"))
        await flush()
        await viewModel.interrupt()
        XCTAssertFalse(viewModel.isWorking, "cancel clears the indicator")
        XCTAssertFalse(stopShown(viewModel), "cancel clears Stop")

        // Failure path (rejected submission).
        scripted.submitError = .rpcFailed("nope")
        _ = await viewModel.send("three")
        XCTAssertFalse(viewModel.isWorking, "failure clears the indicator")
        XCTAssertFalse(stopShown(viewModel), "failure clears Stop")
    }

    // MARK: - Interrupt

    func testInterruptStopsStreaming() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        await viewModel.send("hello")
        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.messageDelta(sessionID: "s-1", text: "par", rendered: nil))
        await flush()
        XCTAssertTrue(viewModel.isStreaming)

        await viewModel.interrupt()

        XCTAssertFalse(viewModel.isStreaming)
        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertEqual(viewModel.transcript.last?.text, "par")
        XCTAssertFalse(viewModel.transcript.last?.isStreaming == true)
    }

    func testFailedInterruptPreservesStreamingStateAndPartialRowForRetry() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        await viewModel.send("hello")
        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.messageDelta(sessionID: "s-1", text: "partial", rendered: nil))
        await flush()
        scripted.interruptError = .rpcFailed("interrupt unavailable")

        await viewModel.interrupt()

        XCTAssertTrue(viewModel.isStreaming, "a failed interrupt cannot prove the turn stopped")
        XCTAssertEqual(viewModel.phase, .streaming)
        XCTAssertEqual(viewModel.transcript.last?.text, "partial")
        XCTAssertTrue(viewModel.transcript.last?.isStreaming == true)
        XCTAssertNotNil(viewModel.errorMessage)
    }

    // MARK: - Cold-start persisted history (M10)

    func testEmptyInitialHistoryDoesNotEraseRowsArrivingWhileFetchIsInFlight() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        let gate = OneShotGate()
        scripted.historyGate = gate
        scripted.historyResult = .success(SessionHistory(sessionID: "s-1", count: 0, messages: []))

        await viewModel.start()
        for _ in 0..<20 where scripted.historyParkedCount == 0 {
            await flush()
        }
        XCTAssertEqual(scripted.historyParkedCount, 1, "initial empty history fetch is held in flight")

        await viewModel.send("run the tools")
        let names = ["terminal", "memory", "git", "browser", "editor", "make"]
        for (index, name) in names.enumerated() {
            scripted.push(.toolStart(
                sessionID: "s-1", toolID: "t-\(index)", name: name,
                context: "fixture", argsText: nil))
            scripted.push(.toolComplete(
                sessionID: "s-1", toolID: "t-\(index)", name: name,
                summary: "complete"))
        }
        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.messageComplete(sessionID: "s-1", text: "done", status: nil, error: nil))
        await flush()

        let streamedWhileHistoryHeld = await waitUntil(timeout: .seconds(4)) {
            let toolNames = viewModel.transcript.filter { $0.kind == .tool }.map(\.text)
            let finalAssistant = viewModel.transcript.last { $0.kind == .assistant }
            return toolNames == names && finalAssistant?.text == "done" && finalAssistant?.isStreaming == false
        }
        XCTAssertTrue(streamedWhileHistoryHeld,
                      "all scripted events should render while the empty history fetch is still held in flight")

        gate.open()
        let historySettled = await waitUntil(timeout: .seconds(4)) { !viewModel.isHistoryHydrationInProgress }
        XCTAssertTrue(historySettled, "the held empty-history fetch should finish after its gate opens")

        XCTAssertEqual(
            viewModel.transcript.filter { $0.kind == .tool }.map(\.text), names,
            "the stale empty snapshot must not erase tool rows streamed after its request began")
    }

    func testColdStartHydratesFromCache() async throws {
        // Pre-seed the cache with persisted history for the session.
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        try await cache.saveHistory(
            SessionHistory(sessionID: "s-1", count: 2, messages: [
                SessionMessage(role: .user, text: "cached question", timestamp: 1, rowID: "r1"),
                SessionMessage(role: .assistant, text: "cached answer", timestamp: 2, rowID: "r2"),
            ]),
            for: GatewayID(rawValue: "workstation")
        )
        // H1: the post-resume authoritative fetch now runs eagerly; hold it
        // with the one-shot gate so the COLD-START phase (cache rows on
        // screen, hydratedFromCache) is observed deterministically. Once
        // released, the authoritative history (same rows) settles the swap.
        let gate = OneShotGate()
        scripted.historyGate = gate
        scripted.historyResult = .success(SessionHistory(sessionID: "s-1", count: 2, messages: [
            SessionMessage(role: .user, text: "cached question", timestamp: 1, rowID: "r1"),
            SessionMessage(role: .assistant, text: "cached answer", timestamp: 2, rowID: "r2"),
        ]))

        await viewModel.start()
        await flush()

        XCTAssertTrue(viewModel.hydratedFromCache)
        XCTAssertEqual(viewModel.transcript.count, 2)
        XCTAssertEqual(viewModel.transcript.first?.text, "cached question")
        XCTAssertEqual(viewModel.transcript.last?.kind, .assistant)

        // Release the authoritative fetch: same durable rows ⇒ ids preserved.
        gate.open()
        await flush()
        XCTAssertEqual(viewModel.transcript.count, 2)
        XCTAssertFalse(viewModel.hydratedFromCache)
    }

    // MARK: - Reconnect / replay hydration (M6)

    func testReconnectRunsReplayAndShowsNotice() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()

        scripted.replayOutcomes = .success([
            .replayed(sessionID: "s-1", count: 2),
        ])
        await viewModel.reconnect()

        XCTAssertEqual(scripted.connectCount, 2)
        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertEqual(viewModel.replayNotice, "Reconnected · replayed 2 missed events")
    }

    func testReconnectResumesDurableSessionAndUsesFreshRuntimeIDWithoutReplacingTranscript() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "stored-chat")
        scripted.approvalsBox.returnsRestoredApproval = false
        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-before", storedSessionID: "stored-chat",
            messages: [SessionMessage(role: .user, text: "kept question", timestamp: 1, rowID: "q"),
                       SessionMessage(role: .assistant, text: "kept answer", timestamp: 2, rowID: "a")]))
        await viewModel.start()
        XCTAssertEqual(viewModel.transcript.map(\.text), ["kept question", "kept answer"])

        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-after", storedSessionID: "stored-chat", messages: []))
        scripted.historyResult = .success(SessionHistory(
            sessionID: "runtime-after", count: 2,
            messages: [
                SessionMessage(role: .user, text: "kept question", timestamp: 1, rowID: "q"),
                SessionMessage(role: .assistant, text: "kept answer", timestamp: 2, rowID: "a"),
            ]))
        await viewModel.reconnect()
        XCTAssertEqual(scripted.resumedSessionIDs, ["stored-chat", "stored-chat"])
        XCTAssertEqual(scripted.resumedEventIDs, [nil, nil])
        XCTAssertEqual(Set(scripted.clearedWatermarkSessionIDs), Set(["runtime-before", "runtime-after"]))
        XCTAssertEqual(viewModel.transcript.map(\.text), ["kept question", "kept answer"])
        XCTAssertEqual(viewModel.resolvedSessionID, "stored-chat")
        XCTAssertEqual(viewModel.phase, .ready)

        scripted.push(.messageStart(sessionID: "runtime-after", seq: 1))
        scripted.push(.messageDelta(sessionID: "runtime-after", text: "fresh sequence", rendered: nil, seq: 2))
        scripted.push(.messageComplete(
            sessionID: "runtime-after", text: "fresh sequence", status: "complete", error: nil, seq: 3))
        scripted.push(.approvalRequested(
            sessionID: "runtime-after", requestID: "fresh-approval", command: "echo safe",
            detail: nil, choices: ["allow", "deny"], seq: 4))
        await flush()
        XCTAssertTrue(viewModel.transcript.contains { $0.text == "fresh sequence" },
                      "events from the replacement runtime must not be dropped by an old cursor")
        XCTAssertEqual(viewModel.approvalViewModel?.pending?.requestID, "fresh-approval",
                       "approval state must bind to the replacement runtime")
        XCTAssertTrue(scripted.approvalsBox.pendingCalls.contains("runtime-after"),
                      "recovery must restore pending approvals for the replacement runtime")

        let image = Data([0x89, 0x50, 0x4e, 0x47])
        await viewModel.stageAttachment(
            name: "photo.png", mime: "image/png", byteCount: image.count, loadBytes: { image })
        XCTAssertEqual(scripted.attachmentDouble.imageSessionIDs, ["runtime-after"],
                       "image attachment staging must use the replacement runtime")
        await viewModel.refreshUsageSnapshot()
        XCTAssertFalse(scripted.toolingBox.usageSessionIDs.isEmpty)
        XCTAssertTrue(scripted.toolingBox.usageSessionIDs.allSatisfy { $0 == "runtime-after" },
                      "every usage refresh must use the replacement runtime")

        await viewModel.send("after reconnect")
        XCTAssertEqual(scripted.submittedSessionIDs, ["runtime-after"])
        XCTAssertEqual(scripted.createCallCount, 0, "recovery must not replace the canonical conversation")
    }

    func testReconnectRoutesNewRuntimeEventsWhileWatermarksAreBeingCleared() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "stored-chat")
        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-before", storedSessionID: "stored-chat"))
        await viewModel.start()

        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-after", storedSessionID: "stored-chat"))
        let gate = OneShotGate()
        scripted.watermarkClearGate = gate
        let recovery = Task { await viewModel.reconnect() }
        for _ in 0..<200 where scripted.clearedWatermarkSessionIDs.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(scripted.clearedWatermarkSessionIDs.isEmpty,
                       "recovery should reach atomic watermark cleanup")

        scripted.push(.messageStart(sessionID: "runtime-after", seq: 1))
        scripted.push(.messageDelta(
            sessionID: "runtime-after", text: "arrived during recovery", rendered: nil, seq: 2))
        await flush()
        XCTAssertTrue(viewModel.transcript.contains { $0.text == "arrived during recovery" },
                      "the adopted runtime identity must accept events during watermark cleanup")

        gate.open()
        await recovery.value
        XCTAssertEqual(viewModel.phase, .ready)
    }

    func testReconnectRetainsOpenRequestDeliveredBeforeResumeReturns() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "stored-chat")
        scripted.approvalsBox.returnsRestoredApproval = false
        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-before", storedSessionID: "stored-chat"))
        await viewModel.start()

        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-after", storedSessionID: "stored-chat"))
        let gate = OneShotGate()
        scripted.resumeGate = gate
        let watermarkGate = OneShotGate()
        scripted.watermarkClearGate = watermarkGate
        let recovery = Task { await viewModel.reconnect() }
        for _ in 0..<200 where scripted.resumeParkedCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(scripted.resumeParkedCount, 1, "resume must be held before the replacement ID is known")

        scripted.push(.serverRequest(clarifyRequest(sessionID: "runtime-after")))
        await flush()
        XCTAssertNil(viewModel.serverPromptViewModel?.pending,
                     "the replacement request should wait until its runtime ID is adopted")

        gate.open()
        for _ in 0..<200 where scripted.clearedWatermarkSessionIDs.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertFalse(scripted.clearedWatermarkSessionIDs.isEmpty,
                       "the new runtime identity should be adopted before clearing watermarks")
        scripted.push(.requestCancelled(
            sessionID: "runtime-after", requestID: "srq-clarify1",
            method: "clarify", reason: "timeout"))
        scripted.push(.serverRequest(clarifyRequest(id: "srq-clarify2", sessionID: "runtime-after")))
        await flush()
        XCTAssertNil(viewModel.serverPromptViewModel?.pending,
                     "request and cancellation should remain ordered until the runtime switch settles")

        watermarkGate.open()
        await recovery.value
        XCTAssertEqual(viewModel.serverPromptViewModel?.pending?.id, "srq-clarify2")
        XCTAssertEqual(viewModel.serverPromptViewModel?.pending?.sessionID, "runtime-after")
    }

    func testSupersedingReconnectKeepsBufferedOpenRequest() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "stored-chat")
        scripted.approvalsBox.returnsRestoredApproval = false
        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-before", storedSessionID: "stored-chat"))
        await viewModel.start()

        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-after", storedSessionID: "stored-chat"))
        let firstResumeGate = OneShotGate()
        scripted.resumeGate = firstResumeGate
        let firstRecovery = Task { await viewModel.reconnect() }
        for _ in 0..<200 where scripted.resumeParkedCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(scripted.resumeParkedCount, 1)

        scripted.push(.serverRequest(clarifyRequest(sessionID: "runtime-after")))
        await flush()
        XCTAssertNil(viewModel.serverPromptViewModel?.pending)

        // A second recovery supersedes the parked resume. It must adopt the
        // already-consumed request buffer because the transport dedupes the
        // matching open_requests row by request ID.
        await viewModel.reconnect()
        XCTAssertEqual(viewModel.serverPromptViewModel?.pending?.id, "srq-clarify1")
        XCTAssertEqual(viewModel.serverPromptViewModel?.pending?.sessionID, "runtime-after")

        firstResumeGate.open()
        await firstRecovery.value
        XCTAssertEqual(viewModel.serverPromptViewModel?.pending?.id, "srq-clarify1")
    }

    func testUnrelatedSessionLifecycleTrafficDoesNotExhaustResumeBuffer() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "stored-chat")
        scripted.approvalsBox.returnsRestoredApproval = false
        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-before", storedSessionID: "stored-chat"))
        await viewModel.start()

        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-after", storedSessionID: "stored-chat"))
        let resumeGate = OneShotGate()
        scripted.resumeGate = resumeGate
        let recovery = Task { await viewModel.reconnect() }
        for _ in 0..<200 where scripted.resumeParkedCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(scripted.resumeParkedCount, 1)

        for index in 0..<24 {
            scripted.push(.requestCancelled(
                sessionID: "unrelated-session", requestID: "unrelated-\(index)",
                method: "clarify", reason: "fixture"))
        }
        scripted.push(.serverRequest(clarifyRequest(sessionID: "runtime-after")))
        await flush()
        resumeGate.open()
        await recovery.value

        XCTAssertEqual(viewModel.serverPromptViewModel?.pending?.id, "srq-clarify1")
        XCTAssertEqual(viewModel.serverPromptViewModel?.pending?.sessionID, "runtime-after")
        XCTAssertNotEqual(
            viewModel.integrityNotice,
            "A gateway prompt arrived during reconnect but could not be retained. Reconnect again to check for pending requests.")
    }

    func testResumeBufferOverflowDropsIncompleteLifecyclePrefix() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "stored-chat")
        scripted.approvalsBox.returnsRestoredApproval = false
        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-before", storedSessionID: "stored-chat"))
        await viewModel.start()

        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-after", storedSessionID: "stored-chat"))
        let resumeGate = OneShotGate()
        scripted.resumeGate = resumeGate
        let recovery = Task { await viewModel.reconnect() }
        for _ in 0..<200 where scripted.resumeParkedCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(scripted.resumeParkedCount, 1)

        for index in 0..<15 {
            scripted.push(.requestCancelled(
                sessionID: "runtime-after", requestID: "older-\(index)",
                method: "clarify", reason: "fixture"))
        }
        scripted.push(.serverRequest(clarifyRequest(id: "srq-overflow", sessionID: "runtime-after")))
        scripted.push(.requestCancelled(
            sessionID: "runtime-after", requestID: "srq-overflow",
            method: "clarify", reason: "cancelled after buffer cap"))
        await flush()

        resumeGate.open()
        await recovery.value
        XCTAssertNil(viewModel.serverPromptViewModel?.pending,
                     "overflow must not apply a request without its later cancellation")
        XCTAssertEqual(
            viewModel.integrityNotice,
            "A gateway prompt arrived during reconnect but could not be retained. Reconnect again to check for pending requests.")
    }

    func testRedeliveredServerRequestRefreshesItsRuntimeSessionID() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "stored-chat")
        scripted.approvalsBox.returnsRestoredApproval = false
        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-before", storedSessionID: "stored-chat"))
        await viewModel.start()

        scripted.push(.serverRequest(clarifyRequest(id: "srq-rebind1", sessionID: "runtime-before")))
        await flush()
        XCTAssertEqual(viewModel.serverPromptViewModel?.pending?.sessionID, "runtime-before")

        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-after", storedSessionID: "stored-chat"))
        await viewModel.reconnect()
        scripted.push(.serverRequest(clarifyRequest(id: "srq-rebind1", sessionID: "runtime-after")))
        await flush()

        XCTAssertEqual(viewModel.serverPromptViewModel?.pending?.id, "srq-rebind1")
        XCTAssertEqual(viewModel.serverPromptViewModel?.pending?.sessionID, "runtime-after",
                       "an existing prompt must answer against the adopted runtime session")
    }

    func testRestoredApprovalWithExistingRequestIDAdoptsReplacementRuntime() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "stored-chat")
        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-before", storedSessionID: "stored-chat"))
        await viewModel.start()
        for _ in 0..<200 where scripted.approvalsBox.pendingCalls.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        await flush()
        XCTAssertEqual(viewModel.approvalViewModel?.pending?.sessionID, "runtime-before")

        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-after", storedSessionID: "stored-chat"))
        await viewModel.reconnect()
        XCTAssertEqual(viewModel.approvalViewModel?.pending?.requestID, "req-restore-1")
        XCTAssertEqual(viewModel.approvalViewModel?.pending?.sessionID, "runtime-after",
                       "a restored duplicate must refresh the runtime ID used for its response")

        await viewModel.approvalViewModel?.deny()
        XCTAssertEqual(scripted.approvalsBox.respondedSessionIDs, ["runtime-after"])
    }

    func testReauthenticateResumesDurableSessionBeforeSending() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "stored-chat")
        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-before", storedSessionID: "stored-chat"))
        await viewModel.start()

        scripted.resumeResult = .success(ConversationSession(
            sessionID: "runtime-after-auth", storedSessionID: "stored-chat"))
        await viewModel.reauthenticate()

        XCTAssertEqual(scripted.resumedSessionIDs, ["stored-chat", "stored-chat"])
        XCTAssertEqual(scripted.resumedEventIDs, [nil, nil])
        XCTAssertEqual(Set(scripted.clearedWatermarkSessionIDs), Set(["runtime-before", "runtime-after-auth"]))
        XCTAssertEqual(scripted.reauthenticateCount, 1)
        XCTAssertEqual(viewModel.resolvedSessionID, "stored-chat")
        XCTAssertEqual(viewModel.phase, .ready)
        await viewModel.send("after re-auth")
        XCTAssertEqual(scripted.submittedSessionIDs, ["runtime-after-auth"])
        XCTAssertEqual(scripted.createCallCount, 0)
    }

    func testReplayDedupeVisibleInTranscript() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        await viewModel.send("hello")

        // Connection 1 streams a partial turn.
        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.messageDelta(sessionID: "s-1", text: "Hel", rendered: nil))
        scripted.push(.messageDelta(sessionID: "s-1", text: "lo", rendered: nil))
        await flush()

        // Simulate a mid-stream drop: status flips offline → view model goes
        // disconnected and finalizes the partial row.
        scripted.statusValue = .offline
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(viewModel.phase, .disconnected)
        XCTAssertFalse(viewModel.isStreaming)

        // Reconnect: replay re-injects the missed tail, never the already
        // rendered prefix ("Hel"/"lo" must not duplicate).
        scripted.statusValue = .online
        scripted.replayOutcomes = .success([.replayed(sessionID: "s-1", count: 1)])
        await viewModel.reconnect()

        scripted.push(.messageDelta(sessionID: "s-1", text: " world", rendered: nil))
        scripted.push(.messageComplete(sessionID: "s-1", text: "Hello world", status: nil, error: nil))
        await flush()

        XCTAssertEqual(viewModel.phase, .ready)
        let assistantRows = viewModel.transcript.filter { $0.kind == .assistant }
        XCTAssertEqual(assistantRows.count, 1, "replay must not duplicate the assistant row")
        XCTAssertEqual(assistantRows.first?.text, "Hello world")
        XCTAssertEqual(viewModel.replayNotice, "Reconnected · replayed 1 missed event")
    }

    // MARK: - P1-5 — recovery after an initial connect/open failure

    /// P1-5 regression: when the INITIAL connection fails, the reconnect must
    /// actually open a session and start subscriptions — never flip to `.ready`
    /// with a dead composer. Pre-fix, `reconnect()` only reconnected + replayed,
    /// leaving `openedSessionID` nil, so the enabled composer silently dropped
    /// every `send()`.
    func testReconnectAfterInitialConnectFailureRecoversToLiveSession() async throws {
        let (scripted, viewModel) = try await makeFixture() // sessionID nil → create
        scripted.connectError = .unreachable
        await viewModel.start()
        XCTAssertEqual(viewModel.phase, .failed("gateway unreachable"))

        // Gateway comes back; the user taps Reconnect.
        scripted.connectError = nil
        await viewModel.reconnect()

        XCTAssertEqual(viewModel.phase, .ready, "reconnect after initial failure must reach ready")
        XCTAssertEqual(scripted.connectCount, 2, "reconnect must re-drive connect")
        // The composer must be LIVE: send() must append a user row (pre-fix it
        // no-oped because no session was ever opened).
        await viewModel.send("hello")
        XCTAssertEqual(viewModel.transcript.count, 1)
        XCTAssertEqual(viewModel.transcript.first?.kind, .user)
        XCTAssertEqual(viewModel.transcript.first?.text, "hello")
        // Subscriptions must be live: a streamed turn must render.
        scripted.push(.messageStart(sessionID: "s-1"))
        await flush()
        XCTAssertEqual(viewModel.phase, .streaming, "event subscription must be live after recovery")
    }

    /// P1-5 regression: an initial OPEN failure (createSession rejected) must
    /// be retried by the reconnect — ready must not be reached with no session.
    func testReconnectAfterInitialOpenFailureReopensSession() async throws {
        let (scripted, viewModel) = try await makeFixture()
        scripted.createResult = .failure(.sessionNotFound("gone"))
        await viewModel.start()
        XCTAssertEqual(viewModel.phase, .failed("Session not found: gone. Start a new conversation."))

        scripted.createResult = .success(ConversationSession(sessionID: "s-1", profileName: "default"))
        await viewModel.reconnect()

        XCTAssertEqual(viewModel.phase, .ready, "reconnect after initial open failure must reach ready")
        await viewModel.send("retry")
        XCTAssertEqual(viewModel.transcript.count, 1)
        XCTAssertEqual(viewModel.transcript.first?.kind, .user)
        XCTAssertEqual(viewModel.transcript.first?.text, "retry")
    }

    /// Another client (the desktop app) holds the session: the open classifies
    /// as the ownership phase with plain-language copy, and "Wait and retry"
    /// (reconnect) re-runs the resume once the other client releases it.
    func testSessionOwnedElsewhereOnOpenOffersWaitAndRetry() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-9")
        scripted.resumeResult = .failure(.sessionOwnedElsewhere)

        await viewModel.start()

        XCTAssertEqual(viewModel.phase, .sessionOwnedElsewhere)
        let banner = ConversationBannerSelector.select(
            phase: viewModel.phase, integrityNotice: nil, replayNotice: nil,
            hydratedFromCache: false, historyLoadError: nil, errorMessage: nil)
        XCTAssertEqual(banner?.kind, .sessionOwnedElsewhere)
        XCTAssertEqual(banner?.text, ConversationBannerSelector.sessionOwnedElsewhereText)

        scripted.resumeResult = .success(ConversationSession(sessionID: "s-9", profileName: "default"))
        await viewModel.reconnect()

        XCTAssertEqual(viewModel.phase, .ready, "Wait and retry must re-run the open to ready")
        XCTAssertEqual(scripted.resumeCallCount, 2, "retry must re-issue session.resume")
    }

    // MARK: - 4401 re-auth UX (M11 — no silent retry)

    func test4401SurfacesAuthRequiredNoSilentRetry() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        XCTAssertEqual(scripted.connectCount, 1)

        // Gateway closes with 4401 → status flips to authenticationRequired.
        scripted.statusValue = .authenticationRequired
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(viewModel.phase, .authRequired)
        XCTAssertFalse(viewModel.isStreaming)
        // NO silent retry: connect was not automatically re-driven.
        XCTAssertEqual(scripted.connectCount, 1, "4401 must never silently reconnect")

        // Explicit re-authenticate drives a fresh connect + replay.
        scripted.statusValue = .online
        scripted.replayOutcomes = .success([.nothingToReplay])
        await viewModel.reauthenticate()

        XCTAssertEqual(scripted.reauthenticateCount, 1)
        XCTAssertEqual(viewModel.phase, .ready)
    }

    // MARK: - Epoch change / truncation refetch (authoritative history)

    func testReplayTruncationRefetchesHistory() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()

        scripted.replayOutcomes = .success([.truncated(sessionID: "s-1")])
        scripted.historyResult = .success(SessionHistory(sessionID: "s-1", count: 2, messages: [
            SessionMessage(role: .user, text: "authoritative q"),
            SessionMessage(role: .assistant, text: "authoritative a"),
        ]))

        await viewModel.reconnect()

        XCTAssertEqual(viewModel.transcript.count, 2)
        XCTAssertEqual(viewModel.transcript.first?.text, "authoritative q")
        XCTAssertEqual(viewModel.replayNotice, "Reconnected · history refreshed")
    }

    func testReplayEpochChangedRefetchesHistory() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()

        scripted.replayOutcomes = .success([.epochChanged(from: "epoch-1", to: "epoch-2")])
        scripted.historyResult = .success(SessionHistory(sessionID: "s-1", count: 1, messages: [
            SessionMessage(role: .assistant, text: "post-restart history"),
        ]))

        await viewModel.reconnect()

        XCTAssertEqual(viewModel.transcript.count, 1)
        XCTAssertEqual(viewModel.transcript.first?.text, "post-restart history")
        XCTAssertEqual(viewModel.replayNotice, "Reconnected · gateway restarted — history refreshed")
    }

    // MARK: - P2-3 reappear keeps live subscriptions

    /// RED (old): `teardown()` cancelled the event task, and `start()` returned
    /// early on re-appear (session already open) — so a temporary
    /// disappearance left the screen with NO live subscriptions; a pushed event
    /// was silently dropped. GREEN (fix): the event subscription is ONE-TIME
    /// (single-subscriber `AsyncStream` — cannot be re-created after
    /// cancellation) and survives teardown; re-appear restarts the status
    /// watcher. A pushed event still renders after teardown + re-appear.
    func testReappearAfterTeardownRestartsSubscriptions() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        XCTAssertEqual(viewModel.phase, .ready)

        // Render one event while subscriptions are live.
        scripted.push(.statusUpdate(sessionID: "s-1", kind: "info", text: "first"))
        await flush()
        XCTAssertTrue(viewModel.transcript.contains { $0.text == "first" })

        // Simulate onDisappear: cancels the restartable status watcher (the
        // one-time event subscription is intentionally retained).
        viewModel.teardown()

        // Simulate re-appear: `.task` calls start() again. The session is still
        // open; start() restarts the status watcher and the live event
        // subscription keeps flowing (P2-3).
        await viewModel.start()

        scripted.push(.statusUpdate(sessionID: "s-1", kind: "info", text: "second"))
        await flush()
        XCTAssertTrue(viewModel.transcript.contains { $0.text == "second" },
                      "P2-3: reappear after teardown must keep the event subscription live")
    }

    // MARK: - P2-8 bounded display window preserves authoritative history

    /// RED (old): `transcript` grew without bound as events streamed — after
    /// 240 status rows the array held all 240. GREEN (fix): the public
    /// transcript is a capped display window (default `maxDisplayRows = 200`)
    /// over the authoritative history, so a long session stays bounded in the
    /// UI while the full history remains persisted (cache) and rehydratable.
    /// Uses the DEFAULT window (no new API) so this test compiles + runs on the
    /// pre-fix VM too (runtime RED).
    func testTranscriptWindowIsCappedAndPreservesAuthoritativeHistory() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()

        // Stream 240 status rows — far beyond the default 200-row window.
        for i in 0..<240 {
            scripted.push(.statusUpdate(sessionID: "s-1", kind: "info", text: "row-\(i)"))
        }
        // Drain the buffered events (the event task consumes on the main actor;
        // a few 25ms flushes are enough for 240 cheap appends).
        for _ in 0..<8 {
            await flush()
            if viewModel.transcript.last?.text == "row-239" { break }
        }

        // Display window is capped at the default 200.
        XCTAssertEqual(viewModel.transcript.count, 200,
                       "P2-8: display window must be capped at maxDisplayRows (200)")
        // The NEWEST rows are the ones kept.
        XCTAssertEqual(viewModel.transcript.last?.text, "row-239",
                       "P2-8: newest rows retained at the window tail")

        // Authoritative history is preserved: persist the full transcript and
        // verify the cache holds ALL 240 rows, not just the 200-row window.
        scripted.push(.messageComplete(sessionID: "s-1", text: "done", status: "ok", error: nil))
        await flush()
        let cached = try await cache.loadHistory(sessionID: "s-1", for: GatewayID(rawValue: "workstation"))
        XCTAssertEqual(cached?.messages.count, 240,
                       "P2-8: authoritative history must survive the display cap (cache holds all rows)")
    }

    // MARK: - t_8401d3c3 — Last-Event-ID resume semantics

    /// Gap on the live stream (seq jumps 3 → 6): the missed events 4-5 are
    /// recovered via targeted `resumeEvents(since: cursor)` and the result is
    /// EXACT — every token rendered exactly once, in order, and the explicit
    /// integrity notice surfaces the recovery.
    func testLiveStreamGapRecoveredExactly() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        await viewModel.send("hello")

        // Stamped live prefix: seq 1-3 (start + "Hel" + "lo").
        scripted.push(.messageStart(sessionID: "s-1", seq: 1))
        scripted.push(.messageDelta(sessionID: "s-1", text: "Hel", rendered: nil, seq: 2))
        scripted.push(.messageDelta(sessionID: "s-1", text: "lo", rendered: nil, seq: 3))
        await flush()

        // The recovery tail the gateway ring will return: seq 4-5 + the
        // triggering live event 6 arrives with the gap.
        scripted.resumeEventsResult = .success([
            .messageDelta(sessionID: "s-1", text: " wo", rendered: nil, seq: 4),
            .messageDelta(sessionID: "s-1", text: "rl", rendered: nil, seq: 5),
        ])
        // Live frame jumps to seq 6 — events 4,5 were missed.
        scripted.push(.messageDelta(sessionID: "s-1", text: "d", rendered: nil, seq: 6))
        // Let the recovery task run to completion.
        for _ in 0..<50 where viewModel.integrityNotice == nil {
            await flush()
        }

        // Recovery requested from the CLIENT cursor (last applied = 3).
        XCTAssertEqual(scripted.resumeEventsRequests.count, 1)
        XCTAssertEqual(scripted.resumeEventsRequests.first?.lastEventID, 3,
                       "gap recovery must resume from the client's last applied event id")
        XCTAssertEqual(scripted.resumeEventsRequests.first?.sessionID, "s-1")

        // EXACT resumption: all six events applied, none duplicated.
        let assistant = viewModel.transcript.first { $0.kind == .assistant }
        XCTAssertEqual(assistant?.text, "Hello world",
                       "recovered tokens concatenate in order — zero lost, zero duplicated")
        XCTAssertNotNil(viewModel.integrityNotice, "recovery must be surfaced, never silent")
        XCTAssertTrue(viewModel.integrityNotice?.contains("recovered") ?? false)

        // The live tail continues contiguously after recovery.
        scripted.push(.messageComplete(sessionID: "s-1", text: "Hello world", status: nil, error: nil, seq: 7))
        await flush()
        let completed = viewModel.transcript.first { $0.kind == .assistant }
        XCTAssertEqual(completed?.text, "Hello world")
        XCTAssertEqual(viewModel.phase, .ready)
    }

    /// Duplicates after recovery (a re-delivered overlap) are dropped by the
    /// cursor gate — the RT1 replay-hold composition guarantee at the layer
    /// that renders.
    func testDuplicateEventsAfterRecoveryAreDropped() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        await viewModel.send("hello")

        scripted.push(.messageStart(sessionID: "s-1", seq: 1))
        scripted.push(.messageDelta(sessionID: "s-1", text: "a", rendered: nil, seq: 2))
        await flush()

        // The SAME event re-delivered (replay overlap / duplicate frame).
        scripted.push(.messageDelta(sessionID: "s-1", text: "a", rendered: nil, seq: 2))
        scripted.push(.messageComplete(sessionID: "s-1", text: "a", status: nil, error: nil, seq: 3))
        await flush()

        let assistant = viewModel.transcript.first { $0.kind == .assistant }
        XCTAssertEqual(assistant?.text, "a", "duplicate seq must not double-render")
        XCTAssertEqual(scripted.resumeEventsRequests.count, 0,
                       "duplicates are NOT gaps — no recovery request fires")
    }

    /// Unrecoverable gap (ring evicted): the explicit signal surfaces, the
    /// authoritative history is refetched, and the stale cursor is discarded
    /// — never silent loss.
    func testUnrecoverableGapSurfacesSignalAndRefetchesHistory() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        await viewModel.send("hello")

        scripted.push(.messageStart(sessionID: "s-1", seq: 1))
        scripted.push(.messageDelta(sessionID: "s-1", text: "par", rendered: nil, seq: 2))
        await flush()

        // The ring no longer retains the tail after 2.
        scripted.resumeEventsResult = .failure(.gapUnrecoverable(sessionID: "s-1", afterEventID: 2))
        // Authoritative history has the full turn.
        scripted.historyResult = .success(SessionHistory(sessionID: "s-1", count: 2, messages: [
            SessionMessage(role: .user, text: "hello", timestamp: nil, rowID: nil, displayKind: nil, reasoning: nil, toolName: nil, toolContext: nil),
            SessionMessage(role: .assistant, text: "partial recovered from history", timestamp: nil, rowID: nil, displayKind: nil, reasoning: nil, toolName: nil, toolContext: nil),
        ]))
        // Live frame jumps to seq 9 — gap.
        scripted.push(.messageDelta(sessionID: "s-1", text: "tail", rendered: nil, seq: 9))
        for _ in 0..<50 where viewModel.integrityNotice == nil {
            await flush()
        }

        XCTAssertNotNil(viewModel.integrityNotice)
        XCTAssertTrue(viewModel.integrityNotice?.contains("no longer retained") ?? false,
                      "the unrecoverable-gap signal must be explicit")
        // Transcript was replaced by the authoritative history (2 rows:
        // user + assistant) — no partial hole, no silent loss.
        let assistant = viewModel.transcript.first { $0.kind == .assistant }
        XCTAssertEqual(assistant?.text, "partial recovered from history",
                       "authoritative history replaces the gapped stream")
    }

    /// t_8401d3c3 review round 1 (apple-qa) — gateway PROCESS restart (epoch
    /// change) resets the gateway's per-session seq to 1 while the client may
    /// still hold a high-watermark cursor. The epoch-change history refetch
    /// must DROP the cursor, so the first post-restart stamped event (seq 1)
    /// is APPLIED and re-establishes continuity instead of being classified
    /// `.duplicate` and silently dropped.
    func testEpochChangeRefetchDropsStaleCursor() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        await viewModel.send("hello")

        // Establish a HIGH client cursor (seq 1-3) against the old epoch.
        scripted.push(.messageStart(sessionID: "s-1", seq: 1))
        scripted.push(.messageDelta(sessionID: "s-1", text: "old", rendered: nil, seq: 2))
        scripted.push(.messageComplete(sessionID: "s-1", text: "old", status: nil, error: nil, seq: 3))
        await flush()
        let before = viewModel.transcript.first { $0.kind == .assistant }
        XCTAssertEqual(before?.text, "old", "pre-restart cursor established at seq 3")

        // Gateway restarts: epoch change → authoritative history refetch
        // (history survives restarts; seq does not — it restarts at 1).
        scripted.replayOutcomes = .success([.epochChanged(from: "epoch-1", to: "epoch-2")])
        scripted.historyResult = .success(SessionHistory(sessionID: "s-1", count: 2, messages: [
            SessionMessage(role: .user, text: "hello", timestamp: nil, rowID: nil, displayKind: nil, reasoning: nil, toolName: nil, toolContext: nil),
            SessionMessage(role: .assistant, text: "old", timestamp: nil, rowID: nil, displayKind: nil, reasoning: nil, toolName: nil, toolContext: nil),
        ]))
        await viewModel.reconnect()
        XCTAssertEqual(viewModel.replayNotice, "Reconnected · gateway restarted — history refreshed")

        // Post-restart live turn: events arrive with seq 1, 2 — all ≤ the
        // stale cursor 3. They MUST render (cursor dropped with the refetch),
        // never drop silently as duplicates.
        scripted.push(.messageStart(sessionID: "s-1", seq: 1))
        scripted.push(.messageDelta(sessionID: "s-1", text: "post-restart ", rendered: nil, seq: 2))
        scripted.push(.messageDelta(sessionID: "s-1", text: "turn", rendered: nil, seq: 3))
        await flush()

        let replayedTailApplied = await waitUntil(timeout: .seconds(4)) {
            viewModel.transcript.last { $0.kind == .assistant }?.text == "post-restart turn"
        }
        XCTAssertTrue(replayedTailApplied,
                      "both low-sequence post-restart deltas should be consumed after the epoch refresh")

        let assistant = viewModel.transcript.last { $0.kind == .assistant }
        XCTAssertEqual(assistant?.text, "post-restart turn",
                       "post-restart low-seq events must APPLY (cursor dropped), not drop as duplicates")

        // The applied tail is contiguous from the fresh epoch: the next live
        // event (seq 4) renders without firing a spurious gap recovery.
        scripted.push(.messageComplete(sessionID: "s-1", text: "post-restart turn", status: nil, error: nil, seq: 4))
        await flush()
        let turnSettled = await waitUntil(timeout: .seconds(4)) {
            viewModel.phase == .ready
                && viewModel.transcript.last { $0.kind == .assistant }?.text == "post-restart turn"
                && viewModel.transcript.last { $0.kind == .assistant }?.isStreaming == false
        }
        XCTAssertTrue(turnSettled, "the contiguous terminal event should settle the post-restart turn")
        XCTAssertEqual(scripted.resumeEventsRequests.count, 0,
                       "fresh-epoch tail must be contiguous — no spurious gap recovery")
        let completed = viewModel.transcript.last { $0.kind == .assistant }
        XCTAssertEqual(completed?.text, "post-restart turn")
    }

    // MARK: - Confirmed connection state outranks frame freshness

    /// A recently received frame must not mask a subsequent disconnect.
    /// Keep the snapshot fresh throughout: waiting for its expiry would
    /// reproduce the bug rather than prove prompt disconnect detection.
    func testOfflineStatusWinsWhileTransportSnapshotIsFresh() async throws {
        let (scripted, viewModel) = try await makeFixture()
        scripted.livenessValue = ConnectionLivenessSnapshot(lastFrameReceivedAt: .now)
        await viewModel.start()
        XCTAssertEqual(viewModel.phase, .ready)

        scripted.statusValue = .offline
        let deadline = ContinuousClock.now + .seconds(1)
        while viewModel.phase != .disconnected && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(scripted.livenessValue?.tier(), .fresh)
        XCTAssertEqual(viewModel.phase, .disconnected,
                       "a confirmed disconnect must not wait for freshness to expire")
        XCTAssertEqual(scripted.connectCount, 1, "status observation must not reconnect silently")
    }

    func testAuthenticationFailureWinsWhileTransportSnapshotIsFresh() async throws {
        let (scripted, viewModel) = try await makeFixture()
        scripted.livenessValue = ConnectionLivenessSnapshot(lastFrameReceivedAt: .now)
        await viewModel.start()
        XCTAssertEqual(viewModel.phase, .ready)

        scripted.statusValue = .authenticationRequired
        let deadline = ContinuousClock.now + .seconds(1)
        while viewModel.phase != .authRequired && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(scripted.livenessValue?.tier(), .fresh)
        XCTAssertEqual(viewModel.phase, .authRequired)
        XCTAssertNotNil(viewModel.errorMessage)
        XCTAssertEqual(scripted.reauthenticateCount, 0, "re-authentication remains an explicit user action")
    }

    func testUnsupportedStatusWinsWhileTransportSnapshotIsFresh() async throws {
        let (scripted, viewModel) = try await makeFixture()
        scripted.livenessValue = ConnectionLivenessSnapshot(lastFrameReceivedAt: .now)
        await viewModel.start()
        XCTAssertEqual(viewModel.phase, .ready)

        scripted.statusValue = .unsupported
        let deadline = ContinuousClock.now + .seconds(1)
        while viewModel.phase != .disconnected && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(scripted.livenessValue?.tier(), .fresh)
        XCTAssertEqual(viewModel.phase, .disconnected)
    }

    /// Nil liveness (no transport signal — doubles/previews) keeps the
    /// previous always-poll behavior.
    func testNilLivenessKeepsAlwaysPollBehavior() async throws {
        let (scripted, viewModel) = try await makeFixture()
        scripted.livenessValue = nil
        await viewModel.start()
        XCTAssertEqual(viewModel.phase, .ready)

        scripted.statusValue = .offline
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(viewModel.phase, .disconnected,
                       "nil liveness must not gate status polls")
    }

    // MARK: - t_e77c614c generation-token fencing

    /// Superseded recovery's history refetch (epoch-change path) must not
    /// overwrite the transcript a NEWER reconnect already established.
    ///
    /// Race: reconnect #1 in flight, its replay hydration hits an
    /// epoch-changed outcome and refetches history; before that fetch lands,
    /// reconnect #2 (the user retapped) completes with a DIFFERENT (newer)
    /// authoritative history. The stale refetch landing last must be dropped
    /// — the transcript keeps the newest reconnect's state.
    func testSupersededReconnectRefetchDoesNotOverwriteNewerState() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()

        // start() intentionally launches eager history hydration asynchronously.
        // Settle it before arming the reconnect gate, otherwise the gate can
        // capture that initial fetch instead of reconnect #1's refetch.
        for _ in 0..<100 {
            if !viewModel.isHistoryHydrationInProgress { break }
            await flush()
        }
        XCTAssertFalse(viewModel.isHistoryHydrationInProgress)

        // Hold reconnect #1's history refetch in flight.
        let gate = OneShotGate()
        scripted.historyGate = gate
        scripted.replayOutcomes = .success([.epochChanged(from: "e1", to: "e2")])
        // Stale history the OLD refetch will eventually return.
        scripted.historyResult = .success(SessionHistory(sessionID: "s-1", count: 1, messages: [
            SessionMessage(role: .assistant, text: "STALE old refetch"),
        ]))
        async let staleReconnect: Void = viewModel.reconnect()

        // Deterministically wait until #1's history refetch has PARKED (the
        // stale result is captured, the fetch held) before starting the
        // newer operation which must supersede it.
        while scripted.historyParkedCount == 0 { await flush() }
        XCTAssertEqual(viewModel.phase, .reconnecting)

        // Reconnect #2 supersedes; it must complete fully and settle state
        // (its own epoch-change outcome refetches the NEW history ungated).
        scripted.replayOutcomes = .success([.epochChanged(from: "e2", to: "e3")])
        scripted.historyGate = nil // subsequent fetches pass straight through
        scripted.historyResult = .success(SessionHistory(sessionID: "s-1", count: 1, messages: [
            SessionMessage(role: .assistant, text: "NEW authoritative history"),
        ]))
        await viewModel.reconnect()
        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertEqual(viewModel.replayNotice, "Reconnected · gateway restarted — history refreshed")

        // Release the stale refetch AFTER the newer state settled.
        gate.open()
        _ = await staleReconnect

        let assistant = viewModel.transcript.last { $0.kind == .assistant }
        XCTAssertEqual(assistant?.text, "NEW authoritative history",
                       "stale (superseded) refetch must be dropped, not overwrite newer state")
        XCTAssertEqual(viewModel.phase, .ready,
                       "stale completion must not flip the phase either")
    }

    /// Superseded reconnect's replay notice must not overwrite the newer
    /// operation's notice (observable UI state, same fence).
    func testSupersededReconnectDoesNotOverwriteNewerNotice() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        let parkedBaseline = scripted.replayParkedCount

        // Reconnect #1 in flight, holding the replay RPC.
        let gate = OneShotGate()
        scripted.replayGate = gate
        scripted.replayOutcomes = .success([.replayed(sessionID: "s-1", count: 9)])
        async let staleReconnect: Void = viewModel.reconnect()

        // Deterministically wait until #1 has PARKED on the gate (its token
        // is captured and its RPC is held) before starting the newer op.
        while scripted.replayParkedCount == parkedBaseline { await flush() }

        // Reconnect #2 supersedes and settles a different notice.
        scripted.replayGate = nil
        scripted.replayOutcomes = .success([.replayed(sessionID: "s-1", count: 1)])
        await viewModel.reconnect()
        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertEqual(viewModel.replayNotice, "Reconnected · replayed 1 missed event")

        // Stale replay lands now — its notice must be dropped.
        gate.open()
        _ = await staleReconnect
        XCTAssertEqual(viewModel.replayNotice, "Reconnected · replayed 1 missed event",
                       "stale replay notice must not overwrite the newer operation's")
    }

    /// In-order (non-raced) reconnect behaves exactly as before: notice set,
    /// phase ready, transcript refetched on epoch change.
    func testInOrderReconnectUnchanged() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()

        scripted.replayOutcomes = .success([.epochChanged(from: "e1", to: "e2")])
        scripted.historyResult = .success(SessionHistory(sessionID: "s-1", count: 1, messages: [
            SessionMessage(role: .assistant, text: "in-order history"),
        ]))
        await viewModel.reconnect()

        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertEqual(viewModel.replayNotice, "Reconnected · gateway restarted — history refreshed")
        let assistant = viewModel.transcript.last { $0.kind == .assistant }
        XCTAssertEqual(assistant?.text, "in-order history")
    }

    // MARK: - DEV14 Issue 3 — routine recovery must not look like a failure

    /// The transport watermarks every session it has ever seen, so one
    /// reconnect returns one outcome per session. Pre-fix the banner read
    /// "Reconnected · nothing new, nothing new, ..." until truncated.
    func testManyNothingToReplayOutcomesShowNoNotice() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()

        scripted.replayOutcomes = .success(Array(repeating: .nothingToReplay, count: 40))
        await viewModel.reconnect()

        XCTAssertEqual(viewModel.phase, .ready)
        XCTAssertNil(viewModel.replayNotice, "routine recovery with nothing to replay shows no notice")
        XCTAssertNil(ConversationViewModel.replayNotice(
            Array(repeating: .nothingToReplay, count: 40), openSessionID: "s-1"))
    }

    func testReplayNoticeOnlyDescribesOpenSessionAndCollapsesDuplicates() async throws {
        let notice = ConversationViewModel.replayNotice([
            .nothingToReplay, .nothingToReplay,
            .replayed(sessionID: "other-1", count: 7),
            .failed(sessionID: "other-2", detail: "boom"),
            .truncated(sessionID: "other-3"),
            .replayed(sessionID: "s-1", count: 3),
            .nothingToReplay,
        ], openSessionID: "s-1")
        XCTAssertEqual(notice, "Reconnected · replayed 3 missed events")

        let dupes = ConversationViewModel.replayNotice([
            .epochChanged(from: "a", to: "b"), .epochChanged(from: "a", to: "b"),
        ], openSessionID: "s-1")
        XCTAssertEqual(dupes, "Reconnected · gateway restarted — history refreshed")

        XCTAssertNil(ConversationViewModel.replayNotice([
            .replayed(sessionID: "other-1", count: 7),
            .failed(sessionID: "other-2", detail: "boom"),
        ], openSessionID: "s-1"), "other sessions' outcomes are not this conversation's notice")
    }

    func testGenuineOpenSessionFailureAndGapRemainVisible() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()

        scripted.replayOutcomes = .success(
            Array(repeating: .nothingToReplay, count: 10)
                + [.failed(sessionID: "s-1", detail: "gap")])
        await viewModel.reconnect()
        XCTAssertEqual(viewModel.replayNotice, "Reconnected · replay failed: gap")

        scripted.replayOutcomes = .success([.truncated(sessionID: "s-1"), .nothingToReplay])
        await viewModel.reconnect()
        XCTAssertEqual(viewModel.replayNotice, "Reconnected · history refreshed")

        // A later routine recovery clears the sticky notice.
        scripted.replayOutcomes = .success([.nothingToReplay])
        await viewModel.reconnect()
        XCTAssertNil(viewModel.replayNotice)

        // RPC-level failure stays visible.
        scripted.replayOutcomes = .failure(.notConnected)
        await viewModel.reconnect()
        XCTAssertEqual(viewModel.replayNotice, "Replay unavailable after reconnect.")
    }

    /// Repeated background/foreground cycles resume the canonical durable chat
    /// without creating replacements, duplicating rows, or dropping transcript.
    func testRepeatedForegroundCyclesKeepOneSessionAndNoDuplicateRows() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        await viewModel.start()
        let submitted = await viewModel.send("hello")
        XCTAssertTrue(submitted, "the setup prompt must be accepted before streaming events are pushed")
        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.messageDelta(sessionID: "s-1", text: "Hi", rendered: nil))
        scripted.push(.messageComplete(sessionID: "s-1", text: "Hi", status: nil, error: nil))
        await flush()
        XCTAssertEqual(viewModel.transcript.count, 2,
                       "the submitted prompt and streamed reply must render before recovery; history=\(scripted.historyCallCount), submitted=\(scripted.submittedTexts)")
        let creates = scripted.createCallCount
        let resumes = scripted.resumeCallCount
        let rowsBefore = viewModel.transcript.count
        XCTAssertEqual(rowsBefore, 2, "the reconnect loop must start with the submitted and streamed rows")

        scripted.replayOutcomes = .success(Array(repeating: .nothingToReplay, count: 25))
        for cycle in 0..<4 {
            scripted.statusValue = .offline
            viewModel.forceDisconnectedForTesting()
            scripted.statusValue = .online
            await viewModel.appBecameActive()
            XCTAssertEqual(viewModel.phase, .ready)
            XCTAssertNil(viewModel.replayNotice)
            XCTAssertEqual(viewModel.transcript.count, rowsBefore,
                           "foreground cycle \(cycle) must preserve the existing transcript; history=\(scripted.historyCallCount), resumes=\(scripted.resumedSessionIDs)")
        }

        XCTAssertEqual(scripted.createCallCount, creates,
                       "foreground recovery must not create replacement chats")
        XCTAssertEqual(scripted.resumeCallCount, resumes + 4,
                       "each interrupted connection must refresh the runtime session id")
        XCTAssertEqual(viewModel.transcript.count, rowsBefore)
        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.messageDelta(sessionID: "s-1", text: "again", rendered: nil))
        scripted.push(.messageComplete(sessionID: "s-1", text: "again", status: nil, error: nil))
        await flush()
        XCTAssertEqual(viewModel.transcript.filter { $0.text == "again" }.count, 1,
                       "one live event must yield exactly one row (no duplicate subscriptions)")
        XCTAssertEqual(viewModel.transcript.count, rowsBefore + 1)
    }

    func testLateEmptyOpeningHistoryCannotEraseNewLiveRows() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        let sent = await viewModel.send("hello")
        XCTAssertTrue(sent)
        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.messageDelta(sessionID: "s-1", text: "Hi", rendered: nil))
        scripted.push(.messageComplete(sessionID: "s-1", text: "Hi", status: nil, error: nil))
        await flush()
        XCTAssertEqual(viewModel.transcript.count, 2)

        // The empty projection's request began at revision zero. Model its
        // task reaching the history seam only after both live rows were added.
        let outcome = await viewModel.refetchAuthoritativeHistory(
            sessionID: "s-1", originRevision: 0, originWasEmpty: true)

        XCTAssertEqual(outcome, .rejectedStale)
        XCTAssertEqual(viewModel.transcript.count, 2)
        XCTAssertEqual(viewModel.transcript.last?.text, "Hi")
    }

    // MARK: - F0 transcript.open signpost

    private func makeSignposts() -> (FleetSignposts, FleetSignpostRecorder) {
        let recorder = FleetSignpostRecorder()
        return (FleetSignposts(sink: recorder, stats: FleetPerformanceStats()), recorder)
    }

    /// Cached rows land first: the interval ends once, as `cached`; the later
    /// authoritative swap must not end it again.
    func testTranscriptOpenIntervalEndsOnceCached() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        let (signposts, recorder) = makeSignposts()
        viewModel.signposts = signposts
        try await cache.saveHistory(
            SessionHistory(sessionID: "s-1", count: 1, messages: [
                SessionMessage(role: .user, text: "cached", timestamp: 1, rowID: "r1"),
            ]), for: GatewayID(rawValue: "workstation"))
        scripted.historyResult = .success(SessionHistory(sessionID: "s-1", count: 1, messages: [
            SessionMessage(role: .user, text: "cached", timestamp: 1, rowID: "r1"),
        ]))

        await viewModel.start()
        await flush()
        await viewModel.start() // re-appear: must not begin a second interval

        XCTAssertEqual(recorder.beginCount(.transcriptOpen), 1)
        XCTAssertEqual(recorder.endEvents(.transcriptOpen).map(\.variant), [.cached])
        XCTAssertTrue(recorder.isBalanced(.transcriptOpen))
    }

    /// No cache: rows arrive from the live gateway history → `live`.
    func testTranscriptOpenIntervalEndsOnceLive() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        let (signposts, recorder) = makeSignposts()
        viewModel.signposts = signposts
        scripted.historyResult = .success(SessionHistory(sessionID: "s-1", count: 1, messages: [
            SessionMessage(role: .user, text: "wire", timestamp: 1, rowID: "r1"),
        ]))

        await viewModel.start()
        await flush()

        XCTAssertEqual(recorder.beginCount(.transcriptOpen), 1)
        XCTAssertEqual(recorder.endEvents(.transcriptOpen).map(\.variant), [.live])
        XCTAssertEqual(recorder.endEvents(.transcriptOpen).map(\.outcome), [.completed])
        XCTAssertTrue(recorder.isBalanced(.transcriptOpen))
    }

    /// A new chat has no rows to render: settles as `empty` once open.
    func testTranscriptOpenIntervalEndsEmptyForNewChat() async throws {
        let (_, viewModel) = try await makeFixture(sessionID: nil)
        let (signposts, recorder) = makeSignposts()
        viewModel.signposts = signposts

        await viewModel.start()
        await flush()

        XCTAssertEqual(recorder.endEvents(.transcriptOpen).map(\.variant), [.empty])
        XCTAssertTrue(recorder.isBalanced(.transcriptOpen))
    }

    /// A failed open ends the interval as `failed`, never leaking it.
    func testTranscriptOpenIntervalEndsFailedWhenConnectFails() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        let (signposts, recorder) = makeSignposts()
        viewModel.signposts = signposts
        scripted.connectError = .unreachable

        await viewModel.start()

        XCTAssertEqual(recorder.endEvents(.transcriptOpen).map(\.outcome), [.failed])
        XCTAssertTrue(recorder.isBalanced(.transcriptOpen))
    }

    // MARK: - Speed batch: stream.first-token signpost

    /// Submit to first streamed text: one interval per turn, ended by the
    /// first delta (later deltas and the completion never end it again).
    func testFirstTokenIntervalEndsAtTheFirstDelta() async throws {
        let (scripted, viewModel) = try await makeFixture()
        let (signposts, recorder) = makeSignposts()
        viewModel.signposts = signposts
        await viewModel.start()

        await viewModel.send("hello")
        XCTAssertEqual(recorder.beginCount(.firstToken), 1)
        XCTAssertTrue(recorder.endEvents(.firstToken).isEmpty, "still waiting for the reply")

        scripted.push(.messageStart(sessionID: "s-1"))
        scripted.push(.messageDelta(sessionID: "s-1", text: "Hel", rendered: nil))
        scripted.push(.messageDelta(sessionID: "s-1", text: "lo", rendered: nil))
        scripted.push(.messageComplete(sessionID: "s-1", text: "Hello", status: nil, error: nil))
        await flush()

        XCTAssertEqual(recorder.endEvents(.firstToken).map(\.outcome), [.completed])
        XCTAssertEqual(recorder.endEvents(.firstToken).map(\.variant), [.live])
        XCTAssertTrue(recorder.isBalanced(.firstToken))
    }

    /// The streamed transcript stays correct with the cached projection: each
    /// delta shows up, and the completion replaces the text.
    func testCachedTranscriptFollowsEveryStreamedDelta() async throws {
        let (scripted, viewModel) = try await makeFixture()
        await viewModel.start()
        await viewModel.send("hello")
        scripted.push(.messageStart(sessionID: "s-1"))
        await flush()
        var seen: [String] = []
        for piece in ["One", " two", " three"] {
            scripted.push(.messageDelta(sessionID: "s-1", text: piece, rendered: nil))
            await flush()
            seen.append(viewModel.transcript.last?.text ?? "")
        }
        XCTAssertEqual(seen, ["One", "One two", "One two three"])
        scripted.push(.messageComplete(sessionID: "s-1", text: "Final", status: nil, error: nil))
        await flush()
        XCTAssertEqual(viewModel.transcript.last?.text, "Final")
        XCTAssertEqual(viewModel.transcript.map(\.kind), [.user, .assistant])
    }

    // MARK: - H1 history hydration UX (t_01c9d411)

    /// H1: opening an existing session with an EMPTY cache must show the
    /// loading placeholder (never a bare new-chat slate) and fetch the
    /// authoritative history IMMEDIATELY after resume — the resume
    /// projection suppressing its messages is not an "empty session".
    func testEmptyCacheShowsPlaceholderThenAuthoritativeHistory() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        // Empty cache (nothing seeded) AND empty resume projection (the
        // gateway default) — history must come from session.history.
        scripted.historyResult = .success(SessionHistory(sessionID: "s-1", count: 2, messages: [
            SessionMessage(role: .user, text: "wire question", timestamp: 1, rowID: "r1"),
            SessionMessage(role: .assistant, text: "wire answer", timestamp: 2, rowID: "r2"),
        ]))

        await viewModel.start()
        await flush() // let the eager post-resume history fetch land

        XCTAssertTrue(viewModel.isHistoryHydrationInProgress == false,
                      "authoritative history landed — hydration must be settled")
        XCTAssertFalse(viewModel.showsHistoryLoadingPlaceholder)
        XCTAssertEqual(scripted.historyCallCount, 1,
                       "suppressed resume projection must trigger exactly one eager session.history fetch")
        XCTAssertEqual(viewModel.transcript.count, 2)
        XCTAssertEqual(viewModel.transcript.first?.text, "wire question")
        XCTAssertEqual(viewModel.transcript.last?.kind, .assistant)
    }

    /// H1: the placeholder phase must be OBSERVABLE while hydration is still
    /// in flight — arm the one-shot history gate so the eager fetch parks,
    /// then assert the loading state shows before it completes.
    func testPlaceholderVisibleWhileHistoryInFlight() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        let gate = OneShotGate()
        scripted.historyGate = gate
        scripted.historyResult = .success(SessionHistory(sessionID: "s-1", count: 1, messages: [
            SessionMessage(role: .assistant, text: "late history", rowID: "r1"),
        ]))

        await viewModel.start()
        await flush()

        XCTAssertTrue(scripted.historyParkedCount > 0, "the eager history fetch must be in flight")
        XCTAssertTrue(viewModel.showsHistoryLoadingPlaceholder,
                      "empty transcript + hydration in flight ⇒ placeholder, not a blank slate")
        XCTAssertTrue(viewModel.isHistoryHydrationInProgress)

        gate.open()
        await flush()
        XCTAssertFalse(viewModel.showsHistoryLoadingPlaceholder)
        XCTAssertEqual(viewModel.transcript.last?.text, "late history")
    }

    /// H1: a POPULATED cache renders immediately and the later authoritative
    /// swap PRESERVES row identities (no flash/jump when history replaces
    /// the cached rows). The one-shot history gate holds the eager fetch so
    /// both phases are observed deterministically.
    func testPopulatedCacheRendersImmediatelyAndSwapPreservesIDs() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        try await cache.saveHistory(
            SessionHistory(sessionID: "s-1", count: 2, messages: [
                SessionMessage(role: .user, text: "cached question", timestamp: 1, rowID: "r1"),
                SessionMessage(role: .assistant, text: "cached answer", timestamp: 2, rowID: "r2"),
            ]),
            for: GatewayID(rawValue: "workstation")
        )
        // The authoritative history carries the SAME durable rows.
        scripted.historyResult = .success(SessionHistory(sessionID: "s-1", count: 2, messages: [
            SessionMessage(role: .user, text: "cached question", timestamp: 1, rowID: "r1"),
            SessionMessage(role: .assistant, text: "cached answer", timestamp: 2, rowID: "r2"),
        ]))
        let gate = OneShotGate()
        scripted.historyGate = gate

        await viewModel.start()
        await flush()

        // Cache rows rendered immediately; no placeholder once they land.
        XCTAssertEqual(viewModel.transcript.map(\.text), ["cached question", "cached answer"])
        XCTAssertTrue(viewModel.hydratedFromCache)
        XCTAssertFalse(viewModel.showsHistoryLoadingPlaceholder)

        // Release the (parked) eager authoritative fetch — the swap must
        // preserve row ids so SwiftUI updates bubbles in place.
        gate.open()
        await flush()
        XCTAssertFalse(viewModel.hydratedFromCache)
        XCTAssertEqual(viewModel.transcript.map(\.text), ["cached question", "cached answer"])
        XCTAssertEqual(viewModel.transcript.map(\.id), ["row-1", "row-2"],
                       "cache→authoritative swap must preserve row ids (no flash)")
        XCTAssertEqual(scripted.historyCallCount, 1)
    }

    /// H1: a FAILED authoritative fetch must NEVER wipe cached rows — the
    /// cache stays rendered and an honest error surfaces.
    func testFailedAuthoritativeFetchKeepsCacheAndSurfacesError() async throws {
        let (scripted, viewModel) = try await makeFixture(sessionID: "s-1")
        try await cache.saveHistory(
            SessionHistory(sessionID: "s-1", count: 2, messages: [
                SessionMessage(role: .user, text: "cached question", timestamp: 1, rowID: "r1"),
                SessionMessage(role: .assistant, text: "cached answer", timestamp: 2, rowID: "r2"),
            ]),
            for: GatewayID(rawValue: "workstation")
        )
        scripted.historyResult = .failure(.rpcFailed("gateway hiccup"))

        await viewModel.start()
        await flush()

        XCTAssertTrue(viewModel.hydratedFromCache, "cache must remain the rendered source")
        XCTAssertEqual(viewModel.transcript.map(\.text), ["cached question", "cached answer"],
                       "a failed refetch must never wipe cached rows")
        XCTAssertNotNil(viewModel.historyLoadError, "an honest error must surface")
        XCTAssertTrue(viewModel.historyLoadError?.contains("gateway hiccup") == true)
    }

    /// H1: an authoritatively EMPTY session (empty cache + empty fetch
    /// result) settles hydration — placeholder clears, honest blank state.
    func testAuthoritativelyEmptySessionClearsPlaceholder() async throws {
        let (_, viewModel) = try await makeFixture(sessionID: "s-1")
        // Empty cache + empty history result: session.history confirming
        // zero messages is authoritative (unlike the suppressed projection).

        await viewModel.start()
        await flush()

        XCTAssertFalse(viewModel.showsHistoryLoadingPlaceholder,
                       "authoritative empty ⇒ no perpetual spinner")
        XCTAssertFalse(viewModel.isHistoryHydrationInProgress)
        XCTAssertTrue(viewModel.transcript.isEmpty)
    }

    /// H1: `mergePreservingIDs` — durable row_id matches keep their rendered
    /// ids; unmatched authoritative messages get fresh ids.
    func testMergePreservingIDsDurableAndContentPaths() {
        let existing = [
            ConversationRow(id: "row-1", kind: .user, text: "hello", rowID: "r1"),
            ConversationRow(id: "row-2", kind: .assistant, text: "hi", rowID: "r2"),
        ]
        let authoritative = [
            SessionMessage(role: .user, text: "hello", timestamp: 1, rowID: "r1"),
            SessionMessage(role: .assistant, text: "hi", timestamp: 2, rowID: "r2"),
            SessionMessage(role: .user, text: "second turn", timestamp: 3, rowID: "r3"),
        ]
        var counter = 0
        let merged = FleetUI.ConversationViewModel.mergePreservingIDs(
            existing: existing, authoritative: authoritative,
            nextRowID: { counter += 1; return "fresh-\(counter)" }
        )
        XCTAssertEqual(merged.map(\.id), ["row-1", "row-2", "fresh-1"])
        XCTAssertEqual(merged.map(\.rowID), ["r1", "r2", "r3"])

        // Content-match fallback (no durable ids, identical content+position).
        let existingNoIDs = [
            ConversationRow(id: "row-A", kind: .user, text: "q"),
            ConversationRow(id: "row-B", kind: .assistant, text: "a"),
        ]
        let authoritativeNoIDs = [
            SessionMessage(role: .user, text: "q"),
            SessionMessage(role: .assistant, text: "a"),
        ]
        counter = 0
        let mergedContent = FleetUI.ConversationViewModel.mergePreservingIDs(
            existing: existingNoIDs, authoritative: authoritativeNoIDs,
            nextRowID: { counter += 1; return "fresh-\(counter)" }
        )
        XCTAssertEqual(mergedContent.map(\.id), ["row-A", "row-B"])
    }
}

/// GitHub #107 (DEV19 L7): the presence decision behind the thinking
/// placeholder, the working line and the streaming caret. Pure: no model.
final class ConversationPresenceStateTests: XCTestCase {

    func testIdleWhenNoTurnIsInFlight() {
        XCTAssertEqual(ConversationPresence.state(
            isTurnActive: false, hasAssistantTextThisTurn: false, hasToolActivity: false), .idle)
        XCTAssertEqual(ConversationPresence.state(
            isTurnActive: false, hasAssistantTextThisTurn: true, hasToolActivity: true), .idle)
    }

    func testThinkingBeforeAnyTextOrToolActivity() {
        XCTAssertEqual(ConversationPresence.state(
            isTurnActive: true, hasAssistantTextThisTurn: false, hasToolActivity: false), .thinking)
    }

    func testWorkingWhenToolActivityStartedBeforeText() {
        XCTAssertEqual(ConversationPresence.state(
            isTurnActive: true, hasAssistantTextThisTurn: false, hasToolActivity: true), .working)
    }

    func testStreamingOnceAssistantTextArrives() {
        XCTAssertEqual(ConversationPresence.state(
            isTurnActive: true, hasAssistantTextThisTurn: true, hasToolActivity: false), .streaming)
        // Text wins over tool activity: the row is streaming, not working.
        XCTAssertEqual(ConversationPresence.state(
            isTurnActive: true, hasAssistantTextThisTurn: true, hasToolActivity: true), .streaming)
    }

    func testElapsedClockAppearsAtThreeSeconds() {
        XCTAssertFalse(ConversationPresence.showsElapsed(0))
        XCTAssertFalse(ConversationPresence.showsElapsed(2))
        XCTAssertTrue(ConversationPresence.showsElapsed(3))
        XCTAssertTrue(ConversationPresence.showsElapsed(42))
    }
}
