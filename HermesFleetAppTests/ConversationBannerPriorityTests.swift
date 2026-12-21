import XCTest
import FleetCore
@testable import FleetUI

/// Dogfood top-space fix — banner selection policy unit tests.
///
/// The compact conversation chrome renders exactly ONE banner; these tests
/// pin the priority ladder (authRequired > disconnected > failed >
/// progress > informational), the preserved copy, and the streaming-phase
/// notice suppression that the old stacked implementation carried.
@MainActor
final class ConversationBannerPriorityTests: XCTestCase {

    private func select(
        phase: ConversationViewModel.Phase,
        integrityNotice: String? = nil,
        replayNotice: String? = nil,
        hydratedFromCache: Bool = false,
        historyLoadError: String? = nil,
        errorMessage: String? = nil,
        historyMayBeIncomplete: Bool = false,
        openTimedOut: Bool = false
    ) -> ConversationBanner? {
        ConversationBannerSelector.select(
            phase: phase,
            integrityNotice: integrityNotice,
            replayNotice: replayNotice,
            hydratedFromCache: hydratedFromCache,
            historyLoadError: historyLoadError,
            errorMessage: errorMessage,
            historyMayBeIncomplete: historyMayBeIncomplete,
            openTimedOut: openTimedOut
        )
    }

    /// A timed-out open replaces the progress spinner in every state the open
    /// can still be in, and never masks a terminal failure.
    func testTimedOutOpenReplacesSpinnerAndKeepsTerminalStates() {
        for phase: ConversationViewModel.Phase in [.idle, .opening, .connecting, .reconnecting, .ready] {
            XCTAssertEqual(select(phase: phase, openTimedOut: true)?.kind, .timedOut, "\(phase)")
        }
        XCTAssertEqual(select(phase: .opening, openTimedOut: false)?.kind, .opening)
        XCTAssertEqual(select(phase: .disconnected, openTimedOut: true)?.kind, .disconnected)
        XCTAssertEqual(select(phase: .authRequired, openTimedOut: true)?.kind, .authRequired)
        XCTAssertEqual(select(phase: .failed("boom"), openTimedOut: true)?.kind, .failed)
        XCTAssertFalse(ConversationBannerKind.timedOut.showsSpinner)
    }

    func testIncompleteHistoryNoticeStaysVisibleWhileStreaming() {
        XCTAssertNil(select(phase: .streaming, integrityNotice: "skipped"),
                     "ordinary integrity notices stay hidden mid-turn")
        let banner = select(phase: .streaming, integrityNotice: "History may be incomplete", historyMayBeIncomplete: true)
        XCTAssertEqual(banner?.kind, .integrity)
        XCTAssertEqual(banner?.text, "History may be incomplete")
    }

    // MARK: - Priority ladder

    func testAuthRequiredOutranksEverything() {
        let banner = select(
            phase: .authRequired,
            integrityNotice: "integrity",
            replayNotice: "replay",
            historyLoadError: "history error",
            errorMessage: "auth exploded"
        )
        XCTAssertEqual(banner?.kind, .authRequired)
        XCTAssertEqual(banner?.text, "auth exploded")
    }

    func testDisconnectedOutranksFailedAndInformational() {
        let banner = select(
            phase: .disconnected,
            integrityNotice: "integrity",
            historyLoadError: "history error"
        )
        XCTAssertEqual(banner?.kind, .disconnected)
        XCTAssertEqual(banner?.text, ConversationBannerSelector.disconnectedText)
    }

    /// Session held by another client: plain-language copy, failed-tier
    /// priority (outranks cache/notice context), and no raw RPC wording.
    func testSessionOwnedElsewhereUsesPlainCopyAtFailedPriority() {
        let banner = select(
            phase: .sessionOwnedElsewhere,
            hydratedFromCache: true,
            historyLoadError: nil
        )
        XCTAssertEqual(banner?.kind, .sessionOwnedElsewhere)
        XCTAssertEqual(banner?.kind.priority, .failed)
        XCTAssertEqual(banner?.text, "This session is open on your desktop. Close it there or wait for it to finish, then retry.")
        XCTAssertFalse(banner?.text.contains("4090") ?? true)
        XCTAssertFalse(banner?.text.contains("SESSION_NOT_OWNED") ?? true)
        XCTAssertTrue(ConversationBannerKind.sessionOwnedElsewhere.symbolName == "desktopcomputer")
    }

