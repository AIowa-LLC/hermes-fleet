import SwiftUI
import AVFoundation
import PhotosUI
import UniformTypeIdentifiers
import FleetCore
import FleetPersistence
import UIKit

/// B87 follow-up ("Cannot open chat"): what `ConversationView.body` should
/// render for a given (VM presence, fleet hydration, gateway registration)
/// snapshot. Before this, `viewModel == nil` always meant `.unavailable` —
/// including while the fleet was still hydrating on cold launch, or (with a
/// persisted navigation path) for a route whose gateway hadn't answered
/// yet. Pure and testable so the loading/unavailable split doesn't depend on
/// a live `AppEnvironment`.
public enum ConversationOpenState: Equatable, Sendable {
    /// A `ConversationViewModel` exists — render the canvas.
    case ready
    /// No VM yet, but there is something to wait on (the fleet is still
    /// hydrating, or this route's gateway has not answered yet) — show a
    /// loading placeholder and retry, never the dead-end unavailable state.
    case loading
    /// Hydration has settled and this route has nothing left to wait on
    /// (its gateway was removed, or the gateway has no conversation seam
    /// wired) — nothing to retry; show the honest unavailable state.
    case unavailable
}

/// Pure decision the view's `.task(id:)` and `body` both read from.
public enum ConversationOpenPolicy {
    /// - Parameters:
    ///   - hasViewModel: `ConversationView.viewModel != nil`.
    ///   - hydrationPhase: `AppEnvironment.hydrationPhase` at render time.
    ///   - attemptedOpen: whether VM creation has been attempted against
    ///     the CURRENT (hydration, gateway-registration) snapshot. Reset on
    ///     every `openTrigger` change so a gateway appearing re-arms loading.
    public static func resolve(
        hasViewModel: Bool,
        hydrationPhase: AppEnvironment.HydrationPhase,
        attemptedOpen: Bool
    ) -> ConversationOpenState {
        if hasViewModel { return .ready }
        // Fleet-wide restore hasn't settled yet (cold launch, or a restored
        // navigation path racing the durable gateway read) — the registry is
        // not authoritative yet, so a missing gateway right now proves
        // nothing. Keep waiting.
        if hydrationPhase == .loading { return .loading }
        // Settled, but this snapshot has not been tried yet (first frame
        // before `.task` runs, or a trigger change mid-flight): show loading,
        // never a flash of the dead-end state.
        if !attemptedOpen { return .loading }
        // Settled AND tried against this exact snapshot with no VM: the
        // gateway is gone or has no conversation seam — terminal until the
        // snapshot changes (which re-arms `attemptedOpen`). Never an endless
        // spinner.
        return .unavailable
    }
}

/// Conversation canvas (U3) — the full streaming/replay/reconnect screen.
///
/// Drives a `ConversationViewModel` (observable) built by the composition root
/// over the FleetCore `ConversationSessionProviding` seam. Renders:
/// - the transcript (user/assistant/tool/status/system/error rows),
/// - a composer (send; Stop while a turn is streaming → interrupt),
/// - reconnect / replay-hydration banner (M6),
/// - 4401 re-auth UX (M11 — explicit re-authenticate, never a silent retry),
/// - cold-start persisted history indicator (M10).
///
/// FleetUI depends only on FleetCore seams; the transport module is wired by
/// the app composition root (M0 hard guard).
public struct ConversationView: View {
    @Environment(\.fleetTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openFleetDrawer) private var openDrawer
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    /// GitHub #107: bumps once per turn when the first assistant text lands;
    /// drives the single `.selection` haptic for that turn.
    @State private var firstTokenCounter = 0
    @State private var showingTimeline = false
    @State private var followingLatest = true
    /// Dogfood top-space fix: bumped by the toolbar/menu "Latest" action;
    /// the transcript scrolls to the live bottom on change (the toolbar
    /// cannot reach the ScrollViewReader proxy directly).
    @State private var scrollPulse = 0
    /// B87 round 2 (ported from `RoomChatView`'s FOS-8 follow pattern,
    /// simplified — no lazy-history frame convergence loop; this transcript
    /// scrolls a single known row via `ScrollViewProxy` directly).
    /// True once the transcript's own scroll geometry reports the live
    /// bottom is on-screen (tolerance-based). This only CONFIRMS arrival —
    /// it never itself unfollows; see `isUserInteractingWithScroll` below.
    @State private var isAtBottomLatest = true
    /// True only while a REAL finger drag is in progress
    /// (`onScrollPhaseChange` reports `.interacting`). Combined with
    /// `isAtBottomLatest`, this is the ONLY thing allowed to flip
    /// `followingLatest` to false — a brand-new row, a growing streamed
    /// reply/reasoning block, or this view's own `scrollToLive` calls must
    /// never unfollow the user.
    @State private var isUserInteractingWithScroll = false
    /// Set for the duration of every scroll this view issues itself
    /// (`scrollToLive`) so the geometry/phase observers below never mistake
    /// a programmatic scroll for the user's own drag.
    @State private var isProgrammaticFollow = false
    private let environment: AppEnvironment
    private let route: Route
    private let sessionID: String?
    /// #228: the `/new <title>` name when this is a command-pushed new chat.
    private let newChatTitle: String?

    /// D03 (design acceptance finding): a conversation opened through the
    /// canonical Bot Chat path must be TITLED exactly "Bot Chat" — the title
    /// is identity, not decoration. The profile context stays available in
    /// the row/detail trail; the raw slug title is kept only for non-
    /// canonical sessions.
    private var screenTitle: String {
        guard let sessionID else { return route.profileSlug.rawValue }
        return environment.isCanonicalBotChat(route: route, sessionID: sessionID)
            ? environment.bot(for: route).map { BotRosterPresentation.displayTitle(for: $0) } ?? route.profileSlug.rawValue
            : route.profileSlug.rawValue
    }

    @State private var viewModel: ConversationViewModel?
    @State private var composerText = ""
    /// P0.4a: true once the persisted draft for this conversation has been
    /// applied (or found absent), so it is restored at most once per mount.
    @State private var draftRestored = false
    /// Bumped by "Reopen session" so `.task(id:)` builds and starts a fresh
    /// view model even though the trigger inputs did not change.
    @State private var reopenGeneration = 0
    /// V4 motion: bumped on every composer submit so `.sensoryFeedback`
    /// fires the send haptic (trigger-based; not on initial appearance).
    @State private var sendPulse = 0
    /// R9-T2: model picker sheet presentation.
    @State private var showingModelPicker = false

    /// Dogfood r8: thinking-level overlay presentation.
    @State private var showingReasoningSlider = false
    /// R9-T3: context breakdown sheet presentation.
    @State private var showingContextBreakdown = false
    @State private var showingFolderPath = false
    // r9 toolbelt sheet state.
    @State private var showingWorkingFolder = false
    @State private var showingDossier = false
    /// R9-T4: fork navigation — the new session id to route to.
    @State private var forkTargetSessionID: String?
    /// Slash parity: pending command-driven navigation (new chat / model
    /// picker / sessions list) and composer prefill adoption, each fired once.
    @State private var pendingNewChat: PendingNewChat?
    /// R10-T1: composer attachment pickers.
    @State private var selectedPhoto: PhotosPickerItem?
    @State private var showingPhotoPicker = false
    @State private var showingFileImporter = false
    /// Capture flows from the Add dialog: camera, document scan, voice note.
    @State private var showingCamera = false
    @State private var cameraDenied = false
    @State private var showingScanner = false
    @State private var showingVoiceNote = false
    @State private var showingAddActions = false
    @State private var pendingAddPresentation: PendingAddPresentation?
    /// UI-test breadcrumbs for the Add dialog's picker hand-off (simulator
    /// debug builds with `HERMES_FLEET_ADD_TRACE=1` only).
    @State private var addTrace: [String] = []
    @State private var isResolvingPickedAttachment = false
    /// R10-T5: the pending attachment whose preview sheet is presented.
    @State private var previewingAttachment: ConversationViewModel.PendingAttachment?
    @FocusState private var composerFocused: Bool
    /// Dogfood r6 (G1): the focus signal driving the pill→card morph. (The
    /// composer's adaptive glass + shadow no longer read the color scheme
    /// directly — the shadow is a theme token, `theme.shadow`.)

    /// R10-T4: voice transcript review confirmation (sheet). Presented when a
    /// transcript lands for review (submit-on-silence OFF).
    @State private var showingTranscriptReview = false

    // P0-B (RC-84): Find in Conversation — view-local search over the
    // loaded transcript. Purely additive: never mutates conversation state.
    @State private var findActive = false
    @State private var findQuery = ""
    @State private var findMatches: [ConversationFindPolicy.Match] = []
    @State private var findIndex = 0
    /// Bumped to ask the transcript's ScrollViewReader to scroll to the
    /// active match (the find bar cannot reach the proxy directly — same
    /// pulse pattern as `scrollPulse`).
    @State private var findScrollPulse = 0
    @State private var findTargetRowID: String?
    @FocusState private var findFieldFocused: Bool

    public init(environment: AppEnvironment, route: Route, sessionID: String?, newChatTitle: String? = nil) {
        self.environment = environment
        self.route = route
        self.sessionID = sessionID
        self.newChatTitle = newChatTitle
    }

    /// B87 follow-up: whether this route's gateway is registered right now.
    /// Read fresh on every access (never cached) — it is the live signal
    /// both the render decision and the retry trigger key off of.
    private var isGatewayPresent: Bool {
        environment.gateway(for: route.gatewayID) != nil
    }

    /// The retry key for `.task(id:)`: VM creation is re-attempted whenever
    /// the fleet's hydration settles or this route's gateway registration
    /// changes, instead of freezing forever on whatever was true at the
    /// instant this screen first mounted.
    /// The `openTrigger` snapshot VM creation was last attempted against
    /// (nil = never). `openState` is `.unavailable` only once the CURRENT
    /// snapshot has been tried and produced no VM.
    @State private var attemptedOpenTrigger: OpenTrigger?
    /// The view model whose `.task(id:)` run is inside `viewModel.start()` and
    /// its post-open bookkeeping (see the guard there). Keyed per view model so
    /// a "Reopen session" never waits behind a parked open of the old one.
    @State private var startInFlightViewModel: ObjectIdentifier?

    private struct OpenTrigger: Equatable {
        let hydrationPhase: AppEnvironment.HydrationPhase
        let gatewayPresent: Bool
        var reopenGeneration = 0
    }

    private enum PendingAddPresentation {
        case photo
        case file
        case camera
        case scan
        case voiceNote
    }

    /// #228: a `/new` push — always a fresh conversation (no session id).
    private struct PendingNewChat {
        let title: String?
    }

    private var openTrigger: OpenTrigger {
        OpenTrigger(
            hydrationPhase: environment.hydrationPhase,
            gatewayPresent: isGatewayPresent,
            reopenGeneration: reopenGeneration)
    }

    private var openState: ConversationOpenState {
        ConversationOpenPolicy.resolve(
            hasViewModel: viewModel != nil,
            hydrationPhase: environment.hydrationPhase,
            attemptedOpen: attemptedOpenTrigger == openTrigger)
    }

