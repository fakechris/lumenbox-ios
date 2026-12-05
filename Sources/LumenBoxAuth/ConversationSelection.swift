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
