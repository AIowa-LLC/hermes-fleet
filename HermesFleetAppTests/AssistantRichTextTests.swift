import SwiftUI
import XCTest
@testable import FleetUI

/// Issue #5 deterministic presentation tests. These deliberately observe the
/// Fleet-owned policy/source boundary instead of snapshotting dependency
/// internals: the Markdown renderer is free to change its private view tree,
/// while Fleet's role, safety, lifecycle, and configuration contracts remain
/// stable.
@MainActor
final class AssistantRichTextTests: XCTestCase {

    func testMarkdownFixtureCoversRequiredSyntaxAndSafetyProjection() {
        let fixture = """
        # Heading one
        ## Heading two
        ### Heading three

        A paragraph with **bold**, *italic*, ~~strikethrough~~, and `inline code`.

        ```swift
        let answer = "streaming"
        ```

        - unordered item
        - [x] completed task
        1. ordered item
        2. second item

        > A blockquote from the assistant.

        [safe link](https://example.com/docs)

        | Name | State |
        | --- | --- |
        | parser | active |

        ---

        <script>alert("inert")</script>
        ![pixel](https://example.invalid/tracker.png)
        [unsafe](javascript:alert(1))
        [local](file:///tmp/private.txt)
        [custom](myapp://private)
        [relative](docs/readme)
        [malformed](not a valid destination)
        Malformed **bold and [link
        """

        let sanitized = AssistantRichTextMarkdownSafety.sanitizedMarkdown(fixture)

        // The display projection preserves Markdown content and the safe link.
        for marker in [
            "# Heading one", "## Heading two", "### Heading three", "**bold**",
            "*italic*", "~~strikethrough~~", "`inline code`", "```swift",
            "- [x] completed task", "1. ordered item", "> A blockquote",
            "[safe link](https://example.com/docs)", "| parser | active |", "---",
            "<script>alert(\"inert\")</script>",
            "![pixel](https://example.invalid/tracker.png)",
        ] {
            XCTAssertTrue(sanitized.contains(marker), "fixture marker disappeared: \(marker)")
        }

        // Unsafe destinations become visible, non-interactive labels. No
        // unsafe scheme reaches the third-party renderer input.
        for unsafe in ["javascript:", "file:", "myapp://", "docs/readme", "not a valid destination"] {
            XCTAssertFalse(sanitized.contains(unsafe), "unsafe destination leaked: \(unsafe)")
        }
        XCTAssertTrue(sanitized.contains("unsafe"))
        XCTAssertTrue(sanitized.contains("local"))
        XCTAssertTrue(sanitized.contains("custom"))
        XCTAssertTrue(sanitized.contains("relative"))
        XCTAssertTrue(sanitized.contains("malformed"))
    }

    func testRoleSelectionKeepsUserAndNonMessageRowsLiteral() {
        XCTAssertTrue(AssistantRichTextPresentation.shouldRenderDirect(.assistant))
        for kind in [ConversationRow.Kind.user, .tool, .status, .system, .error] {
            XCTAssertFalse(
                AssistantRichTextPresentation.shouldRenderDirect(kind),
                "only direct assistant rows may use rich Markdown")
        }

        XCTAssertTrue(AssistantRichTextPresentation.shouldRenderRoom(.message(isUser: false)))
        XCTAssertFalse(AssistantRichTextPresentation.shouldRenderRoom(.message(isUser: true)))
        XCTAssertFalse(AssistantRichTextPresentation.shouldRenderRoom(.failure))
    }

    func testURLPolicyRequiresExplicitSafeHTTPSDestination() {
        XCTAssertTrue(AssistantRichTextURLPolicy.isActionable(URL(string: "https://example.com/docs")!))
        XCTAssertFalse(AssistantRichTextURLPolicy.isActionable(URL(string: "http://example.com/docs")!))
        XCTAssertFalse(AssistantRichTextURLPolicy.isActionable(URL(string: "javascript:alert(1)")!))
        XCTAssertFalse(AssistantRichTextURLPolicy.isActionable(URL(string: "file:///tmp/private.txt")!))
        XCTAssertFalse(AssistantRichTextURLPolicy.isActionable(URL(string: "myapp://private")!))
        XCTAssertFalse(AssistantRichTextURLPolicy.isActionable(URL(string: "https://user:password@example.com")!))
        XCTAssertFalse(AssistantRichTextURLPolicy.isActionable(URL(string: "https:///missing-host")!))
    }

    func testURLPolicyRejectsCredentialLikeQueryParameters() {
        for name in [
            "token", "access_token", "api_key", "authorization", "password",
            "secret", "session-token"
        ] {
            let url = URL(string: "https://example.com/docs?\(name)=redacted")!
            XCTAssertFalse(
                AssistantRichTextURLPolicy.isActionable(url),
                "credential-like query parameter should remain inert: \(name)")
        }
        XCTAssertTrue(AssistantRichTextURLPolicy.isActionable(URL(string: "https://example.com/docs?tab=overview")!))
    }

