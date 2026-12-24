#if os(iOS) && canImport(CarPlay)
import CarPlay
import FleetCore
import Observation
import SwiftUI
import UIKit

// CarPlay voice: the car's screen runs the same hands-free loop as the
// iPhone (listen, send, speak the reply, listen again) against the driver's
// own agent. Apple's rules for voice-based conversation apps shape it:
//   - voice is the primary mode at launch: the voice control template opens
//     over the home list as soon as the car connects, and shows status words
//     only, never the reply as text
//   - CarPlay only presents the voice control template (modally); it can't be
//     the root of the template stack, so a short home list is the root
//   - the microphone is open only while the voice template is on screen
//   - at most three templates deep: the home list, then the machines list,
//     then one machine's agents (or the home list, then the chats list)
//   - every CarPlay call passes a completion closure: without one, CarPlay
//     raises an exception on any error and the app crashes
//   - lists show names, status words and avatars, never message text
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

    // MARK: Push notifications (forwarded to `PushNotificationsController`)

    public func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        PushNotificationsController.didRegister(deviceToken: deviceToken)
    }

    public func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        PushNotificationsController.didFailToRegister()
    }

    public func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        await PushNotificationsController.handleBackgroundPush(userInfo) ? .newData : .noData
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
    /// The root template: Talk, Agents and Chats.
    private var homeTemplate: CPListTemplate?
    /// True from asking CarPlay to show the voice screen until asking it to
    /// close it.
    private var isVoicePresented = false
    private var conversation: ConversationViewModel?
    private var route: Route?
    /// The name the voice screen's titles use for the current agent.
    private var agentName: String?
    /// The agent name the current voice template was built with.
    private var voiceTemplateAgentName: String?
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
            setAgentName(nil)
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
        isVoicePresented = false
        if #available(iOS 26.4, *) {
            // Name the likely agent up front from what the phone already has,
            // so the voice screen doesn't have to be swapped once the
            // connection is up.
            if let environment, lockController?.allowsCarPlayVoice == true,
               let route = chooseRoute(in: environment) {
                agentName = name(of: route, in: environment)
            }
            let template = makeVoiceTemplate(agentName: agentName)
            voiceTemplate = template
            voiceTemplateAgentName = agentName
            let home = CPListTemplate(title: "Hermes Fleet", sections: [CPListSection(items: homeItems())])
            homeTemplate = home
            interfaceController.setRootTemplate(home, animated: false) { @Sendable installed, _ in
                guard installed else { return }
                Task { @MainActor in FleetCarPlayController.shared.presentVoice() }
            }
            show(.connecting)
            prepare()
        } else {
            interfaceController.setRootTemplate(
                makeUnsupportedTemplate(), animated: false) { @Sendable _, _ in }
        }
    }

    func disconnect() {
        prepareTask?.cancel()
        prepareTask = nil
        isConnected = false
        isCarSceneActive = false
        isVoicePresented = false
        voiceTemplate = nil
        homeTemplate = nil
        voiceTemplateAgentName = nil
        agentName = nil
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
        startHandsFreeIfVoiceShows()
    }

    /// Opening the app in the car starts the conversation by voice, but only
    /// while the voice screen is on top: the microphone stays closed while
    /// the driver is in the home, agents or chats lists.
    private func startHandsFreeIfVoiceShows() {
        guard isCarSceneActive, isVoicePresented, phase == .ready,
              let conversation, !conversation.isHandsFreeActive else { return }
        Task { await conversation.startHandsFree() }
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
            setAgentName(nil)
            show(.noAgent)
            return
        }
        setAgentName(name(of: route, in: environment))
        show(.connecting)
        await open(route: route, chat: .latest, in: environment)
    }

    /// Which chat with the agent the voice screen opens.
    private enum ChatChoice {
        /// The chat the driver last had with the agent, else its newest.
        case latest
        /// A fresh chat.
        case new
        /// One chat the driver picked from the chats list.
        case session(String)
    }

    private func open(route: Route, chat: ChatChoice, in environment: AppEnvironment) async {
        if let previous = conversation {
            conversation = nil
            await previous.endHandsFree()
            previous.teardown()
        }
        self.route = route
        let sessionID: String?
        switch chat {
        case .latest: sessionID = latestSessionID(for: route, in: environment)
        case .new: sessionID = nil
        case .session(let id): sessionID = id
        }
        guard let model = environment.makeConversationViewModel(
            route: route, sessionID: sessionID) else {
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
        refreshHome()
        if isCarSceneActive, isVoicePresented {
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

    private func bot(for route: Route, in environment: AppEnvironment) -> FleetBot? {
        availableBots(in: environment).first(where: { $0.route == route })
    }

    private func name(of route: Route, in environment: AppEnvironment) -> String? {
        bot(for: route, in: environment).map { BotRosterPresentation.displayTitle(for: $0) }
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

    // MARK: Machines, agents and chats

    /// Agents, grouped by machine. With more than one machine the driver
    /// picks the machine first (home, machines, agents: three deep); with
    /// one machine the agents list comes straight off the home list.
    private func showAgents() {
        guard let environment, let interfaceController else { return }
        let rows = directoryRows(in: environment)
        let template: CPListTemplate
        if CarPlayDirectory.needsMachineLevel(rows) {
            let items = rows.map { makeMachineItem($0) }
            template = CPListTemplate(title: "Machines", sections: [CPListSection(items: items)])
        } else {
            template = makeAgentsTemplate(title: "Agents", agents: rows.first?.agents ?? [])
        }
        template.emptyViewTitleVariants = ["No agents yet"]
        template.emptyViewSubtitleVariants = ["Add an agent on your iPhone."]
        interfaceController.pushTemplate(template, animated: true) { @Sendable _, _ in }
    }

    private func directoryRows(in environment: AppEnvironment) -> [CarPlayMachineRow] {
        let machines = environment.gateways.map { gateway in
            CarPlayMachineInput(
                id: gateway.id,
                name: gateway.displayName,
                isOnline: gateway.connectionState == .connected)
        }
        // Hidden agents stay out of the car, unless the driver is already
        // talking to one.
        let bots = availableBots(in: environment).filter {
            $0.botModeMetadata?.hidden != true || $0.route == route
        }
        let agents = bots.map { bot in
            CarPlayAgentInput(
                route: bot.route,
                name: BotRosterPresentation.displayTitle(for: bot),
                isBusy: Self.isBusy(bot))
        }
        return CarPlayDirectory.machines(machines, agents: agents, current: route)
    }

    private static func isBusy(_ bot: FleetBot) -> Bool {
        switch bot.activity {
        case .working, .thinking, .usingTool: return true
        case .waiting, .needsAttention, .idle, .offline, .unknown: return false
        }
    }

    private func makeMachineItem(_ row: CarPlayMachineRow) -> CPListItem {
        let item = CPListItem(
            text: row.title,
            detailText: row.detail,
            image: UIImage(systemName: row.isOnline ? "desktopcomputer" : "powersleep"))
        item.accessoryType = .disclosureIndicator
        let title = row.title
        let agents = row.agents
        item.handler = { @Sendable _, completion in
            completion()
            Task { @MainActor in
                FleetCarPlayController.shared.showMachine(title: title, agents: agents)
            }
        }
        return item
    }

    private func showMachine(title: String, agents: [CarPlayAgentRow]) {
        guard let interfaceController else { return }
        interfaceController.pushTemplate(
            makeAgentsTemplate(title: title, agents: agents), animated: true) { @Sendable _, _ in }
    }

    private func makeAgentsTemplate(title: String, agents: [CarPlayAgentRow]) -> CPListTemplate {
        let items = agents.map { makeAgentItem($0) }
        let template = CPListTemplate(title: title, sections: [CPListSection(items: items)])
        template.emptyViewTitleVariants = ["No agents yet"]
        return template
    }

    private func makeAgentItem(_ row: CarPlayAgentRow) -> CPListItem {
        let agentBot = environment.flatMap { self.bot(for: row.route, in: $0) }
        let item = CPListItem(text: row.title, detailText: row.detail, image: avatarImage(for: agentBot, route: row.route))
        item.isEnabled = row.isEnabled
        let route = row.route
        item.handler = { @Sendable _, completion in
            completion()
            Task { @MainActor in
                await FleetCarPlayController.shared.switchAgent(to: route)
            }
        }
        // An uploaded avatar the phone hasn't fetched yet fills in when it
        // arrives; until then the agent shows its generated face.
        if let bot = agentBot, bot.hasAvatar, let environment,
           environment.botManagement.avatarDataByRoute[bot.route] == nil {
            Task { @MainActor [weak self, weak item] in
                await environment.botManagement.loadAvatar(for: bot)
                guard let self, let item,
                      environment.botManagement.avatarDataByRoute[bot.route] != nil,
                      let image = self.avatarImage(for: bot, route: bot.route) else { return }
                item.setImage(image)
            }
        }
        return item
    }

    private func switchAgent(to route: Route) async {
        guard let environment else { return }
        returnToVoice()
        guard route != self.route else { return }
        setAgentName(name(of: route, in: environment))
        show(.connecting)
        await open(route: route, chat: .latest, in: environment)
    }

    /// The current agent's chats: New Chat first, then the most recent.
    private func showChats() {
        guard let environment, let interfaceController, let route else { return }
        let template = CPListTemplate(title: agentName ?? "Chats", sections: chatSections(for: route, in: environment))
        template.emptyViewTitleVariants = ["No chats yet"]
        interfaceController.pushTemplate(template, animated: true) { @Sendable _, _ in }
        // The list opens on what the phone already has, then refreshes.
        Task { @MainActor [weak self, weak template] in
            await environment.loadSessions(for: route)
            guard let self, let template, self.route == route else { return }
            template.updateSections(self.chatSections(for: route, in: environment))
        }
    }

    private func chatSections(for route: Route, in environment: AppEnvironment) -> [CPListSection] {
        let chats = (environment.sessions(for: route) ?? []).map { session in
            CarPlayChatInput(
                sessionID: session.id,
                title: session.title,
                lastActive: session.lastActive,
                startedAt: session.startedAt)
        }
        let rows = CarPlayChatList.rows(
            chats,
            currentSessionID: conversation?.resolvedSessionID,
            now: Date().timeIntervalSince1970)
        let items = rows.map { row in
            let item = CPListItem(
                text: row.title,
                detailText: row.detail,
                image: UIImage(systemName: row.sessionID == nil ? "plus.bubble" : "bubble.left"))
            let sessionID = row.sessionID
            item.handler = { @Sendable _, completion in
                completion()
                Task { @MainActor in
                    await FleetCarPlayController.shared.switchChat(to: sessionID)
                }
            }
            return item
        }
        return [CPListSection(items: items)]
    }

    /// Open a chat with the current agent; nil starts a new one.
    private func switchChat(to sessionID: String?) async {
        guard let environment, let route else { return }
        returnToVoice()
        if let sessionID, sessionID == conversation?.resolvedSessionID { return }
        show(.connecting)
        await open(route: route, chat: sessionID.map { .session($0) } ?? .new, in: environment)
    }

    // MARK: Avatars

    /// The agent's avatar at the car's list-image size: the picture uploaded
    /// for it when the phone has it, otherwise the same generated face the
    /// phone's roster shows.
    private func avatarImage(for bot: FleetBot?, route: Route) -> UIImage? {
        let size = CPListItem.maximumImageSize
        let scale = interfaceController?.carTraitCollection.displayScale ?? 2
        let slug = route.profileSlug.rawValue
        let uploaded: UIImage? = {
            guard let bot, bot.hasAvatar,
                  let data = environment?.botManagement.avatarDataByRoute[route] else { return nil }
            return BoundedImageDecoder.decode(data, maxDimension: max(size.width, size.height) * max(scale, 1))
        }()
        let view = CarPlayAvatarView(
            uploaded: uploaded,
            shape: bot?.botModeMetadata?.shape ?? BotAvatarIdentity.defaultShape(forName: slug),
            seed: slug,
            tint: BotAvatarAppearanceTint.resolvedTint(
                metadataHex: bot?.botModeMetadata?.color, identity: route.id))
            .frame(width: size.width, height: size.height)
        let renderer = ImageRenderer(content: view)
        renderer.scale = max(scale, 1)
        return renderer.uiImage
    }

    // MARK: Templates

    @available(iOS 26.4, *)
    private func makeVoiceTemplate(agentName: String?) -> CPVoiceControlTemplate {
        let states = CarPlayVoiceScreen.allSpecs(agentName: agentName).map { spec in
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

    /// Record the agent the voice screen talks to. The voice control states'
    /// titles are fixed when the template is made, so a new name means a new
    /// voice template; one already on screen is swapped for it.
    private func setAgentName(_ name: String?) {
        agentName = name
        refreshHome()
        guard #available(iOS 26.4, *), interfaceController != nil, voiceTemplate != nil,
              voiceTemplateAgentName != name else { return }
        let template = makeVoiceTemplate(agentName: name)
        voiceTemplate = template
        voiceTemplateAgentName = name
        show(phase)
        if isVoicePresented {
            closeVoice(then: .voice)
        }
    }

    // MARK: Voice screen over the home list

    /// What to show once the voice screen has closed.
    private enum AfterVoice: Sendable {
        case voice
        case agents
        case chats
    }

    /// Show the voice screen over the home list. CarPlay only presents the
    /// voice control template; it can never be the root.
    private func presentVoice() {
        guard isConnected, !isVoicePresented, let interfaceController, let template = voiceTemplate,
              interfaceController.presentedTemplate == nil else { return }
        isVoicePresented = true
        interfaceController.presentTemplate(template, animated: true) { @Sendable presented, _ in
            Task { @MainActor in FleetCarPlayController.shared.voicePresentationEnded(presented) }
        }
    }

    private func voicePresentationEnded(_ presented: Bool) {
        guard presented else {
            isVoicePresented = false
            return
        }
        startHandsFreeIfVoiceShows()
    }

    /// Close the voice screen (and its microphone), then show `next`.
    private func closeVoice(then next: AfterVoice) {
        guard isVoicePresented, let interfaceController else {
            voiceClosed(then: next)
            return
        }
        isVoicePresented = false
        if let conversation, conversation.isHandsFreeActive {
            Task { await conversation.endHandsFree() }
        }
        interfaceController.dismissTemplate(animated: true) { @Sendable _, _ in
            Task { @MainActor in FleetCarPlayController.shared.voiceClosed(then: next) }
        }
    }

    private func voiceClosed(then next: AfterVoice) {
        guard isConnected else { return }
        switch next {
        case .voice: presentVoice()
        case .agents: showAgents()
        case .chats: showChats()
        }
    }

    /// Back from the agents or chats lists: pop to the home list, then bring
    /// the voice screen back over it.
    private func returnToVoice() {
        guard let interfaceController else { return }
        guard interfaceController.templates.count > 1 else {
            presentVoice()
            return
        }
        interfaceController.popToRootTemplate(animated: true) { @Sendable _, _ in
            Task { @MainActor in FleetCarPlayController.shared.presentVoice() }
        }
    }

    // MARK: Home list

    private func homeItems() -> [CPListItem] {
        CarPlayHome.rows(hasAgent: route != nil).map { row in
            let item = CPListItem(
                text: CarPlayHome.title(for: row, agentName: agentName),
                detailText: nil,
                image: UIImage(systemName: CarPlayHome.symbolName(for: row)))
            if row != .talk {
                item.accessoryType = .disclosureIndicator
            }
            item.handler = { @Sendable _, completion in
                completion()
                Task { @MainActor in FleetCarPlayController.shared.openHomeRow(row) }
            }
            return item
        }
    }

    private func refreshHome() {
        homeTemplate?.updateSections([CPListSection(items: homeItems())])
    }

    private func openHomeRow(_ row: CarPlayHomeRow) {
        guard isConnected else { return }
        switch row {
        case .talk: presentVoice()
        case .agents: showAgents()
        case .chats: showChats()
        }
    }

    private func show(_ newPhase: CarPlayVoicePhase) {
        phase = newPhase
        guard #available(iOS 26.4, *), let template = voiceTemplate else { return }
        template.activateVoiceControlState(
            withIdentifier: CarPlayVoiceScreen.spec(for: newPhase, agentName: agentName).identifier)
        var leading: [CPBarButton] = []
        if CarPlayVoiceScreen.showsAgentPicker(for: newPhase) {
            leading.append(CPBarButton(title: "Agents") { @Sendable _ in
                Task { @MainActor in FleetCarPlayController.shared.closeVoice(then: .agents) }
            })
        }
        if CarPlayVoiceScreen.showsChatPicker(for: newPhase), route != nil {
            leading.append(CPBarButton(title: "Chats") { @Sendable _ in
                Task { @MainActor in FleetCarPlayController.shared.closeVoice(then: .chats) }
            })
        }
        template.leadingNavigationBarButtons = leading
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

/// One agent's avatar as the car's list shows it: the uploaded picture in a
/// circle, else the generated face.
private struct CarPlayAvatarView: View {
    let uploaded: UIImage?
    let shape: String
    let seed: String
    let tint: Color

    var body: some View {
        if let uploaded {
            Image(uiImage: uploaded).resizable().scaledToFill().clipShape(Circle())
        } else {
            BotAvatarFace(shape: shape, seed: seed, tint: tint)
        }
    }
}
#endif
