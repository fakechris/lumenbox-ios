import Foundation
import Testing
@testable import LumenBoxAuth

/// Which conversation stands beside the roster (`INV-2688`): chosen — for itself, or for an item
/// its dock is to find — let go, and let go by the list when the conversation is gone from it; and
/// by nothing else.
@MainActor
@Suite("The conversation beside the roster")
struct ConversationSelectionTests {
    @Test("Chosen for itself — as a task's page names it — or for an item its dock is to find; let go")
    func choosing() {
        let selection = ConversationSelection()
        #expect(selection.conversationId == nil)
        #expect(selection.locating == nil)

        selection.select("main-1")
        #expect(selection.conversationId == "main-1")
        #expect(selection.locating == nil, "nothing to find when it was chosen for itself")

        // Opened for an item — a banner's, or a row of what waits: the dock finds it. Chosen again
        // for itself, there is nothing to find.
        selection.select("main-1", locating: "question:q-1")
        #expect(selection.conversationId == "main-1")
        #expect(selection.locating == "question:q-1")
        selection.select("chat-2")
        #expect(selection.conversationId == "chat-2")
        #expect(selection.locating == nil)

        selection.clear()
        #expect(selection.conversationId == nil)
        #expect(selection.locating == nil)
    }

    @Test("Chosen again — even the one already standing there — is another choice, so that its screen stands anew")
    func chosenAgainIsAnotherChoice() {
        let selection = ConversationSelection()
        selection.select("main-1")
        let first = selection.choice
        // A task's page pushed over this very conversation names it: the page goes, and the
        // conversation is shown — a screen apart from the one before it (`ConversationSelection.Choice`).
        selection.select("main-1")
        #expect(selection.conversationId == "main-1")
        #expect(selection.choice != first)

        // Let go, then chosen: none of the choices before comes back.
        selection.clear()
        selection.select("main-1")
        #expect(selection.choice != first)
    }

    @Test("Let go by the list when the conversation chosen is gone from it — archived, or beyond the page's end")
    func goneFromTheList() {
        let selection = ConversationSelection()
        selection.select("main-1", locating: "question:q-1")
        selection.reconcile(with: ["main-1", "chat-1"])
        #expect(selection.conversationId == "main-1", "still in the list: it stays")

        selection.reconcile(with: ["chat-1", "chat-2"])
        #expect(selection.conversationId == nil)
        #expect(selection.locating == nil, "nothing to find in a conversation no longer shown")

        // Already let go: the list saying so again changes nothing.
        selection.reconcile(with: [])
        #expect(selection.conversationId == nil)
    }

    @Test("News in another conversation, another order, or a page read behind the first moves nothing")
    func newsMovesNothing() {
        let selection = ConversationSelection()
        selection.select("main-1", locating: "question:q-1")
        let chosen = selection.choice
        selection.reconcile(with: ["chat-2", "chat-1", "main-1"])
        #expect(selection.choice == chosen, "not another choice: the screen stands as it was")
        // A page read behind the first: more conversations than there were, the chosen one among them.
        selection.reconcile(with: ["main-1", "chat-9", "chat-10"])
        #expect(selection.choice == chosen)
    }

    @Test("Asked for by its id alone — as a task's page names it — a conversation the list has not read is not chosen until the list has it; read to its end without it, it is not to be had")
    func askingForAnUnreadConversation() {
        let selection = ConversationSelection()
        // The list shows its first page, and has a page behind: nothing stands beside the roster yet.
        #expect(selection.ask("chat-9", read: ["main-1", "chat-2"], moreToRead: true) == .readOn)
        #expect(selection.conversationId == nil, "nothing is chosen that the list does not have: there would be nothing to stand there")

        // The page behind was read, and has it: chosen — for the item its dock is to find, where
        // one was named.
        #expect(selection.ask("chat-9", locating: "question:q-9", read: ["main-1", "chat-2", "chat-9"], moreToRead: true) == .shown)
        #expect(selection.conversationId == "chat-9")
        #expect(selection.locating == "question:q-9")

        // Among those the list has read, though it has a page behind: chosen now.
        selection.clear()
        #expect(selection.ask("main-1", read: ["main-1", "chat-2"], moreToRead: true) == .shown)
        #expect(selection.conversationId == "main-1")

        // The list read to its end without it.
        selection.clear()
        #expect(selection.ask("chat-404", read: ["main-1", "chat-2"], moreToRead: false) == .missing)
        #expect(selection.conversationId == nil)
    }

    @Test("Another of the agent's conversations shown in the chosen one's place: the choice names it, the same showing, with nothing left to find")
    func shownInItsPlace() {
        let selection = ConversationSelection()
        selection.showInstead("chat-2")
        #expect(selection.conversationId == nil, "nothing stands there to show another in place of")

        selection.select("main-1", locating: "question:q-1")
        let chosen = selection.choice
        selection.showInstead("chat-2")
        #expect(selection.conversationId == "chat-2")
        #expect(selection.locating == nil, "the item was the one before's to find")
        #expect(selection.choice?.serial == chosen?.serial, "the same showing: what it holds it keeps")

        // Gone from the list all the same: let go by the list.
        selection.reconcile(with: ["main-1"])
        #expect(selection.conversationId == nil)
    }
}
