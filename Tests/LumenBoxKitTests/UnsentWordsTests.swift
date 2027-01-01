import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxStorage

/// What is counted before an account is left (`UnsentWords`): the person's own words this phone holds
/// for that installation and no other, each once, and nothing already sent.
@Suite("Words not sent", .timeLimit(.minutes(1)))
@MainActor
struct UnsentWordsTests {
    @MainActor
    private struct World {
        let root: URL
        let store: InstallationStore
        let drafts = ConversationDrafts()
    }

    private func makeWorld() throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        for id in ["org-acme", "org-globex"] {
            try store.addConnection(InstallationConnection(
                id: id, connId: "conn-" + id, kind: .organisation,
                displayName: id, serverOriginOrRelayURL: "https://" + id + ".example.net"
            ))
        }
        return World(root: root, store: store)
    }

    private func count(_ world: World, _ id: String = "org-acme") -> Int {
        UnsentWords.count(connectionId: id, store: world.store, drafts: world.drafts)
    }

    private func message(_ text: String, refused: Bool = false) -> KeptMessage {
        KeptMessage(
            conversationId: "c-1", text: text, files: [], atEpochMillis: 0,
            refusal: refused ? .init(.refused(code: "conversation-gone", message: "Gone", status: 404)) : nil
        )
    }

    @Test("Drafts, waiting and refused messages and shares are counted once each, for their installation only")
    func counted() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        #expect(count(world) == 0)

        world.drafts.keep(.init(text: "Half a sentence"), installation: "org-acme", conversation: "c-1")
        world.drafts.keep(.init(text: "Elsewhere"), installation: "org-globex", conversation: "c-1")
        #expect(count(world) == 1)

        let offline = try world.store.offlineStore(forConnectionId: "org-acme")
        _ = try offline.enqueueOutboundAction(OutboundActionDraft(
            idempotencyKey: "m-1", clientMessageId: "m-1", kind: "message", path: "/api/v1/conversations/c-1/messages",
            payloadJSON: "{}", enqueuedAtEpochMillis: 0
        ))
        try KeptMessages.keep(message("Waiting"), clientMessageId: "m-1", in: offline)
        #expect(count(world) == 2, "a waiting message and its files' names are one")
        try KeptMessages.keep(message("Refused", refused: true), clientMessageId: "m-2", in: offline)
        #expect(count(world) == 3)
        try KeptMessages.keep(message("Sent, and the app closed before letting go of it"), clientMessageId: "m-3", in: offline)
        #expect(count(world) == 3)

        let shares = ShareQueue(store: offline)
        for (id, sent) in [("s-1", nil), ("s-2", Date())] as [(String, Date?)] {
            var share = ShareRecord(
                id: id, target: .agent(id: "agent-1", name: "Researcher"), words: "Look",
                material: ShareMaterial(sourceApp: "Safari", title: "A page", url: "https://example.net/a", text: nil),
                files: [], notices: [], clientMessageId: UUID().uuidString, fileMessageId: UUID().uuidString,
                sessionID: nil, at: Date(timeIntervalSince1970: 0)
            )
            share.sentAt = sent
            try shares.commit(share)
        }
        #expect(count(world) == 4, "a share the server took is not lost")
        #expect(count(world, "org-globex") == 1)
    }

    @Test("A question for a side chat is counted until it is sent, and so is one whose message is gone")
    func sideChats() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        var at = SidechatDrafts()
        at.current.text = "How long?"
        world.drafts.keep(at, installation: "org-acme", conversation: "c-1", message: "m-1")
        #expect(count(world) == 1)
        at.recover("And how much?")
        world.drafts.keep(at, installation: "org-acme", conversation: "c-1", message: "m-1")
        #expect(count(world) == 2, "the one set aside is still held")
        world.drafts.keepRecovered("Where?", installation: "org-acme", conversation: "c-1")
        #expect(count(world) == 3)
        world.drafts.keep(.init(text: "Main"), installation: "org-acme", conversation: "c-1")
        #expect(count(world) == 4)
        #expect(count(world, "org-globex") == 0)

        at.advance()
        world.drafts.keep(at, installation: "org-acme", conversation: "c-1", message: "m-1")
        world.drafts.keepRecovered("", installation: "org-acme", conversation: "c-1")
        #expect(count(world) == 2, "sent, and placed at another message")
    }

    @Test("With its store gone, what is in memory is still counted")
    func storeGone() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.drafts.keep(.init(text: "Half a sentence"), installation: "org-nowhere", conversation: "c-1")
        #expect(count(world, "org-nowhere") == 1)
    }
}
