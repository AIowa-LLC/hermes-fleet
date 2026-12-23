import XCTest

/// FOS-5 (t_41672ceb) — Bots+Groups+Chats refinement UI suite against the
/// scripted simulator fleet (deterministic; no live gateway):
/// 1. Fleet-wide Active Now preview renders ONCE above the groups (no
///    per-gateway strips) — the scripted fleet has no executing bots, so
///    the preview is ABSENT (honest) and only ONE "Active Now" header may
///    exist even when active bots exist.
/// 2. All/Bots/Groups scope picker: Groups scope hides bot rows and shows
///    the Groups section; Bots scope hides group rows.
/// 3. Groups terminology: roster section header says "GROUPS"; legacy room
///    row reads "Managed by Hermes Desktop · Read only".
/// 4. Chats: Compose opens the source-qualified bot picker; the list shows
///    recent conversations.
final class FOS5BotsGroupsChatsUITests: XCTestCase {

    private var app: XCUIApplication?

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    override func tearDownWithError() throws {
        app?.terminate()
        app = nil
    }

    private func launch(extraEnv: [String: String] = [:]) -> XCUIApplication {
        let app = XCUIApplication()
        self.app = app
        app.launchEnvironment["HERMES_FLEET_AUTO_NAV"] = "roster"
        app.launchEnvironment["HERMES_FLEET_NAV_RESET"] = "1"
        for (key, value) in extraEnv {
            app.launchEnvironment[key] = value
        }
        app.launch()
        return app
    }

    /// A scope segment INSIDE the scope picker — `app.buttons["Bots"]` alone
    /// matches the tab bar's Bots tab first, so scope the query.
    private func scopeSegment(_ app: XCUIApplication, _ title: String) -> XCUIElement {
        let control = app.segmentedControls["fleet.roster.scope"].firstMatch
        if control.exists { return control.buttons[title] }
        return app.segmentedControls.firstMatch.buttons[title]
    }

    private func firstMatch(in app: XCUIApplication, identifier: String) -> XCUIElement {
        let any = app.descendants(matching: .any)[identifier]
        if any.exists { return any }
        return any
    }

    private func scrollToFind(_ app: XCUIApplication, identifier: String, label: String?) {
        let element = app.descendants(matching: .any)[identifier]
        var attempts = 0
        while !element.exists && attempts < 12 {
            app.swipeUp(velocity: .slow)
            attempts += 1
        }
        XCTAssertTrue(
            element.waitForExistence(timeout: 5),
            "expected element \(identifier) to exist after scrolling")
        if let label {
            XCTAssertTrue(
                element.label.localizedCaseInsensitiveContains(label),
                "element \(identifier) should read '\(label)' (got: \(element.label))")
        }
    }

    // MARK: 1. Fleet-wide Active Now

    func testActiveNowPreviewAbsentWithoutExecutingBotsAndNeverDuplicated() throws {
        let app = launch()
        // The scripted fleet has NO executing bots — honest absence: no
        // Active Now header at all.
        XCTAssertTrue(
            firstMatch(in: app, identifier: "fleet.roster.row.workstation#researcher")
                .waitForExistence(timeout: 10))
        XCTAssertFalse(
            app.descendants(matching: .any)["fleet.roster.active-now"].exists,
            "no executing bots → no Active Now preview (honest absence)")
    }

    // MARK: 2. Scope picker

    func testEmptySearchCanRecoverRoster() throws {
        let app = launch()
        let bot = firstMatch(in: app, identifier: "fleet.roster.row.workstation#researcher")
        XCTAssertTrue(bot.waitForExistence(timeout: 10))
        let search = app.searchFields.firstMatch
        if !search.isHittable { app.swipeDown() }
        search.tap()
        search.typeText("zznomatch105")
        let clear = app.buttons["Clear Filters"].firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        clear.tap()
        XCTAssertTrue(bot.waitForExistence(timeout: 5))
    }

    func testScopePickerFiltersBotsAndGroups() throws {
        let app = launch()
        XCTAssertTrue(
            firstMatch(in: app, identifier: "fleet.roster.row.workstation#researcher")
                .waitForExistence(timeout: 10))

        // Groups scope: bot rows disappear; the Groups header appears with
        // its room rows.
        scopeSegment(app, "Groups").tap()
        XCTAssertFalse(
            app.descendants(matching: .any)["fleet.roster.row.workstation#researcher"].exists,
            "Groups scope must hide bot rows")
        scrollToFind(app, identifier: "fleet.roster.rooms", label: "GROUPS")
        scrollToFind(app, identifier: "fleet.room.row.room-alpha", label: nil)

        // Bots scope: room rows disappear; bot rows return.
        scopeSegment(app, "Bots").tap()
        XCTAssertTrue(
            firstMatch(in: app, identifier: "fleet.roster.row.workstation#researcher")
                .waitForExistence(timeout: 10))
        XCTAssertFalse(
            app.descendants(matching: .any)["fleet.roster.rooms"].exists,
            "Bots scope must hide the Groups section")

        // All scope: both render.
        scopeSegment(app, "All").tap()
        XCTAssertTrue(
            firstMatch(in: app, identifier: "fleet.roster.row.workstation#researcher")
                .waitForExistence(timeout: 10))
        scrollToFind(app, identifier: "fleet.roster.rooms", label: "GROUPS")
    }