    func testFailedPhaseShowsDetail() {
        let banner = select(phase: .failed("gateway exploded"))
        XCTAssertEqual(banner?.kind, .failed)
        XCTAssertEqual(banner?.text, "gateway exploded")
    }

    // MARK: - Progress states

    func testProgressStatesRenderTheirExactCopy() {
        XCTAssertEqual(select(phase: .idle)?.kind, .opening)
        XCTAssertEqual(select(phase: .idle)?.text, ConversationBannerSelector.openingText)
        XCTAssertEqual(select(phase: .opening)?.text, ConversationBannerSelector.openingText)
        XCTAssertEqual(select(phase: .connecting)?.text, ConversationBannerSelector.connectingText)
        XCTAssertEqual(select(phase: .reconnecting)?.text, ConversationBannerSelector.reconnectingText)
    }

    func testProgressStatesShowSpinner() {
        XCTAssertTrue(ConversationBannerKind.opening.showsSpinner)
        XCTAssertTrue(ConversationBannerKind.connecting.showsSpinner)
        XCTAssertTrue(ConversationBannerKind.reconnecting.showsSpinner)
        XCTAssertFalse(ConversationBannerKind.disconnected.showsSpinner)
        XCTAssertFalse(ConversationBannerKind.authRequired.showsSpinner)
        XCTAssertFalse(ConversationBannerKind.replay.showsSpinner)
    }

    // MARK: - Settled states (ready/streaming)

    func testReadyWithNoStateRendersNothing() {
        XCTAssertNil(select(phase: .ready))
        XCTAssertNil(select(phase: .streaming))
    }

    func testHistoryLoadErrorBeatsErrorMessage() {
        // H1 copy discipline: the authoritative fetch failure wins over a
        // stale generic error message.
        let banner = select(phase: .ready, historyLoadError: "history fetch failed", errorMessage: "old error")
        XCTAssertEqual(banner?.kind, .failed)
        XCTAssertEqual(banner?.text, "history fetch failed")
    }

    func testErrorMessageRendersAsFailed() {
        let banner = select(phase: .ready, errorMessage: "send failed")
        XCTAssertEqual(banner?.kind, .failed)
        XCTAssertEqual(banner?.text, "send failed")
    }

    func testNoticesHiddenWhileStreaming() {
        XCTAssertNil(select(phase: .streaming, integrityNotice: "integrity", replayNotice: "replay"))
    }

    func testNoticesRenderWhenReady() {
        XCTAssertEqual(select(phase: .ready, integrityNotice: "integrity")?.kind, .integrity)
        XCTAssertEqual(select(phase: .ready, replayNotice: "replay")?.kind, .replay)
        XCTAssertEqual(select(phase: .ready, integrityNotice: "i", replayNotice: "r")?.kind, .integrity,
                       "integrity outranks replay at the same band")
    }

    func testHydratedFromCacheNoticeRendersLowest() {
        XCTAssertEqual(select(phase: .ready, hydratedFromCache: true)?.kind, .info)
        XCTAssertEqual(
            select(phase: .ready, replayNotice: "replay", hydratedFromCache: true)?.kind,
            .replay,
            "replay notice outranks the cold-cache notice"
        )
        XCTAssertEqual(
            select(phase: .ready, hydratedFromCache: true)?.text,
            ConversationBannerSelector.hydratedFromCacheText
        )
    }

    // MARK: - Ordering contract

    func testPriorityOrdering() {
        XCTAssertLessThan(ConversationBannerPriority.informational, ConversationBannerPriority.progress)
        XCTAssertLessThan(ConversationBannerPriority.progress, ConversationBannerPriority.failed)
        XCTAssertLessThan(ConversationBannerPriority.failed, ConversationBannerPriority.disconnected)
        XCTAssertLessThan(ConversationBannerPriority.disconnected, ConversationBannerPriority.authRequired)
    }

    // MARK: - Actionable states carry their identifiers (source guard)

