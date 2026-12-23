import XCTest

/// Phase B: the approvals Inbox over the deterministic scripted fleet.
///
/// `HERMES_FLEET_INBOX_FIXTURE=1` seeds one pending command approval
/// (`ls ~/Projects`) on the `workstation` gateway, delivered through a
/// registered answer source. Scripted biometrics succeed by default, so the
/// approval is answered end to end through the real `InboxStore`.
/// `HERMES_FLEET_INBOX_OFFLINE=1` also seeds it, but leaves every gateway
/// disconnected.
///
/// Proves:
///   1. with no pending request the Inbox shows its designed empty state;
///   2. the drawer offers Inbox with a pending count, and the row opens a
///      detail sheet with the full command and the offered scopes;
///   3. approving moves the item from Pending to History;
///   4. with no gateway connected the inbox shows its offline banner and the
///      decisions are visible but disabled.
///
/// Screenshots for each state are attached (`.keepAlways`) to the result
/// bundle and exported from it.
final class FleetInboxUITests: XCTestCase {

    private let requestRowIdentifier =
        "fleet.inbox.row.workstation#workstation.default.s1#inbox-approval-ls-projects"

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launch(
        withFixture: Bool,
        offline: Bool = false,
        darkAppearance: Bool = false
    ) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["HERMES_FLEET_NAV_RESET"] = "1"
        app.launchEnvironment["HERMES_FLEET_APP_LOCK"] = "disabled"
        if darkAppearance {
            app.launchArguments += ["-uiUserInterfaceStyle", "dark"]
        }
        if withFixture {
            app.launchEnvironment["HERMES_FLEET_INBOX_FIXTURE"] = "1"
        }
        if offline {
            app.launchEnvironment["HERMES_FLEET_INBOX_OFFLINE"] = "1"
        }
        app.launch()
        // Each case gets a fresh process: the next launch must not overlap a
        // still-running instance (the drawer's Menu button was not ready then).
        addTeardownBlock { app.terminate() }
        UITabNavigation.shellReady(app, timeout: 20)
        // Hydration can still be settling after the tab shell appears; the
        // roster is the first real screen, and the drawer is only reliably
        // hittable once it is on screen.
        XCTAssertTrue(firstMatch(app, "fleet.roster").waitForExistence(timeout: 30),
                      "the roster should be on screen before the drawer opens")
        return app
    }

    private func firstMatch(_ app: XCUIApplication, _ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    /// Records the current screen as a kept attachment for later export.
    private func attachScreen(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Requires both light and dark pixels at the center of the capsule, excluding
    /// its edge and the surrounding dark screen. White-on-white labels fail.
    private func darkPixels(in element: XCUIElement, screenshot: UIImage) -> Int {
        guard let image = screenshot.cgImage else { return 0 }
        let width = image.width
        let height = image.height
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 0, count: height * bytesPerRow)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return 0 }

        let scaleX = CGFloat(width) / screenshot.size.width
        let scaleY = CGFloat(height) / screenshot.size.height
        let frame = element.frame
        let minX = max(0, Int((frame.midX - frame.width * 0.10) * scaleX))
        let maxX = min(width, Int((frame.midX + frame.width * 0.10) * scaleX))
        let minY = max(0, Int((frame.minY + 5) * scaleY))
        let maxY = min(height, Int((frame.maxY - 5) * scaleY))
        guard minX < maxX, minY < maxY else { return 0 }
        var count = 0
        var light = 0
        for y in minY..<maxY {
            for x in minX..<maxX {
                let offset = y * bytesPerRow + x * bytesPerPixel
                let luminance = 0.2126 * Double(pixels[offset])
                    + 0.7152 * Double(pixels[offset + 1])
                    + 0.0722 * Double(pixels[offset + 2])
                if luminance < 80 { count += 1 }
                if luminance > 175 { light += 1 }
            }
        }
        return min(count, light)
    }

    /// Opens Inbox from the compact drawer. The drawer's row can swallow a
    /// tap while it is still presenting, so the tap is retried. The row label
    /// is checked while the drawer is open, because the row is only in the
    /// accessibility tree then.
    private func openInbox(_ app: XCUIApplication, expectedDrawerLabel: String? = nil) {
        _ = UITabNavigation.openDrawer(app)
        let row = firstMatch(app, "fleet.drawer.destination.inbox")
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the drawer must offer Inbox")
        if let expectedDrawerLabel {
            XCTAssertEqual(row.label, expectedDrawerLabel,
                           "the drawer row carries no pending count when nothing is waiting")
        }
        for _ in 0..<4 {
            // The row can report not hittable while the drawer is presenting
            // (XCTest's hit point is not yet the row). Tap its center then, as
            // UITabNavigation's drawer destination helper does.
            if row.isHittable {
                row.tap()
            } else {
                row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            }
            usleep(700_000)
            if firstMatch(app, "fleet.inbox").waitForExistence(timeout: 3) { return }
            if !app.buttons["fleet.drawer.open"].exists { break }
            _ = UITabNavigation.openDrawer(app)
            if !row.waitForExistence(timeout: 3) { break }
        }
        XCTAssertTrue(firstMatch(app, "fleet.inbox").waitForExistence(timeout: 10),
                      "the Inbox destination must open from the drawer")
    }

    // MARK: 1. Designed empty state

    func testEmptyInboxExplainsItself() {
        let app = launch(withFixture: false)
        openInbox(app, expectedDrawerLabel: "Inbox")

        XCTAssertTrue(firstMatch(app, "fleet.inbox.empty").waitForExistence(timeout: 10),
                      "with no pending request the Inbox shows its empty state")
        XCTAssertTrue(app.staticTexts["No agent is waiting on you"].exists,
                      "the empty state names what the user is waiting for")
        attachScreen("inbox-empty")
    }

    // MARK: 2. Pending approval, drawer count, and detail

    func testPendingApprovalShowsCommandAndBadge() {
        let app = launch(withFixture: true)
        // The drawer row carries the pending count; the helper checks it while
        // the drawer is open and retries the tap while the drawer is presenting.
        openInbox(app, expectedDrawerLabel: "Inbox, 1 pending")

        XCTAssertTrue(firstMatch(app, "fleet.inbox.section.pending").waitForExistence(timeout: 10),
                      "pending section first")
        let pendingRow = firstMatch(app, requestRowIdentifier)
        XCTAssertTrue(pendingRow.waitForExistence(timeout: 10), "the scripted approval is listed")
        XCTAssertTrue(pendingRow.label.contains("ls ~/Projects"), "the row names the command")
        attachScreen("inbox-pending-list")

        pendingRow.tap()
        XCTAssertTrue(firstMatch(app, "fleet.inbox.detail.approve").waitForExistence(timeout: 10),
                      "the detail sheet offers Approve once")
        XCTAssertTrue(firstMatch(app, "fleet.inbox.detail.deny").exists, "Deny is always offered")
        XCTAssertTrue(firstMatch(app, "fleet.inbox.detail.open-session").exists,
                      "the detail links to the session")
        attachScreen("inbox-detail-pending")
    }

    func testDarkFleetApprovalScopesHaveVisibleLabels() {
        let app = launch(withFixture: true, darkAppearance: true)
        openInbox(app)
        let pendingRow = firstMatch(app, requestRowIdentifier)
        XCTAssertTrue(pendingRow.waitForExistence(timeout: 10), "the scripted approval is listed")
        pendingRow.tap()

        let identifiers = [
            "fleet.inbox.detail.approve",
            "fleet.inbox.detail.approve-session"
        ]
        let buttons = identifiers.map { firstMatch(app, $0) }
        for button in buttons {
            XCTAssertTrue(button.waitForExistence(timeout: 10), "each offered approval scope is present")
        }
        let capture = XCUIScreen.main.screenshot()
        let evidence = XCTAttachment(screenshot: capture)
        evidence.lifetime = .keepAlways
        add(evidence)
        let screenshot = capture.image
        for (button, expectedLabel) in zip(buttons, ["Approve once", "Approve for this session"]) {
            XCTAssertEqual(button.label, expectedLabel, "the scope has its distinct accessible name")
            XCTAssertGreaterThan(
                darkPixels(in: button, screenshot: screenshot),
                8,
                "\(expectedLabel) must render dark visible text on the white dark-mode capsule")
        }
    }

    // MARK: 3. Approve moves the item to History

    func testApprovingMovesTheItemToHistory() {
        let app = launch(withFixture: true)
        openInbox(app)

        let pendingRow = firstMatch(app, requestRowIdentifier)
        XCTAssertTrue(pendingRow.waitForExistence(timeout: 10), "the scripted approval is listed")
        pendingRow.tap()

        let approve = firstMatch(app, "fleet.inbox.detail.approve")
        XCTAssertTrue(approve.waitForExistence(timeout: 10), "Approve once is offered")
        // Approve is disabled until the gateway reports connected. Wait for the
        // enabled state (bounded) instead of tapping a control that is still
        // disabled, which silently does nothing.
        let enabled = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == true"), object: approve)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 20), .completed,
                       "Approve once must become enabled once the gateway is connected")
        approve.tap()

        XCTAssertTrue(firstMatch(app, "fleet.inbox.section.history").waitForExistence(timeout: 15),
                      "the resolved item moves into History")
        let historyRow = firstMatch(app, requestRowIdentifier)
        XCTAssertTrue(historyRow.waitForExistence(timeout: 10), "the same item stays listed in History")
        XCTAssertTrue(historyRow.label.contains("Approved"), "History shows the approval outcome")
        XCTAssertTrue(firstMatch(app, "fleet.inbox.pending.empty").exists,
                      "nothing is left pending once the approval is answered")
        attachScreen("inbox-history")
    }

    // MARK: 4. Offline: banner, and decisions visible but disabled

    func testOfflineShowsBannerAndDisablesDecisions() {
        let app = launch(withFixture: true, offline: true)
        openInbox(app)

        XCTAssertTrue(firstMatch(app, "fleet.inbox.offline").waitForExistence(timeout: 15),
                      "with no gateway connected the Inbox shows its offline banner")
        attachScreen("inbox-offline")

        let pendingRow = firstMatch(app, requestRowIdentifier)
        XCTAssertTrue(pendingRow.waitForExistence(timeout: 10), "the pending item is still listed")
        pendingRow.tap()

        let approve = firstMatch(app, "fleet.inbox.detail.approve")
        XCTAssertTrue(approve.waitForExistence(timeout: 10), "Approve stays visible while offline")
        XCTAssertFalse(approve.isEnabled, "Approve is disabled while offline")
        let deny = firstMatch(app, "fleet.inbox.detail.deny")
        XCTAssertTrue(deny.exists, "Deny stays visible while offline")
        XCTAssertFalse(deny.isEnabled, "Deny is disabled while offline")
        XCTAssertTrue(firstMatch(app, "fleet.inbox.detail.offline").exists,
                      "the detail explains why the decisions are off")
        attachScreen("inbox-detail-offline")
    }
}
