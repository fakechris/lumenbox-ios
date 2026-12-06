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

    /// What was asked for (`ask`) and stands beside the roster not.
    public enum Asked: Equatable, Sendable {
        /// The list is being read on for it: the conversation, and the item its dock is to find
        /// where one was named.
        case reading(conversationId: String, locating: String?)
        /// The list was read to its end and has it not: archived, perhaps, or not this person's
        /// to see.
        case missing
        /// A page of the list did not come.
        case unreadable
    }

    /// The conversation beside the roster, and for what; nil with none.
    public private(set) var choice: Choice?
    /// What was asked for and not had yet, or not to be had; nil with nothing asked for.
    public private(set) var asked: Asked?
    /// The installation what stands and what is asked for belong to; nil before either.
    public private(set) var installationId: String?
    private var chosen = 0

    /// The conversation beside the roster; nil with none.
    public var conversationId: String? { choice?.conversationId }
    /// The item the conversation's dock is to find; nil with none named.
    public var locating: String? { choice?.locating }

    public init() {}

    /// Stands a conversation beside the roster — for an item its dock is to find, where one is
    /// named, else for itself. Chosen again, even the one already standing there, it is shown
    /// anew: whatever was pushed over it — a task's page — goes, and the item is found again.
    /// Chosen from the roster, a conversation asked for is asked for no longer: what the person
    /// chose last is what stands.
    public func select(_ conversationId: String, locating itemId: String? = nil) {
        asked = nil
        chosen += 1
        choice = Choice(conversationId: conversationId, locating: itemId, serial: chosen)
    }

    /// What became of asking for a conversation (`ask`).
    public enum Asking: Equatable, Sendable {
        /// Among the conversations the list has read: it stands beside the roster now.
        case shown
        /// Not among them, and the list may have a page behind what it shows (`ask`): the list is
        /// read on, and it is asked for again.
        case readOn
        /// Not among them, and no page behind: the list has it not.
        case missing
    }

    /// Asks for a conversation to stand beside the roster. Among the conversations the list has
    /// read (`ConversationsFlow.conversations`) it is chosen, as `select` chooses. Not among them,
    /// what stood there stands no longer — the place is the asking's while the list is read on for
    /// it, and when it is not to be had (`asked`): a task's page names its conversation by its id
    /// alone (`RosterScreen`), and the list shows its first page.
    ///
    /// `moreBehind`: the list has a page behind what it shows — or was not read in this run of the
    /// app, so whether it has is not known yet. Only then is the list read on; with none, the list
    /// has the conversation not, and it is asked for again after every page read, the last one too.
    @discardableResult
    public func ask(_ conversationId: String, locating itemId: String? = nil, read conversationIds: [String], moreBehind: Bool) -> Asking {
        guard conversationIds.contains(conversationId) else {
            clear()
            asked = moreBehind ? .reading(conversationId: conversationId, locating: itemId) : .missing
            return moreBehind ? .readOn : .missing
        }
        select(conversationId, locating: itemId)
        return .shown
    }

    /// The list was read for what was asked, and a page did not come: said beside the roster.
    /// Nothing asked for, or not any more: nothing changes.
    public func askingUnreadable() {
        guard case .reading = asked else { return }
        asked = .unreadable
    }

    /// Asks for nothing: what was asked for is asked for no longer, and nothing else moves — neither
    /// what stands there nor the reading's end, come late. A conversation opened on the stack
    /// meanwhile, where there is no room beside the roster (`RosterScreen.show`): what was asked
    /// for would stand in that one's place were it found after.
    public func unask() {
        asked = nil
    }

    /// Another installation is the one shown: what stood beside the roster, and what was asked
    /// for, belonged to the one before. The same installation changes nothing — so that a route
    /// from elsewhere that made another installation the one shown (`showConversation`) is kept
    /// whichever comes first, this or the asking (`RosterScreen.show`).
    public func installationChanged(to installationId: String?) {
        guard self.installationId != installationId else { return }
        self.installationId = installationId
        choice = nil
        asked = nil
    }

    /// Another of the agent's conversations is shown in the chosen one's place
    /// (`AgentConversationScreen`): from now on the choice names it — the same showing, not
    /// another, so what it holds it keeps. The item the one before was to find was that
    /// conversation's: let go.
    public func showInstead(_ conversationId: String) {
        guard let choice else { return }
        self.choice = Choice(conversationId: conversationId, locating: nil, serial: choice.serial)
    }

    /// Stands nothing beside the roster. What is asked for is asked for still: the list may be
    /// being read for it.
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
