import SwiftUI
import AppIntents
import Network
import UIKit
import FleetUI
import FleetCore
import FleetSecurity

/// Composition root for Hermes Fleet.
///
/// Builds the observable `AppEnvironment` runtime and injects it into the
/// navigation shell. This is the only app-level surface that wires concrete
/// networking services into the application; SwiftUI remains behind the
/// FleetCore seams enforced by `ModuleBoundaryTests`.
///
/// The root also owns the biometric app-lock controller and forwards
/// `scenePhase` so protected content is gated when the app returns to the
/// foreground. Keychain reads retain their platform at-rest protection.
@main
struct HermesFleetApp: App {
    // F0: must stay the first stored property so `launch.to-paint` begins
    // before the service graph below is built.
    private let launchSignpost = FleetLaunchSignpostMark()
    @Environment(\.scenePhase) private var scenePhase
    /// Routes a connecting CarPlay session to the CarPlay voice screen.
    @UIApplicationDelegateAdaptor(FleetAppDelegate.self) private var appDelegate
    @State private var environment = FleetServiceGraph.sharedEnvironment
    @State private var lockController = FleetServiceGraph.sharedLockController
    /// Feeds the Home Screen widgets a redacted fleet summary.
    @State private var widgetPublisher = FleetWidgetPublisher(shared: .live())
    // FOS-3 (§12): System/Light/Dark appearance preference applied at the
    // app root (nil = System — defer to the device setting).
    @State private var appearanceController = FleetAppearanceController.shared
    @State private var themeController = FleetThemeController.shared
    /// Speed batch: holds gateway sockets open briefly after a quick app
    /// switch so coming back does not pay a full reconnect.
    @State private var connectionGrace = BackgroundConnectionGrace(
        startBackgroundTask: FleetBackgroundTask.start)
    /// Speed batch: retries waiting gateways as soon as the network changes.
    @State private var networkPathWatcher = FleetNetworkPathWatcher()
    #if FLEET_DEV
    // Fleet Dev only: phone side of the Apple Watch companion link.
    @State private var watchLink = FleetWatchLink()
    #endif

    init() {
        // B3: installed before the first scene so a cold-launch notification
        // tap is delivered. Requests no permission.
        FleetNotificationRouter.shared.install()
        // CarPlay can connect before (or without) the iPhone window, so it
        // gets the shared runtime here, before any scene.
        FleetCarPlayController.shared.install(
            environment: FleetServiceGraph.sharedEnvironment,
            lockController: FleetServiceGraph.sharedLockController)
    }

