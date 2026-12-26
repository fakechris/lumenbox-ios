import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// When the flow says it is: 28 November 2026, 13:00 UTC.
private let whenSent = Date(timeIntervalSince1970: 1_795_856_400)

/// What a person sent from a conversation, found again after the app was relaunched (`INV-2993`):
/// in the conversation it was sent to, with its words and files — still waiting, or refused for
/// good — until the server takes it or the person lets it go. Over a scripted `/api/v1`, with
/// hand-fed streams.
@Suite("What was sent, found after a relaunch", .timeLimit(.minutes(2)))
@MainActor
struct ConversationRecoveryTests {
    private struct World {
        let server: ChatServer
        let store: InstallationStore
        let keychain: Keychain
        let root: URL
    }

    /// The Keychain, as these tests hold it: it can be made unreadable for a while, as one is on a
    /// phone that has not been unlocked since it restarted.
    private final class Keychain: KeychainStoreProtocol, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String: Data] = [:]
        private var unreadable = false

        func lockIt() { lock.withLock { unreadable = true } }
        func unlock() { lock.withLock { unreadable = false } }

        private func entry(_ namespace: String, _ key: String) throws -> Data? {
            try lock.withLock {
                guard !unreadable else { throw OfflineCacheError.keyMissing(namespace) }
                return items["\(namespace)\u{0}\(key)"]
            }
        }

        func read(namespace: String, key: String) throws -> Data? {
            try entry(namespace, key)
        }

        func write(namespace: String, key: String, data: Data) throws {
            _ = try entry(namespace, key)
            items["\(namespace)\u{0}\(key)"] = data
        }

        func deleteNamespace(_ namespace: String) throws {
            _ = try entry(namespace, "")
            items = items.filter { !$0.key.hasPrefix("\(namespace)\u{0}") }
        }

        func deleteAll() throws {
            _ = try entry("", "")
            items = [:]
        }
    }

    private func makeWorld() throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let keychain = Keychain()
        let store = try InstallationStore(keychain: keychain, rootDirectory: root)
        try store.addConnection(InstallationConnection(
            id: "org-acme", connId: "conn-acme", kind: .organisation,
            displayName: "Acme", serverOriginOrRelayURL: "https://box.example.net"
        ))
        return World(server: ChatServer(), store: store, keychain: keychain, root: root)
    }

    private func makeFlow(
        _ world: World, conversation: String = "c-1", now: @escaping @Sendable () -> Date = { whenSent }
    ) -> ConversationFlow {
        let server = world.server
        return ConversationFlow(
            connectionId: "org-acme",
            conversationId: conversation,
            canWrite: true,
            store: world.store,
            transportProvider: { server as any StreamingTransport },
            reconnectDelay: { _ in 0 },
            now: now
        )
    }

    private func offline(_ world: World) throws -> ConnectionOfflineStore {
        try world.store.offlineStore(forConnectionId: "org-acme")
    }

    /// A clock that moves a minute with each reading, so what is sent later is later.
    private final class Clock: @unchecked Sendable {
        private var moment = whenSent

        func next() -> Date {
            moment += 60
            return moment
        }
    }

    /// A file as `POST /uploads` answers for it: the server's until the next day.
    private func upload(_ id: String, name: String = "notes.png", expiresAt: String = "2026-11-29T13:00:00Z") -> Upload {
        Upload(
            id: id, conversationId: "c-1", name: name, mimeType: "image/png", kind: .known(.image),
            sizeBytes: 3, expiresAt: expiresAt
        )
    }

    private func sent(_ request: TransportRequest) throws -> SendMessage {
        try JSONDecoder().decode(SendMessage.self, from: try #require(request.body))
    }

    private var messagesPath: String { "/api/v1/conversations/c-1/messages" }

    private var modelNotConfigured: InstallationProblem {
        .refused(code: "model-not-configured", message: "refused for the test", status: 409)
    }

    // MARK: - Still waiting

    @Test("History outage keeps the queue; lost conversation access preserves the draft without another POST")
    func historyRefusal() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.nextSendError = URLError(.networkConnectionLost)
        let flow = makeFlow(world)
        await flow.send("Review")
        world.server.nextMessagesReadRefusals = [(503, "unavailable"), (404, "api-not-found")]
        await flow.flush()
        #expect(flow.queued == 1)
        await flow.flush()
        #expect(flow.queued == 0)
        let again = makeFlow(world)
        await again.flush()
        let draft = try #require(again.pending.first)
        #expect(draft.text == "Review")
        #expect(draft.state == .failed(.refused(code: "api-not-found", message: "refused for the test", status: 404)))
        #expect(again.letGo(of: draft.id))
        #expect(world.server.answers("POST", messagesPath).count == 1)
    }

    @Test("A receipt for a different conversation or client cannot retire a queued message")
    func mismatchedReceipt() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        world.server.nextMessageReceipt = MessageSent(messageId: "other", clientMessageId: "other", conversationId: "c-1", acceptedAt: "")
        await flow.send("Review")
        let client = try #require(flow.pending.first?.id)
        world.server.nextMessageReceipt = MessageSent(messageId: "other", clientMessageId: client, conversationId: "c-2", acceptedAt: "")
        await flow.flush()
        #expect(flow.echoes.isEmpty)
        #expect(flow.queued == 1)
        await flow.flush()
        #expect(flow.pending.isEmpty)
        #expect(flow.echoes.count == 1)
        #expect(world.server.answers("POST", messagesPath).map(\.idempotencyKey) == [client, client, client])
    }

    @Test("A lost reply reconciles against the host sent id after restart without another POST")
    func lostReply() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        #expect(ConversationFlow.recordId(person: "person", conversation: "c-1", client: "msg_test")
            == "v1-fc09a1b8e752e3c3eefe68fcaee5d08b3195bca6")
        world.server.nextSendError = URLError(.networkConnectionLost)
        let file = upload("file")
        await makeFlow(world).send("Review", attachmentIds: [file.id], uploads: [file])
        let again = makeFlow(world)
        let waiting = try #require(again.pending.first)
        #expect(waiting.attachments == [file])
        let id = ConversationFlow.recordId(person: "person", conversation: "c-1", client: waiting.id)
        world.server.messages["c-1"] = [message("row", "Review", kind: .person, sentIds: [id])]
        await again.load()
        await again.flush()
        #expect(world.server.answers("POST", messagesPath).count == 1)
        #expect(again.pending.isEmpty && again.echoes.isEmpty)
        #expect(again.messages.map(\.id) == ["row"])
        #expect(makeFlow(world).pending.isEmpty)
    }

    @Test("A late receipt during retry replaces the pending bubble; same words from another person do not")
    func lateReceipt() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { flow.streamConnected }
        let stream = try #require(world.server.opened.first)
        await stream.push(turnEvent(.started))
        try await waitUntil { flow.live.running }
        world.server.nextAnswerRefusals = [(408, "timeout")]
        await flow.send("Review")
        let client = try #require(flow.pending.first?.id)
        let other = ConversationFlow.recordId(person: "other", conversation: "c-1", client: client)
        world.server.messages["c-1"] = [message("other", "Review", kind: .person, sentIds: [other])]
        let gate = ChatGate()
        world.server.holdNextAnswer = gate
        let retry = Task { await flow.flush() }
        await gate.waitUntilArrived()
        let sent = ConversationFlow.recordId(person: "person", conversation: "c-1", client: client)
        world.server.messages["c-1"]?.append(message("mine", "Review", kind: .person, sentIds: [sent]))
        try await flow.refreshNewest()
        #expect(flow.pending.isEmpty)
        await gate.release()
        await retry.value
        #expect(flow.unreadSentIds == [sent])
        #expect(flow.messages.map(\.id) == ["other", "mine"])
        #expect(flow.echoes.isEmpty)
        #expect(world.server.answers("POST", messagesPath).map(\.idempotencyKey) == [client, client])
    }

    @Test("An older receipt settles the queue before and after replay expiry", arguments: [60.0, 86_401.0])
    func olderReceipt(delay: TimeInterval) async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.nextSendError = URLError(.networkConnectionLost)
        await makeFlow(world).send("Review")
        let flow = makeFlow(world, now: { whenSent.addingTimeInterval(delay) })
        let client = try #require(flow.pending.first?.id)
        let id = ConversationFlow.recordId(person: "person", conversation: "c-1", client: client)
        world.server.messages["c-1"] = [message("new", "Review", kind: .person)]
        world.server.messageCursor = "previous"
        world.server.older["c-1"] = [message("old", "Review", kind: .person, sentIds: [id])]
        await flow.flush()
        #expect(flow.messages.map(\.id) == ["old", "new"])
        #expect(flow.pending.isEmpty && flow.echoes.isEmpty)
        #expect(makeFlow(world).pending.isEmpty)
        #expect(world.server.answers("POST", messagesPath).count == 1)
    }

    @Test("A lost reply past the replay window is checked but never replayed or allowed to block later sends")
    func checkOnly() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.nextSendError = URLError(.networkConnectionLost)
        await makeFlow(world).send("Review")
        let flow = makeFlow(world, now: { whenSent.addingTimeInterval(86_401) })
        await flow.load()
        #expect(flow.pending.first?.checkOnly == true)
        await flow.send("Next")
        #expect(try world.server.answers("POST", messagesPath).map { try sent($0).text } == ["Review", "Next"])
        #expect(flow.pending.map(\.text) == ["Review"])
    }

    @Test("After a relaunch with no line, what was sent is where it was sent, with its files, still waiting")
    func foundWaiting() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        world.server.down = true

        let file = upload("up-3")
        let unnamed = upload("up-9", name: "later.jpg")
        #expect(await flow.send("Look at this", attachmentIds: [file.id], uploads: [unnamed, file]) == nil)
        let sent = try #require(flow.pending.first)
        #expect(sent.attachments == [file], "only the files the message names")

        // A relaunch: nothing in memory but what this phone keeps.
        let relaunched = makeFlow(world)
        #expect(relaunched.pending.count == 1)
        let found = try #require(relaunched.pending.first)
        #expect(found.id == sent.id, "the same message, so the same key when it goes")
        #expect(found.text == "Look at this")
        #expect(found.attachmentIds == ["up-3"])
        #expect(found.attachments == [file], "the files, as the server described them")
        #expect(found.at == sent.at)
        #expect(found.state == .queued)
        #expect(relaunched.queued == 1)

        // Still no line: the ask is made and fails, and it stays.
        await relaunched.load()
        #expect(relaunched.pending.map(\.state) == [.queued])
        #expect(relaunched.pending.first?.id == sent.id)
        #expect(relaunched.echoes.isEmpty, "not taken")

        // Not let go of from here while it waits: the server's, to take or to refuse.
        relaunched.letGo(of: sent.id)
        #expect(relaunched.pending.map(\.state) == [.queued])
    }

    @Test("What an earlier version of this app queued is found too, by its words; another conversation's is not found here")
    func foundByItsWordsAlone() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        for (id, conversation, text) in [("msg_old", "c-1", "From before"), ("msg_elsewhere", "c-2", "Elsewhere")] {
            _ = try offline(world).enqueueOutboundAction(OutboundActionDraft(
                idempotencyKey: "k-\(id)", clientMessageId: id, kind: "message",
                path: "/api/v1/conversations/\(conversation)/messages",
                payloadJSON: "{\"clientMessageId\":\"\(id)\",\"text\":\"\(text)\",\"attachmentIds\":[\"up-1\"]}",
                enqueuedAtEpochMillis: 1_795_856_400_000
            ))
        }

        let flow = makeFlow(world)
        #expect(flow.pending.map(\.text) == ["From before"])
        #expect(flow.pending.first?.attachmentIds == ["up-1"])
        #expect(flow.pending.first?.attachments.isEmpty == true, "what the queue says of the files: their ids, and no more")
        #expect(flow.queued == 1)

        let other = makeFlow(world, conversation: "c-2")
        #expect(other.pending.map(\.text) == ["Elsewhere"], "each conversation its own")
    }

    // MARK: - Taken

    @Test("When the line is back it goes as it was written — the same key, the same words — once, and is one bubble at the end")
    func goesOnceUnderTheSameKey() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()

        // The first try: the way dropped after the request left, before its answer came.
        world.server.nextSendError = URLError(.networkConnectionLost)
        #expect(await flow.send("Ship it?") == nil)
        #expect(flow.pending.map(\.state) == [.queued])
        let first = try #require(world.server.answers("POST", messagesPath).first)

        // A relaunch, and the line is back.
        let relaunched = makeFlow(world)
        await relaunched.load()
        let posts = world.server.answers("POST", messagesPath)
        #expect(posts.count == 2)
        let second = try #require(posts.last)
        #expect(second.idempotencyKey == first.idempotencyKey)
        #expect(second.body == first.body, "a key is for one body: the server refuses it for other words")
        #expect(second.path == first.path)
        #expect(try sent(second).clientMessageId == first.idempotencyKey)
        #expect(relaunched.pending.isEmpty, "taken: the bubble that waited goes")
        #expect(relaunched.echoes.map(\.text) == ["Ship it?"], "and one stands for it")
        #expect(try offline(world).pendingOutboundActions().isEmpty)
        #expect(KeptMessages.kept(clientMessageId: first.idempotencyKey ?? "", in: try offline(world)) == nil, "nothing of it kept: the server has it")
        #expect(relaunched.queued == 0)

        // The record has it: the record's message stands, once.
        world.server.messages["c-1"] = [message("m-1", "Ship it?", kind: .person, sentIds: ["m-1"])]
        try await relaunched.refreshNewest()
        #expect(relaunched.echoes.isEmpty)
        #expect(relaunched.messages.map(\.text) == ["Ship it?"])

        // Nothing of it is left to find, and nothing is sent a third time.
        #expect(makeFlow(world).pending.isEmpty)
        #expect(world.server.answers("POST", messagesPath).count == 2)
    }

    @Test("What is found is oldest first, as it was sent: one refused for good before what waits after it")
    func foundOldestFirst() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let clock = Clock()
        let flow = makeFlow(world, now: { clock.next() })
        await flow.load()
        world.server.refusalForAnswers = (409, "model-not-configured")
        #expect(await flow.send("First") == modelNotConfigured)
        world.server.refusalForAnswers = nil
        world.server.down = true
        await flow.send("Second")
        await flow.send("Third")

        let relaunched = makeFlow(world)
        #expect(relaunched.pending.map(\.text) == ["First", "Second", "Third"])
        #expect(relaunched.pending.map(\.state) == [.failed(modelNotConfigured), .queued, .queued])
        #expect(relaunched.queued == 2, "the two that wait; the refused one waits for no line")
    }

    @Test("A record kept for another conversation is not taken as this message's files")
    func aRecordOfAnotherConversationIsNotTaken() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        _ = try offline(world).enqueueOutboundAction(OutboundActionDraft(
            idempotencyKey: "k-1", clientMessageId: "msg_1", kind: "message",
            path: "/api/v1/conversations/c-1/messages", payloadJSON: "{\"clientMessageId\":\"msg_1\",\"text\":\"Here\"}",
            enqueuedAtEpochMillis: 1_795_856_400_000
        ))
        try KeptMessages.keep(
            KeptMessage(conversationId: "c-2", text: "Here", files: [upload("up-3")], atEpochMillis: 1_795_856_400_000, refusal: nil),
            clientMessageId: "msg_1", in: try offline(world)
        )

        let flow = makeFlow(world)
        #expect(flow.pending.map(\.text) == ["Here"], "the queue's words")
        #expect(flow.pending.first?.attachments.isEmpty == true, "not the files another conversation's record names")

        // Refused for good, and found again: kept with its refusal, and still not those.
        world.server.refusalForAnswers = (409, "model-not-configured")
        await flow.load()
        let again = makeFlow(world)
        #expect(again.pending.map(\.text) == ["Here"])
        #expect(again.pending.first?.attachments.isEmpty == true, "kept with its refusal, without another conversation's files")
    }

    @Test("The server's refusal is kept as it was given: its own words, and its step-up one as the key having changed")
    func aRefusalIsKeptAsGiven() {
        #expect(KeptMessage.Refusal(modelNotConfigured).problem == modelNotConfigured)
        #expect(KeptMessage.Refusal(.stepUpRejected).problem == .stepUpRejected)
    }

    @Test("A message the server took as the app died is not found again as waiting")
    func takenAsTheAppDied() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        world.server.down = true
        await flow.send("Ship it?")
        // The queue row went — the server took it — and the app died before its record was let go of.
        let waiting = try #require(try offline(world).pendingOutboundActions().first)
        try offline(world).acknowledgeOutboundAction(clientMessageId: waiting.clientMessageId)
        let asked = world.server.answers("POST", messagesPath).count

        let relaunched = makeFlow(world)
        #expect(relaunched.pending.isEmpty, "not waiting: the server has it")
        #expect(KeptMessages.kept(clientMessageId: waiting.clientMessageId, in: try offline(world)) == nil, "and what was kept for it is let go of")
        #expect(relaunched.queued == 0)
        await relaunched.load()
        #expect(world.server.answers("POST", messagesPath).count == asked, "not asked again: the server has it")
    }

    // MARK: - Refused for good

    @Test("A refusal for good after a relaunch shows the words as failed — and still after another relaunch, until the person lets them go")
    func refusedForGoodIsFound() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        world.server.down = true
        await flow.send("Ship it?")
        let sent = try #require(flow.pending.first)

        // A relaunch, the line is back, and the server will not take it.
        let askedWhileDown = world.server.answers("POST", messagesPath).count
        world.server.down = false
        world.server.refusalForAnswers = (409, "model-not-configured")
        let relaunched = makeFlow(world)
        await relaunched.load()
        let asked = world.server.answers("POST", messagesPath).count
        #expect(asked == askedWhileDown + 1, "asked once more, now that there is a line")
        #expect(relaunched.pending.map(\.text) == ["Ship it?"], "the words are still the person's to take back")
        #expect(relaunched.pending.map(\.state) == [.failed(modelNotConfigured)])
        #expect(try offline(world).pendingOutboundActions().isEmpty, "and not tried again on its own")

        // Another relaunch: found as it stood, and still not sent on its own.
        let again = makeFlow(world)
        #expect(again.pending.map(\.text) == ["Ship it?"])
        #expect(again.pending.map(\.state) == [.failed(modelNotConfigured)])
        await again.load()
        #expect(world.server.answers("POST", messagesPath).count == asked, "not asked again")

        // Let go of: not found again.
        again.letGo(of: sent.id)
        #expect(again.pending.isEmpty)
        #expect(makeFlow(world).pending.isEmpty)
        #expect(makeFlow(world).queued == 0)
    }

    @Test("Of what waited, one refused for good and the rest taken: each in the order it was sent")
    func oneRefusedTheRestTaken() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        world.server.down = true
        for words in ["One", "Two", "Three"] { await flow.send(words) }
        #expect(flow.pending.count == 3)
        let askedWhileDown = world.server.answers("POST", messagesPath).count

        world.server.down = false
        world.server.nextAnswerRefusals = [(409, "model-not-configured")]
        let relaunched = makeFlow(world)
        #expect(relaunched.pending.map(\.text) == ["One", "Two", "Three"], "all three found, in the order sent")
        await relaunched.load()

        let posts = Array(world.server.answers("POST", messagesPath).dropFirst(askedWhileDown))
        #expect(try posts.map(sent).map(\.text) == ["One", "Two", "Three"], "in the order sent, the refused one not tried twice")
        #expect(try posts.map(sent).map(\.clientMessageId).count == 3)
        #expect(relaunched.pending.map(\.text) == ["One"])
        #expect(relaunched.pending.map(\.state) == [.failed(modelNotConfigured)])
        #expect(relaunched.echoes.map(\.text) == ["Two", "Three"])
        #expect(try offline(world).pendingOutboundActions().isEmpty)
    }

    @Test("With no model set up the words come back with their files, and go once there is one")
    func wordsComeBackWhole() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()

        world.server.refusalForAnswers = (409, "model-not-configured")
        let file = upload("up-3")
        #expect(await flow.send("Look", attachmentIds: [file.id], uploads: [file]) == modelNotConfigured)
        let failed = try #require(flow.pending.first)
        #expect(failed.attachments == [file])

        // The composer was emptied by the send: the words and the file are back, as they were.
        let back = ConversationDrafts.puttingBack(failed, into: ConversationDrafts.Draft(), now: whenSent)
        #expect(back.draft == ConversationDrafts.Draft(text: "Look", attachments: [file]))
        #expect(back.filesGone.isEmpty)
        flow.letGo(of: failed.id)

        // The model is set up: sent again, as a new message under a key of its own.
        world.server.refusalForAnswers = nil
        #expect(await flow.send(back.draft.text, attachmentIds: ["up-3"], uploads: back.draft.attachments) == nil)
        #expect(flow.pending.isEmpty)
        let posts = world.server.answers("POST", messagesPath)
        #expect(posts.count == 2)
        #expect(posts.last?.idempotencyKey != posts.first?.idempotencyKey)
        #expect(try sent(try #require(posts.last)).attachmentIds == ["up-3"])
    }

    @Test("A file the server has let go of is not put back: the words are, and the file is said by name")
    func aFileLetGoOfIsNotPutBack() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        world.server.down = true
        let file = upload("up-3", expiresAt: "2026-11-29T01:00:00Z")
        await flow.send("Look at this", attachmentIds: [file.id], uploads: [file])

        // A day later the line is back: the upload is the server's no longer.
        let nextDay = Date(timeIntervalSince1970: 1_795_856_400 + 86_400)
        world.server.down = false
        world.server.nextAnswerRefusals = [(400, "upload-unknown")]
        let relaunched = makeFlow(world, now: { nextDay })
        await relaunched.load()
        #expect(relaunched.pending.map(\.state) == [.failed(.refused(code: "upload-unknown", message: "refused for the test", status: 400))])
        let failed = try #require(relaunched.pending.first)
        #expect(failed.attachments == [file], "still named, to be said")
        let afterAnotherRelaunch = makeFlow(world, now: { nextDay })
        #expect(afterAnotherRelaunch.pending.first?.attachments == [file], "and after another relaunch")

        let back = ConversationDrafts.puttingBack(failed, into: ConversationDrafts.Draft(), now: nextDay)
        #expect(back.draft == ConversationDrafts.Draft(text: "Look at this"))
        #expect(back.filesGone == ["notes.png"])
    }

    @Test("Putting words back keeps what was written since: the words go after them, and the files join without doubling")
    func puttingBackKeepsWhatWasWrittenSince() {
        let since = upload("up-9", name: "later.jpg", expiresAt: "2026-12-20T12:00:00Z")
        let gone = upload("up-3", name: "notes.png", expiresAt: "2026-11-27T13:00:00Z")
        let there = upload("up-4", name: "plan.pdf", expiresAt: "2026-12-20T12:00:00Z")
        let undated = upload("up-7", name: "scan.heic", expiresAt: "not a time")
        let failed = ConversationFlow.Pending(
            id: "msg_1", text: "Look at this", attachmentIds: ["up-3", "up-4", "up-9", "up-7"],
            attachments: [gone, there, since, undated], at: whenSent, state: .failed(.unexpected)
        )

        let back = ConversationDrafts.puttingBack(
            failed, into: ConversationDrafts.Draft(text: "Written since", attachments: [since]), now: whenSent
        )
        #expect(back.draft.text == "Written since\nLook at this", "the newer words first, as they stand")
        #expect(back.draft.attachments == [since, there, undated], "the files that are the server's still, and not twice")
        #expect(back.filesGone == ["notes.png"])
    }

    // MARK: - The installation

    @Test("An installation removed from this phone takes what was sent with it")
    func removedWithTheInstallation() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        world.server.down = true
        let file = upload("up-3")
        await flow.send("Mine", attachmentIds: [file.id], uploads: [file])
        let asked = world.server.answers("POST", messagesPath).count

        try world.store.wipeConnection(id: "org-acme")
        #expect(!FileManager.default.fileExists(atPath: world.root.appendingPathComponent("org-acme").path), "the encrypted copy is gone")

        let after = makeFlow(world)
        #expect(after.pending.isEmpty)
        #expect(after.queued == 0)
        await after.load()
        #expect(world.server.answers("POST", messagesPath).count == asked, "nothing of it is sent")
    }

    @Test("Another person signing in to the same installation finds nothing of the one before, and none of it is sent as theirs")
    func anotherPersonFindsNothing() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        world.server.down = true
        await flow.send("Mine")
        let asked = world.server.answers("POST", messagesPath).count

        // As a sign-in does it (`DeviceSession`): everything of the installation goes first.
        let before = try #require(world.store.connection(byId: "org-acme"))
        #expect(try world.store.wipeConnection(id: "org-acme", matchingInstallation: before))
        try world.store.addConnection(InstallationConnection(
            id: "org-acme", connId: "conn-acme", kind: .organisation,
            displayName: "Acme", serverOriginOrRelayURL: "https://box.example.net"
        ))

        world.server.down = false
        let theirs = makeFlow(world)
        #expect(theirs.pending.isEmpty)
        await theirs.load()
        #expect(world.server.answers("POST", messagesPath).count == asked, "not sent as theirs")
        #expect(theirs.echoes.isEmpty)
    }

    @Test("The same person signing in again finds what they sent, still waiting, and it goes")
    func theSamePersonFindsTheirOwn() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        world.server.down = true
        await flow.send("Mine")
        let sent = try #require(flow.pending.first)

        // As a sign-in of the same person does it (`DeviceSession`): the session is replaced, the cache stays.
        let before = try #require(world.store.connection(byId: "org-acme"))
        #expect(try world.store.replaceConnectionSession(
            InstallationConnection(
                id: "org-acme", connId: "conn-acme", kind: .organisation,
                displayName: "Acme", serverOriginOrRelayURL: "https://box.example.net"
            ),
            matchingSessionID: before.installationSessionID
        ))

        world.server.down = false
        let again = makeFlow(world)
        #expect(again.pending.map(\.text) == ["Mine"])
        #expect(again.pending.first?.id == sent.id)
        await again.load()
        #expect(again.echoes.map(\.text) == ["Mine"])
        #expect(try #require(world.server.answers("POST", messagesPath).first).idempotencyKey == sent.id)
    }

    @Test("A refusal for good that could not be written down leaves the message waiting, to be refused again: never taken for taken")
    func aRefusalThatCouldNotBeWritten() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        // A message whose record the store will not take: it keeps no key so long. Its queue row
        // it takes, so the server can still be asked, and refuse it for good.
        let long = "msg_" + String(repeating: "m", count: 5_000)
        _ = try offline(world).enqueueOutboundAction(OutboundActionDraft(
            idempotencyKey: "k-long", clientMessageId: long, kind: "message",
            path: "/api/v1/conversations/c-1/messages",
            payloadJSON: "{\"clientMessageId\":\"\(long)\",\"text\":\"Keep my words\"}",
            enqueuedAtEpochMillis: 1_795_856_400_000
        ))
        world.server.refusalForAnswers = (409, "model-not-configured")
        let flow = makeFlow(world)
        #expect(flow.pending.map(\.text) == ["Keep my words"])

        await flow.load()
        // The refusal could not go down, so the message did not leave the queue.
        #expect(flow.pending.map(\.state) == [.queued], "not said to be failed: the queue still has it")
        #expect(try offline(world).pendingOutboundActions().map(\.clientMessageId) == [long])

        // Found again after a relaunch, and asked again.
        let again = makeFlow(world)
        #expect(again.pending.map(\.text) == ["Keep my words"])
        await again.load()
        #expect(world.server.answers("POST", messagesPath).count == 2, "refused once more")
        #expect(try offline(world).pendingOutboundActions().count == 1)
    }

    @Test("A durable refusal stops replay even if the app died before deleting the queue row")
    func aRefusalWrittenBeforeTheQueueLetGo() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        world.server.down = true
        await flow.send("Ship it?")
        let sent = try #require(flow.pending.first)

        // The app stopped between the two writes: the refusal is down, and the queue still has it.
        try KeptMessages.keep(
            KeptMessage(conversationId: "c-1", text: "Ship it?", files: [], atEpochMillis: 1_795_856_400_000, refusal: KeptMessage.Refusal(modelNotConfigured)),
            clientMessageId: sent.id, in: try offline(world)
        )

        world.server.down = false
        world.server.refusalForAnswers = (409, "model-not-configured")
        let relaunched = makeFlow(world)
        #expect(relaunched.pending.map(\.text) == ["Ship it?"], "not let go of as taken")
        #expect(relaunched.pending.map(\.state) == [.failed(modelNotConfigured)])
        let attempts = world.server.answers("POST", messagesPath).count
        await relaunched.load()
        #expect(world.server.answers("POST", messagesPath).count == attempts)
        #expect(relaunched.pending.map(\.state) == [.failed(modelNotConfigured)])
        #expect(try offline(world).pendingOutboundActions().isEmpty)
    }

    @Test("A queue that cannot be read says nothing: what is kept for its messages is neither found nor let go of")
    func aQueueThatCannotBeRead() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        _ = try offline(world).enqueueOutboundAction(OutboundActionDraft(
            idempotencyKey: "k-1", clientMessageId: "msg_1", kind: "message",
            path: "/api/v1/conversations/c-1/messages", payloadJSON: "{\"clientMessageId\":\"msg_1\",\"text\":\"Earlier\"}",
            enqueuedAtEpochMillis: 1
        ))
        // The installation added again without the wipe a sign-in does: a new key, under which the
        // row written before cannot be read. What is written now can.
        try world.store.addConnection(InstallationConnection(
            id: "org-acme", connId: "conn-acme", kind: .organisation,
            displayName: "Acme", serverOriginOrRelayURL: "https://box.example.net"
        ))
        try KeptMessages.keep(
            KeptMessage(conversationId: "c-1", text: "Later", files: [upload("up-3")], atEpochMillis: 2, refusal: nil),
            clientMessageId: "msg_2", in: try offline(world)
        )

        let flow = makeFlow(world)
        #expect(flow.pending.isEmpty)
        #expect(KeptMessages.kept(clientMessageId: "msg_2", in: try offline(world)) != nil, "kept: the queue said nothing of what waits")
    }

    @Test("A send is answered with the server's refusal, even when its failed row was let go of while the drain went on")
    func aRefusalSaidToItsSendHoweverItsRowFares() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()

        // Two answers overlap. The first is held on its way; the second waits behind it in the
        // drain, and is held in its turn. The refusal is the first one's, by the order the asks
        // arrive — not the order they are answered.
        let firstAsk = ChatGate(), secondAsk = ChatGate()
        world.server.nextAnswerRefusals = [(409, "model-not-configured")]
        world.server.holdNextAnswer = firstAsk
        let first = Task { await flow.send("One") }
        try await firstAsk.waitUntilArrived(within: .seconds(5))
        let one = try #require(flow.pending.first { $0.text == "One" }?.id)

        world.server.holdNextAnswer = secondAsk
        let second = Task { await flow.send("Two") }
        try await waitUntil { flow.pending.count == 2 }
        await firstAsk.release()
        try await secondAsk.waitUntilArrived(within: .seconds(5))
        try await waitUntil { flow.pending.first { $0.id == one }?.state == .failed(modelNotConfigured) }

        // Its row is let go of while the drain still waits on the second answer.
        #expect(flow.letGo(of: one))
        #expect(flow.pending.map(\.text) == ["Two"])
        await secondAsk.release()

        #expect(await first.value == modelNotConfigured, "the send is answered with the refusal, row or no row")
        #expect(await second.value == nil)
        #expect(flow.pending.isEmpty)
        #expect(flow.echoes.map(\.text) == ["Two"])
    }

    @Test("Letting go that could not be done says so, and the message stays to be let go of again")
    func aLetGoThatWouldNotGo() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        world.server.refusalForAnswers = (409, "model-not-configured")
        #expect(await flow.send("Ship it?") == modelNotConfigured)
        let failed = try #require(flow.pending.first)

        // The store cannot be opened, as when the Keychain will not be read just now.
        try offline(world).close()
        world.keychain.lockIt()
        #expect(flow.letGo(of: failed.id) == false)
        #expect(flow.pending.map(\.text) == ["Ship it?"], "still shown, to be let go of again")
        #expect(flow.lastProblem == .unexpected, "and the failure is said")

        world.keychain.unlock()
        #expect(flow.letGo(of: failed.id))
        #expect(flow.pending.isEmpty)
        #expect(makeFlow(world).pending.isEmpty, "nor found again")
    }

    @Test("A refusal scripted for the next ask is the next ask's by arrival, though one after it is answered first")
    func aScriptedRefusalIsTheNextAsks() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let first = makeFlow(world)
        let later = makeFlow(world, conversation: "c-2")
        await first.load()
        await later.load()

        // The next ask is held on its way; one that arrives after it, in another conversation, is
        // answered first.
        let held = ChatGate()
        world.server.nextAnswerRefusals = [(409, "model-not-configured")]
        world.server.holdNextAnswer = held
        let firsts = Task { await first.send("One") }
        try await held.waitUntilArrived(within: .seconds(5))
        #expect(await later.send("Two") == nil, "taken: the refusal scripted for the next ask was not this one's")
        await held.release()

        #expect(await firsts.value == modelNotConfigured)
        #expect(later.echoes.map(\.text) == ["Two"])
        #expect(first.pending.map(\.state) == [.failed(modelNotConfigured)])
    }

    // MARK: - The stream

    @Test("Relaunched onto a turn under way with a message waiting: the message goes first and is marked not read, and the turn's words are neither dropped nor doubled")
    func relaunchedOntoATurn() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("a-1", "Hello")]
        let flow = makeFlow(world)
        await flow.load()
        world.server.down = true
        await flow.send("And?")
        let askedWhileDown = world.server.answers("POST", messagesPath).count
        world.server.down = false

        let relaunched = makeFlow(world)
        await relaunched.start()
        defer { relaunched.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let first = try #require(world.server.opened.first)
        #expect(relaunched.pending.isEmpty, "what waited went before the stream opened")
        #expect(relaunched.echoes.map(\.text) == ["And?"])
        let post = try #require(world.server.answers("POST", messagesPath).dropFirst(askedWhileDown).first)
        #expect(post.idempotencyKey?.isEmpty == false)

        // The turn is under way: the list says the message is queued behind it.
        world.server.conversations = [conversation(id: "c-1", running: true, unreadSentIds: ["m-1"])]
        await first.push(snapshotEvent(activeTurnId: "t-1"))
        try await waitUntil { relaunched.live.running && relaunched.unreadSentIds == ["m-1"] }
        await first.push(textEvent("Hel", turnId: "t-1"))
        await first.push(textEvent("lo", turnId: "t-1"))
        try await waitUntil { relaunched.live.text == "Hello" }

        // The line drops and comes back to the same turn: what was shown stands, and the rest joins it.
        await first.end()
        try await waitUntil { world.server.opened.count == 2 && relaunched.streamConnected }
        let second = try #require(world.server.opened.last)
        await second.push(snapshotEvent(activeTurnId: "t-1"))
        try await waitUntil { relaunched.live.missedWords }
        #expect(relaunched.live.text == "Hello")
        await second.push(textEvent("!", turnId: "t-1"))
        try await waitUntil { relaunched.live.text == "Hello!" }

        // The turn ends before the record keeps its words: the stand-in stands for them. The read
        // that follows the turn's end is held to the page as it stands, so that what replaces the
        // stand-in below is the sent event's own read.
        let turnEndRead = ChatGate()
        world.server.holdNextMessagesRead = turnEndRead
        await second.push(turnEvent(.ended, turnId: "t-1"))
        try await turnEndRead.waitUntilArrived(within: .seconds(5))
        try await waitUntil { !relaunched.live.running && relaunched.messages.count == 2 }
        #expect(relaunched.messages.last?.id.hasPrefix(ConversationFlow.standInPrefix) == true)
        #expect(relaunched.messages.last?.text == "Hello!")
        #expect(relaunched.echoes.map(\.text) == ["And?"], "the person's message stands apart")

        // The record keeps both the person's message and the turn's: each gives way to it, once.
        world.server.messages["c-1"] = [message("a-1", "Hello"), message("m-2", "And?", kind: .person, sentIds: ["m-1"]), message("a-3", "Hello, world!")]
        let listReads = world.server.reads("/api/v1/conversations?").count
        await turnEndRead.release()
        // The turn's end read what stood: nothing gives way yet.
        try await waitUntil { world.server.reads("/api/v1/conversations?").count > listReads }
        #expect(relaunched.messages.last?.id.hasPrefix(ConversationFlow.standInPrefix) == true, "the stand-in stays until the server says its message is kept")
        #expect(relaunched.echoes.map(\.text) == ["And?"], "and the echo with it")
        await second.push(sentEvent("m-2"))
        try await waitUntil { relaunched.messages.map(\.id) == ["a-1", "m-2", "a-3"] }
        #expect(relaunched.echoes.isEmpty, "the record's message stands for the echo")
        // Counted outside the expectation: a closure inside `#expect` does not expand alike on
        // every Swift the CI runs.
        let personsMessages = relaunched.messages.filter { $0.text == "And?" }
        #expect(personsMessages.count == 1)
        let halfAnswers = relaunched.messages.filter { ($0.text ?? "").contains("Hello!") }
        #expect(halfAnswers.isEmpty, "the stand-in gives way to the record's whole words")
        #expect(relaunched.live == ConversationFlow.Live(), "nothing is under way")
        #expect(relaunched.pending.isEmpty)
        #expect(world.server.answers("POST", messagesPath).count == askedWhileDown + 1, "sent once")
    }
}