    // MARK: 3. Groups terminology

    func testGroupsTerminologyOnLegacyRoomRow() throws {
        let app = launch()
        XCTAssertTrue(
            firstMatch(in: app, identifier: "fleet.roster.row.workstation#researcher")
                .waitForExistence(timeout: 10))
        scrollToFind(app, identifier: "fleet.roster.rooms", label: "GROUPS")
        // The legacy projection row reads the exact §9 sentence.
        let legacy = app.descendants(matching: .any)["fleet.room.row.name:Research Crew"]
        var attempts = 0
        while !(legacy.exists && legacy.label.contains("Read only")) && attempts < 12 {
            app.swipeUp(velocity: .slow)
            attempts += 1
        }
        XCTAssertTrue(
            legacy.waitForExistence(timeout: 5),
            "legacy room row renders")
        XCTAssertTrue(
            legacy.label.localizedCaseInsensitiveContains("Managed by Hermes Desktop"),
            "legacy row carries the managed-by label (got: \(legacy.label))")
        XCTAssertTrue(
            legacy.label.localizedCaseInsensitiveContains("Read only"),
            "legacy row carries the read-only label (got: \(legacy.label))")
    }

    func testOfflineGhostDisablesNewSession() throws {
        let app = launch(extraEnv: ["HERMES_FLEET_ROSTER_BLIP": "1"])

        // Own the scripted workstation connection, then disconnect it so the
        // next roster refresh produces the cached ghost path.
        UITabNavigation.selectTab(app, label: "Fleet")
        XCTAssertTrue(app.navigationBars["Fleet"].waitForExistence(timeout: 10))
        let manage = app.descendants(matching: .any)["fleet.dashboard.gateways.manage"]
        XCTAssertTrue(manage.waitForExistence(timeout: 10))
        manage.tap()
        let gateway = app.descendants(matching: .any)["fleet.gateways.row.workstation"]
        XCTAssertTrue(gateway.waitForExistence(timeout: 10))
        gateway.tap()
        let connect = app.descendants(matching: .any)["fleet.gateway-detail.connect.workstation"]
        XCTAssertTrue(connect.waitForExistence(timeout: 10))
        connect.tap()
        sleep(2)
        app.navigationBars.buttons["BackButton"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Gateways"].waitForExistence(timeout: 10))
        let rowMenu = app.descendants(matching: .any)["fleet.gateways.row.workstation.menu"]
        XCTAssertTrue(rowMenu.waitForExistence(timeout: 10))
        rowMenu.tap()
        XCTAssertTrue(app.buttons["Disconnect"].waitForExistence(timeout: 5))
        app.buttons["Disconnect"].tap()

        UITabNavigation.selectTab(app, label: "Bots")
        let refresh = app.buttons["fleet.roster.refresh"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 10))
        refresh.tap()
        let outage = app.descendants(matching: .any)["fleet.roster.outage.workstation"]
        XCTAssertTrue(outage.waitForExistence(timeout: 15))
        let ghost = app.descendants(matching: .any)["fleet.roster.row.workstation#default"]
        XCTAssertTrue(ghost.waitForExistence(timeout: 10))
        ghost.tap()

        let newSession = app.descendants(matching: .any)["fleet.bot-detail.sessions.new"]
        XCTAssertTrue(newSession.waitForExistence(timeout: 10),
                      "ghost detail keeps New Session discoverable")
        XCTAssertFalse(newSession.isEnabled,
                       "ghost detail must disable the session-create write")
        XCTAssertTrue(newSession.label.localizedCaseInsensitiveContains("New Session"))
    }

    // MARK: 4a. Codex-style chat menu cleanup (dogfood)

