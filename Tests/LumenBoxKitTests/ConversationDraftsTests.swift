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
}
