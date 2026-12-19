import Foundation

// Platform-free model of the CarPlay voice screen.
//
// These types describe what the CarPlay voice control template should show
// for each voice phase: its identifier, the title to display, the SF Symbol,
// whether it animates, which primary button to offer, and which agent to
// talk to. No UIKit or CarPlay import lives here; the CarPlay scene in the app
// target maps these values onto the template. Titles are status words only,
// because Apple's CarPlay guidelines forbid showing assistant replies as text
// in the car, so no title ever contains reply text.

/// A phase of the CarPlay voice conversation. Each phase drives one state of
/// the voice control template.
public enum CarPlayVoicePhase: String, CaseIterable, Sendable {
    /// Establishing the connection to the agent gateway.
    case connecting
    /// Connected and waiting for the driver to start talking.
    case ready
    /// Recording the driver's speech.
    case listening
    /// Waiting for the agent to produce a reply.
    case thinking
    /// Reading the agent's reply aloud.
    case speaking
    /// The app is locked by App Lock and voice is not allowed while locked.
    case locked
    /// No agent has been set up yet.
    case noAgent
    /// Voice cannot be used right now.
    case unavailable
}

/// The display description of one CarPlay voice phase.
public struct CarPlayVoiceStateSpec: Equatable, Sendable {
    /// Stable template identifier, `"fleet.carplay." + phase.rawValue`.
    public let identifier: String
    /// Title candidates, longest first, then shorter fallbacks. The template
    /// uses the first one that fits the screen.
    public let titleVariants: [String]
    /// SF Symbol name for the phase.
    public let symbolName: String
    /// Whether the symbol animates while the phase is shown.
    public let repeats: Bool

    public init(identifier: String, titleVariants: [String], symbolName: String, repeats: Bool) {
        self.identifier = identifier
        self.titleVariants = titleVariants
        self.symbolName = symbolName
        self.repeats = repeats
    }
}

/// A button the CarPlay voice screen can offer.
public enum CarPlayVoiceAction: String, CaseIterable, Sendable {
    /// Start a turn by talking.
    case talk
    /// Finish the driver's utterance and send it.
    case send
    /// Stop the agent's spoken reply and move on.
    case skip
    /// Stop the agent while it is thinking.
    case stop
    /// Try the connection or the request again.
    case retry
}

/// The CarPlay voice screen model: per-phase display specs, the primary
/// action for each phase, action titles, and the agent picker rule.
public enum CarPlayVoiceScreen {

    /// The display spec for a phase.
    public static func spec(for phase: CarPlayVoicePhase) -> CarPlayVoiceStateSpec {
        switch phase {
        case .connecting:
            return CarPlayVoiceStateSpec(
                identifier: "fleet.carplay." + phase.rawValue,
                titleVariants: ["Connecting to your agent", "Connecting"],
                symbolName: "antenna.radiowaves.left.and.right",
                repeats: true
            )
        case .ready:
            return CarPlayVoiceStateSpec(
                identifier: "fleet.carplay." + phase.rawValue,
                titleVariants: ["Tap Talk to start", "Ready"],
                symbolName: "mic",
                repeats: false
            )
        case .listening:
            return CarPlayVoiceStateSpec(
                identifier: "fleet.carplay." + phase.rawValue,
                titleVariants: ["Listening"],
                symbolName: "waveform",
                repeats: true
            )
        case .thinking:
            return CarPlayVoiceStateSpec(
                identifier: "fleet.carplay." + phase.rawValue,
                titleVariants: ["Thinking"],
                symbolName: "ellipsis",
                repeats: true
            )
        case .speaking:
            return CarPlayVoiceStateSpec(
                identifier: "fleet.carplay." + phase.rawValue,
                titleVariants: ["Speaking"],
                symbolName: "speaker.wave.2",
                repeats: true
            )
        case .locked:
            return CarPlayVoiceStateSpec(
                identifier: "fleet.carplay." + phase.rawValue,
                titleVariants: ["Locked by App Lock", "Locked"],
                symbolName: "lock",
                repeats: false
            )
        case .noAgent:
            return CarPlayVoiceStateSpec(
                identifier: "fleet.carplay." + phase.rawValue,
                titleVariants: ["No agent set up yet", "No agent"],
                symbolName: "person.crop.circle.badge.questionmark",
                repeats: false
            )
        case .unavailable:
            return CarPlayVoiceStateSpec(
                identifier: "fleet.carplay." + phase.rawValue,
                titleVariants: ["Voice is unavailable", "Unavailable"],
                symbolName: "exclamationmark.triangle",
                repeats: false
            )
        }
    }

