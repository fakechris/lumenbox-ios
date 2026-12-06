import Foundation
import Observation

/// Which conversation stands beside the roster where there is room for both — an iPad in its
/// regular width (`INV-2688`). Kept apart from the screens: the roster asks for one, and what
/// becomes of the list decides whether it stays. What the conversation holds of its own — its
/// draft, its attachments, where it is scrolled to — is the screen's, and each showing of a
/// conversation starts from its own: a draft is kept for it by `ConversationDrafts`.
@MainActor
@Observable
public final class ConversationSelection {
    /// What was chosen: the conversation, the item its dock is to find when one was named, and
    /// which choosing it was. The same conversation chosen again is another choice: its screen is
    /// told apart from the one before it, and stands anew from its start.
    public struct Choice: Hashable, Sendable {
        public let conversationId: String
        /// The item the conversation's dock is to find (`NeedDock`); nil when it was chosen for
        /// itself.
        public let locating: String?
        /// Which choosing it is, counted from the first.
        public let serial: Int
    }

    /// The conversation beside the roster, and for what; nil with none.
    public private(set) var choice: Choice?
    private var chosen = 0

    /// The conversation beside the roster; nil with none.
    public var conversationId: String? { choice?.conversationId }
    /// The item the conversation's dock is to find; nil with none named.
    public var locating: String? { choice?.locating }

    public init() {}

    /// Stands a conversation beside the roster — for an item its dock is to find, where one is
    /// named, else for itself. Chosen again, even the one already standing there, it is shown
    /// anew: whatever was pushed over it — a task's page — goes, and the item is found again.
    public func select(_ conversationId: String, locating itemId: String? = nil) {
        chosen += 1
        choice = Choice(conversationId: conversationId, locating: itemId, serial: chosen)
    }

    /// What became of asking for a conversation (`ask`).
    public enum Asking: Equatable, Sendable {
        /// Among the conversations the list has read: it stands beside the roster now.
        case shown
        /// Not among them, and the list has a page behind what it shows (`ConversationsFlow.nextCursor`):
        /// the list is read on, and it is asked for again.
        case readOn
        /// Not among them, and no page behind: the list has it not.
        case missing
    }

    /// Asks for a conversation to stand beside the roster. Among the conversations the list has
    /// read (`ConversationsFlow.conversations`) it is chosen, as `select` chooses. Not among them
    /// with a page behind, nothing is chosen yet: a task's page names its conversation by its id
    /// alone (`RosterScreen`), and the list shows its first page — the list is read on for it,
    /// and it is asked for again, until the list has it or has no page behind.
    @discardableResult
    public func ask(_ conversationId: String, locating itemId: String? = nil, read conversationIds: [String], moreToRead: Bool) -> Asking {
        guard conversationIds.contains(conversationId) else { return moreToRead ? .readOn : .missing }
        select(conversationId, locating: itemId)
        return .shown
    }

    /// Another of the agent's conversations is shown in the chosen one's place
    /// (`AgentConversationScreen`): from now on the choice names it — the same showing, not
    /// another, so what it holds it keeps. The item the one before was to find was that
    /// conversation's: let go.
    public func showInstead(_ conversationId: String) {
        guard let choice else { return }
        self.choice = Choice(conversationId: conversationId, locating: nil, serial: choice.serial)
    }

    /// Stands nothing beside the roster.
    public func clear() {
        choice = nil
    }

    /// The list as it stands (`ConversationsFlow.conversations`): a conversation no longer in it —
    /// archived, or beyond the page's end — is not shown any more. Nothing else moves the
    /// choice: news in another conversation, the order of them, a page read behind the first.
    public func reconcile(with conversationIds: some Sequence<String>) {
        guard let choice, !conversationIds.contains(choice.conversationId) else { return }
        clear()
    }
}