    func testRendererConfigurationDisablesImagesAndRevealAnimation() {
        let normal = FleetMarkdownRenderConfiguration.make(
            reduceMotion: false,
            dynamicTypeSize: .large)
        let reduced = FleetMarkdownRenderConfiguration.make(
            reduceMotion: true,
            dynamicTypeSize: .accessibility3)

        XCTAssertFalse(normal.imageConfig.enabled, "remote image loading must be off in V1")
        XCTAssertFalse(reduced.imageConfig.enabled, "remote image loading must be off in V1")
        XCTAssertFalse(normal.shouldAnimateText, "streaming text must not reveal/flicker per token")
        XCTAssertFalse(reduced.shouldAnimateText, "Reduce Motion must remain a hard no-animation path")
    }

    func testRendererConfigurationUsesTheAppliedThemePalette() {
        let theme = FleetThemeValues(
            palette: FleetThemePalette(
                highlight: FleetStoredColor(hex: 0xE95D90),
                text: FleetStoredColor(hex: 0xF1E8D8),
                background: FleetStoredColor(hex: 0x17202A)),
            isDarkAppearance: true,
            isIncreasedContrast: false)
        let config = FleetMarkdownRenderConfiguration.make(
            theme: theme,
            reduceMotion: false,
            dynamicTypeSize: .large)

        XCTAssertEqual(config.paragraphStyle.textColor, theme.textPrimary)
        XCTAssertEqual(config.inlineStyle.linkTextColor, theme.highlight)
        XCTAssertEqual(config.inlineStyle.codeBackgroundColor, theme.surfaceElevated)
        // Dogfood r6 (G3): code blocks render on the DEDICATED adaptive card
        // (dynamic UIColor: near-black dark / tertiary light) — no longer the
        // flat surfaceElevated token. Assert the provider, not a flat value.
        XCTAssertNotNil(config.codeBlockConfig.backgroundColor)
        XCTAssertEqual(config.thematicBreakColor, theme.border)
    }