    var body: some Scene {
        WindowGroup {
            FleetThemeRoot(controller: themeController) {
                ZStack {
                    FleetTabView(environment: environment, lockController: lockController)
                        .id(environment.cacheDeletionGeneration)
                        .task {
                            // Authenticate before touching the registry,
                            // cache, or roster. Protected content must not
                            // be hydrated while the lock screen is showing.
                            environment.setForegroundRecoveryAllowed(false)
                            await lockController.authenticateIfNeeded()
                            guard !lockController.isLocked, scenePhase == .active else { return }
                            environment.setForegroundRecoveryAllowed(true)
                            await environment.hydrateIfNeeded()
                            await connectScriptedLiveOpsIfNeeded()
                        }

                    // Continue the launch artwork past the native LaunchScreen
                    // for a guaranteed minimum display window, then cross-fade
                    // into the app UI. UI tests can skip or explicitly opt in.
                    if SplashOverlayView.isEnabled {
                        SplashOverlayView()
                    }

                    #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("-issue6-theme-proof") {
                        FleetThemeProofView()
                            .allowsHitTesting(false)
                    }
                    #endif
                }
            }
            .task {
                let runtime = environment
                networkPathWatcher.start {
                    await runtime.networkPathDidChange()
                }
                HermesFleetShortcuts.updateAppShortcutParameters()
                FleetMetricKitSubscriber.shared.register() // F0: on-device only
                // B3: local approval notifications observe the inbox from here on.
                await environment.inboxNotifications.start()
                // Notification Review/tap and onOpenURL share one parser
                // (FleetInboxDeepLink) and one focus path (openInbox).
                FleetNotificationRouter.shared.attach(environment.inboxNotifications) { itemID in
                    environment.openInbox(focus: itemID)
                }
                // Push: off until turned on in Settings; when on, it registers
                // every gateway with the relay.
                runtime.pushNotifications?.start(gateways: { runtime.gateways })
            }
            .task {
                // Approval counts reach the widgets from the inbox's own update
                // stream, not from an `onChange` here: reading the inbox in the
                // app's body would re-run the whole scene on every inbox write
                // (a new approval, marking one reviewed) while a sheet is up.
                var lastCounts: [GatewayID: Int]?
                for await items in environment.inbox.updates() {
                    let counts = FleetInboxPresentation.pendingCountsByGateway(items)
                    guard counts != lastCounts else { continue }
                    let isFirst = lastCounts == nil
                    lastCounts = counts
                    if !isFirst || !counts.isEmpty { publishWidgets() }
                }
            }
            // FOS-3: apply the persisted appearance override app-wide.
            .preferredColorScheme(appearanceController.selection.colorScheme)
            .fleetPrivacyShield(lockController: lockController)
            .onOpenURL { url in
                // `<scheme>://pair#…` (and https `/pair#…`) starts the connect flow; other
                // links on the same scheme (conversations) keep their own handling.
                if environment.pairing.receive(url: url) { return }
                // Phase B: `<scheme>://inbox[?item=<id>]` opens the approvals inbox.
                if let inboxTarget = FleetInboxDeepLink.target(
                    from: url, scheme: FleetAppIdentity.current.conversationURLScheme) {
                    environment.openInbox(focus: inboxTarget.itemID)
                    return
                }
                guard let target = FleetConversationDeepLink.target(from: url) else { return }
                environment.openConversationFromShortcut(
                    route: target.route,
                    sessionID: target.sessionID,
                    canonical: target.canonical)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            lockController.handleScenePhase(phase)
            FleetCarPlayController.shared.phoneScenePhaseChanged(phase)
            environment.inboxNotifications.setAppActive(phase == .active)
            if phase == .active {
                environment.pushNotifications?.refresh()
            } else {
                environment.pushNotifications?.publishDetailsFlag()
            }
            #if FLEET_DEV
            watchLink.scenePhaseChanged(phase, environment: environment, lock: lockController)
            #endif
            // A connected car keeps talking through the gateways while the
            // iPhone sits locked or in the background (when App Lock allows).
            let carKeepsConnections = FleetCarPlayController.shared.keepsConnectionsAlive
            let canRecover = phase == .active && !lockController.isLocked
            environment.setForegroundRecoveryAllowed(canRecover || carKeepsConnections)
            if phase == .background {
                if !carKeepsConnections {
                    // Save drafts now; only the socket teardown waits.
                    environment.conversationDrafts.flush()
                    if lockController.isEnabled {
                        // App Lock keeps its old posture: nothing stays
                        // connected behind the lock screen.
                        environment.beginBackgroundSuspension()
                    } else {
                        let runtime = environment
                        connectionGrace.enterBackground {
                            runtime.beginBackgroundSuspension()
                        }
                    }
                }
                return
            }
            // Back before the grace window ran out: keep the sockets.
            connectionGrace.returnToForeground()
            if canRecover {
                Task {
                    await environment.resumeAfterForeground()
                    await connectScriptedLiveOpsIfNeeded()
                }
            }
        }
        .onChange(of: lockController.isLocked) { _, isLocked in
            FleetCarPlayController.shared.appLockChanged()
            if isLocked {
                if !FleetCarPlayController.shared.keepsConnectionsAlive {
                    environment.setForegroundRecoveryAllowed(false)
                }
                // App Lock gates presentation. It is not a user disconnect
                // and must not clear desired gateway connection intent.
            } else {
                let canRecover = scenePhase == .active
                environment.setForegroundRecoveryAllowed(canRecover)
                // Biometric failure enters passcode fallback. The initial
                // launch task has already returned at that point, so the
                // unlock transition must resume protected hydration.
                if canRecover {
                    Task {
                        await environment.resumeAfterForeground()
                        await connectScriptedLiveOpsIfNeeded()
                    }
                }
            }
        }
        .onChange(of: lockController.isEnabled) { _, _ in
            // App Intents caches entity display representations for system
            // surfaces. Refresh those labels whenever the privacy setting
            // changes so a previously unlocked name is not left cached.
            HermesFleetShortcuts.updateAppShortcutParameters()
            // Widgets show "Gateway N" instead of names while App Lock is on.
            publishWidgets()
        }
        .onChange(of: environment.rosterSnapshot) { _, _ in publishWidgets() }
        .onChange(of: environment.gateways) { _, _ in publishWidgets() }
    }

