#if os(iOS) && canImport(CarPlay)
import CarPlay
import FleetCore
import Observation
import SwiftUI
import UIKit

// CarPlay voice: the car's screen runs the same hands-free loop as the
// iPhone (listen, send, speak the reply, listen again) against the driver's
// own agent. Apple's rules for voice-based conversation apps shape it:
//   - voice is the primary mode at launch; the voice control template is the
//     root and shows status words only, never the reply as text
//   - the microphone is open only while the voice template is on screen
//   - at most three templates deep (root + the agent list here)
// The pure decisions (state titles, buttons, access, which agent) live in
// FleetCore's CarPlayVoice so they are unit-tested on the host.
//
// The CarPlay scene is declared in the app's Info.plist and also returned
// from FleetAppDelegate, and only connects once Apple grants the
// voice-based conversation entitlement.

/// The CarPlay scene delegate named in Info.plist. A stable Objective-C name
/// keeps the plist independent of the module that defines it.
@objc(FleetCarPlaySceneDelegate)
public final class FleetCarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    public func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        FleetCarPlayController.shared.connect(interfaceController)
    }

    public func templateApplicationScene(
        _ templateApplicationScene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        FleetCarPlayController.shared.disconnect()
    }

    public func sceneDidBecomeActive(_ scene: UIScene) {
        FleetCarPlayController.shared.carSceneBecameActive()
    }

    public func sceneWillResignActive(_ scene: UIScene) {
        FleetCarPlayController.shared.carSceneResignedActive()
    }

    /// The scene configuration UIKit should use for a connecting session:
    /// the CarPlay template scene wired to this delegate, or nil for any
    /// other role (the phone's SwiftUI window keeps its own configuration).
    /// Returned from the app delegate so the CarPlay scene never depends on
    /// how Xcode merges the generated Info.plist scene manifest.
    @MainActor
    public static func sceneConfiguration(for role: UISceneSession.Role) -> UISceneConfiguration? {
        guard role == .carTemplateApplication else { return nil }
        let configuration = UISceneConfiguration(name: "CarPlay", sessionRole: role)
        configuration.sceneClass = CPTemplateApplicationScene.self
        configuration.delegateClass = FleetCarPlaySceneDelegate.self
        return configuration
    }
}

/// The app delegate behind the SwiftUI app (`@UIApplicationDelegateAdaptor`).
/// Its only job is routing a connecting CarPlay session to
/// `FleetCarPlaySceneDelegate`. Every other session gets a fresh
/// configuration with no delegate class, which SwiftUI fills in with its own
/// window scene. Handing back `connectingSceneSession.configuration` here
/// coincided with the app crashing at launch in CI.
@MainActor
public final class FleetAppDelegate: NSObject, UIApplicationDelegate {
    public func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let role = connectingSceneSession.role
        return FleetCarPlaySceneDelegate.sceneConfiguration(for: role)
            ?? UISceneConfiguration(name: "Default Configuration", sessionRole: role)
    }
}

/// Owns the CarPlay voice screen: the template, the agent it talks to, and
/// the hands-free conversation behind it.
@MainActor
public final class FleetCarPlayController {
    public static let shared = FleetCarPlayController()

    private weak var environment: AppEnvironment?
    private weak var lockController: AppLockController?
    private var interfaceController: CPInterfaceController?
    private var voiceTemplate: CPVoiceControlTemplate?
    private var conversation: ConversationViewModel?
    private var route: Route?
    private var phase: CarPlayVoicePhase = .connecting
    private var prepareTask: Task<Void, Never>?
    private var isCarSceneActive = false
    private var phoneScenePhase: ScenePhase = .background

    /// True while the car's screen is connected to the app.
    public private(set) var isConnected = false

    private init() {}

    /// Called once by the composition root, before any scene connects.
    public func install(environment: AppEnvironment, lockController: AppLockController) {
        self.environment = environment
        self.lockController = lockController
    }

    /// While CarPlay voice is allowed and the car is connected, the iPhone
    /// going to the background (or locking) must not drop the gateway
    /// connections the car is talking through.
    public var keepsConnectionsAlive: Bool {
        isConnected && (lockController?.allowsCarPlayVoice ?? false)
    }

    /// The iPhone scene's phase, forwarded by the composition root so the
    /// car knows whether the phone still owns the connections when it leaves.
    public func phoneScenePhaseChanged(_ phase: ScenePhase) {
        phoneScenePhase = phase
    }

