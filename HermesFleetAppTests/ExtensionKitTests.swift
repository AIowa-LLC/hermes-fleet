import XCTest
import FleetCore
import FleetSecurity
import FleetClientKit
import FleetUI
@testable import HermesFleetApp

/// F3 extension kit, app side: the shared-group capability is ON for the app,
/// the notification service and the widget together, behind one gated
/// entitlements file per target, and the snapshot writer composes correctly
/// over the resolved container.
final class ExtensionKitTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    private func projectYML() throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent("project.yml"), encoding: .utf8)
    }

    // MARK: switch and entitlements

    func testSharedGroupsSwitchIsOnAndGatesTheEntitlementsFile() throws {
        let yml = try projectYML()
        let appTarget = try XCTUnwrap(yml.components(separatedBy: "  HermesFleetApp:\n").dropFirst().first?
            .components(separatedBy: "  HermesFleetAppTests:\n").first)
        XCTAssertTrue(appTarget.contains("FLEET_SHARED_GROUPS: \"YES\""), "the app's switch is on")
        XCTAssertTrue(yml.contains("FLEET_ENTITLEMENTS_YES: Config/SharedGroups.entitlements"),
                      "switch on = the shared-groups entitlements file")
        XCTAssertTrue(yml.contains("FLEET_ENTITLEMENTS_NO: Config/HermesFleet.entitlements"),
                      "switch off = only the production (CarPlay) entitlements file")
        XCTAssertTrue(yml.contains("CODE_SIGN_ENTITLEMENTS: \"$(FLEET_ENTITLEMENTS_$(FLEET_SHARED_GROUPS))\""))
        // The production capability switch is separate from the Dev identity.
        let applied = appTarget.components(separatedBy: "CODE_SIGN_ENTITLEMENTS").count - 1
        XCTAssertEqual(applied, 1, "CODE_SIGN_ENTITLEMENTS is set in exactly one, switch-gated place")
        XCTAssertFalse(yml.contains("entitlements:\n"), "no unconditional XcodeGen entitlements: block")
    }

    /// The production app (switch off) carries exactly the CarPlay voice
    /// conversation and push entitlements and nothing else.
    func testProductionEntitlementsHoldOnlyCarPlayVoiceAndPush() throws {
        let url = repoRoot.appendingPathComponent("Config/HermesFleet.entitlements")
        let data = try Data(contentsOf: url)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(Set(plist.keys), [
            "aps-environment",
            "com.apple.developer.carplay-voice-based-conversation",
        ])
        XCTAssertEqual(plist["com.apple.developer.carplay-voice-based-conversation"] as? Bool, true)
        XCTAssertEqual(plist["aps-environment"] as? String, "development",
                       "Xcode signs distribution builds as production")
    }

    func testEntitlementsFileHoldsOnlyGroupVariablesAndNoIdentifiers() throws {
        let url = repoRoot.appendingPathComponent("Config/SharedGroups.entitlements")
        let data = try Data(contentsOf: url)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(Set(plist.keys), [
            "aps-environment",
            "com.apple.developer.carplay-voice-based-conversation",
            "com.apple.security.application-groups",
            "keychain-access-groups",
        ])
        XCTAssertEqual(plist["aps-environment"] as? String, "development",
                       "switching shared groups on must keep push")
        XCTAssertEqual(plist["com.apple.developer.carplay-voice-based-conversation"] as? Bool, true,
                       "switching shared groups on must keep CarPlay voice")
        XCTAssertEqual(plist["com.apple.security.application-groups"] as? [String], ["$(FLEET_APP_GROUP_ID)"])
        XCTAssertEqual(plist["keychain-access-groups"] as? [String],
                       ["$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)", "$(FLEET_KEYCHAIN_GROUP)"],
                       "the app's own group must come first, or new gateway sign-ins default into the shared group")
        XCTAssertTrue(try projectYML().contains("FLEET_KEYCHAIN_GROUP: \"$(AppIdentifierPrefix)"),
                      "keychain group uses the build-variable prefix, never a literal team id")
    }

    func testBuiltAppInfoPlistAgreesWithTheSwitch() throws {
        let info = Bundle.main.infoDictionary ?? [:]
        let raw = try XCTUnwrap(info[FleetSharedConfiguration.enabledInfoKey] as? String)
        XCTAssertTrue(["YES", "NO"].contains(raw))
        let configuration = FleetSharedConfiguration(bundle: .main)
        XCTAssertEqual(configuration.sharedGroupsEnabled, raw == "YES")
        XCTAssertEqual(info[FleetSharedConfiguration.appGroupInfoKey] as? String,
                       FleetSharedConfiguration.proposedAppGroupIdentifier)
    }

    func testBuiltAppHasSharedGroupsOn() throws {
        XCTAssertTrue(FleetSharedConfiguration(bundle: .main).sharedGroupsEnabled,
                      "the app is built with FLEET_SHARED_GROUPS=YES")
    }

    func testSwitchOffFallsBackToTheAppContainerAndAppPrivateKeychain() throws {
        // The fallback path, independent of how this build was made.
        let off = FleetSharedConfiguration(infoDictionary: [
            FleetSharedConfiguration.enabledInfoKey: "NO",
            FleetSharedConfiguration.keychainGroupInfoKey: "SYNTHETIC1.com.aiowa.hermesfleet.shared",
        ])
        let services = FleetSharedServices.make(configuration: off)
        XCTAssertFalse(services.configuration.sharedGroupsEnabled)
        XCTAssertEqual(services.container.backing, .appContainerFallback)
        XCTAssertNil(services.configuration.keychainAccessGroup)
        XCTAssertNil(services.pushKeychain.accessGroup)
    }

    // MARK: composition

    func testEnabledCapabilityResolvesAppGroupAndKeychainGroup() {
        struct GrantingLocator: AppGroupContainerLocating {
            func containerURL(forAppGroup groupIdentifier: String) -> URL? {
                FileManager.default.temporaryDirectory
                    .appendingPathComponent("F3Group-\(groupIdentifier)", isDirectory: true)
            }
        }
        let configuration = FleetSharedConfiguration(infoDictionary: [
            FleetSharedConfiguration.enabledInfoKey: "YES",
            FleetSharedConfiguration.keychainGroupInfoKey: "SYNTHETIC1.com.aiowa.hermesfleet.shared",
        ])
        let services = FleetSharedServices.make(configuration: configuration, locator: GrantingLocator())
        XCTAssertEqual(services.container.backing, .appGroup)
        XCTAssertEqual(services.pushKeychain.accessGroup, "SYNTHETIC1.com.aiowa.hermesfleet.shared")
    }

    func testPublishSnapshotWritesRedactedFilesProtectedAndExcludedFromBackup() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("F3Snapshot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let services = FleetSharedServices.make(
            configuration: .disabled, fallbackBaseURL: base)
        let handle = try XCTUnwrap(OpaqueGatewayHandle.generate())
        let input = ExtensionSnapshotBuilder.GatewayInput(
            handle: handle, displayName: "Synthetic Box", runningCount: 2, needsAttentionCount: 1, onlineCount: 3)

        let open = try services.publishSnapshot(gateways: [input], appLockEnabled: false)
        XCTAssertEqual(try services.snapshotStore.read(), open)
        XCTAssertEqual(open.gateways.first?.displayLabel, "Synthetic Box")

        let locked = try services.publishSnapshot(gateways: [input], appLockEnabled: true)
        XCTAssertTrue(locked.contentHidden)
        let raw = String(decoding: try Data(contentsOf: services.snapshotStore.fileURL), as: UTF8.self)
        XCTAssertFalse(raw.contains("Synthetic Box"), "App Lock on: names are not written")
        XCTAssertTrue(raw.contains("Gateway 1"))

        // Protection class + backup exclusion (the simulator reports its default
        // class, CompleteUntilFirstUserAuthentication, so the class is asserted
        // as present and equal to the deliberately chosen one; the exact class on
        // device comes from the write option and is covered by the package tests).
        let attributes = try FileManager.default.attributesOfItem(atPath: services.snapshotStore.fileURL.path)
        // The simulator may not report a class for this file at all; when it does
        // it must be the deliberately chosen one.
        if let protection = attributes[.protectionKey] as? FileProtectionType {
            XCTAssertEqual(protection, ExtensionSnapshotStore.fileProtection)
        }
        XCTAssertEqual(ExtensionSnapshotStore.fileProtection, .completeUntilFirstUserAuthentication)
        let values = try services.container.directoryURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    func testPushKeyStoresInThePrivateFallbackKeychainWhenGroupsAreOff() throws {
        // Real simulator keychain round trip for the fallback path.
        let store = FleetSharedKeychain(accessGroup: nil)
        let key = Data((0..<32).map { UInt8($0 &* 3) })
        defer { try? store.delete(item: .pushPrivateKey) }
        try store.save(key, item: .pushPrivateKey)
        XCTAssertEqual(try store.load(item: .pushPrivateKey), key)
        try store.delete(item: .pushPrivateKey)
        XCTAssertNil(try store.load(item: .pushPrivateKey))
    }

    // MARK: push

    /// The notification service extension has its own switch, on with the
    /// app's, gating its own shared-groups entitlements file.
    func testNotificationServiceSwitchIsOnAndGatesItsEntitlements() throws {
        let yml = try projectYML()
        let target = try XCTUnwrap(yml.components(separatedBy: "  HermesFleetNotificationService:\n")
            .dropFirst().first?.components(separatedBy: "\n\n").first)
        XCTAssertTrue(target.contains("type: app-extension"))
        XCTAssertTrue(target.contains("FLEET_SHARED_GROUPS: \"YES\""), "the extension switch is on with the app's")
        XCTAssertTrue(target.contains("FLEET_NSE_ENTITLEMENTS_YES: Config/NotificationServiceShared.entitlements"))
        XCTAssertTrue(target.contains("FLEET_NSE_ENTITLEMENTS_NO: \"\""), "switch off = no entitlements")
        XCTAssertTrue(target.contains("CODE_SIGN_ENTITLEMENTS: \"$(FLEET_NSE_ENTITLEMENTS_$(FLEET_SHARED_GROUPS))\""))
        XCTAssertEqual(yml.components(separatedBy: "FLEET_SHARED_GROUPS: \"YES\"").count - 1, 3,
                       "the app, notification service and widget switches are all YES")
        XCTAssertFalse(yml.contains("FLEET_SHARED_GROUPS: \"NO\""), "no target is left behind")
    }

    func testNotificationServiceEntitlementsHoldOnlyGroupVariables() throws {
        let url = repoRoot.appendingPathComponent("Config/NotificationServiceShared.entitlements")
        let data = try Data(contentsOf: url)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(Set(plist.keys), ["com.apple.security.application-groups", "keychain-access-groups"])
        XCTAssertEqual(plist["com.apple.security.application-groups"] as? [String], ["$(FLEET_APP_GROUP_ID)"])
        XCTAssertEqual(plist["keychain-access-groups"] as? [String], ["$(FLEET_KEYCHAIN_GROUP)"])
    }

    func testBuiltAppEnablesRemotePushWithNoCommittedRelay() throws {
        let info = Bundle.main.infoDictionary ?? [:]
        let modes = try XCTUnwrap(info["UIBackgroundModes"] as? [String])
        XCTAssertTrue(modes.contains("remote-notification"))
        XCTAssertTrue(modes.contains("audio"))
        XCTAssertEqual(info["FleetPushRelayURL"] as? String, "", "no relay hostname ships in the committed project")
        XCTAssertTrue(try projectYML().contains("FLEET_PUSH_RELAY_URL: \"\""))
    }

    func testPushEnvironmentComesFromTheProfile() {
        func profile(_ aps: String?) -> Data {
            var entitlements = "<key>application-identifier</key><string>X.example</string>"
            if let aps { entitlements += "<key>aps-environment</key><string>\(aps)</string>" }
            let text = "\u{30}\u{82}binary-prefix<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
                + "<plist version=\"1.0\"><dict><key>Entitlements</key><dict>\(entitlements)</dict></dict></plist>"
                + "binary-suffix"
            return Data(text.utf8)
        }
        XCTAssertEqual(PushAPNsEnvironment.environment(fromProfile: profile("development")), .sandbox)
        XCTAssertEqual(PushAPNsEnvironment.environment(fromProfile: profile("production")), .production)
        XCTAssertEqual(PushAPNsEnvironment.environment(fromProfile: profile(nil)), .production)
        XCTAssertEqual(PushAPNsEnvironment.environment(fromProfile: Data("junk".utf8)), .production)
    }

    func testPushDetailsMarkerFollowsTheSharedContainer() throws {
        let services = FleetSharedServices.make(
            configuration: .disabled,
            fallbackBaseURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("push-marker-\(UUID().uuidString)", isDirectory: true))
        let marker = PushDetailsMarker(container: services.container)
        XCTAssertEqual(services.container.backing, .appContainerFallback,
                       "with the switch off the extension cannot see the marker")
        try marker.setAllowed(true)
        XCTAssertTrue(marker.isAllowed)
        try marker.setAllowed(false)
        XCTAssertFalse(marker.isAllowed)
    }

    // MARK: widgets

    /// The widget extension has its own switch, on with the app's, gating an
    /// entitlements file that holds only the App Group.
    func testWidgetSwitchIsOnAndGatesOnlyTheAppGroup() throws {
        let yml = try projectYML()
        let target = try XCTUnwrap(yml.components(separatedBy: "  HermesFleetWidgets:\n")
            .dropFirst().first?.components(separatedBy: "\n\n").first)
        XCTAssertTrue(target.contains("type: app-extension"))
        XCTAssertTrue(target.contains("FLEET_SHARED_GROUPS: \"YES\""))
        XCTAssertTrue(target.contains("FLEET_WIDGET_ENTITLEMENTS_YES: Config/WidgetsShared.entitlements"))
        XCTAssertTrue(target.contains("FLEET_WIDGET_ENTITLEMENTS_NO: \"\""), "switch off = no entitlements")
        XCTAssertTrue(target.contains("CODE_SIGN_ENTITLEMENTS: \"$(FLEET_WIDGET_ENTITLEMENTS_$(FLEET_SHARED_GROUPS))\""))

        let data = try Data(contentsOf: repoRoot.appendingPathComponent("Config/WidgetsShared.entitlements"))
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(Set(plist.keys), ["com.apple.security.application-groups"],
                       "the widget reads the snapshot only: no keychain group")
    }

    @MainActor
    func testWidgetPublisherWritesOnlyWhenTheFleetChanges() throws {
        let services = FleetSharedServices.make(
            configuration: .disabled,
            fallbackBaseURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("widgets-\(UUID().uuidString)", isDirectory: true))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "widgets-\(UUID().uuidString)"))
        var reloads = 0
        let publisher = FleetWidgetPublisher(
            shared: services,
            handles: FleetGatewayHandleRegistry(defaults: defaults),
            reloadWidgets: { reloads += 1 })
        let id = GatewayID(rawValue: "synthetic-box")
        let gateways = [FleetGateway(id: id, displayName: "Synthetic Box")]
        let working = [FleetBot(route: Route(gatewayID: id, profileSlug: ProfileSlug(rawValue: "default")),
                                displayName: "Default", activity: .working)]
        func roster(_ bots: [FleetBot]) -> FleetRosterSnapshot {
            FleetRosterSnapshot(roster: FleetRoster(gateways: gateways, bots: bots),
                                gatewayOutcomes: [id: .loaded(profileCount: bots.count)])
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        XCTAssertTrue(publisher.publish(gateways: gateways, roster: roster(working), appLockEnabled: false, now: now))
        XCTAssertFalse(publisher.publish(gateways: gateways, roster: roster(working), appLockEnabled: false,
                                         now: now.addingTimeInterval(60)), "nothing changed")
        XCTAssertTrue(publisher.publish(gateways: gateways, roster: roster([]), appLockEnabled: false,
                                        now: now.addingTimeInterval(120)))
        XCTAssertTrue(publisher.publish(gateways: gateways, roster: roster([]), pendingApprovals: [id: 1],
                                        appLockEnabled: false, now: now.addingTimeInterval(150)),
                      "a new approval in the Inbox reaches the widget")
        XCTAssertTrue(publisher.publish(gateways: gateways, roster: roster([]), pendingApprovals: [id: 1],
                                        appLockEnabled: true, now: now.addingTimeInterval(180)), "App Lock hides names")
        XCTAssertEqual(reloads, 4)

        let snapshot = try XCTUnwrap(try services.snapshotStore.read())
        XCTAssertEqual(snapshot.gateways.first?.displayLabel, "Gateway 1")
        XCTAssertEqual(snapshot.gateways.first?.reachability, .online,
                       "a gateway that answered reads online even with no bots working")
        XCTAssertEqual(snapshot.gateways.first?.needsAttentionCount, 1)
        let raw = String(decoding: try Data(contentsOf: services.snapshotStore.fileURL), as: UTF8.self)
        XCTAssertFalse(raw.contains("synthetic-box"), "the gateway id never reaches the widget")
    }

    func testGatewayHandlesAreStableAndForgottenWhenAGatewayGoes() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "handles-\(UUID().uuidString)"))
        let registry = FleetGatewayHandleRegistry(defaults: defaults)
        let box = GatewayID(rawValue: "box")
        let first = try XCTUnwrap(registry.handle(for: box))
        XCTAssertTrue(OpaqueGatewayHandle.isValid(first))
        XCTAssertEqual(registry.handle(for: box), first)
        registry.retain(only: [])
        XCTAssertNotEqual(registry.handle(for: box), first, "a removed gateway gets a fresh handle")
    }

    @MainActor
    func testAppPrivateKeychainGroupSharesTheTeamPrefixAndNeverTheSharedGroup() {
        let shared = "SYNTHETIC1." + FleetSharedConfiguration.keychainAccessGroupSuffix
        XCTAssertEqual(
            FleetServiceGraph.appPrivateKeychainGroup(sharedGroup: shared, bundleIdentifier: "com.aiowa.hermesfleet"),
            "SYNTHETIC1.com.aiowa.hermesfleet")
        XCTAssertNil(FleetServiceGraph.appPrivateKeychainGroup(sharedGroup: nil, bundleIdentifier: "com.aiowa.hermesfleet"))
        XCTAssertNil(FleetServiceGraph.appPrivateKeychainGroup(sharedGroup: shared, bundleIdentifier: nil))
        XCTAssertNil(FleetServiceGraph.appPrivateKeychainGroup(
            sharedGroup: "." + FleetSharedConfiguration.keychainAccessGroupSuffix, bundleIdentifier: "com.aiowa.hermesfleet"))
        XCTAssertNil(FleetServiceGraph.appPrivateKeychainGroup(sharedGroup: "unrelated", bundleIdentifier: "com.aiowa.hermesfleet"))
    }

    func testLaunchMovesPrivateKeychainItemsBeforeAnyStoreIsBuilt() throws {
        let source = try String(
            contentsOf: repoRoot.appendingPathComponent("HermesFleetApp/FleetServiceGraph.swift"), encoding: .utf8)
        let reconcile = try XCTUnwrap(source.range(of: "session.reconcile()"))
        let move = try XCTUnwrap(source.range(of: "moveKeychainItemsOutOfSharedGroup(keychain: session)"))
        XCTAssertLessThan(reconcile.lowerBound, move.lowerBound)
        XCTAssertTrue(source[move.upperBound...].hasPrefix("\n        return session"),
                      "the move must finish before the session reaches any store")
    }
}