    /// Hand the widgets the current fleet: per-gateway counts and whether
    /// each gateway answered, with names hidden while App Lock is on.
    private func publishWidgets() {
        widgetPublisher.publish(
            gateways: environment.gateways,
            roster: environment.rosterSnapshot,
            pendingApprovals: FleetInboxPresentation.pendingCountsByGateway(environment.inbox.items),
            appLockEnabled: lockController.isEnabled)
    }

    private func connectScriptedLiveOpsIfNeeded() async {
        #if DEBUG && targetEnvironment(simulator)
        guard scenePhase == .active, !lockController.isLocked else { return }
        // Preserve the connected-only synthetic fixture whether authentication
        // settles in the initial task or in a later active/unlock transition.
        if ProcessInfo.processInfo.environment["HERMES_FLEET_LIVEOPS_UI_FIXTURE"] == "1" {
            for id in ["workstation", "render-box", "arch"] {
                await environment.connect(to: GatewayID(rawValue: id))
            }
        }
        // The inbox fixture's approval is answerable only while its gateway is
        // connected (Approve is disabled offline). Connect the scripted
        // workstation for the connected fixture; the offline knob skips this.
        if ScriptedInboxFixture.seeded, !ScriptedInboxFixture.offline {
            await environment.connect(to: ScriptedInboxFixture.gatewayID)
        }
        #endif
    }
}

/// Speed batch: the UIKit background task that keeps the process running for
/// the short connection grace window after the app leaves the screen.
enum FleetBackgroundTask {
    @MainActor
    private final class Token {
        var identifier = UIBackgroundTaskIdentifier.invalid

        func end() {
            guard identifier != .invalid else { return }
            UIApplication.shared.endBackgroundTask(identifier)
            identifier = .invalid
        }
    }

    @MainActor
    static func start(
        onExpiration: @escaping @MainActor @Sendable () -> Void
    ) -> (@MainActor () -> Void) {
        let token = Token()
        token.identifier = UIApplication.shared.beginBackgroundTask(
            withName: "fleet.connection-grace"
        ) {
            MainActor.assumeIsolated {
                onExpiration()
                token.end()
            }
        }
        return { token.end() }
    }
}

/// Speed batch: watches the device's network path and reports a real change
/// (a new interface, or coming back online) so waiting gateways retry at once
/// instead of after their backoff.
@MainActor
final class FleetNetworkPathWatcher {
    private var monitor: NWPathMonitor?
    private var lastSignature: String?

    func start(onChange: @escaping @MainActor @Sendable () async -> Void) {
        guard monitor == nil else { return }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = Self.signature(of: path)
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let previous = self.lastSignature
                self.lastSignature = signature
                // The first report is the current state, not a change.
                guard let previous, previous != signature, satisfied else { return }
                await onChange()
            }
        }
        monitor.start(queue: DispatchQueue(label: "fleet.network-path"))
    }

    nonisolated private static func signature(of path: NWPath) -> String {
        let kinds: [(NWInterface.InterfaceType, String)] = [
            (.wifi, "wifi"), (.cellular, "cell"), (.wiredEthernet, "wired"), (.other, "other"),
        ]
        let used = kinds.filter { path.usesInterfaceType($0.0) }.map(\.1)
        let status = path.status == .satisfied ? "up" : "down"
        return status + "|" + used.joined(separator: ",")
    }
}
