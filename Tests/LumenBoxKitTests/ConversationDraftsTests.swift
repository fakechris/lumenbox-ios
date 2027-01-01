import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract

/// Drafts kept per installation and conversation (`ConversationDrafts`, `INV-2666`): one is never
/// shown in another, an empty one is not kept, and an installation's go with it.
@Suite("What a person was writing", .timeLimit(.minutes(1)))
@MainActor
struct ConversationDraftsTests {
    private func upload(_ id: String) -> Upload {
        Upload(
            id: id, conversationId: "c-1", name: "photo.jpg", mimeType: "image/jpeg", kind: .known(.image),
            sizeBytes: 12, expiresAt: "2026-12-04T12:00:00Z"
        )
    }

    @Test("Kept by installation and conversation, and brought back whole")
    func keptByPlace() {
        let drafts = ConversationDrafts()
        #expect(drafts.draft(installation: "org-acme", conversation: "c-1").isEmpty, "nothing, when nothing is kept")

        let words = ConversationDrafts.Draft(text: "Ship it?", attachments: [upload("up-1")])
        drafts.keep(words, installation: "org-acme", conversation: "c-1")
        #expect(drafts.draft(installation: "org-acme", conversation: "c-1") == words)
        #expect(drafts.count == 1)

        // Another conversation of the same installation, and the same name under another: neither has it.
        #expect(drafts.draft(installation: "org-acme", conversation: "c-2").isEmpty)
        #expect(drafts.draft(installation: "org-globex", conversation: "c-1").isEmpty)

        drafts.keep(ConversationDrafts.Draft(text: "And this"), installation: "org-acme", conversation: "c-2")
        drafts.keep(ConversationDrafts.Draft(text: "Elsewhere"), installation: "org-globex", conversation: "c-1")
        #expect(drafts.count == 3)
        #expect(drafts.draft(installation: "org-acme", conversation: "c-1") == words, "the first stays as it was")
        #expect(drafts.draft(installation: "org-acme", conversation: "c-2").text == "And this")
        #expect(drafts.draft(installation: "org-globex", conversation: "c-1").text == "Elsewhere")
    }

    @Test("An empty draft is not kept: sending clears it, and so does taking the words back")
    func emptyIsNotKept() {
        let drafts = ConversationDrafts()
        drafts.keep(ConversationDrafts.Draft(text: "Half written"), installation: "org-acme", conversation: "c-1")
        #expect(drafts.count == 1)

        drafts.keep(ConversationDrafts.Draft(text: " \n "), installation: "org-acme", conversation: "c-1")
        #expect(drafts.count == 0, "only whitespace is nothing")

        drafts.keep(ConversationDrafts.Draft(attachments: [upload("up-1")]), installation: "org-acme", conversation: "c-1")
        #expect(drafts.count == 1, "an attachment alone is a draft")
        drafts.keep(ConversationDrafts.Draft(), installation: "org-acme", conversation: "c-1")
        #expect(drafts.count == 0, "sent")
    }

    @Test("An installation's drafts go with it, and only its")
    func forgottenWithTheInstallation() {
        let drafts = ConversationDrafts()
        for conversation in ["c-1", "c-2", "c-3"] {
            drafts.keep(ConversationDrafts.Draft(text: "To \(conversation)"), installation: "org-acme", conversation: conversation)
        }
        drafts.keep(ConversationDrafts.Draft(text: "Stays"), installation: "org-globex", conversation: "c-1")

        #expect(drafts.forget(installation: "org-acme") == 3)
        #expect(drafts.count == 1)
        #expect(drafts.draft(installation: "org-acme", conversation: "c-2").isEmpty)
        #expect(drafts.draft(installation: "org-globex", conversation: "c-1").text == "Stays")
        #expect(drafts.forget(installation: "org-acme") == 0, "nothing left to let go of")
    }

    @Test("An installation gone from the list takes its drafts along, whatever way it went, and nothing is kept for it until it stands again")
    func goneFromTheList() {
        let drafts = ConversationDrafts()
        for installation in ["org-acme", "org-globex", "personal-mac"] {
            drafts.keep(ConversationDrafts.Draft(text: "To \(installation)"), installation: installation, conversation: "c-1")
        }

        // The Mac removed this phone: it is gone from the list, as a sign-out or a forgetting would make it.
        #expect(drafts.keepOnly(["org-acme", "org-globex"]) == 1)
        #expect(drafts.count == 2)
        #expect(drafts.draft(installation: "personal-mac", conversation: "c-1").isEmpty)

        // An upload that lands late writes nothing for it — neither a whole draft nor an attachment.
        drafts.keep(ConversationDrafts.Draft(text: "Late"), installation: "personal-mac", conversation: "c-1")
        drafts.attach(upload("up-9"), installation: "personal-mac", conversation: "c-1")
        #expect(drafts.count == 2)
        #expect(drafts.draft(installation: "personal-mac", conversation: "c-1").isEmpty)

        // Back in the list — paired again — it is kept for again.
        _ = drafts.keepOnly(["org-acme", "org-globex", "personal-mac"])
        drafts.keep(ConversationDrafts.Draft(text: "New"), installation: "personal-mac", conversation: "c-1")
        #expect(drafts.draft(installation: "personal-mac", conversation: "c-1").text == "New")
        #expect(drafts.keepOnly(["org-acme", "org-globex", "personal-mac"]) == 0, "nobody else went")
    }