    public var body: some View {
        Group {
            if let viewModel {
                canvas(viewModel)
            } else if openState == .loading {
                loadingPlaceholder
            } else {
                unavailable
            }
        }
        .navigationTitle(screenTitle)
        // Compaction round 2: the conversation owns ALL of its chrome in one
        // 44pt row — the system navigation bar is hidden here (back, drawer,
        // status, timeline and latest all live in the compact header row /
        /// the floating latest chevron / the ⋯ menu).
        .navigationBarTitleDisplayMode(.inline)
        // B87 follow-up: the compact in-canvas header (with its own back
        // control) exists only once a VM is live. Loading and unavailable
        // render before that header exists, so the system navigation bar —
        // and its back button — must stay visible, or the screen is a dead
        // end with no way out.
        .toolbar(viewModel == nil ? .visible : .hidden, for: .navigationBar)
        .task(id: openTrigger) {
            if viewModel == nil {
                viewModel = environment.makeConversationViewModel(
                    route: route, sessionID: sessionID, newChatTitle: newChatTitle)
                attemptedOpenTrigger = openTrigger
                restoreDraftIfNeeded()
            }
            // Nothing to (re)start yet — the next retrigger of `openTrigger`
            // (hydration settling, or the gateway appearing/disappearing)
            // tries again. `start()` below is idempotent for an
            // already-live VM (P2-3), so a retrigger after success is safe.
            guard let viewModel else { return }
            // `.task(id:)` cancellation is cooperative and `start()` has no
            // re-entrancy guard until `openedSessionID` lands, so a trigger
            // change while the first open is still awaiting would run a
            // SECOND concurrent open (for a new chat: two createSession
            // calls). The in-flight run finishes the open and its
            // post-open bookkeeping; a later run (re-appear) still restarts
            // the status watcher as before.
            let startKey = ObjectIdentifier(viewModel)
            guard startInFlightViewModel != startKey else { return }
            startInFlightViewModel = startKey
            defer { if startInFlightViewModel == startKey { startInFlightViewModel = nil } }
            // Foreground auto-heal: a mounted conversation reconnects itself
            // when the app returns (no manual banner tap).
            viewModel.startForegroundHealing()
            await viewModel.start()
            // A brand-new chat only learns its durable session id here (also
            // restored on resolution below, so this is idempotent).
            restoreDraftIfNeeded()
            // FOS-4 (SPEC §7 Continue / §17): record the open ONLY after the
            // destination resolved — the view model's resolved id is the
            // exact session (resumed or created), never a title guess.
            if let resolved = viewModel.resolvedSessionID {
                // Dogfood r4 (decision 1): opening marks read. Use the
                // LISTED session's lastActive when this entry came from a
                // list read; a brand-new session has nothing unread yet.
                if let listed = environment.sessionsByRoute[route]?.first(where: { $0.id == resolved }) {
                    environment.markConversationRead(route: route, sessionID: resolved, lastActive: listed.lastActive)
                }
                let gatewayLabel = environment.gateway(for: route.gatewayID)?.displayName
                    ?? route.gatewayID.rawValue
                environment.recordConversationOpen(
                    route: route,
                    sessionID: resolved,
                    canonical: environment.isCanonicalBotChat(route: route, sessionID: resolved),
                    title: screenTitle,
                    subtitle: "\(route.profileSlug.rawValue) · \(gatewayLabel)")
            }
            #if DEBUG && targetEnvironment(simulator)
            // R10-T1 demo hook (simulator only): `HERMES_FLEET_ATTACHMENT_PICK=1`
            // stages a fixture markdown file through the seam once the session
            // is open — the deterministic UI-test stand-in for the system
            // photo/document pickers (which cannot be driven deterministically
            // on the simulator).
            if ProcessInfo.processInfo.environment["HERMES_FLEET_ATTACHMENT_PICK"] == "1",
               viewModel.pendingAttachments.isEmpty {
                let fixture = Data("# fixture notes\nR10-T1 scripted attachment.\n".utf8)
                await viewModel.stageAttachment(
                    name: "notes.md",
                    mime: "text/markdown",
                    byteCount: fixture.count,
                    loadBytes: { fixture })
            }
            #endif
        }
        // Draft restore is keyed on the durable session id and never waits on
        // the open: it runs the moment the id resolves, not after start().
        .onChange(of: viewModel?.resolvedSessionID) { _, id in
            restoreDraftIfNeeded()
            // Notifications for this session are suppressed while it is on screen.
            environment.inboxNotifications.setViewedSession(id)
        }
        .onAppear {
            environment.inboxNotifications.setViewedSession(viewModel?.resolvedSessionID)
        }
        .onDisappear {
            pendingAddPresentation = nil
            showingAddActions = false
            viewModel?.teardown()
            environment.conversationDrafts.flush()
            environment.inboxNotifications.setViewedSession(nil)
        }
        // P0.4a: App Lock / backgrounding can tear the view down before the
        // debounce fires — write pending draft text out first.
        .onChange(of: scenePhase) { _, phase in
            // Active also retries a protected-file write deferred while locked.
            environment.conversationDrafts.flush()
            // Only backgrounding cancels the Add hand-off. Inactive is
            // transient (a system picker closing, Control Center) and must
            // not swallow the choice the user just made.
            if phase == .background {
                if pendingAddPresentation != nil { traceAdd("cleared:background") }
                pendingAddPresentation = nil
                showingAddActions = false
            }
        }
        .fleetHaptic(.send, trigger: sendPulse)
        .fleetHaptic(.failure, trigger: viewModel?.errorMessage != nil) { _, failed in failed }
        .background(theme.background.ignoresSafeArea())
        .overlay(alignment: .bottomLeading) { addTraceProbe }
    }

    // MARK: Canvas

    private func canvas(_ model: ConversationViewModel) -> some View {
        VStack(spacing: 0) {
            header(model)
            // P0-B (RC-84): the Find in Conversation bar docks directly
            // under the compact header while active.
            if findActive {
                ConversationFindBar(
                    query: $findQuery,
                    fieldFocused: $findFieldFocused,
                    statusText: findStatusText,
                    hasMatches: !findMatches.isEmpty,
                    onAdvance: { advanceFind(direction: $0) },
                    onClose: { closeFind() },
                    onQuerySettled: { recomputeFind(model) })
            }
            bannerArea(model)
            // R9-T4: transient tooling notices (fork/rename failures) —
            // renders nothing when clear, so the steady-state chrome stays
            // one banner; failures are never silenced.
            if let toolingModel = model.toolingViewModel {
                ToolingNoticeBanner(model: toolingModel)
            }
            if let replyActionError = model.replyActionError {
                replyActionErrorBanner(model, message: replyActionError)
            }
            // R9-T1: the mid-session approval banner (danger surface) sits
            // above the transcript; nil model → nothing renders.
            if let approvalModel = model.approvalViewModel {
                ApprovalBanner(
                    model: approvalModel,
                    origin: model.approvalOrigin(
                        gatewayLabel: environment.gateway(for: route.gatewayID)?.displayName
                            ?? route.gatewayID.rawValue,
                        botLabel: environment.bot(for: route)?.displayName)
                ) {
                    Task { await approvalModel.deny() }
                }
            }
            // P0.1: clarify / sudo / secret prompts from server→client
            // requests, in the same place and style as the approval banner.
            if let promptModel = model.serverPromptViewModel {
                ServerPromptCard(model: promptModel)
            }
            transcriptList(model)
            composer(model)
        }
        // Dogfood r8: thinking-level overlay — presented above the composer
        // (NOT a sheet: no presentation animation can drop taps; the scrim
        // keeps the composer visible below the panel).
        .overlay {
            if showingReasoningSlider, let reasoningModel = model.reasoningViewModel {
                ReasoningSliderOverlay(model: reasoningModel) {
                    showingReasoningSlider = false
                }
                .transition(.opacity)
            }
        }
        // R9-T2/T3/T4 sheets.
        .sheet(isPresented: $showingModelPicker) {
            if let toolingModel = model.toolingViewModel {
                ModelPickerSheet(model: toolingModel) { _ in
                    // The pick is sticky in the tooling VM; a NEW chat (next
                    // conversation open) rides it on session.create.
                }
            }
        }
        .sheet(isPresented: $showingContextBreakdown) {
            if let toolingModel = model.toolingViewModel {
                ContextBreakdownSheet(model: toolingModel)
            }
        }
        // Keep system pickers and action dialogs attached to the stable
        // conversation canvas. Menu content is transient and SwiftUI can
        // dismiss it before a nested presentation request is delivered.
        .confirmationDialog("Add to message", isPresented: $showingAddActions, titleVisibility: .visible) {
            Button("Photo…", systemImage: "photo") {
                requestAddPresentation(.photo)
            }
            .accessibilityIdentifier("fleet.conversation.attach.photo")
            Button("File or PDF…", systemImage: "doc") {
                requestAddPresentation(.file)
            }
            .accessibilityIdentifier("fleet.conversation.attach.file")
            if AttachmentCaptureAvailability.canTakePhoto {
                Button("Take Photo…", systemImage: "camera") {
                    requestAddPresentation(.camera)
                }
                .accessibilityIdentifier("fleet.conversation.attach.camera")
            }
            if AttachmentCaptureAvailability.canScanDocuments {
                Button("Scan Document…", systemImage: "doc.viewfinder") {
                    requestAddPresentation(.scan)
                }
                .accessibilityIdentifier("fleet.conversation.attach.scan")
            }
            if model.isVoiceNoteAvailable && !model.isHandsFreeActive && !model.isListening {
                Button("Voice Note…", systemImage: "waveform.badge.mic") {
                    requestAddPresentation(.voiceNote)
                }
                .accessibilityIdentifier("fleet.conversation.attach.voiceNote")
            }
            let previousPrompts = model.transcript
                .filter { $0.kind == .user && !$0.text.isEmpty }
                .suffix(10)
            ForEach(previousPrompts.reversed()) { row in
                Button("Reuse: \(String(row.text.prefix(64)))") {
                    composerText = row.text
                    composerFocused = true
                }
                .accessibilityIdentifier("fleet.conversation.reusePrompt.\(row.id)")
            }
            Button {
                Task { await model.setVoiceMode(!model.isVoiceModeEnabled) }
            } label: {
                Label(
                    model.isVoiceModeEnabled ? "Speak Replies: On" : "Speak Replies: Off",
                    systemImage: model.isVoiceModeEnabled ? "speaker.wave.2.fill" : "speaker.wave.2"
                )
            }
            .accessibilityIdentifier("fleet.conversation.voiceMode.toggle")
            if model.isVoiceAvailable {
                Button {
                    Task {
                        if model.isHandsFreeActive {
                            await model.endHandsFree()
                        } else {
                            await model.startHandsFree()
                        }
                    }
                } label: {
                    Label(
                        model.isHandsFreeActive ? "End Hands-Free Voice" : "Hands-Free Voice",
                        systemImage: "waveform"
                    )
                }
                .accessibilityIdentifier("fleet.conversation.handsFree.toggle")
            }
            Button("Cancel", role: .cancel) {}
        }
        .onChange(of: showingAddActions) { _, isPresented in
            if !isPresented { presentPendingAddPresentation() }
        }
        .photosPicker(isPresented: $showingPhotoPicker, selection: $selectedPhoto, matching: .images)
        .onChange(of: selectedPhoto) { _, item in
            guard let item else { return }
            selectedPhoto = nil
            isResolvingPickedAttachment = true
            Task { await loadPickedPhoto(item, model: model) }
        }
        .fileImporter(isPresented: $showingFileImporter, allowedContentTypes: [.pdf, .item]) { result in
            switch result {
            case .success(let url):
                isResolvingPickedAttachment = true
                Task { await loadPickedFile(url, model: model) }
            case .failure(let error):
                let nsError = error as NSError
                guard nsError.domain != NSCocoaErrorDomain || nsError.code != CocoaError.userCancelled.rawValue else {
                    return
                }
                Task {
                    await model.stageAttachment(
                        name: "file", mime: nil, byteCount: 0,
                        loadBytes: { throw error })
                }
            }
        }
        // R10-T5: picture/document preview for a staged composer attachment.
        .sheet(item: $previewingAttachment) { attachment in
            AttachmentPreviewSheet(attachment: attachment)
        }
        // Capture flows: the photo and the scan are staged like a picked
        // photo or PDF; nothing is saved to the photo library.
        .alert("Camera Unavailable", isPresented: $cameraDenied) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Allow camera access in Settings to take a photo. Device restrictions may also limit access.")
        }
        .fullScreenCover(isPresented: $showingCamera) {
            CameraCaptureView { image in
                showingCamera = false
                guard let image else { return }
                isResolvingPickedAttachment = true
                Task { await stageCameraPhoto(image, model: model) }
            }
            .ignoresSafeArea()
        }
        .fullScreenCover(isPresented: $showingScanner) {
            DocumentScannerView { pages, error in
                showingScanner = false
                if let error {
                    model.reportAttachmentNotice(
                        "The document scanner stopped (\(ConversationViewModel.nonSecret(error))). Try scanning again.")
                    return
                }
                guard !pages.isEmpty else { return }
                isResolvingPickedAttachment = true
                Task { await stageScannedDocument(pages, model: model) }
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showingVoiceNote) {
            VoiceNoteSheet(model: model) { transcript in
                composerText = CapturedAttachmentRules.composerText(
                    appendingTranscript: transcript, to: composerText)
            }
        }
        // R9-T4: navigate to a successfully forked session.
        .onChange(of: model.forkedSession?.storedSessionID ?? model.forkedSession?.sessionID) { _, newID in
            guard let newID, newID != forkTargetSessionID else { return }
            // session.branch returns distinct runtime + stored identities;
            // ConversationViewModel's open path accepts the stored/list key.
            forkTargetSessionID = newID
            model.consumeForkedSession()
        }
        .navigationDestination(isPresented: forkNavigationBinding) {
            ConversationDestination(environment: environment, route: route, sessionID: forkTargetSessionID)
        }
        // Slash parity: command-driven navigation. /new pushes a fresh
        // conversation on the SAME route (gateway/profile preserved);
        // /model opens the native picker; /resume,/sessions,/switch pop to
        // the Chats list (Fleet's native session UX). Each navigation is
        // CONSUMED after handling (the consumeForkedSession pattern) so a
        // second identical command re-fires.
        .onChange(of: model.commandNavigation) { _, navigation in
            guard let navigation else { return }
            switch navigation {
            case .newConversation(let title):
                pendingNewChat = PendingNewChat(title: title)
            case .modelPicker:
                showingModelPicker = true
            case .sessionsList:
                dismiss()
            }
            model.consumeCommandNavigation()
        }
        .navigationDestination(isPresented: newChatBinding) {
            ConversationDestination(environment: environment, route: route, sessionID: nil,
                                    newChatTitle: pendingNewChat?.title)
        }
        // (Toolbar intentionally empty: the former principal StatusPill and
        // the trailing timeline/latest items now live in ConversationHeader and
        // the ⋯ session-actions menu; latest ALSO floats on the transcript.)
        .overlay(alignment: .bottomTrailing) {
            floatingLatestChevron
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: showingJumpToLatest)
    }