/// What the conversation screen does with a message refused for good, as its source says it
/// (`INV-2993`). The screen is not run here (`App/` is outside the package tests), and what it
/// decides is in the libraries' suites; this reads that it asks for that.
struct RecoveryScreenTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static var screen: String {
        get throws { try String(contentsOf: root.appendingPathComponent("App/ConversationScreen.swift"), encoding: .utf8) }
    }

    @Test("A refusal for good has one way back: the kept message's, not the composer's too")
    func oneWayBack() throws {
        let screen = try Self.screen
        let refusalIsKnown = screen.contains("case .refused, .stepUpRejected: refusedForGood = true")
        let onlyTheOthersGoBack = screen.contains("if !refusedForGood, drafting.isEmpty, attachments.isEmpty {")
        #expect(refusalIsKnown)
        #expect(onlyTheOthersGoBack)
    }

    @Test("The failed message's buttons each take their own tap, and a let-go that failed is said")
    func eachButtonItsOwnTap() throws {
        let screen = try Self.screen
        let words = try #require(screen.range(of: "Button(\"Put the words back\") { restore() }"))
        let after = screen[words.lowerBound...]
        let ownTap = try #require(after.range(of: ".buttonStyle(.borderless)"))
        let asking = try #require(after.range(of: ".confirmationDialog("))
        #expect(ownTap.lowerBound < asking.lowerBound, "on the row's buttons, before the ask to let go")
        // Asked of the source, not shown whole when it is not so: it is a long file to print.
        let saidFromTheList = screen.contains("if !flow.letGo(of: pending.id) { problem = .unexpected }")
        let saidFromTheComposer = screen.contains(
            "guard flow.letGo(of: failed.id) else {\n            problem = .unexpected\n            return\n        }"
        )
        #expect(saidFromTheList)
        #expect(saidFromTheComposer)
    }

    @Test("The words go back into the composer only once the message is let go of")
    func letGoBeforeTheWordsGoBack() throws {
        let screen = try Self.screen
        let start = try #require(screen.range(of: "private func restore(_ failed: ConversationFlow.Pending) {"))
        let end = try #require(screen[start.upperBound...].range(of: "\n    }\n"))
        let body = screen[start.lowerBound..<end.upperBound]
        let letGo = try #require(body.range(of: "guard flow.letGo(of: failed.id) else {"))
        let wordsBack = try #require(body.range(of: "drafting = back.draft.text"))
        // Let go of first: put back while the message stayed, a second ask would put them back twice.
        #expect(letGo.upperBound <= wordsBack.lowerBound)
    }

    @Test("What one message put back had to leave behind is still said when another is put back")
    func noticesStay() throws {
        let said = try Self.screen.contains("filesGone += back.filesGone.filter { !filesGone.contains($0) }")
        #expect(said)
    }
}