    func testActionableBannerIdentifiersPreserved() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Packages/FleetUI/Sources/FleetUI/ConversationView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(source.contains("\"fleet.conversation.reconnect\""),
                      "Reconnect must keep its identifier")
        XCTAssertTrue(source.contains("\"fleet.conversation.reauthenticate\""),
                      "Re-authenticate must keep its identifier")
        // #215: the toolbelt (model chip) is its own view in ConversationChrome.
        let chromeSource = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Packages/FleetUI/Sources/FleetUI/ConversationChrome.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(chromeSource.contains("\"model.chip\""),
                      "the model chip must keep its identifier")
        // Compaction round 2: timeline.open lives in the ⋯ session-actions
        // menu (SessionSteerControls) — guarded there, not in ConversationView.
        let steerSource = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Packages/FleetUI/Sources/FleetUI/SessionSteerControls.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(steerSource.contains("\"fleet.conversation.timeline.open\""),
                      "timeline.open must stay reachable (session-actions menu)")
        XCTAssertTrue(
            source.contains("\"fleet.conversation.timeline.latest\"")
                || steerSource.contains("\"fleet.conversation.timeline.latest\""),
            "timeline.latest must stay reachable (floating chevron or menu)")
        XCTAssertFalse(source.contains("safeAreaInset(edge: .top"),
                       "the permanent transcript top inset must stay gone")
        XCTAssertTrue(source.contains(".navigationBarTitleDisplayMode(.inline)"),
                       "the conversation must use the inline navigation title")
        XCTAssertFalse(source.contains("Text(\"Conversation timeline\")"),
                       "the permanent Conversation timeline row must stay gone")
    }
}

/// Build 104 bug: a chat started on Hermes Desktop with its own model showed
/// this phone's pick for new chats (or the profile default) in the model
/// chip. The chip now shows the model the gateway reports for an existing
/// chat, and `/model` no longer claims to change the open chat.
final class ConversationModelChipTests: XCTestCase {

    func testExistingChatShowsItsOwnModelOverThePickForNewChats() {
        let chip = ConversationModelChip.content(
            isExistingChat: true,
            sessionModel: "claude-opus · anthropic",
            pickForNewChats: "gpt-5")
        XCTAssertEqual(chip.text, "claude-opus")
        XCTAssertFalse(chip.showsPickForNewChats)
    }

    func testExistingChatWithNoReportedModelNeverBorrowsThePick() {
        let chip = ConversationModelChip.content(
            isExistingChat: true, sessionModel: nil, pickForNewChats: "gpt-5")
        XCTAssertEqual(chip.text, ConversationModelChip.unknownText)
        XCTAssertFalse(chip.showsPickForNewChats)

        let blank = ConversationModelChip.content(
            isExistingChat: true, sessionModel: "  ", pickForNewChats: "gpt-5")
        XCTAssertEqual(blank.text, ConversationModelChip.unknownText)
    }

    func testNewChatShowsThePickForNewChats() {
        let chip = ConversationModelChip.content(
            isExistingChat: false, sessionModel: nil, pickForNewChats: "gpt-5")
        XCTAssertEqual(chip.text, "gpt-5")
        XCTAssertTrue(chip.showsPickForNewChats)
    }

    func testNewChatWithoutAPickShowsTheGatewayReadback() {
        let chip = ConversationModelChip.content(
            isExistingChat: false, sessionModel: "hermes-4", pickForNewChats: nil)
        XCTAssertEqual(chip.text, "hermes-4")
        XCTAssertFalse(chip.showsPickForNewChats)
    }

    @MainActor
    func testModelCommandWordingSaysItAppliesToNewChats() {
        XCTAssertEqual(
            ConversationViewModel.modelPickConfirmation("gpt-5", currentModel: "claude-opus · anthropic"),
            "New chats on this phone will use gpt-5. This chat stays on claude-opus.")
        XCTAssertEqual(
            ConversationViewModel.modelPickConfirmation("gpt-5", currentModel: nil),
            "New chats on this phone will use gpt-5. This chat keeps its own model.")
        XCTAssertFalse(
            ConversationViewModel.modelPickConfirmation("gpt-5", currentModel: nil).contains("this session"))
    }
}
