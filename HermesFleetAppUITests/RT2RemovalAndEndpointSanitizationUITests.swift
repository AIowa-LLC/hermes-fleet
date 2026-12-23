import XCTest

private func openAdvancedSetup(in app: XCUIApplication) {
    // Additional servers default to the QR-first sheet; the manual form is a
    // secondary path under Advanced setup.
    let scan = app.buttons["fleet.add-gateway.scan"]
    XCTAssertTrue(scan.waitForExistence(timeout: 10), "add-server sheet should appear after Add Gateway")
    let advanced = app.buttons["fleet.add-gateway.advanced"]
    XCTAssertTrue(advanced.waitForExistence(timeout: 10), "Advanced setup should be available")
    for _ in 0..<6 where !advanced.isHittable { app.swipeUp(velocity: .fast) }
    XCTAssertTrue(advanced.isHittable, "scroll the footer into view before tapping Advanced")
    advanced.tap()
    let manual = app.buttons["fleet.add-gateway.advanced.manual"]
    XCTAssertTrue(manual.waitForExistence(timeout: 10), "manual setup should be listed under Advanced")
    manual.tap()
    XCTAssertTrue(app.textFields["fleet.gateways.form.name"].waitForExistence(timeout: 10), "manual gateway form should appear")
}

/// RT2 UI regression tests (t_2c13bdb3):
/// - P1-8: gateway removal requires an explicit, named confirmation that
///   explains credential deletion; removal succeeds after confirm; a bounded
///   undo restores the gateway.
/// - P1-6: the add-gateway form treats the endpoint as an ORIGIN — a pasted
///   `user:pass@host` endpoint is rejected (Save stays disabled), so
///   credential material never leaves the field.
///
/// Drives the DEBUG build (scripted fleet — workstation, render-box, arch),
/// so the flows are deterministic.
final class RT2RemovalAndEndpointSanitizationUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - P1-8 removal confirmation + undo

    func testRemovalRequiresConfirmationAndCanUndo() throws {
        let app = XCUIApplication()
        app.launchEnvironment["HERMES_FLEET_NAV_RESET"] = "1"
        XCTAssertTrue(
            UITestLaunchSupport.launch(app, ready: app.staticTexts["Workstation"].firstMatch),
            "scripted fleet should launch and render Workstation")
        UITabNavigation.openGatewaysTab(app)

        // Seed fleet present.
        XCTAssertTrue(app.staticTexts["Workstation"].waitForExistence(timeout: 10),
                      "Gateways screen should list Workstation")

        // Swipe the row left to reveal the destructive Remove action.
        let row = firstMatch(in: app, identifier: "fleet.gateways.row.workstation")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertTrue(waitUntilHittable(row, timeout: 10), "gateway row should become hittable before swipe")
        row.swipeLeft()

        let remove = firstMatch(in: app, identifier: "fleet.gateways.row.workstation.remove")
        XCTAssertTrue(remove.waitForExistence(timeout: 5), "Remove action should appear after swipe")
        sleep(1)
        let render = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        render.name = "gateways-swipe-remove-render"
        render.lifetime = .keepAlways
        add(render)
        remove.tap()

        // A named confirmation dialog explaining credential deletion must
        // appear — the gateway must NOT be removed by the swipe alone.
        let confirmTitle = app.staticTexts["Remove Gateway?"]
        XCTAssertTrue(confirmTitle.waitForExistence(timeout: 5),
                      "P1-8: removal must require a named confirmation dialog")
        XCTAssertTrue(app.staticTexts["Keychain"].exists ||
                      app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'credential'")).firstMatch.exists,
                      "confirmation must explain credential deletion")

        // Cancel first: the gateway stays.
        let cancel = firstMatch(in: app, identifier: "fleet.gateways.remove.cancel")
        XCTAssertTrue(cancel.waitForExistence(timeout: 5), "Cancel button should appear")
        cancel.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5), "Cancel keeps the gateway")

        // Swipe again and confirm removal.
        XCTAssertTrue(waitUntilHittable(row, timeout: 10), "gateway row should become hittable before second swipe")
        row.swipeLeft()
        let removeAgain = firstMatch(in: app, identifier: "fleet.gateways.row.workstation.remove")
        XCTAssertTrue(removeAgain.waitForExistence(timeout: 5))
        removeAgain.tap()
        let confirm = firstMatch(in: app, identifier: "fleet.gateways.remove.confirm")
        XCTAssertTrue(confirm.waitForExistence(timeout: 5), "confirm button should appear")
        confirm.tap()

        // Gateway gone from the list.
        XCTAssertTrue(waitForGone(row, timeout: 5), "confirmed removal should delete the gateway")

        // Bounded undo restores the gateway.
        let undo = firstMatch(in: app, identifier: "fleet.gateways.remove.undo")
        XCTAssertTrue(undo.waitForExistence(timeout: 5), "undo affordance should appear after removal")
        undo.tap()
        XCTAssertTrue(app.staticTexts["Workstation"].waitForExistence(timeout: 10),
                      "undo should restore the gateway")
        attachScreenshot(of: app, name: "rt2-p1-8-removal-confirm-undo")
    }

    // MARK: - P1-6 form rejects user-info endpoint

    func testFormRejectsUserInfoEndpoint() throws {
        let app = XCUIApplication()
        XCTAssertTrue(
            UITestLaunchSupport.launch(app, ready: app.staticTexts["Workstation"].firstMatch),
            "scripted fleet should launch and render Workstation")
        UITabNavigation.openGatewaysTab(app)

        tap(firstMatch(in: app, identifier: "fleet.gateways.add"))
        openAdvancedSetup(in: app)
        let nameField = app.textFields["fleet.gateways.form.name"]
        let endpointField = app.textFields["fleet.gateways.form.endpoint"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 10), "name field should appear")
        focus(nameField, in: app)
        nameField.typeText("Tainted Gateway")
        focus(endpointField, in: app)

        // user:pass@host is not a valid ORIGIN — Save must stay disabled so
        // credential material never leaves the text field.
        endpointField.typeText("http://alice:fixture-password@10.0.0.58:9120")
        let save = app.buttons["fleet.gateways.form.save"].firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled,
                       "P1-6: Save must be disabled when the endpoint carries user-info")
        attachScreenshot(of: app, name: "rt2-p1-6-userinfo-save-disabled")
    }

    func testInvalidSchemeExplainsWhySaveIsDisabled() throws {
        let app = XCUIApplication()
        app.launchEnvironment["HERMES_FLEET_NAV_RESET"] = "1"
        XCTAssertTrue(
            UITestLaunchSupport.launch(app, ready: app.staticTexts["Workstation"].firstMatch),
            "scripted fleet should launch and render Workstation")
        UITabNavigation.openGatewaysTab(app)
        tap(firstMatch(in: app, identifier: "fleet.gateways.add"))
        openAdvancedSetup(in: app)

        let nameField = app.textFields["fleet.gateways.form.name"]
        let endpointField = app.textFields["fleet.gateways.form.endpoint"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 10))
        focus(nameField, in: app)
        nameField.typeText("Invalid Scheme Gateway")
        focus(endpointField, in: app)
        endpointField.typeText("ftp://gateway.example.invalid")

        let save = app.buttons["fleet.gateways.form.save"].firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 5))
        XCTAssertFalse(save.isEnabled, "unsupported schemes must remain blocked")
        XCTAssertTrue(
            app.staticTexts["fleet.gateways.form.endpoint.error"].waitForExistence(timeout: 5),
            "an unsupported scheme needs actionable validation copy")
        XCTAssertTrue(app.staticTexts["fleet.gateways.form.endpoint.error"].label.contains("http:// or https://"))
    }

    // MARK: - Helpers

    private func firstMatch(in app: XCUIApplication, identifier: String) -> XCUIElement {
        let any = app.descendants(matching: .any).matching(identifier: identifier).firstMatch
        if any.exists { return any }
        let btn = app.buttons[identifier].firstMatch
        if btn.exists { return btn }
        let cell = app.cells[identifier].firstMatch
        if cell.exists { return cell }
        return any
    }

    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 10), "element \(element) should appear")
        element.tap()
    }

    @discardableResult
    private func waitUntilHittable(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !element.isHittable && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return element.isHittable
    }

    /// Hosted simulators can report a visible text field before the first tap
    /// has transferred keyboard focus. Confirm the keyboard is active and use
    /// a coordinate tap once when the semantic tap was only acknowledged by
    /// the accessibility tree.
    private func focus(_ field: XCUIElement, in app: XCUIApplication) {
        field.tap()
        let keyboard = app.keyboards.firstMatch
        if !keyboard.waitForExistence(timeout: 2) {
            field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "text field should receive keyboard focus")
    }

    @discardableResult
    private func waitForGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while element.exists && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return !element.exists
    }

    private func attachScreenshot(of app: XCUIApplication, name: String) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