    /// Record the Add dialog's choice. SwiftUI may report the dialog closed
    /// before or after it runs the button's action, so the action also starts
    /// the hand-off when the dialog has already closed.
    private func requestAddPresentation(_ presentation: PendingAddPresentation) {
        traceAdd("tap:\(presentation) dialog=\(showingAddActions) phase=\(scenePhase)")
        pendingAddPresentation = presentation
        if !showingAddActions { presentPendingAddPresentation() }
    }

    /// Consume the attachment action only after the Add dialog has closed.
    /// Keeping this as pending state avoids competing system presentations;
    /// disappearance or backgrounding clears it before a picker can appear.
    /// The picker is requested only once UIKit has finished animating the
    /// dialog away, and asked for again if UIKit still drops it: either
    /// failure left Add's Photo… and File or PDF… doing nothing now and then.
    private func presentPendingAddPresentation() {
        guard scenePhase != .background else {
            if pendingAddPresentation != nil { traceAdd("dropped:background") }
            pendingAddPresentation = nil
            return
        }
        guard pendingAddPresentation != nil else { return }
        Task { @MainActor in
            let waited = await SystemPresentationGate.waitUntilIdle()
            // Backgrounding or leaving the chat clears the pending choice.
            guard !showingAddActions, let pending = pendingAddPresentation else {
                traceAdd("skip dialog=\(showingAddActions) pending=\(pendingAddPresentation != nil)")
                return
            }
            pendingAddPresentation = nil
            traceAdd("idle:\(waited.components.seconds * 1000 + waited.components.attoseconds / 1_000_000_000_000_000)ms")
            await presentAddPicker(pending)
        }
    }

    /// Show the chosen system picker, and confirm UIKit really put it on
    /// screen. A dropped request leaves the binding true with nothing shown,
    /// so a later request would change nothing; reset it and ask again.
    private func presentAddPicker(_ pending: PendingAddPresentation) async {
        if case .camera = pending {
            if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
                _ = await AVCaptureDevice.requestAccess(for: .video)
            }
            guard !Task.isCancelled else { return }
            guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
                cameraDenied = true
                return
            }
        }
        for attempt in 1...3 {
            let before = SystemPresentationGate.topPresentations()
            switch pending {
            case .photo:
                selectedPhoto = nil
                showingPhotoPicker = true
            case .file:
                showingFileImporter = true
            case .camera:
                showingCamera = true
            case .scan:
                showingScanner = true
            case .voiceNote:
                showingVoiceNote = true
            }
            if await SystemPresentationGate.waitForNewPresentation(
                since: before, timeout: SystemPresentationGate.pickerPresentationTimeout) {
                traceAdd("shown:\(pending) try=\(attempt)")
                return
            }
            // A slow device can still be mid-presentation when the first wait
            // ends. Never cancel a presentation in flight: let it settle, then
            // look again before deciding the request was dropped.
            if SystemPresentationGate.isTransitioning() {
                let settled = await SystemPresentationGate.waitUntilIdle(timeout: .seconds(6))
                traceAdd("settling:\(pending) try=\(attempt) \(settled.components.seconds)s")
                if await SystemPresentationGate.waitForNewPresentation(since: before, timeout: .seconds(1)) {
                    traceAdd("shown:\(pending) try=\(attempt) late")
                    return
                }
            }
            let stillRequested: Bool
            switch pending {
            case .photo: stillRequested = showingPhotoPicker
            case .file: stillRequested = showingFileImporter
            case .camera: stillRequested = showingCamera
            case .scan: stillRequested = showingScanner
            case .voiceNote: stillRequested = showingVoiceNote
            }
            guard stillRequested, scenePhase != .background else {
                traceAdd("ended:\(pending) try=\(attempt)")
                return
            }
            #if DEBUG && targetEnvironment(simulator)
            traceAdd("unshown:\(pending) try=\(attempt) \(SystemPresentationGate.describeWindows())")
            #else
            traceAdd("unshown:\(pending) try=\(attempt)")
            #endif
            switch pending {
            case .photo: showingPhotoPicker = false
            case .file: showingFileImporter = false
            case .camera: showingCamera = false
            case .scan: showingScanner = false
            case .voiceNote: showingVoiceNote = false
            }
            try? await Task.sleep(for: .milliseconds(150))
            await SystemPresentationGate.waitUntilIdle()
        }
    }

    private func traceAdd(_ event: String) {
        #if DEBUG && targetEnvironment(simulator)
        guard Self.addTraceEnabled else { return }
        addTrace.append(event)
        if addTrace.count > 24 { addTrace.removeFirst(addTrace.count - 24) }
        #else
        _ = event
        #endif
    }

    #if DEBUG && targetEnvironment(simulator)
    private static let addTraceEnabled =
        ProcessInfo.processInfo.environment["HERMES_FLEET_ADD_TRACE"] == "1"
    #endif

    /// The Add hand-off trace, readable by UI tests and invisible on screen.
    @ViewBuilder
    private var addTraceProbe: some View {
        #if DEBUG && targetEnvironment(simulator)
        if Self.addTraceEnabled {
            Text(addTrace.isEmpty ? "none" : addTrace.joined(separator: " > "))
                .foregroundStyle(.clear)
                .frame(width: 1, height: 1)
                .clipped()
                .allowsHitTesting(false)
                .accessibilityIdentifier("fleet.conversation.attach.trace")
        }
        #endif
    }

    /// Floating jump-to-latest chevron — zero permanent chrome: it renders
    /// ONLY while the user has scrolled away from the live bottom (same
    /// condition the old toolbar item used), overlaid on the transcript's
    /// bottom-trailing corner above the composer.
    @ViewBuilder
    private var floatingLatestChevron: some View {
        if showingJumpToLatest {
            Button {
                followingLatest = true
                scrollPulse += 1
            } label: {
                Image(systemName: "chevron.down.circle.fill")
                    .font(.system(size: min(latestChevronSize, 60), weight: .medium))
                    .foregroundStyle(theme.highlight, theme.surface)
            }
            .buttonStyle(.fleetPressable)
            .accessibilityLabel("Latest")
            .accessibilityIdentifier("fleet.conversation.timeline.latest")
            .padding(.trailing, FleetTheme.spacingLg)
            .padding(.bottom, FleetTheme.spacingSm)
            .transition(.opacity.combined(with: .scale(scale: 0.9)))
        }
    }

    /// Whether any loaded user turn exists (same condition the removed
    /// permanent row used to gate its rendering).
    private var hasUserTurns: Bool {
        viewModel?.transcript.contains(where: { $0.kind == .user }) ?? false
    }

    /// The transcript follows the live bottom until the user scrolls away;
    /// this drives the "Latest" affordance (same semantics as the removed
    /// inset row — manual scroll-off cancels following).
    private var showingJumpToLatest: Bool {
        hasUserTurns && !followingLatest
    }

    /// Two-way binding for the /new push: entering pushes the fresh
    /// conversation; popping clears the target so a SECOND /new can push
    /// again.
    private var newChatBinding: Binding<Bool> {
        Binding(
            get: { pendingNewChat != nil },
            set: { shown in
                if !shown { pendingNewChat = nil }
            }
        )
    }

    /// Two-way binding for the fork push: entering pushes the forked
    /// conversation; popping clears the target so a SECOND fork can push
    /// again (same-session forks dedupe via forkTargetSessionID).
    private var forkNavigationBinding: Binding<Bool> {
        Binding(
            get: { forkTargetSessionID != nil },
            set: { shown in
                if !shown { forkTargetSessionID = nil }
            }
        )
    }

    // MARK: Single-row header (dogfood compaction round 2 — merge the
    // inline nav bar INTO the bot header row; the conversation hides the
    // system navigation bar entirely and owns its chrome: back, drawer,
    // status dot, identity, meter, chip, actions — 44pt total).

    /// Issue #215: the header is a nominal view; this only gathers its inputs.
    private func header(_ model: ConversationViewModel) -> ConversationHeader {
        let bot = environment.bot(for: route)
        return ConversationHeader(
            model: model,
            route: route,
            bot: bot,
            name: bot?.displayName ?? route.profileSlug.rawValue,
            status: headerPillStatus(bot: bot, model: model),
            management: environment.botManagement,
            isFindActive: findActive,
            showsTimeline: hasUserTurns,
            showsLatest: showingJumpToLatest,
            onBack: { dismiss() },
            onToggleFind: { findActive ? closeFind() : openFind() },
            onTimeline: { showingTimeline = true },
            onLatest: {
                followingLatest = true
                scrollPulse += 1
            })
    }

    // MARK: Find in Conversation (P0-B / RC-84)

    /// Opens the find bar fresh (empty query, no stale matches).
    private func openFind() {
        findQuery = ""
        findMatches = []
        findIndex = 0
        findTargetRowID = nil
        findActive = true
    }

    /// Closes find and restores the steady-state chrome — no conversation
    /// state is touched.
    private func closeFind() {
        findActive = false
        findQuery = ""
        findMatches = []
        findIndex = 0
        findTargetRowID = nil
        findFieldFocused = false
    }

    /// The status text in the find bar: "n of m", "No matches" for a live
    /// no-result query, empty while the query is blank.
    private var findStatusText: String {
        guard !findQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        guard !findMatches.isEmpty else { return "No matches" }
        return ConversationFindPolicy.positionText(index: findIndex, count: findMatches.count)
    }

    /// Recomputes matches over the loaded (bounded) transcript. `resetIndex`
    /// is true for a fresh query (land on the first match) and false when
    /// the transcript grew underneath a live query (keep the user's place).
    private func recomputeFind(_ model: ConversationViewModel, resetIndex: Bool = true) {
        let previousTarget = findTargetRowID
        findMatches = ConversationFindPolicy.matches(rows: model.transcript, query: findQuery)
        guard !findMatches.isEmpty else {
            findIndex = 0
            findTargetRowID = nil
            return
        }
        findIndex = resetIndex ? 0 : min(max(findIndex, 0), findMatches.count - 1)
        findTargetRowID = findMatches[findIndex].rowID
        if findTargetRowID != previousTarget {
            // Manual navigation stops live-follow; the floating chevron
            // carries the way back (same rule as the timeline sheet).
            followingLatest = false
            findScrollPulse += 1
        }
    }

    /// Moves to the previous/next match with wrap-around.
    private func advanceFind(direction: Int) {
        guard !findMatches.isEmpty else { return }
        findIndex = direction >= 0
            ? ConversationFindPolicy.nextIndex(current: findIndex, count: findMatches.count)
            : ConversationFindPolicy.previousIndex(current: findIndex, count: findMatches.count)
        findTargetRowID = findMatches[findIndex].rowID
        followingLatest = false
        findScrollPulse += 1
    }