    /// The floating Chat button opens the source-qualified compose picker.
    func testChatsFloatingChatOpensComposeWithoutSettings() throws {
        let app = XCUIApplication()
        self.app = app
        app.launchEnvironment["HERMES_FLEET_AUTO_NAV"] = "chats"
        app.launchEnvironment["HERMES_FLEET_NAV_RESET"] = "1"
        app.launch()
        _ = firstMatch(in: app, identifier: "fleet.chats").waitForExistence(timeout: 10)

        // ADR-0010: New Group moved to the Groups tab — the Chats FAB is a
        // direct New-conversation button (no menu wrapper). The glass
        // cluster surfaces to AX by LABEL; label is stable and localized.
        let newChat = firstMatch(in: app, identifier: "fleet.chats.new")
        XCTAssertTrue(newChat.waitForExistence(timeout: 10), "floating new-chat control must render")
        newChat.tap()
        let candidate = app.descendants(matching: .any)["fleet.chats.compose.bot.workstation#researcher"]
        XCTAssertTrue(candidate.waitForExistence(timeout: 10), "direct opens the bot picker")

        // Dismiss the picker and confirm Chat remains the sole floating action.
        let cancel = app.buttons["Cancel"].firstMatch
        if cancel.waitForExistence(timeout: 3) { cancel.tap() }
        _ = candidate.waitForNonExistence(timeout: 5)

        XCTAssertFalse(app.buttons["fleet.chats.settings"].exists)
        XCTAssertTrue(newChat.isHittable)
        XCTAssertTrue(app.navigationBars["Chats"].exists)

    }