    @Test("Gone from the list with no draft of its own, an installation is let go of all the same: a late upload makes none")
    func goneWithNothingKept() {
        let drafts = ConversationDrafts()
        // The list as the app reads it at launch, with nothing written anywhere yet.
        _ = drafts.keepOnly(["org-acme", "personal-mac"])
        #expect(drafts.count == 0)

        // The Mac removes this phone while an upload of its is on its way.
        #expect(drafts.keepOnly(["org-acme"]) == 0, "nothing of it was kept to let go of")
        drafts.attach(upload("up-1"), installation: "personal-mac", conversation: "c-1")
        drafts.keep(ConversationDrafts.Draft(text: "Late"), installation: "personal-mac", conversation: "c-1")
        #expect(drafts.count == 0, "and none is made for it")
        #expect(drafts.draft(installation: "personal-mac", conversation: "c-1").isEmpty)

        // Paired again: nothing of the old pairing's comes back.
        _ = drafts.keepOnly(["org-acme", "personal-mac"])
        #expect(drafts.draft(installation: "personal-mac", conversation: "c-1").isEmpty)
        drafts.keep(ConversationDrafts.Draft(text: "New"), installation: "personal-mac", conversation: "c-1")
        #expect(drafts.count == 1)
    }

    @Test("An upload that lands after the person left joins the draft as it stands, not the composer's old words, and only once")
    func attachToTheDraftAsItStands() {
        let drafts = ConversationDrafts()
        drafts.attach(upload("up-1"), installation: "org-acme", conversation: "c-1")
        #expect(drafts.draft(installation: "org-acme", conversation: "c-1").attachments.map(\.id) == ["up-1"], "no draft yet: the upload starts one")

        // The person came back and wrote anew: the upload joins those words, and leaves them.
        drafts.keep(ConversationDrafts.Draft(text: "Written since", attachments: [upload("up-1")]), installation: "org-acme", conversation: "c-1")
        drafts.attach(upload("up-2"), installation: "org-acme", conversation: "c-1")
        let draft = drafts.draft(installation: "org-acme", conversation: "c-1")
        #expect(draft.text == "Written since")
        #expect(draft.attachments.map(\.id) == ["up-1", "up-2"])

        // Once: the same upload again changes nothing. And never in another conversation.
        drafts.attach(upload("up-2"), installation: "org-acme", conversation: "c-1")
        #expect(drafts.draft(installation: "org-acme", conversation: "c-1") == draft)
        drafts.attach(upload("up-3"), installation: "org-acme", conversation: "c-2")
        #expect(drafts.draft(installation: "org-acme", conversation: "c-2").attachments.map(\.id) == ["up-3"])
    }

    @Test("Questions for side chats are kept by message, outlive the screen, and go with the installation")
    func sideChatQuestions() {
        let drafts = ConversationDrafts()
        var at = SidechatDrafts()
        at.current.text = "How long?"
        let asked = at.current.request(at: "point")
        drafts.keep(at, installation: "org-acme", conversation: "c-1", message: "m-1")
        drafts.keepRecovered("Where?", installation: "org-acme", conversation: "c-1")

        var back = drafts.sidechat(installation: "org-acme", conversation: "c-1", message: "m-1")
        #expect(back.current.text == "How long?")
        #expect(back.current.request(at: "point") == asked, "sent again, it is the same request")
        #expect(drafts.recoveredQuestion(installation: "org-acme", conversation: "c-1") == "Where?")
        #expect(drafts.sidechat(installation: "org-acme", conversation: "c-1", message: "m-2").count == 0)
        #expect(drafts.sidechat(installation: "org-globex", conversation: "c-1", message: "m-1").count == 0)

        back.current.text = "  "
        drafts.keep(back, installation: "org-acme", conversation: "c-1", message: "m-1")
        #expect(drafts.count == 1, "only whitespace is nothing to lose")
        #expect(drafts.sidechat(installation: "org-acme", conversation: "c-1", message: "m-1").current.text == "  ",
                "and the field still shows what was typed")

        _ = drafts.keepOnly(["org-acme"])
        #expect(drafts.keepOnly([]) == 1)
        #expect(drafts.count == 0)
        drafts.keep(at, installation: "org-acme", conversation: "c-1", message: "m-1")
        #expect(drafts.count == 0, "nothing is kept for one that is gone")
    }
}