/// Header chip string helpers.
enum ConversationHeaderChips {
    /// Last path component of a working directory ("/a/b/hermes-fleet" ->
    /// "hermes-fleet"; "/" -> "/"; trailing slashes normalized).
    static func lastPathComponent(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return "/" }
        return String(trimmed.split(separator: "/").last ?? Substring(trimmed))
    }
}

    private func headerPillStatus(bot: FleetBot?, model: ConversationViewModel) -> FleetStatus {
        if let bot {
            // P0-7: presence (owning gateway's roster outcome) is the primary
            // signal; live conversation phase refines only when no roster bot.
            return FleetStatus(
                activity: bot.activity,
                presence: environment.botPresence(for: bot.route)
            )
        }
        switch model.phase {
        case .streaming:
            return .executing(.working)
        case .ready:
            return .online
        case .idle, .opening, .connecting, .reconnecting:
            return .waiting
        case .authRequired:
            return .authRequired
        case .failed, .sessionOwnedElsewhere:
            return .degraded
        case .disconnected:
            return .offline
        }
    }

    // MARK: Status / reconnect / replay / auth banners

    /// Compact banner chrome (dogfood top-space fix): exactly ONE banner —
    /// the highest-priority surface for the current state (see
    /// `ConversationBannerSelector`). Actionable failure states keep their
    /// Reconnect / Re-authenticate buttons and identifiers; networking and
    /// session semantics are untouched.
    @ViewBuilder
    private func bannerArea(_ model: ConversationViewModel) -> some View {
        if let banner = ConversationBannerSelector.select(
            phase: model.phase,
            integrityNotice: model.integrityNotice,
            replayNotice: model.replayNotice,
            hydratedFromCache: model.hydratedFromCache,
            historyLoadError: model.historyLoadError,
            errorMessage: model.errorMessage,
            historyMayBeIncomplete: model.historyMayBeIncomplete,
            openTimedOut: model.isOpenTimedOut
        ) {
            HStack(spacing: 12) {
                bannerBody(banner)
                switch banner.kind {
                case .disconnected:
                    Button("Reconnect") {
                        Task { await model.reconnect() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("fleet.conversation.reconnect")
                case .authRequired:
                    Button("Re-authenticate") {
                        Task { await model.reauthenticate() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(theme.highlight)
                    .foregroundStyle(theme.onHighlight)
                    .controlSize(.small)
                    .accessibilityIdentifier("fleet.conversation.reauthenticate")
                case .timedOut:
                    openRetryButton(model)
                    reopenSessionButton
                case .failed where !model.hasOpenedSession:
                    // An open that failed before the session existed has no
                    // other way forward; offer the same retry as a timeout.
                    openRetryButton(model)
                case .sessionOwnedElsewhere:
                    // Re-runs the open (reconnect → open → subscribe). The only
                    // action offered: Fleet never takes the session over.
                    Button("Wait and retry") {
                        Task { await model.reconnect() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityIdentifier("fleet.conversation.wait-and-retry")
                default:
                    EmptyView()
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(theme.surface)
        }
    }

    private func openRetryButton(_ model: ConversationViewModel) -> some View {
        Button("Retry") {
            Task { await model.retryOpen() }
        }
        .buttonStyle(.borderedProminent)
        .tint(theme.highlight)
        .foregroundStyle(theme.onHighlight)
        .controlSize(.small)
        .accessibilityIdentifier("fleet.conversation.open.retry")
    }

    private var reopenSessionButton: some View {
        Button("Reopen session") {
            reopenSession()
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityIdentifier("fleet.conversation.open.reopen")
    }

    /// Detach the current view model (a parked open can only complete into
    /// that now-unused instance) and build a fresh one for the same route and
    /// session, which starts its own open.
    private func reopenSession() {
        viewModel?.teardown()
        draftRestored = false
        reopenGeneration += 1
        viewModel = environment.makeConversationViewModel(
            route: route, sessionID: sessionID, newChatTitle: newChatTitle)
        restoreDraftIfNeeded()
    }

    /// One banner row: spinner (progress states) or glyph + text.
    private func bannerBody(_ banner: ConversationBanner) -> some View {
        HStack(spacing: 8) {
            if banner.kind.showsSpinner {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: banner.kind.symbolName)
                    .foregroundStyle(bannerTint(banner.kind))
            }
            Text(banner.text)
                .font(.caption)
                .foregroundStyle(theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func bannerTint(_ kind: ConversationBannerKind) -> Color {
        switch kind {
        case .integrity, .disconnected, .authRequired, .failed:
            return FleetTheme.statusDestructive
        default:
            return theme.highlight
        }
    }

    // MARK: Transcript

    /// H1 (t_01c9d411) — native loading placeholder shown while an existing
    /// session's history is in flight and no row has rendered yet. A spinner
    /// plus "Loading conversation…" keeps the screen from reading as a
    /// blank new chat. Redacted skeleton rows would imply content shape we
    /// do not know yet; the plain ProgressView is the honest HIG choice.
    private var historyLoadingPlaceholder: some View {
        VStack(spacing: 12) {
            ProgressView()
            Text("Loading conversation…")
                .font(.callout)
                .foregroundStyle(theme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, 120)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Loading conversation history")
        .accessibilityIdentifier("fleet.conversation.history.loading")
    }

    /// 7s / 1m 05s — compact elapsed format.
    static func workingDuration(_ seconds: Int) -> String {
        seconds < 60 ? "\(seconds)s" : String(format: "%dm %02ds", seconds / 60, seconds % 60)
    }

    /// Spoken form for VoiceOver.
    static func workingSpoken(_ seconds: Int) -> String {
        seconds < 60 ? "\(seconds) seconds" : String(format: "%d minutes %d seconds", seconds / 60, seconds % 60)
    }

    /// Stage 1 (+ extensions): builds one transcript bubble with its footer
    /// wiring as a sub-expression — the inline form outgrew the type-checker.
    private func bubbleView(model: ConversationViewModel, row: ConversationRow, showsTimestamp: Bool) -> some View {
        ConversationBubbleView(
            row: row,
            showsTimestamp: showsTimestamp,
            environment: environment,
            react: { emoji in
                Task { await model.react(rowID: row.rowID, kind: row.kind, emoji: emoji) }
            },
            clear: {
                Task { await model.clearReaction(rowID: row.rowID, kind: row.kind) }
            },
            onReadAloud: model.voiceCanSpeakFooter
                ? { Task { await model.readReplyAloud(rowID: row.id, text: row.text) } }
                : nil,
            onStopReading: model.voiceCanSpeakFooter
                ? { Task { await model.stopReadingReply() } }
                : nil,
            onBranch: AssistantReplyActionPolicy.branchMessageCount(
                rows: model.transcript, selectedRowID: row.id) != nil
                ? { Task { await model.branchReply(rowID: row.id) } }
                : nil,
            onRetry: AssistantReplyActionPolicy.canRetry(
                rows: model.transcript, selectedRowID: row.id, isStreaming: model.isStreaming)
                ? { Task { await model.retryReply(rowID: row.id) } }
                : nil,
            onSearchWeb: model.phase == .ready && !model.isStreaming
                ? { Task { await model.searchWebReply(rowID: row.id, text: row.text) } }
                : nil,
            isSearchInFlight: model.searchingWebRowID == row.id,
            isReadingThisRow: model.readAloudRowID == row.id
        )
    }

    /// B87 round 2 — ported from `RoomChatView`'s FOS-8 follow pattern,
    /// simplified for this transcript: a single known row is scrolled
    /// directly via `ScrollViewProxy`, so no lazy-history frame-convergence
    /// loop is needed here (that machinery exists there to cope with a
    /// LazyVStack's height estimates for rows it has not yet materialized
    /// over a large durable room history).
    ///
    /// Marks the scroll as programmatic (`isProgrammaticFollow`) so the
    /// `onScrollGeometryChange`/`onScrollPhaseChange` observers in
    /// `transcriptList` never mistake it for the user's own drag — which is
    /// the only thing allowed to unfollow. `animate` is false for in-place
    /// growth (a token, or a streaming Reasoning block, growing the SAME
    /// last row) so a spring animation never replays on every delta; true
    /// only for a brand-new row arriving or an explicit "Latest" jump.
    private func transcriptBlockID(containing rowID: String, rows: [ConversationRow]) -> String {
        TranscriptBlock.id(containing: rowID, in: ToolActivityGrouping.group(rows)) ?? "row:\(rowID)"
    }

    private func scrollToLive(
        _ id: String,
        rows: [ConversationRow],
        proxy: ScrollViewProxy,
        animate: Bool
    ) {
        let targetID = transcriptBlockID(containing: id, rows: rows)
        isProgrammaticFollow = true
        if animate && !reduceMotion {
            withAnimation { proxy.scrollTo(targetID, anchor: .bottom) }
        } else {
            proxy.scrollTo(targetID, anchor: .bottom)
        }
        Task { @MainActor in
            await Task.yield()
            isProgrammaticFollow = false
        }
    }

    /// iOS 26.5 can re-enter ScrollView layout indefinitely when an automatic
    /// scroll overlaps a newly cited image. The tool row was followed when
    /// generation began, so let it grow through the image/assistant handoff.
    /// Later rows resume auto-follow once this image leaves the recent tail;
    /// the explicit Latest action still calls scrollToLive directly.
    private func shouldAutoFollow(_ model: ConversationViewModel) -> Bool {
        !model.transcript.suffix(3).contains { !($0.artifacts ?? []).isEmpty }
    }

    /// #188: "Load earlier messages" at the top of a paged transcript. The
    /// oldest visible row is captured before the request and kept at the top
    /// edge after the older rows prepend, so the reading position holds.
    @ViewBuilder
    private func olderHistoryControl(_ model: ConversationViewModel, proxy: ScrollViewProxy) -> some View {
        VStack(spacing: 6) {
            if let notice = model.pagedHistoryNotice, model.olderHistoryError == nil {
                Text(notice)
                    .font(.footnote)
                    .foregroundStyle(theme.textSecondary)
                    .multilineTextAlignment(.center)
            }
            if model.isLoadingOlderHistory {
                ProgressView()
                    .accessibilityLabel("Loading earlier messages")
            } else {
                if let error = model.olderHistoryError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(theme.textSecondary)
                        .multilineTextAlignment(.center)
                }
                Button(model.olderHistoryError == nil ? "Load earlier messages" : "Try again") {
                    let anchor = ToolActivityGrouping.group(model.transcript).first?.id
                    Task {
                        await model.loadOlderHistory()
                        guard let anchor else { return }
                        // Re-anchor only after the prepended rows have laid
                        // out: in the same update the lazy stack still keeps
                        // the content offset at the top, so the reader would
                        // land on the oldest NEW row instead of their place.
                        await Task.yield()
                        try? await Task.sleep(for: .milliseconds(80))
                        proxy.scrollTo(anchor, anchor: .top)
                    }
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("fleet.conversation.load-earlier")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }

    private func transcriptList(_ model: ConversationViewModel) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                // FB5 (Build 90 feedback #5 — "too much room for tool
                // calling"): fold consecutive COMPLETED tool calls (plus any
                // absorbed completed reasoning) into one compact block
                // before rendering. Pure/cheap over the already-bounded
                // display window; an in-flight tool, a failure, an approval
                // (never a transcript row at all), and any artifact/
                // generation row are excluded by the grouping function
                // itself and always render as their own live row below.
                let blocks = ToolActivityGrouping.group(model.transcript)
                // Refinement Phase 2: grouped timestamps + date separators,
                // one pass over the same bounded window.
                let rhythm = ConversationRhythm.marks(for: model.transcript)
                LazyVStack(spacing: 12) {
                    // #188: paged chats load older messages on demand, from
                    // the top of the transcript.
                    if model.isPagedHistory,
                       model.hasOlderHistory || model.isLoadingOlderHistory || model.olderHistoryError != nil {
                        olderHistoryControl(model, proxy: proxy)
                    }
                    ForEach(blocks) { block in
                        switch block {
                        case .row(let row):
                            if let date = rhythm.separators[row.id] {
                                ConversationTimeSeparator(date: date)
                            }
                            bubbleView(model: model, row: row,
                                       showsTimestamp: rhythm.timestampRowIDs.contains(row.id))
                            .id(block.id)
                            // P0-B: the active find match gets a border ring
                            // (decorative — the find bar carries the AX truth).
                            .overlay {
                                if findActive, let target = findTargetRowID, row.id == target {
                                    RoundedRectangle(cornerRadius: 12)
                                        .strokeBorder(theme.highlight.opacity(0.7), lineWidth: 1.5)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }
                            }

                            // R10-T3: `@file:`/`@folder:` refs tap through into
                            // the Projects browser. Rendered OUTSIDE the bubble
                            // (the bubble combines its children for a11y — the
                            // R9-T6 lesson: .combine hides descendant buttons).
                            // D-2: rendered under USER rows only — the assistant
                            // bubble's raw @file: text is what wedged iOS 26 AX
                            // snapshots (see FleetSimulator D-2 fix note); the
                            // user row's own refs (the ones the sender attached)
                            // keep the tap-through affordance.
                            if row.kind == .user {
                                fileRefChips(row)
                            }
                        case .toolGroup(let group):
                            ToolActivityGroupView(group: group)
                                .id(block.id)
                        }
                    }
                    // Hermes-parity working indicator: animated dots + a
                    // live elapsed clock for the WHOLE in-flight turn
                    // (submit → complete/error/interrupt) — the tool/reasoning
                    // phases finally say "working" out loud.
                    if model.isWorking {
                        ConversationPresenceIndicator(
                            presence: model.conversationPresence,
                            startedAt: model.turnStartedAt,
                            bot: environment.bot(for: route),
                            management: environment.botManagement)
                    }
                    // GitHub #107 — the transcript's last row is the streaming
                    // row; the caret inside ConversationBubbleView marks it.
                    // H1 (t_01c9d411): while an EXISTING session's history is
                    // still in flight and no row has rendered yet, show a
                    // HIG-native loading placeholder — never a bare blank
                    // slate that reads as a brand-new chat.
                    if model.showsHistoryLoadingPlaceholder && !model.isOpenTimedOut {
                        historyLoadingPlaceholder
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                // V4 motion: gives the user-bubble entrance transition its
                // ease-out context. Keyed to the LAST ROW IDENTITY (not
                // count — the display window caps, P2-8) so it only fires
                // when rows actually arrive.
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.transcript.last?.id)
                .onChange(of: model.conversationPresence) { old, new in
                    // Once per turn: the first streamed text moves the turn
                    // into `.streaming` (it only leaves that state when the
                    // turn ends, so this fires exactly once per turn).
                    if new == .streaming, old != .streaming { firstTokenCounter += 1 }
                }
                .fleetHaptic(.selection, trigger: firstTokenCounter)
            }
            .accessibilityIdentifier("fleet.conversation.transcript")
            // B87 round 2 (ported from RoomChatView's FOS-8 follow pattern):
            // at-bottom detection with tolerance (covers lazy height
            // estimation for a row that just streamed in; tighter than the
            // room's 160pt because this composer is a sibling, not an
            // overlay — a small upward drag must be enough to stop following). This observer
            // only CONFIRMS arrival; it is `isUserInteractingWithScroll`
            // below — the user's own drag — that is allowed to unfollow.
            // Coming back to the bottom under a real drag re-follows (the
            // floating "Latest" chevron hides again).
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentSize.height
                    - geometry.contentOffset.y
                    - geometry.visibleRect.height <= 64
            } action: { _, atBottom in
                isAtBottomLatest = atBottom
                guard isUserInteractingWithScroll, !isProgrammaticFollow else { return }
                // A drag usually STARTS at the live bottom, so the phase
                // callback alone never sees "away from bottom"; the first
                // non-bottom geometry update during a user-driven scroll is
                // the explicit history escape (same rule as RoomChatView).
                // Arriving back at the bottom under the user's own scroll
                // re-follows and hides the floating Latest chevron.
                followingLatest = atBottom
            }
            // B87 round 2: the user's own drag away from the bottom is the
            // ONLY thing that unfollows — a brand-new row, in-place
            // streaming growth, and this view's own `scrollToLive` calls
            // all shift geometry while still "following latest" and must
            // never be mistaken for it (guarded by `isProgrammaticFollow`).
            .onScrollPhaseChange { _, phase in
                // User-driven = finger down OR the fling it released
                // (`.decelerating`); programmatic `scrollTo` animations
                // report `.animating` and never count.
                isUserInteractingWithScroll = phase == .interacting || phase == .decelerating
                if phase == .interacting, !isAtBottomLatest, !isProgrammaticFollow {
                    followingLatest = false
                }
            }
            // Dogfood top-space fix: the permanent 44pt "Conversation
            // timeline / Latest" top inset is GONE — the actions moved into
            // the navigation toolbar (`timelineToolbarContents`). The
            // transcript content now starts directly below the banner
            // chrome.
            .sheet(isPresented: $showingTimeline) {
                NavigationStack {
                    List {
                        Section("Loaded turns") {
                            ForEach(model.transcript.filter { $0.kind == .user }) { row in
                                Button {
                                    showingTimeline = false
                                    followingLatest = false
                                    let targetID = transcriptBlockID(containing: row.id, rows: model.transcript)
                                    if reduceMotion { proxy.scrollTo(targetID, anchor: .top) }
                                    else { withAnimation(.snappy) { proxy.scrollTo(targetID, anchor: .top) } }
                                } label: {
                                    Text(row.text).font(.body).lineLimit(3)
                                        .foregroundStyle(theme.textPrimary).padding(.vertical, 4)
                                }
                            }
                        }
                    }
                    .navigationTitle("Timeline").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showingTimeline = false } } }
                }
                .presentationDetents([.medium, .large])
                .accessibilityIdentifier("fleet.conversation.timeline")
            }
            // P2-8: key auto-scroll off the last row's identity, not the count —
            // the display window is capped, so count stops changing once full
            // while new rows keep arriving at the bottom. A brand-new row is
            // the one case worth an animated scroll.
            .onChange(of: model.transcript.last?.id) {
                guard followingLatest, shouldAutoFollow(model),
                      let last = model.transcript.last else { return }
                scrollToLive(last.id, rows: model.transcript, proxy: proxy, animate: true)
            }
            // B87 fix: the row-identity rescroll above only fires when a
            // NEW row appears. A streaming turn instead grows the SAME last
            // row in place — its reply text, and its Reasoning block, which
            // is force-expanded for the duration of the stream and then
            // auto-collapses when the turn ends (`ReasoningExpansionState`).
            // Neither edge changed `id`, so the transcript never re-followed
            // the live bottom for them: the block would grow past the
            // viewport unfollowed while streaming, then its collapse would
            // leave a gap between the transcript and the composer — read by
            // testers as the thinking block making the chat "scroll a
            // strange way" / the chat not filling the screen. Re-anchor to
            // the bottom on every change to this signature (text/detail
            // length or streaming state of the last row), not just its id —
            // WITHOUT animation: this can fire on every streamed token, and
            // a spring animation replaying per-token would itself jank.
            .onChange(of: model.transcript.last.map {
                "\($0.id)#\($0.text.count)#\($0.detail?.count ?? 0)#\($0.isStreaming)"
            }) { _, _ in
                guard followingLatest, shouldAutoFollow(model),
                      let last = model.transcript.last else { return }
                scrollToLive(last.id, rows: model.transcript, proxy: proxy, animate: false)
            }
            // Dogfood top-space fix: the toolbar/menu "Latest" action bumps
            // `scrollPulse` (the toolbar cannot reach this proxy); scrolling
            // to the live bottom happens here. An explicit jump is worth
            // animating.
            .onChange(of: scrollPulse) { _, _ in
                guard followingLatest, let last = model.transcript.last else { return }
                scrollToLive(last.id, rows: model.transcript, proxy: proxy, animate: true)
            }
            // P0-B: jumps to the active find match (the find bar sits above
            // this ScrollView and cannot reach the proxy).
            .onChange(of: findScrollPulse) { _, _ in
                guard let target = findTargetRowID else { return }
                let blockID = transcriptBlockID(containing: target, rows: model.transcript)
                if reduceMotion { proxy.scrollTo(blockID, anchor: .center) }
                else { withAnimation(.snappy) { proxy.scrollTo(blockID, anchor: .center) } }
            }
            // P0-B: keep matches fresh while the transcript grows (or the
            // bounded display window trims) under a live query.
            .onChange(of: model.transcript.last?.id) { _, _ in
                guard findActive,
                      !findQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                recomputeFind(model, resetIndex: false)
            }
        }
        .scrollDismissesKeyboard(.interactively)
    }

    // MARK: Composer (V2 — surface bar, flat pale-cyan circular send button)

    /// R10-T3 — `@file:`/`@folder:` reference chips under a transcript
    /// row. Each chip deep-links into the Projects browser. The chips
    /// live OUTSIDE the combined bubble element (a11y discipline).
    @ViewBuilder
    private func fileRefChips(_ row: ConversationRow) -> some View {
        let refs = Self.fileRefs(in: row.text)
        if !refs.isEmpty {
            HStack(spacing: 6) {
                ForEach(refs, id: \.self) { ref in
                    fileRefChip(ref, row: row)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: 420, alignment: row.kind == .user ? .trailing : .leading)
            .padding(.top, 2)
        }
    }

    /// One tap-through `@file:` chip under a user transcript row.
    @ViewBuilder
    private func fileRefChip(_ ref: FileRef, row: ConversationRow) -> some View {
        NavigationLink(value: FleetScreen.projects(route.gatewayID, profile: route.profileSlug, focusPath: ref.displayPath)) {
            chipLabelBody(ref)
        }
        .buttonStyle(.fleetPressable)
        .accessibilityLabel("Browse \(ref.displayPath)")
        .accessibilityIdentifier("fleet.conversation.fileref.\(ref.index)")
    }

    /// The chip capsule label body.
    private func chipLabelBody(_ ref: FileRef) -> some View {
        Label(ref.displayPath, systemImage: "doc")
            .font(FleetTheme.monoCaptionFont)
            .foregroundStyle(theme.highlight)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(theme.surfaceElevated, in: Capsule())
            .overlay(
                Capsule().strokeBorder(theme.highlight.opacity(0.35), lineWidth: 1))
    }

    /// One `@file:` / `@folder:` reference found in message text.
    struct FileRef: Hashable {
        let ref: String
        let displayPath: String
        let index: Int
    }

    /// Extract `@file:` / `@folder:` refs from message text (the T1
    /// attachment vocabulary; `@url:`/`@git:` etc. are not paths).
    static func fileRefs(in text: String) -> [FileRef] {
        var results: [FileRef] = []
        var scanner = Substring(text)
        while let atRange = scanner.range(of: "@") {
            let tail = scanner[atRange.upperBound...]
            guard let colon = tail.firstIndex(of: ":") else { break }
            let kind = String(tail[..<colon])
            guard kind == "file" || kind == "folder" else {
                scanner = tail
                continue
            }
            let path = tail[tail.index(after: colon)...]
            let pathEnd = path.firstIndex(where: { $0.isWhitespace || $0 == ")" || $0 == "]" }) ?? path.endIndex
            let value = String(path[..<pathEnd])
            guard !value.isEmpty else {
                scanner = path
                continue
            }
            results.append(FileRef(ref: "@\(kind):\(value)", displayPath: value, index: results.count))
            scanner = path[pathEnd...]
        }
        return results
    }

    /// Issue #215: the composer is a nominal view (`ConversationComposer`) so
    /// this screen's body never inlines its value or its generic type; the
    /// toolbelt shares the header's chip state and stays here.
    private func composer(_ model: ConversationViewModel) -> some View {
        VStack(spacing: 0) {
            ConversationComposer(
                model: model,
                environment: environment,
                route: route,
                composerText: $composerText,
                composerFocused: $composerFocused,
                showingAddActions: $showingAddActions,
                showingReasoningSlider: $showingReasoningSlider,
                previewingAttachment: $previewingAttachment,
                isResolvingPickedAttachment: isResolvingPickedAttachment,
                onSubmit: { Task { await submit(model) } })
            // Scrollable chip zone: model · working folder · profile ·
            // context — the r9 TOOLBELT, docked UNDER the composer (moved
            // from the header in r9; actions live next to the input they
            // affect). DEV14: chips cap + truncate (full values stay in the
            // accessibility value) and the strip scrolls from the LEADING
            // edge when it still overflows. The zone is no longer hidden at
            // accessibility sizes — the ⋯ menu never carried model/folder/
            // profile, so hiding it made them unreachable; instead the
            // chips' own type size is capped (see `ConversationToolbelt`).
            ConversationToolbelt(
                model: model,
                showingModelPicker: $showingModelPicker,
                showingReasoningSlider: $showingReasoningSlider,
                showingContextBreakdown: $showingContextBreakdown,
                showingWorkingFolder: $showingWorkingFolder,
                showingDossier: $showingDossier)
        }
        // r6: the composer floats on the canvas — no full-width surface
        // band, no top hairline (the de-glass contract).
        .background(theme.background.ignoresSafeArea())
        .onChange(of: composerText) { _, newValue in
            model.updateSlashSuggestions(for: newValue)
            persistDraft(newValue)
        }
    }

    /// Assistant-reply actions are user-initiated network operations; any
    /// unsupported gateway or failed request stays visible and dismissible.
    private func replyActionErrorBanner(_ model: ConversationViewModel, message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(FleetTheme.statusDestructive)
            Text(message)
                .font(.caption)
                .foregroundStyle(theme.textPrimary)
                .lineLimit(3)
            Spacer(minLength: 0)
            Button {
                model.clearReplyActionError()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(theme.textSecondary)
            }
            .accessibilityLabel("Dismiss reply action error")
        }
        .padding(.horizontal, FleetTheme.spacingLg)
        .padding(.vertical, 6)
        .background(theme.surfaceElevated)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("fleet.conversation.reply-action.error")
    }


    /// Stage a camera photo as a JPEG (scaled to `photoMaxLongSide`).
    private func stageCameraPhoto(_ image: UIImage, model: ConversationViewModel) async {
        defer { isResolvingPickedAttachment = false }
        guard let jpeg = CapturedAttachmentEncoder.photoJPEG(image) else {
            model.reportAttachmentNotice("The photo could not be prepared. Try taking it again.")
            return
        }
        await model.stageAttachment(
            name: CapturedAttachmentRules.photoFilename(at: Date()),
            mime: "image/jpeg",
            byteCount: jpeg.count,
            loadBytes: { jpeg })
    }

    /// Stage scanned pages as one PDF. A scan longer than the gateway's page
    /// limit keeps its first pages and says so in the composer banner.
    private func stageScannedDocument(_ pages: [UIImage], model: ConversationViewModel) async {
        defer { isResolvingPickedAttachment = false }
        guard let pdf = CapturedAttachmentEncoder.scanPDF(pages) else {
            model.reportAttachmentNotice("The scan could not be prepared. Try scanning again.")
            return
        }
        await model.stageAttachment(
            name: CapturedAttachmentRules.scanFilename(at: Date()),
            mime: "application/pdf",
            byteCount: pdf.count,
            loadBytes: { pdf })
        if model.attachmentError == nil,
           let notice = CapturedAttachmentRules.scanLimitNotice(captured: pages.count) {
            model.reportAttachmentNotice(notice)
        }
    }

    /// Load picked photo bytes (the gateway image allowlist: PNG/JPEG/GIF/
    /// WebP/BMP) and stage them. HEIC/other camera formats convert to JPEG
    /// via ImageIO first (the vision pipeline can't read them, cli.py:3954);
    /// unconvertible data fails honestly pre-upload.
    private func loadPickedPhoto(_ item: PhotosPickerItem, model: ConversationViewModel) async {
        defer { isResolvingPickedAttachment = false }
        let data: Data
        do {
            guard let loaded = try await item.loadTransferable(type: PickedAttachmentData.self),
                  !loaded.data.isEmpty else {
                await model.stageAttachment(
                    name: "photo", mime: nil, byteCount: 0,
                    loadBytes: { throw AttachmentStagingError.rpcFailed("photo could not be read — choose it again") })
                return
            }
            data = loaded.data
        } catch {
            await model.stageAttachment(
                name: "photo.bin", mime: nil, byteCount: 0,
                loadBytes: { throw error })
            return
        }
        if let ext = AttachmentStagingRules.sniffedImageExtension(bytes: data) {
            let stamp = Int(Date.now.timeIntervalSince1970)
            await model.stageAttachment(
                name: "photo_\(stamp).\(ext)",
                mime: nil,
                byteCount: data.count,
                loadBytes: { data })
        } else if let jpeg = Self.cameraDataAsJPEG(data) {
            let stamp = Int(Date.now.timeIntervalSince1970)
            await model.stageAttachment(
                name: "photo_\(stamp).jpg",
                mime: nil,
                byteCount: jpeg.count,
                loadBytes: { jpeg })
        } else {
            await model.stageAttachment(
                name: "photo.unsupported", mime: nil, byteCount: data.count,
                loadBytes: { throw AttachmentStagingError.unsupportedImageFormat(name: "photo") })
        }
    }

    /// HEIC/RAW → JPEG via ImageIO (device photos default to HEIC; the
    /// gateway's image pipeline accepts PNG/JPEG/GIF/WebP/BMP only).
    private static func cameraDataAsJPEG(_ data: Data) -> Data? {
        guard let size = BoundedImageDecoder.pixelSize(of: data),
              BoundedImageDecoder.isWithinBudget(width: size.width, height: size.height),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImageFromSource(destination, source, 0, [
            kCGImageDestinationLossyCompressionQuality: 0.85,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// Load a picked file URL (PDF or any type) via security-scoped access.
    private func loadPickedFile(_ url: URL, model: ConversationViewModel) async {
        defer { isResolvingPickedAttachment = false }
        let gotAccess = url.startAccessingSecurityScopedResource()
        defer { if gotAccess { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
        do {
            // Pre-upload guard on the real size before reading the bytes. An
            // unreadable size fails closed (it never defaults to "small"), and
            // the read itself is bounded so a file that grows cannot slip past.
            let size = try BoundedPickedFile.size(of: url)
            await model.stageAttachment(
                name: name,
                mime: mime,
                byteCount: size,
                loadBytes: {
                    do {
                        return try BoundedPickedFile.read(url, limit: AttachmentStagingRules.clientCapBytes)
                    } catch let error as BoundedPickedFile.TooLarge {
                        throw AttachmentStagingError.fileTooLarge(
                            name: name, sizeBytes: error.sizeBytes,
                            capBytes: AttachmentStagingRules.clientCapBytes)
                    }
                })
        } catch {
            await model.stageAttachment(
                name: name, mime: mime, byteCount: 0,
                loadBytes: { throw error })
        }
    }

    // MARK: Draft persistence (P0.4a)

    /// The durable session id the draft is keyed on: the id this screen was
    /// opened with, else (new chat) the one the open resolved. Nil until known.
    private var draftSessionID: String? {
        sessionID ?? viewModel?.resolvedSessionID
    }

    /// Apply the saved draft once, without clobbering text already typed.
    private func restoreDraftIfNeeded() {
        guard !draftRestored, let draftID = draftSessionID else { return }
        draftRestored = true
        if composerText.isEmpty {
            composerText = environment.conversationDrafts.draft(route: route, sessionID: draftID)
        } else {
            persistDraft(composerText)
        }
    }

    private func persistDraft(_ text: String) {
        guard draftRestored, let draftID = draftSessionID else { return }
        // Skip echoes of the restore itself so merely opening a conversation
        // does not refresh the draft's age.
        guard text != environment.conversationDrafts.draft(route: route, sessionID: draftID) else { return }
        environment.conversationDrafts.scheduleSave(text, route: route, sessionID: draftID)
    }

    /// DEV19 AX5: chrome glyph frames (header back/menu, composer plus/mic/
    /// send) scale with Dynamic Type up to this side, so at the largest
    /// sizes the composer field and header identity keep their room.
    static let maxChromeGlyph: CGFloat = 56
    @ScaledMetric(relativeTo: .title) private var latestChevronSize: CGFloat = 30

    private func submit(_ model: ConversationViewModel) async {
        guard model.phase == .ready,
              !composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.pendingAttachments.isEmpty else { return }
        followingLatest = true
        let text = composerText
        sendPulse += 1
        if await model.send(text) {
            // P0.4a: cleared ONLY on a successful send; a failed send keeps
            // both the composer text and its persisted draft.
            if let draftID = draftSessionID {
                environment.conversationDrafts.clear(route: route, sessionID: draftID)
            }
            // A prefill directive (e.g. /undo) REPLACES the draft instead of
            // clearing: adopted synchronously here so the composer's clear
            // can never race the onChange path.
            if let prefill = model.consumePrefill() {
                composerText = prefill
                composerFocused = true
            } else {
                composerText = ""
            }
        }
    }

    /// B87 follow-up: shown instead of `unavailable` while there is still
    /// something to wait on (fleet hydration settling, or this route's
    /// gateway not having answered yet) — `openTrigger` retries VM creation
    /// the moment either changes, so this is never the terminal state.
    private var loadingPlaceholder: some View {
        VStack(spacing: FleetTheme.spacingMd) {
            ProgressView()
            Text("Opening conversation…")
                .font(FleetTheme.secondaryFont)
                .foregroundStyle(theme.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("fleet.conversation.loading")
    }

    private var unavailable: some View {
        ContentUnavailableView {
            Label {
                Text("Conversation Unavailable")
            } icon: {
                Image(systemName: "text.bubble")
                    .foregroundStyle(theme.textSecondary)
            }
        } description: {
            Text(isGatewayPresent
                ? "Fleet can't open this conversation right now. Reconnect to the gateway and try again."
                : "This conversation's gateway is no longer in your fleet.")
        } actions: {
            // B87 follow-up: the compact in-canvas header (with its own back
            // control) never mounts in this state, and the system nav bar's
            // back button depends on the platform default rendering one —
            // an explicit, always-present way out so the screen is never a
            // dead end.
            Button("Go Back") { dismiss() }
                .accessibilityIdentifier("fleet.conversation.unavailable.back")
        }
        .accessibilityIdentifier("fleet.conversation.unavailable")
    }
}

/// P0-8: collapsible, dimmed reasoning block for assistant rows. The summary
/// header (chevron + "Reasoning") is always visible; the reasoning text is
/// expanded while its turn is streaming so live reasoning stays visible, and
/// collapsed by default for completed turns (it is auxiliary, not the reply).
private struct ReasoningDisclosure: View {
    @Environment(\.fleetTheme) private var theme
    /// Build 46: the completed-turn default comes from the persisted
    /// reasoning-presentation preference (Settings → Conversation).
    @AppStorage(ReasoningPresentationPreference.storageKey)
    private var defaultPreferenceRaw = ReasoningPresentationPreference.collapsed.rawValue
    let text: String
    let isStreaming: Bool

    init(text: String, isStreaming: Bool = false) {
        self.text = text
        self.isStreaming = isStreaming
    }

    private var preference: ReasoningPresentationPreference {
        ReasoningPresentationPreference(rawValue: defaultPreferenceRaw) ?? .collapsed
    }

    @State private var expansionState = ReasoningExpansionState()

    var body: some View {
        VStack(alignment: .leading, spacing: FleetTheme.spacingXs) {
            Button {
                expansionState.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: expansionState.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.textSecondary)
                    Text("Reasoning")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.textSecondary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Reasoning, \(expansionState.isExpanded ? "expanded" : "collapsed")")
            .accessibilityHint("Double tap to \(expansionState.isExpanded ? "collapse" : "expand") reasoning")
            .accessibilityIdentifier("fleet.conversation.reasoning.toggle")
            if expansionState.isExpanded {
                Text(text)
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.background, in: RoundedRectangle(cornerRadius: FleetTheme.radiusRow))
        .onAppear {
            // Completed-turn default from the persisted preference; a live
            // stream immediately re-asserts visibility below.
            if !isStreaming { expansionState.applyDefault(preference) }
        }
        .onChange(of: defaultPreferenceRaw) { _, _ in
            if !isStreaming { expansionState.applyDefault(preference) }
        }
        .onChange(of: isStreaming) { _, nowStreaming in
            // Keep live reasoning visible while the turn streams; auto-
            // collapse when the turn completes. Streaming wins over the
            // preference (live reasoning is the reply being written), but
            // never clears a manual override made during the stream.
            if nowStreaming {
                expansionState.expandForStreaming()
            } else if !expansionState.hasUserOverride {
                expansionState.applyDefault(preference)
            }
        }
    }
}

/// FB5 (Build 90 feedback #5 — "Too much room for tool calling." / "It
/// should look more a chat than technical reporting."): one compact,
/// chat-like row for a whole run of COMPLETED tool activity
/// (`ToolActivityGrouping`), rendered instead of one full-height card per
/// tool call. Tap discloses exactly the SAME per-tool content the
/// uncollapsed transcript already shows (`FleetToolActivityView` /
/// `ReasoningDisclosure`, reused unchanged) — nothing newly hidden or
/// newly exposed, only the vertical cost collapsed while idle.
private struct ToolActivityGroupView: View {
    @Environment(\.fleetTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let group: ToolActivityGroup
    @State private var expanded = false

    private var symbolName: String {
        group.isAllSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
    }

    private var tint: Color {
        group.isAllSucceeded ? theme.textSecondary : FleetTheme.statusDestructive
    }

    var body: some View {
        VStack(alignment: .leading, spacing: FleetTheme.spacingXs) {
            Button {
                if reduceMotion {
                    expanded.toggle()
                } else {
                    withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: FleetTheme.spacingXs) {
                    Image(systemName: symbolName)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(tint)
                    // Dynamic Type: wraps freely, never truncates the count.
                    Text(group.summaryLine)
                        .font(.footnote)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: FleetTheme.spacingXs)
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.textSecondary)
                }
                .frame(minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // A single combined VoiceOver element: the group reads as ONE
            // stop ("Used 4 tools: terminal, memory, and 2 more."), the hint
            // carries the disclosure affordance, and the value announces
            // expanded/collapsed — never the per-tool chatter underneath
            // until the reader asks for it.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(group.accessibilitySummary)
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint("Double-tap to \(expanded ? "hide" : "show") details")
            .accessibilityIdentifier("conversation.toolGroup.\(group.id)")

            if expanded {
                VStack(alignment: .leading, spacing: FleetTheme.spacingSm) {
                    ForEach(group.rows, id: \.id) { row in
                        if row.kind == .tool {
                            FleetToolActivityView(title: row.text, detail: row.detail, risk: row.toolRisk)
                        } else {
                            // An absorbed completed-reasoning aside — same
                            // presentation as an inline assistant Reasoning
                            // block.
                            ReasoningDisclosure(text: row.detail ?? "")
                        }
                    }
                }
                .accessibilityIdentifier("conversation.toolGroup.\(group.id).detail")
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(theme.surface, in: RoundedRectangle(cornerRadius: FleetTheme.radiusRow))
    }
}

/// One transcript row (U6 Gold Fleet re-skin): user bubbles are right-aligned
/// magenta-gradient capsules; assistant replies are left-aligned surface
/// cards; timestamps render under each bubble (caption2 secondary) whenever
/// the row carries one.
/// GitHub #107: soft caret marking the actively streaming assistant text. A
/// 2pt bar at the body line height, fading gently; static under Reduce Motion.
private struct StreamingCaret: View {
    @Environment(\.fleetTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var lineHeight: CGFloat = 20
    @State private var dimmed = false

    var body: some View {
        RoundedRectangle(cornerRadius: 1, style: .continuous)
            .fill(theme.textSecondary)
            .frame(width: 2, height: lineHeight)
            .opacity(dimmed ? 0.25 : 0.9)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) {
                    dimmed = true
                }
            }
            .accessibilityHidden(true)
    }
}

private struct ConversationBubbleView: View {
    @Environment(\.fleetTheme) private var theme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var showingCopyConfirmation = false
    @State private var copyConfirmationResetTask: Task<Void, Never>?
    let row: ConversationRow
    /// Refinement Phase 2: only the last message of a run shows its time
    /// (`ConversationRhythm`); the date lives in the run's separator.
    var showsTimestamp: Bool = true
    /// Card D: needed to retrieve/render inline generated-image artifacts on
    /// the row that cited them. Optional so previews/tests that only exercise
    /// plain bubbles keep working.
    var environment: AppEnvironment? = nil
    /// R10-T2: reaction handlers from the owning view (the bubble owns no
    /// model reference).
    var react: (String) -> Void = { _ in }
    var clear: () -> Void = {}
    /// Stage 1: footer action handlers + state from the owning view. Defaults
    /// keep previews/plain-bubble tests working; nil read-aloud hides the
    /// ellipsis (fail-closed voice wiring).
    var onReadAloud: (() -> Void)? = nil
    var onStopReading: (() -> Void)? = nil
    var onBranch: (() -> Void)? = nil
    var onRetry: (() -> Void)? = nil
    var onSearchWeb: (() -> Void)? = nil
    var isSearchInFlight: Bool = false
    var isReadingThisRow: Bool = false

    /// V4 motion budget: subtle entrance for user bubbles — opacity + a
    /// 0.97 scale settle, ease-out 0.18s. Under Reduce Motion the scale is
    /// dropped (plain opacity cross-fade). Assistant rows stream in text
    /// (their content animates already) — no extra entrance.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var entrance: AnyTransition {
        if reduceMotion {
            AnyTransition.opacity
        } else {
            AnyTransition.opacity.combined(with: .scale(scale: 0.97))
        }
    }

    var body: some View {
        HStack {
            if row.kind == .user { Spacer(minLength: 60) }
            VStack(alignment: row.kind == .user ? .trailing : .leading, spacing: FleetTheme.spacingXs) {
                bubbleContent
                    // Dogfood r7 (decision 2): the width cap is USER-ONLY
                    // (the capsule stays compact); assistant output spans
                    // the full content width like ChatGPT/Hermex.
                    .frame(maxWidth: row.kind == .user ? 420 : (row.kind == .assistant ? .infinity : nil),
                           alignment: row.kind == .user ? .trailing : .leading)
                if let reactions = row.reactions, !reactions.isEmpty {
                    reactionChips(reactions)
                }
                if let timestampText {
                    // V3: timestamps are telemetry — mono caption.
                    Text(timestampText)
                        .font(FleetTheme.monoCaptionFont)
                        .foregroundStyle(theme.textSecondary)
                }
                if showingCopyConfirmation {
                    Text("Copied")
                        .font(FleetTheme.monoCaptionFont)
                        .foregroundStyle(theme.textSecondary)
                        .accessibilityIdentifier("fleet.conversation.row.\(row.id).copied")
                        .accessibilityAddTraits(.updatesFrequently)
                }
                // Stage 1: action footer on COMPLETED assistant replies only
                // (policy gate — streaming/failed/empty rows never render
                // it, so it can never overlap live turns or placeholders).
                if AssistantReplyFooterPolicy.showsFooter(
                    kind: row.kind, text: row.text, isStreaming: row.isStreaming, isFailed: row.isFailed
                ) {
                    AssistantReplyFooter(
                        text: row.text,
                        react: { emoji in react(emoji) },
                        ownReaction: row.reactions?.first(where: { $0.author == "user" })?.emoji,
                        onBranch: onBranch,
                        onRetry: onRetry,
                        onSearchWeb: onSearchWeb,
                        isSearchInFlight: isSearchInFlight,
                        readAloud: onReadAloud,
                        stopReading: onStopReading,
                        isReading: isReadingThisRow,
                        idNamespace: "fleet.conversation.footer.\(row.id)"
                    )
                }
            }
            // B87 fix round 2: the design intent (r7 decision 2, above) is
            // that assistant output spans the FULL content width, like
            // ChatGPT/Hermex — it should never share the row with a
            // trailing spacer at all. Tool/status/system/error rows keep
            // their existing trailing spacer (unchanged card-width look);
            // only `.assistant` drops it. `.layoutPriority(1)` stays as a
            // defensive backstop for those remaining kinds, where the
            // message column can still be exactly as flexible
            // (`.frame(maxWidth: .infinity)`) as their trailing spacer.
            .layoutPriority(1)
            // DEV14: assistant rows claim the full content width and align
            // leading in EVERY state (streaming, expanded, collapsed, final,
            // cancelled). Without this the column shrink-wrapped to the
            // reasoning block's intrinsic width and the row's position moved
            // as content streamed in / the block collapsed on completion.
            .frame(maxWidth: row.kind == .assistant ? .infinity : nil, alignment: .leading)
            if row.kind != .user && row.kind != .assistant { Spacer(minLength: 60) }
        }
        .transition(row.kind == .user ? entrance : .identity)
        // R10-T2: long-press Tapback menu — small palette + Clear. Only
        // user/assistant rows are reactable (tool/status/system rows are
        // not addressable on the wire). r7: the FLAT assistant row has no
        // bubble fill, so a glyph-landing long-press can be claimed by the
        // text system before the menu fires — the ASSISTANT row attaches
        // its menu to a CLEAR BACKGROUND HOST covering the row (the Hermex
        // #208 pattern, SwiftUI-light form): the host owns the interaction,
        // text stays selectable where it renders, nothing is painted. The
        // USER row keeps the direct attachment — its capsule fill is the
        // proven press target (measured: a host behind the capsule loses).
        .background(
            Group {
                if row.kind == .assistant {
                    Color.clear
                        .contentShape(Rectangle())
                        .contextMenu { reactionMenu }
                }
            }
        )
        .contextMenu { if row.kind != .assistant { reactionMenu } }
        // Rich assistant content contains links, code-copy controls, lists,
        // and tables. Keep those descendants independently reachable while
        // preserving the existing single-element semantics for user/status/
        // system/error bubbles. Tool content already used containment.
        .accessibilityElement(children: row.kind == .tool || (row.kind == .assistant && !row.isFailed) ? .contain : .combine)
        // P2-7: expose speaker + content semantics and live turn state to
        // assistive tech. A contained assistant row supplies speaker context
        // on the parent without hiding its interactive descendants.
        .accessibilityLabel(row.accessibilityLabel)
        .accessibilityValue(row.accessibilityValue)
        .accessibilityIdentifier("fleet.conversation.row.\(row.id)")
    }

    /// R10-T2: the long-press context menu (palette + Clear reaction).
    @ViewBuilder
    private var reactionMenu: some View {
        if row.kind == .user || row.kind == .assistant {
            if !row.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button {
                    copyVisibleMessage()
                } label: {
                    Label("Copy Message", systemImage: "doc.on.doc")
                }
                .accessibilityIdentifier("fleet.conversation.reaction.copy")
            }
            ForEach(MessageReactionPalette.standard.emojis, id: \.self) { emoji in
                Button {
                    react(emoji)
                } label: {
                    Text(emoji)
                }
                .accessibilityLabel("React \(emoji)")
                .accessibilityIdentifier("fleet.conversation.reaction.palette.\(emoji)")
            }
            if row.reactions?.contains(where: { $0.author == "user" }) == true {
                Button(role: .destructive) {
                    clear()
                } label: {
                    Label("Clear Reaction", systemImage: "xmark.circle")
                }
                .accessibilityIdentifier("fleet.conversation.reaction.clear")
            }
        }
    }

    private func copyVisibleMessage() {
        // Copy exactly the visible row's raw text, including Markdown and
        // intentional surrounding whitespace.
        UIPasteboard.general.string = row.text
        withAnimation(reduceMotion ? nil : .easeIn(duration: 0.15)) { showingCopyConfirmation = true }
        UIAccessibility.post(notification: .announcement, argument: "Message copied")
        copyConfirmationResetTask?.cancel()
        copyConfirmationResetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { showingCopyConfirmation = false }
        }
    }

    /// R10-T2: reactions rendered under the bubble — one chip per author
    /// (the per-author single-reaction semantics), own emoji emphasized.
    private func reactionChips(_ reactions: [MessageReaction]) -> some View {
        HStack(spacing: 4) {
            ForEach(reactions) { reaction in
                Text(reaction.emoji)
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        theme.surfaceElevated,
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            reaction.author == "user"
                                ? theme.highlight.opacity(0.5)
                                : theme.border,
                            lineWidth: 1)
                    )
                    .accessibilityLabel(
                        reaction.author == "user"
                            ? "Your reaction \(reaction.emoji)"
                            : "Reaction \(reaction.emoji)")
                    .accessibilityIdentifier("fleet.conversation.reaction.chip.\(reaction.emoji)")
            }
        }
        .accessibilityElement(children: .contain)
    }

    /// U6: timestamp under the bubble — rendered only when the gateway
    /// stamped the row (persisted history); live unstamped rows omit it
    /// rather than fabricate a time.
    private var timestampText: String? {
        guard showsTimestamp,
              row.kind == .user || row.kind == .assistant,
              let timestamp = row.timestamp else { return nil }
        return ConversationRhythm.timeText(timestamp)
    }

    @ViewBuilder
    private var bubbleContent: some View {
        switch row.kind {
        case .user:
            // Dogfood r6 (G2, supersedes V3 Direction A per owner approval
            // 2026-09-19): NEUTRAL user capsule — ChatGPT/Hermex pattern.
            // neutralFill (the proven per-appearance token), normal label
            // ink, no accent hairline: the accent belongs to interactive
            // chrome (send pill, links), not message content.
            Text(row.text)
                .font(.body)
                .foregroundStyle(theme.textPrimary)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    FleetTheme.neutralFill,
                    in: RoundedRectangle(cornerRadius: FleetTheme.radiusBubble, style: .continuous)
                )
        case .assistant:
            VStack(alignment: .leading, spacing: 4) {
                if let detail = row.detail, !detail.isEmpty {
                    // P0-8: reasoning renders as a DISTINCT collapsible,
                    // dimmed block — never merged into the assistant text.
                    ReasoningDisclosure(text: detail, isStreaming: row.isStreaming)
                }
                if row.isFailed {
                    // A failed assistant row is an existing error surface;
                    // keep its visual treatment and literal error copy.
                    Text(row.text)
                        .font(.body)
                        .foregroundStyle(FleetTheme.statusDestructive)
                        .textSelection(.enabled)
                } else if row.text.isEmpty, row.isStreaming {
                    // DEV14: no in-row placeholder or dots. The turn-level
                    // "Working for Ns" indicator (`workingIndicator`) is the
                    // ONE pending-operation indicator for the whole turn;
                    // a second set of dots under Reasoning duplicated it.
                    EmptyView()
                } else {
                    AssistantRichTextView(
                        markdown: row.text,
                        isStreaming: row.isStreaming,
                        identity: row.id)
                    // GitHub #107: trailing soft caret on the streaming row
                    // only; removed with `isStreaming` when the turn ends.
                    if row.isStreaming {
                        StreamingCaret()
                    }
                }
            }
            // Dogfood r7 (decision 1, ChatGPT/Hermex parity): the assistant
            // output is FLAT — no capsule. No fill, no border, no wrapper
            // padding: markdown renders directly on the canvas at full
            // content width; only EMBEDDED content draws surfaces (r6 code
            // cards, artifacts). Pinned by the hosted chrome guard.
            //
        case .tool:
            VStack(alignment: .leading, spacing: FleetTheme.spacingSm) {
                FleetToolActivityView(title: row.text, detail: row.detail, risk: row.toolRisk)
                // Card E: the branded indeterminate animation while the
                // gateway has VERIFIED an in-flight image_generate call. The
                // terminal states render nothing here (the artifact slot or
                // the chip above tells the outcome) — and the cross-fade
                // hands the space cleanly to the delivered image.
                if row.generationActivity?.isGenerating == true {
                    FleetWingGenerationView(identifier: row.id)
                        .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.98, anchor: .topLeading)))
                }
                // Card D: generated-image artifacts render in the CITING row's
                // bubble — the row whose result named them (never a positional
                // guess). Retrieval + dedupe live in the shared store.
                if let environment, let artifacts = row.artifacts, !artifacts.isEmpty {
                    ForEach(artifacts, id: \.self) { reference in
                        ConversationArtifactView(
                            reference: reference,
                            environment: environment,
                            identifier: "\(row.id).\(reference.name)")
                            .transition(reduceMotion ? .identity : .opacity)
                    }
                }
            }
            // Card E: the lifecycle swap (animation ⇄ delivered artifact) is
            // one animated handoff; under Reduce Motion both transitions are
            // `.identity` and the animations are nil — an instant, motionless
            // swap.
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: row.generationActivity)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.24), value: row.artifacts)
        case .status, .system:
            Text(row.text)
                .font(.caption)
                .foregroundStyle(theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .error:
            Label(row.text, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(FleetTheme.statusDestructive)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

#if DEBUG
#Preview("Empty conversation") {
    NavigationStack {
        ConversationView(
            environment: AppEnvironment(
                registry: PreviewRegistry(),
                roster: PreviewRoster(),
                cache: try! SwiftDataCacheStore.makeInMemory(),
                sessionList: PreviewSessionList(),
                connectionFactory: { gateway, _ in PreviewConnection(gatewayID: gateway.id) },
                conversationFactory: { gateway, _ in PreviewConversationSession(gatewayID: gateway.id) },
                health: PreviewHealthAccumulator()
            ),
            route: Route(
                gatewayID: GatewayID(rawValue: "workstation"),
                profileSlug: ProfileSlug(rawValue: "default")
            ),
            sessionID: nil
        )
    }
}

// MARK: - Preview seams (DEBUG only, no transport import)

private struct PreviewConnection: GatewayConnectivityProviding {
    let gatewayID: GatewayID
    var status: GatewayStatus { .offline }
    func adoptedReady() async -> GatewayReadyAdoption? { nil }
    func connect() async throws {}
    func disconnect() async {}
    func currentGateway() async -> FleetGateway {
        FleetGateway(id: gatewayID, displayName: gatewayID.rawValue, endpoint: nil)
    }
}

private struct PreviewRegistry: GatewayRegistryManaging {
    func allGateways() async -> [FleetGateway] { [] }
    func gateway(for id: GatewayID) async -> FleetGateway? { nil }
    func addGateway(_ registration: GatewayRegistration) async throws -> FleetGateway {
        // The registration id is optional (derived from endpoint in the real
        // service); for the DEBUG preview, synthesize a stable display key.
        FleetGateway(
            id: registration.id ?? GatewayID(rawValue: "preview-\(registration.displayName)"),
            displayName: registration.displayName,
            endpoint: registration.endpoint
        )
    }
    func updateGateway(_ id: GatewayID, edits: GatewayEdit) async throws -> FleetGateway {
        FleetGateway(id: id, displayName: "preview", endpoint: nil)
    }
    func removeGateway(_ id: GatewayID) async throws {}
    func testConnection(to id: GatewayID) async throws -> GatewayTestResult {
        GatewayTestResult(status: .offline)
    }
    func saveCredential(_ credential: GatewayCredential, for id: GatewayID) async throws {}
    func clearCredential(for id: GatewayID) async throws {}
    func hasCredential(for id: GatewayID) async -> Bool { false }
}

private struct PreviewRoster: FleetRosterProviding {
    func refreshRoster() async -> FleetRosterSnapshot {
        FleetRosterSnapshot()
    }
}

private struct PreviewSessionList: SessionListProviding {
    func fetchSessions(for route: Route, limit: Int) async throws -> [SessionSummary] { [] }
}

/// H2 preview seam: inert health accumulator (no transport, no persistence).
private struct PreviewHealthAccumulator: ConnectionHealthAccumulating {
    func record(_ event: ConnectionHealthEvent, for gatewayID: GatewayID) async {}
    func snapshot() async -> [GatewayID: GatewayHealthStats] { [:] }
    func stats(for gatewayID: GatewayID) async -> GatewayHealthStats? { nil }
    func rehydrate(gatewayIDs: [GatewayID]) async {}
    func forget(gatewayID: GatewayID) async {}
}

private struct PreviewConversationSession: ConversationSessionProviding {
    let gatewayID: GatewayID
    var status: GatewayStatus { .offline }
    func adoptedReady() async -> GatewayReadyAdoption? { nil }
    func connect() async throws {}
    func disconnect() async {}
    func currentGateway() async -> FleetGateway {
        FleetGateway(id: gatewayID, displayName: gatewayID.rawValue, endpoint: nil)
    }
    func reauthenticate() async throws {}
    var conversation: any ConversationProviding {
        PreviewConversation()
    }
    var replay: any ReplayProviding { PreviewReplay(gatewayID: gatewayID) }
    var history: any SessionHistoryProviding { PreviewHistory(gatewayID: gatewayID) }
}

private struct PreviewConversation: ConversationProviding {
    func createSession(title: String?, profile: String?, model: String?, provider: String?, cols: Int?) async throws -> ConversationSession {
        ConversationSession(sessionID: "preview")
    }
    func resumeSession(sessionID: String, lastEventID: Int? = nil, profile: String? = nil) async throws -> ConversationSession {
        ConversationSession(sessionID: sessionID)
    }
    func submitPrompt(sessionID: String, text: String) async throws -> PromptSubmission {
        PromptSubmission(status: "streaming")
    }
    func interrupt(sessionID: String) async throws -> InterruptResult {
        InterruptResult(status: "interrupted")
    }
    var events: AsyncStream<ConversationEvent> {
        AsyncStream { _ in }
    }
    func resumeEvents(since lastEventID: Int, sessionID: String) async throws -> [ConversationEvent] {
        [] // preview never gaps
    }
}

private struct PreviewReplay: ReplayProviding {
    let gatewayID: GatewayID
    func watermarks() async -> [SessionEventWatermark] { [] }
    func replayAfterReconnect() async throws -> [ReplayOutcome] { [.nothingToReplay] }
}

private struct PreviewHistory: SessionHistoryProviding {
    let gatewayID: GatewayID
    func fetchSessionHistory(sessionID: String) async throws -> SessionHistory {
        SessionHistory(sessionID: sessionID, count: 0, messages: [])
    }
    func fetchSessionStatus(sessionID: String) async throws -> SessionStatus {
        SessionStatus.parse(output: "Session ID: \(sessionID)")
    }
}
#endif