    func testAppearanceTransitionRecreatesCapturedMarkdownRenderer() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Packages/FleetUI/Sources/FleetUI/AssistantRichTextView.swift"),
            encoding: .utf8)

        XCTAssertTrue(source.contains(".id(theme.isDarkAppearance)"),
                      "appearance changes must recreate the renderer holding resolved Markdown colors")
    }

    func testCompletedRoomReplyReplaysAfterRendererRemount() async {
        let source = AssistantRichTextStreamSource(identity: "room", snapshot: "reply", isStreaming: false)
        for _ in 0..<2 {
            var reader = source.text.makeAsyncIterator()
            let value = await reader.next()
            XCTAssertEqual(value, "reply")
        }
    }

    func testAppearanceRemountGetsCurrentStreamSnapshot() async {
        let source = AssistantRichTextStreamSource(identity: "answer", snapshot: "first", isStreaming: true)
        var original = source.text.makeAsyncIterator()
        source.publish("latest")
        let received = await original.next()
        XCTAssertEqual(received, "latest")
        var replacement = source.text.makeAsyncIterator()
        source.finish()
        let replay = await replacement.next()
        XCTAssertEqual(replay, "latest")
    }

    func testStreamingSourceCarriesFullSnapshotsWithoutRecreatingIdentity() async {
        let snapshots = [
            "**bo",
            "**bold** and *ita",
            "**bold** and *italic*\n\n- parti",
            "**bold** and *italic*\n\n- partial list\n\n```swift\nlet value =",
            "**bold** and *italic*\n\n- partial list\n\n```swift\nlet value = 1\n```\n\n| Name | State |\n| --- | --- |\n| parser | active |",
        ]
        let source = AssistantRichTextStreamSource(
            identity: "row-42",
            snapshot: snapshots[0],
            isStreaming: true)
        let stableObject = ObjectIdentifier(source)
        var iterator = source.text.makeAsyncIterator()

        let initial = await iterator.next()
        XCTAssertEqual(initial, snapshots[0])
        for snapshot in snapshots.dropFirst() {
            source.publish(snapshot)
            let received = await iterator.next()
            XCTAssertEqual(received, snapshot)
            XCTAssertEqual(ObjectIdentifier(source), stableObject)
        }

        // A repeated full snapshot is ignored rather than appended, so the
        // renderer cannot duplicate the current answer.
        let updateCount = source.snapshotUpdateCount
        source.publish(snapshots.last!)
        XCTAssertEqual(source.snapshotUpdateCount, updateCount)
        XCTAssertEqual(source.latestSnapshot, snapshots.last)

        source.finish()
        XCTAssertTrue(source.isFinished)
        let afterFinish = await iterator.next()
        XCTAssertNil(afterFinish)
    }

    func testCompletedLiveAndHistorySourcesConvergeToTheSameMarkdown() {
        let finalMarkdown = """
        # Final answer

        This has **bold** text and an incomplete-looking `code` span.

        ```swift
        let ready = true
        ```
        """
        let live = AssistantRichTextStreamSource(
            identity: "live-row",
            snapshot: "# Final answer\n\nThis has **bold",
            isStreaming: true)
        live.publish(finalMarkdown)
        live.finish()

        let history = AssistantRichTextStreamSource(
            identity: "history-row",
            snapshot: finalMarkdown,
            isStreaming: false)

        XCTAssertEqual(live.latestSnapshot, history.latestSnapshot)
        XCTAssertTrue(history.isFinished)
    }

    func testStressFixtureIsBoundedAndSupportsManyIncrementalSnapshots() {
        let block = """
        ## Repeated answer section
        Prose stays compact while **emphasis**, *context*, and `inline code` remain readable.
        - [ ] queued item
        - [x] completed item
        1. ordered item
        > quoted context
        ```swift
        let value = "mixed prose, code, lists, and tables"
        ```
        | Column | Value |
        | --- | --- |
        | state | streaming |

        """
        let stressMarkdown = String(repeating: block, count: 23)
        XCTAssertGreaterThanOrEqual(stressMarkdown.utf8.count, 5_000)
        XCTAssertLessThanOrEqual(stressMarkdown.utf8.count, 10_000)

        let source = AssistantRichTextStreamSource(
            identity: "stress-row",
            snapshot: "",
            isStreaming: true)
        let step = max(1, stressMarkdown.count / 240)
        var snapshotCount = 0
        for offset in stride(from: step, through: stressMarkdown.count, by: step) {
            source.publish(String(stressMarkdown.prefix(offset)))
            snapshotCount += 1
        }
        if source.latestSnapshot != stressMarkdown {
            source.publish(stressMarkdown)
            snapshotCount += 1
        }
        source.finish()

        XCTAssertGreaterThanOrEqual(snapshotCount, 200)
        XCTAssertEqual(source.latestSnapshot, stressMarkdown)
        XCTAssertEqual(source.snapshotUpdateCount, snapshotCount)
        XCTAssertTrue(source.isFinished)

        // Cold-cache/history projection uses fresh disposable sources but the
        // exact same final Markdown snapshot. Keep a substantial completed
        // history fixture in the deterministic test without persisting any
        // renderer state.
        let completedHistory = (0..<24).map { index in
            AssistantRichTextStreamSource(
                identity: "history-\(index)",
                snapshot: stressMarkdown,
                isStreaming: false)
        }
        XCTAssertEqual(completedHistory.count, 24)
        XCTAssertTrue(completedHistory.allSatisfy { $0.isFinished && $0.latestSnapshot == stressMarkdown })
    }

    // MARK: - Code-card fill (OCR review t_ba85b063)

    /// The code card must stay legible against the palette's OWN ink. The fill
    /// used to be system-derived while the foreground was palette-derived, so
    /// a `.fixed` palette (returned verbatim for any appearance) could pair
    /// white ink with a light system fill — white-on-white code.
    func testCodeCardFillStaysLegibleAgainstThePaletteInk() throws {
        func fill(_ theme: FleetThemeValues) throws -> FleetStoredColor {
            try XCTUnwrap(
                FleetStoredColor(color: FleetMarkdownRenderConfiguration.codeCardBackground(theme: theme)))
        }
        func ratio(_ theme: FleetThemeValues) throws -> Double {
            FleetThemeContrast.ratio(
                try XCTUnwrap(FleetStoredColor(color: theme.textPrimary)),
                try fill(theme))
        }

        // Stored black canvas + white ink on a LIGHT device: the exact
        // `.fixed` contradiction the review reported.
        let whiteInkOnBlackCanvas = FleetThemeValues(
            palette: FleetThemePalette(
                highlight: FleetStoredColor(hex: 0x5B35D5),
                text: FleetStoredColor(hex: 0xFFFFFF),
                background: FleetStoredColor(hex: 0x000000)),
            isDarkAppearance: false,
            isIncreasedContrast: false)
        XCTAssertGreaterThanOrEqual(
            try ratio(whiteInkOnBlackCanvas), FleetThemeContrast.normalTextMinimum,
            "white code ink must never land on a light fill")

        // The other polarity: stored white canvas + dark ink on a DARK device.
        let darkInkOnWhiteCanvas = FleetThemeValues(
            palette: FleetThemePalette(
                highlight: FleetStoredColor(hex: 0x5B35D5),
                text: FleetStoredColor(hex: 0x111111),
                background: FleetStoredColor(hex: 0xFFFFFF)),
            isDarkAppearance: true,
            isIncreasedContrast: false)
        XCTAssertGreaterThanOrEqual(
            try ratio(darkInkOnWhiteCanvas), FleetThemeContrast.normalTextMinimum,
            "dark code ink must never land on a dark fill")

        // The shipped dark default still renders the measured near-black card,
        // derived from THAT canvas (darker than it) rather than a constant.
        let defaultDark = FleetThemeValues(
            palette: .fleetDefault, isDarkAppearance: true, isIncreasedContrast: false)
        XCTAssertGreaterThanOrEqual(
            try ratio(defaultDark), FleetThemeContrast.normalTextMinimum)
        XCTAssertLessThan(
            FleetThemeContrast.relativeLuminance(try fill(defaultDark)),
            FleetThemeContrast.relativeLuminance(FleetStoredColor(hex: 0x101216)),
            "the dark default keeps the near-black code card")
    }
}