    /// Swipe right (leading) on a conversation row exposes Pin; the row
    /// pins via the shared pin store (same identity as the drawer).
    func testChatsSwipeRightPinsConversation() throws {
        let app = XCUIApplication()
        self.app = app
        app.launchEnvironment["HERMES_FLEET_AUTO_NAV"] = "chats"
        app.launchEnvironment["HERMES_FLEET_NAV_RESET"] = "1"
        app.launch()
        _ = firstMatch(in: app, identifier: "fleet.chats").waitForExistence(timeout: 10)

        let row = firstMatch(in: app, identifier: "fleet.chats.session.workstation#default/workstation.default.s1")
        XCTAssertTrue(row.waitForExistence(timeout: 10), "seeded session row must render")
        // The LAST row can sit under the floating cluster — scroll until the
        // row's frame clears it (cluster ≈ y 700-760), then swipe.
        for _ in 0..<4 where row.isHittable && row.frame.maxY > 690 {
            app.swipeUp(velocity: .slow)
        }

        row.swipeRight()
        let pin = firstMatch(in: app, identifier: "fleet.chats.swipe.pin.workstation#default/workstation.default.s1")
        XCTAssertTrue(pin.waitForExistence(timeout: 5), "swipe right exposes the pin action")
        pin.tap()
        // Give the pin store a beat to persist, then verify via the drawer's
        // pinned section (scroll it into the tree if needed).
        sleep(1)
        let drawer = app.buttons["fleet.drawer.open"].firstMatch
        XCTAssertTrue(drawer.waitForExistence(timeout: 5), "drawer affordance")
        drawer.tap()
        let pinnedRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "fleet.drawer.pinned.individual:workstation")).firstMatch
        var found = pinnedRow.waitForExistence(timeout: 8)
        for _ in 0..<3 where !found {
            app.swipeUp(velocity: .slow)
            found = pinnedRow.waitForExistence(timeout: 3)
        }
        XCTAssertTrue(found, "pinning from the Chats swipe feeds the drawer's pinned section")
    }

    /// Swipe left (trailing) exposes Archive + Delete; archive hides locally
    /// with the honest device-level notice; delete confirms first.
    func testChatsSwipeLeftArchiveAndDelete() throws {
        let app = XCUIApplication()
        self.app = app
        app.launchEnvironment["HERMES_FLEET_AUTO_NAV"] = "chats"
        app.launchEnvironment["HERMES_FLEET_NAV_RESET"] = "1"
        app.launch()
        _ = firstMatch(in: app, identifier: "fleet.chats").waitForExistence(timeout: 10)

        let row0 = firstMatch(in: app, identifier: "fleet.chats.session.workstation#default/workstation.default.s2")
        if !row0.waitForExistence(timeout: 5) || !row0.isHittable {
            app.swipeUp(velocity: .slow)
        }
        let row = firstMatch(in: app, identifier: "fleet.chats.session.workstation#default/workstation.default.s2")
        XCTAssertTrue(row.waitForExistence(timeout: 10), "second seeded session row must render")

        row.swipeLeft()
        let archive = firstMatch(in: app, identifier: "fleet.chats.swipe.archive.workstation#default/workstation.default.s2")
        XCTAssertTrue(archive.waitForExistence(timeout: 5), "swipe left exposes archive")
        let del = firstMatch(in: app, identifier: "fleet.chats.swipe.delete.workstation#default/workstation.default.s2")
        XCTAssertTrue(del.exists, "swipe left exposes delete")
        archive.tap()

        let noticePredicate = NSPredicate(format: "label CONTAINS %@", "Archived on this device")
        let notice = app.descendants(matching: .any).matching(noticePredicate).firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 5), "archive surfaces the honest device-level notice")
        app.buttons["fleet.drawer.open"].firstMatch.tap()
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.drawer").waitForExistence(timeout: 5))
        XCTAssertFalse(firstMatch(in: app, identifier: "fleet.drawer.recent.workstation#default/workstation.default.s2").exists,
                       "Chats archive also hides the drawer row")

        app.buttons["fleet.drawer.destination.chats"].firstMatch.tap()
        let search = app.searchFields["Conversations and bots"].firstMatch
        if !search.isHittable { app.swipeDown() }
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("Replay plan review")
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.swipeLeft()
        let restore = app.buttons["Unarchive"].firstMatch
        XCTAssertTrue(restore.waitForExistence(timeout: 5), "Search must allow restoring archived matches")
        restore.tap()
        app.terminate()
        app.launch()
        UITabNavigation.selectTab(app, label: "Chats")
        XCTAssertTrue(row.waitForExistence(timeout: 10), "Restored session must persist outside search")
    }

    /// Build 96 feedback evidence: Pin/Delete swipe icons rendered blank.
    /// Attaches the real leading and trailing swipe renders of the Chats list
    /// so the icon ink can be inspected under the simulator's current
    /// appearance/accent (no assertion on pixels — the tint contrast contract
    /// is unit-tested in FleetThemeTests).
    func testChatsSwipeActionsRenderEvidence() throws {
        let app = XCUIApplication()
        self.app = app
        app.launchEnvironment["HERMES_FLEET_AUTO_NAV"] = "chats"
        app.launchEnvironment["HERMES_FLEET_NAV_RESET"] = "1"
        app.launch()
        _ = firstMatch(in: app, identifier: "fleet.chats").waitForExistence(timeout: 10)
        let id = "fleet.chats.session.workstation#default/workstation.default.s2"
        let row = firstMatch(in: app, identifier: id)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        for _ in 0..<4 where row.isHittable && row.frame.maxY > 690 { app.swipeUp(velocity: .slow) }

        func attach(_ name: String) {
            let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        row.swipeRight()
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.chats.swipe.pin.workstation#default/workstation.default.s2").waitForExistence(timeout: 5))
        sleep(1)
        attach("swipe-leading-pin")
        row.tap() // close the open swipe
        sleep(1)
        row.swipeLeft()
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.chats.swipe.delete.workstation#default/workstation.default.s2").waitForExistence(timeout: 5))
        sleep(1)
        attach("swipe-trailing-delete-archive")
    }

    /// Render evidence for the DRAWER's swipe actions (same tints as Chats).
    func testDrawerSwipeActionsRenderEvidence() throws {
        let app = launch(extraEnv: ["HERMES_FLEET_AUTO_NAV": "chats"])
        let entryID = "workstation#default/workstation.default.s1"
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.chats.session." + entryID).waitForExistence(timeout: 10))
        app.buttons["fleet.drawer.open"].firstMatch.tap()
        let recent = firstMatch(in: app, identifier: "fleet.drawer.recent." + entryID)
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        for _ in 0..<4 where !recent.isHittable {
            firstMatch(in: app, identifier: "fleet.drawer").swipeUp(velocity: .slow)
        }
        recent.swipeRight()
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.drawer.swipe.pin.individual:" + entryID).waitForExistence(timeout: 5))
        sleep(1)
        attachShot("drawer-swipe-leading-pin")
        recent.swipeLeft() // closes the leading swipe
        sleep(1)
        recent.swipeLeft() // opens the trailing actions
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.drawer.swipe.archive.individual:" + entryID).waitForExistence(timeout: 5))
        sleep(1)
        attachShot("drawer-swipe-trailing-delete-archive")
    }

    func testDrawerSwipePinUnpinArchiveAndDelete() throws {
        let app = launch(extraEnv: ["HERMES_FLEET_AUTO_NAV": "chats"])
        let entryID = "workstation#default/workstation.default.s1"
        let identity = "individual:" + entryID
        let chat = firstMatch(in: app, identifier: "fleet.chats.session." + entryID)
        XCTAssertTrue(chat.waitForExistence(timeout: 10))
        app.buttons["fleet.drawer.open"].firstMatch.tap()
        let recent = firstMatch(in: app, identifier: "fleet.drawer.recent." + entryID)
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        for _ in 0..<4 where !recent.isHittable {
            firstMatch(in: app, identifier: "fleet.drawer").swipeUp(velocity: .slow)
        }
        recent.swipeRight()
        let pin = firstMatch(in: app, identifier: "fleet.drawer.swipe.pin." + identity)
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        pin.tap()
        let pinned = firstMatch(in: app, identifier: "fleet.drawer.pinned." + identity)
        XCTAssertTrue(pinned.waitForExistence(timeout: 5))
        pinned.swipeRight()
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        XCTAssertEqual(pin.label, "Unpin")
        pin.tap()
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        recent.swipeRight()
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        pin.tap()
        XCTAssertTrue(pinned.waitForExistence(timeout: 5))
        pinned.swipeLeft()
        let archive = firstMatch(in: app, identifier: "fleet.drawer.swipe.archive." + identity)
        let delete = firstMatch(in: app, identifier: "fleet.drawer.swipe.delete." + identity)
        XCTAssertTrue(archive.waitForExistence(timeout: 5), "row swipe must not dismiss the drawer")
        XCTAssertTrue(delete.exists)
        delete.tap()
        XCTAssertTrue(app.alerts["Delete conversation?"].waitForExistence(timeout: 5))
        app.alerts.buttons["Cancel"].tap()
        XCTAssertTrue(pinned.exists, "Cancel retains the conversation")
        pinned.swipeLeft()
        XCTAssertTrue(archive.waitForExistence(timeout: 5))
        archive.tap()
        XCTAssertTrue(pinned.waitForNonExistence(timeout: 5))
        XCTAssertFalse(recent.exists)
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.drawer.archived.notice").exists)
        app.buttons["fleet.drawer.destination.chats"].tap()
        XCTAssertTrue(chat.waitForNonExistence(timeout: 5), "drawer archive updates the already mounted Chats list")

        app.buttons["fleet.drawer.open"].firstMatch.tap()
        let secondID = "workstation#default/workstation.default.s2"
        let second = firstMatch(in: app, identifier: "fleet.drawer.recent." + secondID)
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        for _ in 0..<4 where !second.isHittable {
            firstMatch(in: app, identifier: "fleet.drawer").swipeUp(velocity: .slow)
        }
        second.swipeLeft()
        let remove = firstMatch(in: app, identifier: "fleet.drawer.swipe.delete.individual:" + secondID)
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        XCTAssertTrue(app.alerts["Delete conversation?"].waitForExistence(timeout: 5))
        app.alerts["Delete conversation?"].buttons["Delete"].firstMatch.tap()
        XCTAssertTrue(second.waitForNonExistence(timeout: 5))
        app.buttons["fleet.drawer.destination.chats"].tap()
        XCTAssertFalse(firstMatch(in: app, identifier: "fleet.chats.session." + secondID).exists)

        app.terminate()
        app.launchEnvironment.removeValue(forKey: "HERMES_FLEET_NAV_RESET")
        app.launch()
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.chats").waitForExistence(timeout: 10))
        XCTAssertFalse(chat.exists, "archive persists across relaunch")
        XCTAssertFalse(firstMatch(in: app, identifier: "fleet.chats.session." + secondID).exists)
        app.buttons["fleet.drawer.open"].firstMatch.tap()
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.drawer").waitForExistence(timeout: 5))
        XCTAssertFalse(pinned.exists)
        XCTAssertFalse(recent.exists)
        XCTAssertFalse(second.exists)
        // Non-chat chrome retains the shell's swipe-to-dismiss behavior.
        app.buttons["fleet.drawer.destination.fleet"].swipeLeft()
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.drawer").waitForNonExistence(timeout: 5))
    }

    // MARK: Drawer Recents → conversation (Build 96: blank destination)

    private func attachShot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Opens a Recents row from the drawer and asserts the conversation really
    /// renders (header + composer), not a blank pushed destination.
    private func openRecentFromDrawerAndAssertConversation(
        _ app: XCUIApplication, sessionID: String, shot: String
    ) {
        let drawerButton = app.buttons["fleet.drawer.open"].firstMatch
        XCTAssertTrue(drawerButton.waitForExistence(timeout: 10))
        drawerButton.tap()
        let recent = firstMatch(in: app, identifier: "fleet.drawer.recent.workstation#default/workstation.default.\(sessionID)")
        XCTAssertTrue(recent.waitForExistence(timeout: 10), "Recents must list \(sessionID)")
        for _ in 0..<4 where !recent.isHittable {
            firstMatch(in: app, identifier: "fleet.drawer").swipeUp(velocity: .slow)
        }
        recent.tap()
        let header = app.descendants(matching: .any)["fleet.conversation.header"].firstMatch
        let landed = header.waitForExistence(timeout: 10)
        attachShot(shot)
        XCTAssertTrue(landed, "\(shot): the drawer Recents row must open a rendered conversation (header missing = blank destination)")
        XCTAssertTrue(app.textFields["fleet.conversation.composer"].firstMatch.waitForExistence(timeout: 10),
                      "\(shot): the conversation composer must render")
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.drawer").waitForNonExistence(timeout: 5))
    }

    /// The Chats stack has never been mounted in this process (cold launch on
    /// Bots); a PINNED row persists across launches, so it is the drawer route
    /// that exists before any Chats load.
    func testDrawerPinnedOpensConversationBeforeChatsEverMounted() throws {
        let first = launch(extraEnv: ["HERMES_FLEET_AUTO_NAV": "chats"])
        let id = "workstation#default/workstation.default.s1"
        let row = firstMatch(in: first, identifier: "fleet.chats.session." + id)
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.swipeRight()
        let pin = firstMatch(in: first, identifier: "fleet.chats.swipe.pin." + id)
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        pin.tap()
        sleep(1)
        first.terminate()

        let app = XCUIApplication()
        self.app = app
        app.launchEnvironment["HERMES_FLEET_AUTO_NAV"] = "roster"   // Bots; Chats never mounted
        app.launch()
        UITabNavigation.shellReady(app)
        let drawerButton = app.buttons["fleet.drawer.open"].firstMatch
        XCTAssertTrue(drawerButton.waitForExistence(timeout: 10))
        drawerButton.tap()
        let pinned = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "fleet.drawer.pinned.individual:workstation")).firstMatch
        XCTAssertTrue(pinned.waitForExistence(timeout: 10), "pinned row persists across launch")
        pinned.tap()
        let landed = app.descendants(matching: .any)["fleet.conversation.header"].firstMatch.waitForExistence(timeout: 10)
        sleep(2)
        attachShot("pinned-before-chats-mounted")
        XCTAssertTrue(landed, "pinned row opened before Chats was ever mounted must show the conversation")
        XCTAssertTrue(app.textFields["fleet.conversation.composer"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.drawer").waitForNonExistence(timeout: 5))
    }

    func testDrawerRecentOpensConversationFromChatsRoot() throws {
        let app = launch(extraEnv: ["HERMES_FLEET_AUTO_NAV": "chats"])
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.chats.session.workstation#default/workstation.default.s1").waitForExistence(timeout: 10))
        openRecentFromDrawerAndAssertConversation(app, sessionID: "s1", shot: "recent-from-chats-root")
    }

    func testDrawerRecentOpensConversationFromAnotherConversation() throws {
        let app = launch(extraEnv: ["HERMES_FLEET_AUTO_NAV": "chats"])
        let first = firstMatch(in: app, identifier: "fleet.chats.session.workstation#default/workstation.default.s1")
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        first.tap()
        XCTAssertTrue(app.descendants(matching: .any)["fleet.conversation.header"].firstMatch.waitForExistence(timeout: 10))
        openRecentFromDrawerAndAssertConversation(app, sessionID: "s2", shot: "recent-from-open-conversation")
    }

    func testDrawerRecentOpensConversationFromAnotherTab() throws {
        let app = launch(extraEnv: ["HERMES_FLEET_AUTO_NAV": "chats"])
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.chats.session.workstation#default/workstation.default.s1").waitForExistence(timeout: 10))
        UITabNavigation.selectTab(app, label: "Bots")
        XCTAssertTrue(app.navigationBars["Bots"].waitForExistence(timeout: 10))
        openRecentFromDrawerAndAssertConversation(app, sessionID: "s1", shot: "recent-from-bots-tab")
    }

    // MARK: 4. Chats Compose + heading

    func testChatsAndDrawerExcludeScheduledRunsAndEmptyDrafts() throws {
        let app = XCUIApplication()
        self.app = app
        app.launchEnvironment["HERMES_FLEET_AUTO_NAV"] = "chats"
        app.launchEnvironment["HERMES_FLEET_NAV_RESET"] = "1"
        app.launchEnvironment["HERMES_FLEET_CHAT_SOURCE_FIXTURE"] = "1"
        app.launch()

        let human = firstMatch(in: app, identifier: "fleet.chats.session.workstation#default/workstation.default.s1")
        XCTAssertTrue(human.waitForExistence(timeout: 10), "human conversation must load")
        for id in ["cron-1", "empty-1"] {
            XCTAssertFalse(firstMatch(in: app, identifier: "fleet.chats.session.workstation#default/workstation.default.\(id)").exists,
                           "Chats must not show \(id)")
        }

        let drawer = app.buttons["fleet.drawer.open"].firstMatch
        XCTAssertTrue(drawer.waitForExistence(timeout: 5))
        drawer.tap()
        XCTAssertTrue(firstMatch(in: app, identifier: "fleet.drawer.recent.workstation#default/workstation.default.s1")
            .waitForExistence(timeout: 5), "drawer Recents must show the human conversation")
        for id in ["cron-1", "empty-1"] {
            XCTAssertFalse(firstMatch(in: app, identifier: "fleet.drawer.recent.workstation#default/workstation.default.\(id)").exists,
                           "drawer Recents must not show \(id)")
        }
    }

    func testChatsComposeOpensSourceQualifiedBotPicker() throws {
        let app = XCUIApplication()
        self.app = app
        app.launchEnvironment["HERMES_FLEET_AUTO_NAV"] = "chats"
        app.launchEnvironment["HERMES_FLEET_NAV_RESET"] = "1"
        app.launch()

        // ADR-0010: the FAB opens the source-qualified bot picker DIRECTLY
        // (the New conversation / New Group menu is retired).
        let newChat2 = firstMatch(in: app, identifier: "fleet.chats.new")
        XCTAssertTrue(newChat2.waitForExistence(timeout: 10))
        newChat2.tap()
        let candidate = app.descendants(matching: .any)["fleet.chats.compose.bot.workstation#researcher"]
        XCTAssertTrue(
            candidate.waitForExistence(timeout: 10),
            "compose sheet must list source-qualified bot candidates")
        XCTAssertTrue(
            candidate.label.localizedCaseInsensitiveContains("workstation"),
            "compose row carries gateway provenance (got: \(candidate.label))")
    }

    /// Fleet-wide group journey: the creation sheet is entered from Chats,
    /// presents Bots from two distinct gateway routes, and opens the resulting
    /// hosted conversation after the scripted peer setup completes.
    func testChatsNewGroupCreatesAndOpensCrossGatewayRoom() throws {
        let app = XCUIApplication()
        self.app = app
        app.launchEnvironment["HERMES_FLEET_AUTO_NAV"] = "groups"
        app.launchEnvironment["HERMES_FLEET_NAV_RESET"] = "1"
        app.launch()

        // ADR-0010: New Group lives on the Groups tab now (moved from the
        // Chats new-chat menu). The Groups FAB opens CreateRoomSheet.
        let groupsSurface = firstMatch(in: app, identifier: "fleet.groups")
        XCTAssertTrue(groupsSurface.waitForExistence(timeout: 10), "Groups tab root renders")
        let newGroup = firstMatch(in: app, identifier: "fleet.groups.new")
        XCTAssertTrue(newGroup.waitForExistence(timeout: 10), "Groups exposes New Group")
        newGroup.tap()

        let name = app.textFields["fleet.room.create.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 10), "group name field renders")
        name.tap()
        name.typeText("Fleet Cross-Machine")

        let workstation = app.descendants(matching: .any)["fleet.room.create.candidate.workstation#researcher"]
        let renderBox = app.descendants(matching: .any)["fleet.room.create.candidate.render-box#default"]
        XCTAssertTrue(workstation.waitForExistence(timeout: 10), "workstation Bot is listed")
        XCTAssertTrue(renderBox.waitForExistence(timeout: 10), "render-box Bot is listed in the same picker")
        XCTAssertTrue(workstation.label.localizedCaseInsensitiveContains("Workstation"))
        XCTAssertTrue(renderBox.label.localizedCaseInsensitiveContains("Render Box"))

        workstation.tap()
        renderBox.tap()
        let submit = app.buttons["fleet.room.create.submit"]
        XCTAssertTrue(submit.waitForExistence(timeout: 5))
        XCTAssertTrue(submit.isEnabled, "two reachable Bots satisfy the frozen roster minimum")

        let pickerShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        pickerShot.name = "build44-fleet-wide-group-picker"
        pickerShot.lifetime = .keepAlways
        add(pickerShot)

        submit.tap()

        XCTAssertTrue(
            app.descendants(matching: .any)["fleet.room.chat"].waitForExistence(timeout: 15),
            "successful cross-gateway creation opens the interactive hosted room")
        XCTAssertTrue(
            app.descendants(matching: .any)["fleet.room.member.Researcher"].waitForExistence(timeout: 5),
            "host member remains attributed")
        XCTAssertTrue(
            app.descendants(matching: .any)["fleet.room.member.Default"].waitForExistence(timeout: 5),
            "remote member remains attributed")
        let composer = app.textFields["fleet.room.composer.field"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5), "hosted room exposes its composer")
        XCTAssertTrue(composer.isEnabled, "a successfully linked hosted room remains interactive")
        XCTAssertEqual(composer.placeholderValue, "Message the room (@ to mention)")
        composer.tap()
        composer.typeText("Coordinate this")
        let send = app.buttons["fleet.room.send"]
        XCTAssertTrue(send.waitForExistence(timeout: 5), "interactive room exposes send")
        send.tap()
        XCTAssertTrue(
            app.staticTexts["Coordinate this"].waitForExistence(timeout: 5),
            "the user message is rendered in the authoritative room transcript")

        let roomShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        roomShot.name = "build44-cross-gateway-group-chat"
        roomShot.lifetime = .keepAlways
        add(roomShot)
    }

    func testDrawerAndAppearanceAtAccessibility4() throws {
        let app = XCUIApplication()
        self.app = app
        app.launchEnvironment["HERMES_FLEET_NAV_RESET"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXL"]
        app.launch()
        _ = UITabNavigation.openDrawer(app)
        let scheduled = app.buttons["fleet.drawer.destination.cron"].firstMatch
        let inbox = app.buttons["fleet.drawer.destination.inbox"].firstMatch
        let footer = app.buttons["fleet.drawer.new-chat"].firstMatch
        XCTAssertTrue(scheduled.waitForExistence(timeout: 5))
        XCTAssertTrue(footer.waitForExistence(timeout: 5))
        attachShot("ax4-drawer")
        let chats = app.buttons["fleet.drawer.destination.chats"].firstMatch
        let fits = scheduled.frame.height <= chats.frame.height + 3
        XCTAssertTrue(inbox.waitForExistence(timeout: 5))
        let visible = inbox.frame.height > 0 && inbox.frame.maxY <= footer.frame.minY
        inbox.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.descendants(matching: .any)["fleet.inbox"].firstMatch.waitForExistence(timeout: 8))
        _ = UITabNavigation.openDrawer(app)
        app.buttons["fleet.drawer.destination.settings"].firstMatch.tap()
        XCTAssertTrue(app.buttons["fleet.settings.appearance"].firstMatch.waitForExistence(timeout: 8))
        attachShot("ax4-settings")
        XCTAssertTrue(fits, "Scheduled should fit a single row")
        XCTAssertTrue(visible, "Inbox must clear the pinned footer")
    }

    func testGroupsHomeHeaderAtAccessibility5() throws {
        let app = XCUIApplication()
        self.app = app
        app.launchEnvironment["HERMES_FLEET_AUTO_NAV"] = "groups"
        app.launchEnvironment["HERMES_FLEET_NAV_RESET"] = "1"
        app.launchArguments += ["-UIPreferredContentSizeCategoryName",
                                "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()

        let surface = app.descendants(matching: .any)["fleet.groups"]
        let title = app.navigationBars["Groups"].firstMatch
        let newGroup = app.buttons["fleet.groups.new"]
        let search = app.searchFields["Search groups and members"].firstMatch
        XCTAssertTrue(surface.waitForExistence(timeout: 15), "Groups home renders at AX5")
        XCTAssertTrue(title.exists, "Groups title remains visible at AX5")
        XCTAssertTrue(search.exists, "Groups search remains present at AX5")
        XCTAssertTrue(title.frame.intersects(app.windows.firstMatch.frame))
        XCTAssertTrue(newGroup.frame.intersects(app.windows.firstMatch.frame))
        XCTAssertLessThanOrEqual(newGroup.frame.maxY, search.frame.minY,
                                 "New Group action clears the searchable bottom bar at AX5")
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "d1-groups-home-accessibility5"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        newGroup.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.textFields["fleet.room.create.name"].waitForExistence(timeout: 10),
                      "New Group opens from the AX5 Groups home")
    }

    // MARK: 5. Chats refresh-failure surface (dogfood corrective pass F2/F3)

    /// F2: a container `accessibilityIdentifier` on the failure surface
    /// overrode every descendant id, so `fleet.chats.refresh.retry` matched
    /// ZERO elements even though a hittable Retry button was on screen.
    /// F3: the compact Retry's AX frame stayed at the label size despite
    /// `.frame(minHeight: 44)` (QA measured 34.3 × 15.7).
    ///
    /// Deterministic probe: fail the session read for ONE gateway
    /// (`HERMES_FLEET_SESSIONS_FAIL`) while another keeps usable sessions →
    /// the compact INLINE surface renders. The Retry control must be
    /// discoverable by its own identifier AND be a genuine 44pt tap target.
    func testChatsInlineRefreshFailureRetryIsDiscoverableAndMeetsTapTarget() throws {
        let app = XCUIApplication()
        self.app = app
        app.launchEnvironment["HERMES_FLEET_AUTO_NAV"] = "chats"
        app.launchEnvironment["HERMES_FLEET_NAV_RESET"] = "1"
        app.launchEnvironment["HERMES_FLEET_SESSIONS_FAIL"] = "render-box"
        app.launch()

        let inline = app.descendants(matching: .any)["fleet.chats.refresh.inline"]
        XCTAssertTrue(inline.waitForExistence(timeout: 15),
                      "a partial refresh failure must render the compact inline surface")

        let retry = app.buttons["fleet.chats.refresh.retry"].firstMatch
        XCTAssertTrue(retry.waitForExistence(timeout: 5),
                      "the Retry control must be discoverable by its own identifier")
        XCTAssertTrue(retry.isHittable, "the Retry control must be hittable")

        let frame = retry.frame
        XCTAssertGreaterThanOrEqual(
            frame.height, 44,
            "Retry's rendered accessibility frame must be a real tap target (height was \(frame.height))")
        XCTAssertGreaterThanOrEqual(
            frame.width, 44,
            "Retry's rendered accessibility frame must be a real tap target (width was \(frame.width))")
    }
}
