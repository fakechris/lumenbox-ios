import Foundation
import LumenBoxContract

/// One line of the roster (`INV-2697`): an agent, how it stands, and the conversation a tap opens.
/// A row is an agent, as a line of the Mac's sidebar is — never a conversation.
public struct RosterRow: Identifiable, Equatable, Sendable {
    /// The status dot: what the agent is to the person right now, the most demanding first.
    public enum Presence: Int, Comparable, Sendable {
        case waiting
        case working
        case news
        case idle

        public static func < (lhs: Presence, rhs: Presence) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    /// What the line under the name says, before the app says it in the person's language.
    public enum Standing: Equatable, Sendable {
        /// Its tightest item's kind.
        case waiting(OpenEnum<InboxItem.Kind>)
        /// Work in `doing`; zero when it is in a turn with no card of its own.
        case working(count: Int)
        case news
        case idle
    }

    public let agent: Agent
    public let presence: Presence
    public let standing: Standing
    /// The conversation a tap opens: the agent's own (`kind: main`), when the list has it.
    public let mainConversation: Conversation?
    /// The item that has it waiting on the person.
    public let waitingItem: InboxItem?

    public var id: String { agent.id }
}

/// The roster laid out (`INV-2697`): an installation's agents, each with what it is doing, from
/// that installation's conversations, inbox and work. Nothing here is read from anywhere: the
/// lists are handed in, so it all runs in `swift test`.
public enum RosterPresentation {
    /// - Parameters:
    ///   - doing: how much work each agent has in `doing`, by agent id.
    ///   - news: the conversations with something new since they were last opened.
    public static func rows(
        agents: [Agent],
        conversations: [Conversation],
        inbox: [InboxItem],
        doing: [String: Int],
        news: Set<String>
    ) -> [RosterRow] {
        agents
            .map { agent in
                row(agent, conversations: conversations, inbox: inbox, doing: doing, news: news)
            }
            .sorted(by: comesBefore)
    }

    /// The conversation a tap on an agent's line opens: the agent's own (`kind: main`), when the
    /// list has it.
    public static func mainConversation(of agentId: String, in conversations: [Conversation]) -> Conversation? {
        conversations.first { $0.agentId == agentId && $0.kind == .known(.main) }
    }

    /// How one agent stands, and the conversation a tap on its line opens.
    private static func row(
        _ agent: Agent,
        conversations: [Conversation],
        inbox: [InboxItem],
        doing: [String: Int],
        news: Set<String>
    ) -> RosterRow {
        let main = mainConversation(of: agent.id, in: conversations)
        let waiting = inbox.filter { $0.agentId == agent.id }
        let tightest = NeedsYouOrdering.tightest(of: waiting)
        let count = doing[agent.id] ?? 0
        let inTurn = agent.status == .known(.working) || main?.running == true
        let standing: RosterRow.Standing
        if let tightest {
            standing = .waiting(tightest.kind)
        } else if count > 0 || inTurn {
            // Work in `doing` says how many things; a turn with no card of its own says only that.
            standing = .working(count: count)
        } else if let main, news.contains(main.id) {
            standing = .news
        } else {
            standing = .idle
        }
        return RosterRow(
            agent: agent,
            presence: presence(of: standing),
            standing: standing,
            mainConversation: main,
            waitingItem: tightest
        )
    }

    /// The teams on the roster, each once, by name.
    public static func teams(of rows: [RosterRow]) -> [String] {
        Array(Set(rows.flatMap(\.agent.teams))).sorted()
    }

    private static func presence(of standing: RosterRow.Standing) -> RosterRow.Presence {
        switch standing {
        case .waiting: .waiting
        case .working: .working
        case .news: .news
        case .idle: .idle
        }
    }

    /// What waits on the person comes first, then what is being worked on, then what is new, then
    /// the rest; within one of these the most recently written conversation first. What stands
    /// equal keeps a fixed order, so a list read again does not jump.
    private static func comesBefore(_ lhs: RosterRow, _ rhs: RosterRow) -> Bool {
        if lhs.presence != rhs.presence { return lhs.presence < rhs.presence }
        let left = lhs.mainConversation?.updatedAt.flatMap(APITime.parse)
        let right = rhs.mainConversation?.updatedAt.flatMap(APITime.parse)
        switch (left, right) {
        case let (written?, other?) where written != other:
            return written > other
        // One never written in this phone's list stands after one that was.
        case (nil, _?):
            return false
        case (_?, nil):
            return true
        default:
            return lhs.agent.id < rhs.agent.id
        }
    }
}