    /// App Lock locked or unlocked. A car that may no longer talk shows
    /// Locked (and closes its microphone); one that now may starts over.
    public func appLockChanged() {
        guard isConnected, let lockController else { return }
        if !lockController.allowsCarPlayVoice {
            prepareTask?.cancel()
            prepareTask = nil
            let closing = conversation
            conversation = nil
            route = nil
            show(.locked)
            if let closing {
                Task { @MainActor in
                    await closing.endHandsFree()
                    closing.teardown()
                }
            }
        } else if phase == .locked {
            prepare()
        }
    }

    // MARK: Scene lifecycle

    func connect(_ interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        isConnected = true
        if #available(iOS 26.4, *) {
            let template = makeVoiceTemplate()
            voiceTemplate = template
            interfaceController.setRootTemplate(template, animated: false, completion: nil)
            show(.connecting)
            prepare()
        } else {
            interfaceController.setRootTemplate(makeUnsupportedTemplate(), animated: false, completion: nil)
        }
    }

    func disconnect() {
        prepareTask?.cancel()
        prepareTask = nil
        isConnected = false
        isCarSceneActive = false
        voiceTemplate = nil
        interfaceController = nil
        let closing = conversation
        conversation = nil
        route = nil
        Task { @MainActor [weak self] in
            if let closing {
                await closing.endHandsFree()
                closing.teardown()
            }
            self?.releaseConnectionsIfPhoneIsAway()
        }
    }

    func carSceneBecameActive() {
        isCarSceneActive = true
        // Opening the app in the car starts the conversation by voice.
        if phase == .ready, let conversation, !conversation.isHandsFreeActive {
            Task { await conversation.startHandsFree() }
        }
    }

    func carSceneResignedActive() {
        isCarSceneActive = false
        // The microphone stays open only while the voice screen shows.
        if let conversation, conversation.isHandsFreeActive {
            Task { await conversation.endHandsFree() }
        }
    }

    // MARK: Opening the conversation

    private func prepare() {
        prepareTask?.cancel()
        prepareTask = Task { @MainActor [weak self] in
            await self?.runPrepare()
        }
    }

    private func runPrepare() async {
        guard let environment, let lockController else {
            show(.unavailable)
            return
        }
        guard lockController.allowsCarPlayVoice else {
            show(.locked)
            return
        }
        show(.connecting)
        environment.setForegroundRecoveryAllowed(true)
        await environment.resumeAfterForeground()
        guard isConnected, !Task.isCancelled else { return }
        guard let route = chooseRoute(in: environment) else {
            show(.noAgent)
            return
        }
        await open(route: route, in: environment)
    }

    private func open(route: Route, in environment: AppEnvironment) async {
        if let previous = conversation {
            conversation = nil
            await previous.endHandsFree()
            previous.teardown()
        }
        self.route = route
        guard let model = environment.makeConversationViewModel(
            route: route, sessionID: latestSessionID(for: route, in: environment)) else {
            show(.unavailable)
            return
        }
        conversation = model
        model.startForegroundHealing()
        await model.start()
        guard isConnected, conversation === model, !Task.isCancelled else { return }
        guard model.isVoiceAvailable else {
            show(.unavailable)
            return
        }
        observe(model)
        show(.ready)
        if isCarSceneActive {
            await model.startHandsFree()
        }
    }

    /// The agent the driver talked to most recently, else the first one.
    private func chooseRoute(in environment: AppEnvironment) -> Route? {
        let available = availableBots(in: environment).map(\.route)
        let recent = recentConversationEntries(in: environment).map(Self.route(of:))
        return CarPlayAgentChoice.preferredRoute(recent: recent, available: available)
    }

    /// Resume the chat the driver last had with this agent; otherwise its
    /// newest chat; otherwise a new one.
    private func latestSessionID(for route: Route, in environment: AppEnvironment) -> String? {
        if let entry = recentConversationEntries(in: environment).first(where: { Self.route(of: $0) == route }),
           let sessionID = entry.sessionID {
            return sessionID
        }
        return availableBots(in: environment).first(where: { $0.route == route })?.latestSession?.id
    }

    private func availableBots(in environment: AppEnvironment) -> [FleetBot] {
        environment.rosterSnapshot?.roster.allBots ?? []
    }

    private func recentConversationEntries(in environment: AppEnvironment) -> [FleetContinueIndexStore.Entry] {
        environment.continueIndex.entries().filter { $0.kind != .room }
    }

    private static func route(of entry: FleetContinueIndexStore.Entry) -> Route {
        Route(gatewayID: GatewayID(rawValue: entry.gatewayIDRaw),
              profileSlug: ProfileSlug(rawValue: entry.routeProfile ?? ""))
    }

    // MARK: Following the conversation

    private func observe(_ model: ConversationViewModel) {
        withObservationTracking {
            _ = model.handsFreePhase
            _ = model.isVoiceAvailable
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.conversation === model else { return }
                self.observe(model)
                self.show(self.phase(for: model))
            }
        }
    }

    private func phase(for model: ConversationViewModel) -> CarPlayVoicePhase {
        guard model.isVoiceAvailable else { return .unavailable }
        switch model.handsFreePhase {
        case .off: return .ready
        case .listening: return .listening
        case .thinking: return .thinking
        case .speaking: return .speaking
        }
    }

    // MARK: Buttons

    private func perform(_ action: CarPlayVoiceAction) async {
        guard isConnected else { return }
        switch action {
        case .talk:
            guard let conversation else {
                prepare()
                return
            }
            await conversation.startHandsFree()
        case .send, .skip:
            await conversation?.handsFreeTap()
        case .stop:
            guard let conversation else { return }
            await conversation.endHandsFree()
            if conversation.isStreaming {
                await conversation.interrupt()
            }
        case .retry:
            prepare()
        }
    }

    private func showAgents() {
        guard let environment, let interfaceController else { return }
        let bots = Array(availableBots(in: environment).prefix(CarPlayVoiceScreen.maximumAgentsListed))
        let items: [CPListItem] = bots.map { bot in
            let gatewayName = environment.gateway(for: bot.gatewayID)?.displayName
            let item = CPListItem(text: bot.displayName, detailText: gatewayName)
            let route = bot.route
            item.handler = { @Sendable _, completion in
                completion()
                Task { @MainActor in
                    await FleetCarPlayController.shared.switchAgent(to: route)
                }
            }
            return item
        }
        let list = CPListTemplate(title: "Agents", sections: [CPListSection(items: items)])
        interfaceController.pushTemplate(list, animated: true, completion: nil)
    }

    private func switchAgent(to route: Route) async {
        guard let environment, let interfaceController else { return }
        interfaceController.popToRootTemplate(animated: true, completion: nil)
        guard route != self.route else { return }
        show(.connecting)
        await open(route: route, in: environment)
    }

    // MARK: Templates

    @available(iOS 26.4, *)
    private func makeVoiceTemplate() -> CPVoiceControlTemplate {
        let states = CarPlayVoiceScreen.allSpecs.map { spec in
            CPVoiceControlState(
                identifier: spec.identifier,
                titleVariants: spec.titleVariants,
                image: UIImage(systemName: spec.symbolName),
                repeats: spec.repeats)
        }
        return CPVoiceControlTemplate(voiceControlStates: states)
    }

    private func makeUnsupportedTemplate() -> CPInformationTemplate {
        CPInformationTemplate(
            title: "Hermes Fleet",
            layout: .leading,
            items: [CPInformationItem(
                title: "Voice needs a newer iOS",
                detail: "Talking to your agent in CarPlay needs iOS 26.4 or later.")],
            actions: [])
    }

    private func show(_ newPhase: CarPlayVoicePhase) {
        phase = newPhase
        guard #available(iOS 26.4, *), let template = voiceTemplate else { return }
        template.activateVoiceControlState(withIdentifier: CarPlayVoiceScreen.spec(for: newPhase).identifier)
        template.leadingNavigationBarButtons = CarPlayVoiceScreen.showsAgentPicker(for: newPhase)
            ? [CPBarButton(title: "Agents") { @Sendable _ in
                Task { @MainActor in FleetCarPlayController.shared.showAgents() }
              }]
            : []
        if let action = CarPlayVoiceScreen.primaryAction(for: newPhase) {
            template.trailingNavigationBarButtons = [
                CPBarButton(title: CarPlayVoiceScreen.title(for: action)) { @Sendable _ in
                    Task { @MainActor in await FleetCarPlayController.shared.perform(action) }
                }
            ]
        } else {
            template.trailingNavigationBarButtons = []
        }
    }

    // MARK: Connections

    /// When the car leaves and the iPhone isn't showing the app, hand the
    /// connections back to the phone's normal background suspension.
    private func releaseConnectionsIfPhoneIsAway() {
        guard !isConnected, phoneScenePhase != .active, let environment else { return }
        environment.beginBackgroundSuspension()
    }
}
#endif
