import Foundation

// Platform-free model of the CarPlay agent and chat pickers.
//
// The agent picker lists the gateway machines and the agents on each of them,
// and the chat picker lists the recent chats with the current agent. Apple caps
// voice-based conversational CarPlay apps at 3 template screens including the
// root, so the agent picker is voice screen -> machines -> agents, and it
// collapses to voice screen -> agents when only one machine has agents. No
// UIKit or CarPlay import lives here; the CarPlay scene in the app target maps
// these rows onto list templates.

/// A gateway machine the driver can pick an agent on.
public struct CarPlayMachineInput: Equatable, Sendable {
    public let id: GatewayID
    public let name: String
    public let isOnline: Bool

    public init(id: GatewayID, name: String, isOnline: Bool) {
        self.id = id
        self.name = name
        self.isOnline = isOnline
    }
}

/// An agent route the driver can pick, with its live state.
public struct CarPlayAgentInput: Equatable, Sendable {
    public let route: Route
    public let name: String
    public let isBusy: Bool

    public init(route: Route, name: String, isBusy: Bool) {
        self.route = route
        self.name = name
        self.isBusy = isBusy
    }
}

/// One agent row on the CarPlay agents list.
public struct CarPlayAgentRow: Equatable, Sendable {
    public let route: Route
    public let title: String
    public let detail: String?
    public let isCurrent: Bool
    public let isEnabled: Bool
}

/// One machine row on the CarPlay machines list, with its agents.
public struct CarPlayMachineRow: Equatable, Sendable {
    public let id: GatewayID
    public let title: String
    public let detail: String
    public let isOnline: Bool
    public let containsCurrent: Bool
    public let agents: [CarPlayAgentRow]
}

/// Builds the machine and agent rows for the CarPlay agent picker.
public enum CarPlayDirectory {

    /// The most machines the machines list shows.
    public static let maximumMachinesListed = 12

    /// The most agents one machine lists.
    public static let maximumAgentsPerMachine = 12

    /// Machine rows in input order, each with its agent rows in input order.
    /// Duplicate machines and routes are skipped after the first, agents whose
    /// machine is not listed are dropped, and machines with no agents are
    /// dropped. The current route stays listed when its machine is listed.
    public static func machines(
        _ machines: [CarPlayMachineInput],
        agents: [CarPlayAgentInput],
        current: Route?
    ) -> [CarPlayMachineRow] {
        var seenMachineIDs = Set<GatewayID>()
        var rows: [CarPlayMachineRow] = []
        for machine in machines {
            guard seenMachineIDs.insert(machine.id).inserted else { continue }
            let machineAgents = uniqueAgents(for: machine.id, in: agents)
            guard !machineAgents.isEmpty else { continue }
            let kept = capAgents(machineAgents, current: current)
            let agentRows = kept.map { agentRow(for: $0, machine: machine, current: current) }
            rows.append(CarPlayMachineRow(
                id: machine.id,
                title: nonBlank(machine.name, fallback: machine.id.rawValue),
                detail: machineDetail(agentCount: agentRows.count, isOnline: machine.isOnline),
                isOnline: machine.isOnline,
                containsCurrent: agentRows.contains { $0.isCurrent },
                agents: agentRows
            ))
        }
        return Array(rows.prefix(maximumMachinesListed))
    }

    /// True when the picker needs its machines screen (more than one machine row).
    public static func needsMachineLevel(_ rows: [CarPlayMachineRow]) -> Bool {
        rows.count > 1
    }

    /// The agents of one machine, deduplicated by route, in input order.
    private static func uniqueAgents(for id: GatewayID, in agents: [CarPlayAgentInput]) -> [CarPlayAgentInput] {
        var seenRoutes = Set<Route>()
        var result: [CarPlayAgentInput] = []
        for agent in agents where agent.route.gatewayID == id {
            if seenRoutes.insert(agent.route).inserted {
                result.append(agent)
            }
        }
        return result
    }

    /// Caps the agents at `maximumAgentsPerMachine`. When the current route
    /// would be cut, it replaces the last kept agent.
    private static func capAgents(_ agents: [CarPlayAgentInput], current: Route?) -> [CarPlayAgentInput] {
        var kept = Array(agents.prefix(maximumAgentsPerMachine))
        guard let current,
              !kept.isEmpty,
              !kept.contains(where: { $0.route == current }),
              let currentAgent = agents.first(where: { $0.route == current }) else {
            return kept
        }
        kept[kept.count - 1] = currentAgent
        return kept
    }

    private static func agentRow(
        for agent: CarPlayAgentInput,
        machine: CarPlayMachineInput,
        current: Route?
    ) -> CarPlayAgentRow {
        let isCurrent = agent.route == current
        let detail: String?
        if isCurrent {
            detail = "Talking now"
        } else if !machine.isOnline {
            detail = "Offline"
        } else if agent.isBusy {
            detail = "Busy"
        } else {
            detail = nil
        }
        return CarPlayAgentRow(
            route: agent.route,
            title: nonBlank(agent.name, fallback: agent.route.profileSlug.rawValue),
            detail: detail,
            isCurrent: isCurrent,
            isEnabled: machine.isOnline || isCurrent
        )
    }