    /// The spec for every phase, in `CarPlayVoicePhase.allCases` order.
    public static var allSpecs: [CarPlayVoiceStateSpec] {
        CarPlayVoicePhase.allCases.map(spec(for:))
    }

    /// The display spec for a phase, naming the agent the driver talks to when
    /// known. A nil or blank name gives exactly `spec(for:)`.
    public static func spec(for phase: CarPlayVoicePhase, agentName: String?) -> CarPlayVoiceStateSpec {
        let base = spec(for: phase)
        let name = (agentName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return base }
        let namedVariants: [String]
        switch phase {
        case .connecting:
            namedVariants = ["Connecting to \(name)"]
        case .ready:
            namedVariants = ["Tap Talk to start with \(name)", "Talk to \(name)"]
        case .listening:
            namedVariants = ["\(name) is listening"]
        case .thinking:
            namedVariants = ["\(name) is thinking"]
        case .speaking:
            namedVariants = ["\(name) is speaking"]
        case .locked, .noAgent, .unavailable:
            return base
        }
        return CarPlayVoiceStateSpec(
            identifier: base.identifier,
            titleVariants: namedVariants + base.titleVariants,
            symbolName: base.symbolName,
            repeats: base.repeats
        )
    }

    /// Every phase's spec for one agent, in `CarPlayVoicePhase.allCases` order.
    public static func allSpecs(agentName: String?) -> [CarPlayVoiceStateSpec] {
        CarPlayVoicePhase.allCases.map { spec(for: $0, agentName: agentName) }
    }

    /// The primary button offered in a phase, or `nil` when the phase offers
    /// none (connecting, locked, noAgent).
    public static func primaryAction(for phase: CarPlayVoicePhase) -> CarPlayVoiceAction? {
        switch phase {
        case .ready:
            return .talk
        case .listening:
            return .send
        case .speaking:
            return .skip
        case .thinking:
            return .stop
        case .unavailable:
            return .retry
        case .connecting, .locked, .noAgent:
            return nil
        }
    }

    /// The button title for an action.
    public static func title(for action: CarPlayVoiceAction) -> String {
        switch action {
        case .talk:
            return "Talk"
        case .send:
            return "Send"
        case .skip:
            return "Skip"
        case .stop:
            return "Stop"
        case .retry:
            return "Try Again"
        }
    }

    /// Whether the agent picker is shown in a phase. Only the ready and
    /// unavailable phases offer it, so the driver can choose or switch agents
    /// when nothing is in progress.
    public static func showsAgentPicker(for phase: CarPlayVoicePhase) -> Bool {
        switch phase {
        case .ready, .unavailable:
            return true
        case .connecting, .listening, .thinking, .speaking, .locked, .noAgent:
            return false
        }
    }

    /// Whether the chats picker is shown in a phase: same phases as the agent
    /// picker, so the driver can pick a chat only when nothing is in progress.
    public static func showsChatPicker(for phase: CarPlayVoicePhase) -> Bool {
        showsAgentPicker(for: phase)
    }
}

/// The App Lock gate for voice in CarPlay.
public enum CarPlayAccessPolicy {

    /// Whether CarPlay voice may run. Voice is refused only when App Lock is
    /// on, the app is locked, and the user has not allowed voice while locked.
    public static func allowsVoice(appLockEnabled: Bool, isUnlocked: Bool, allowWhileLocked: Bool) -> Bool {
        !appLockEnabled || isUnlocked || allowWhileLocked
    }
}

/// Chooses which agent the CarPlay voice screen talks to.
public enum CarPlayAgentChoice {

    /// The first recent route that is still available; otherwise the first
    /// available route; nil when none is available. Recent order wins, and
    /// duplicates in either list are harmless.
    public static func preferredRoute(recent: [Route], available: [Route]) -> Route? {
        if let recentMatch = recent.first(where: { available.contains($0) }) {
            return recentMatch
        }
        return available.first
    }
}