    private static func machineDetail(agentCount: Int, isOnline: Bool) -> String {
        guard isOnline else { return "Offline" }
        let noun = agentCount == 1 ? "agent" : "agents"
        return "\(agentCount) \(noun) · Online"
    }

    /// The trimmed name, or the fallback when the trimmed name is blank.
    private static func nonBlank(_ name: String, fallback: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }
}

/// A chat the driver can continue from CarPlay.
public struct CarPlayChatInput: Equatable, Sendable {
    public let sessionID: String
    public let title: String
    /// Epoch seconds; 0 means unknown.
    public let lastActive: Double
    /// Epoch seconds; 0 means unknown.
    public let startedAt: Double

    public init(sessionID: String, title: String, lastActive: Double, startedAt: Double) {
        self.sessionID = sessionID
        self.title = title
        self.lastActive = lastActive
        self.startedAt = startedAt
    }
}

/// One row on the CarPlay chats list.
public struct CarPlayChatRow: Equatable, Sendable {
    /// nil for the New Chat row.
    public let sessionID: String?
    public let title: String
    public let detail: String?
    public let isCurrent: Bool
}

/// Builds the chat rows for the CarPlay chats picker.
public enum CarPlayChatList {

    /// The most saved chats the list shows, not counting New Chat.
    public static let maximumChatsListed = 8

    public static let newChatTitle = "New Chat"

    /// New Chat first, then the chats newest first. Chats are deduplicated by
    /// session (first wins), ties keep input order, and the list is capped while
    /// always keeping the current chat when it is present.
    public static func rows(_ chats: [CarPlayChatInput], currentSessionID: String?, now: Double) -> [CarPlayChatRow] {
        var seenSessionIDs = Set<String>()
        var unique: [CarPlayChatInput] = []
        for chat in chats {
            if seenSessionIDs.insert(chat.sessionID).inserted {
                unique.append(chat)
            }
        }

        let ordered = unique.enumerated().sorted { lhs, rhs in
            let left = sortTime(of: lhs.element)
            let right = sortTime(of: rhs.element)
            if left != right {
                return left > right
            }
            return lhs.offset < rhs.offset
        }.map { $0.element }

        var positions = Array(0..<min(maximumChatsListed, ordered.count))
        if let currentSessionID,
           !positions.isEmpty,
           let currentPosition = ordered.firstIndex(where: { $0.sessionID == currentSessionID }),
           !positions.contains(currentPosition) {
            positions[positions.count - 1] = currentPosition
            positions.sort()
        }

        var rows = [CarPlayChatRow(sessionID: nil, title: newChatTitle, detail: nil, isCurrent: false)]
        for position in positions {
            let chat = ordered[position]
            let isCurrent = chat.sessionID == currentSessionID
            let trimmedTitle = chat.title.trimmingCharacters(in: .whitespacesAndNewlines)
            rows.append(CarPlayChatRow(
                sessionID: chat.sessionID,
                title: trimmedTitle.isEmpty ? "Untitled chat" : trimmedTitle,
                detail: isCurrent ? "Current chat" : age(of: chat, now: now),
                isCurrent: isCurrent
            ))
        }
        return rows
    }

    /// Short relative age: "Just now" (<60s or in the future), "N min ago" (<1h),
    /// "N hr ago" (<24h), "Yesterday" (<48h), "N days ago" (<7d), else
    /// "1 week ago" or "N weeks ago". Uses lastActive, or startedAt when lastActive is 0; nil
    /// when both are 0.
    public static func age(of chat: CarPlayChatInput, now: Double) -> String? {
        let timestamp = sortTime(of: chat)
        guard timestamp > 0 else { return nil }
        let elapsed = now - timestamp
        if elapsed < 60 {
            return "Just now"
        }
        if elapsed < 3_600 {
            return "\(Int(elapsed / 60)) min ago"
        }
        if elapsed < 86_400 {
            return "\(Int(elapsed / 3_600)) hr ago"
        }
        if elapsed < 172_800 {
            return "Yesterday"
        }
        if elapsed < 604_800 {
            return "\(Int(elapsed / 86_400)) days ago"
        }
        let weeks = Int(elapsed / 604_800)
        return weeks == 1 ? "1 week ago" : "\(weeks) weeks ago"
    }

    /// The time a chat is ordered and aged by: lastActive, or startedAt when
    /// lastActive is unknown.
    private static func sortTime(of chat: CarPlayChatInput) -> Double {
        chat.lastActive > 0 ? chat.lastActive : chat.startedAt
    }
}
