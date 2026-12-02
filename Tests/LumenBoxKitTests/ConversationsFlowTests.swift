import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// The conversations of an installation on the phone (`INV-2247`), over a scripted `/api/v1`: the
/// list read after the change ledger says what is new, the ledger's position kept for the next
/// launch, and what waited in any conversation sent when the list loads.
@Suite("The conversations", .timeLimit(.minutes(2)))
@MainActor
struct ConversationsFlowTests {
    private struct World {
        let server: ChatServer
        let store: InstallationStore
        let root: URL
    }

    private func makeWorld() throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        try store.addConnection(InstallationConnection(
            id: "org-acme", connId: "conn-acme", kind: .organisation,
            displayName: "Acme", serverOriginOrRelayURL: "https://box.example.net"
        ))
        return World(server: ChatServer(), store: store, root: root)
    }

    private func makeFlow(_ world: World) -> ConversationsFlow {
        let server = world.server
        return ConversationsFlow(
            connectionId: "org-acme", store: world.store, transportProvider: { server as any StreamingTransport }, reconnectDelay: { _ in 0 }
        )
    }

    private func offline(_ world: World) throws -> ConnectionOfflineStore {
        try world.store.offlineStore(forConnectionId: "org-acme")
    }

    private func ledger(_ world: World) -> [String] {
        world.server.reads("/api/v1/changes?").map(\.path)
    }

    private var listPath: String { "/api/v1/conversations?limit=50" }

    // MARK: - Reading

    @Test("The ledger is read first, then the list; what changed is marked, and the ledger's position kept for the next launch")
    func reading() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.changes = [Changes(items: [
            change(1, .conversation, id: "c-1"),
            change(2, .message, id: "m-9", conversation: "c-2"),
            change(3, .work, id: "w-1"),
            change(4, .message, id: "m-10", conversation: "c-unknown"),
        ], durableSeq: 4, hasMore: false, reset: false)]
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2"), conversation(id: "c-3", canWrite: false)]
        let flow = makeFlow(world)

        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.conversations.map(\.id) == ["c-1", "c-2", "c-3"])
        #expect(flow.changed == ["c-1", "c-2", "c-unknown"], "each conversation a change names, whether or not it is listed")
        #expect(!flow.mustReload)
        #expect(flow.lastCatchUp == ConversationsFlow.CatchUp(changes: 4, reset: false))
        #expect(ledger(world) == ["/api/v1/changes?since=0&limit=500"])
        #expect(world.server.requests.map(\.path) == ["/api/v1/changes?since=0&limit=500", listPath], "the ledger, then the list that follows what changed")
        #expect(try offline(world).durableSeq() == 4)
        #expect(flow.cachedConversations().map(\.id) == ["c-1", "c-2", "c-3"])

        // The next launch: from where the ledger was left, keeping unread markers that were never read.
        world.server.changes = [Changes(items: [change(5, .conversation, id: "c-3")], durableSeq: 5, hasMore: false, reset: false)]
        let relaunched = makeFlow(world)
        await relaunched.load()
        #expect(ledger(world).last == "/api/v1/changes?since=4&limit=500")
        #expect(relaunched.changed == ["c-1", "c-2", "c-3", "c-unknown"], "persisted unread markers survive relaunch until read")
        #expect(relaunched.durableSeq == 5)
        #expect(try offline(world).durableSeq() == 5)

        // Read: nothing is new in it any more, and markRead persists across relaunch too.
        #expect(relaunched.hasChanged(relaunched.conversations[2]))
        relaunched.markRead("c-3")
        #expect(!relaunched.hasChanged(relaunched.conversations[2]))
        world.server.changes = [Changes(items: [], durableSeq: 5, hasMore: false, reset: false)]
        let thirdLaunch = makeFlow(world)
        await thirdLaunch.load()
        #expect(!thirdLaunch.hasChanged(thirdLaunch.conversations[2]), "markRead persists across relaunch")
    }

    @Test("The ledger is read until it has no more; one that no longer reaches back means everything is read anew")
    func ledgerPages() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2")]
        world.server.changes = [
            Changes(items: [change(498, .conversation, id: "c-1"), change(499, .inbox, id: "i-1")], durableSeq: 500, hasMore: true, reset: false),
            Changes(items: [change(501, .conversation, id: "c-2")], durableSeq: 501, hasMore: false, reset: false),
        ]
        let flow = makeFlow(world)
        await flow.load()
        #expect(ledger(world) == ["/api/v1/changes?since=0&limit=500", "/api/v1/changes?since=500&limit=500"])
        #expect(flow.durableSeq == 501)
        #expect(flow.lastCatchUp == ConversationsFlow.CatchUp(changes: 3, reset: false))
        #expect(flow.changed == ["c-1", "c-2"], "an inbox change is the list's own to read")

        // A ledger that was trimmed: the list is read again whole.
        world.server.changes = [Changes(items: [], durableSeq: 900, hasMore: false, reset: true)]
        let trimmed = await flow.catchUp()
        #expect(trimmed == ConversationsFlow.CatchUp(changes: 0, reset: true))
        #expect(flow.mustReload)
        #expect(flow.changed == ["c-1", "c-2"])
        await flow.load()
        #expect(!flow.mustReload)

        // Nothing new.
        world.server.changes = [Changes(items: [], durableSeq: 901, hasMore: false, reset: false)]
        #expect(await flow.catchUp() == ConversationsFlow.CatchUp(changes: 0, reset: false))
    }

    @Test("The next page is appended; an item on both pages appears once")
    func pages() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2")]
        world.server.conversationCursor = "page-2"
        let flow = makeFlow(world)
        await flow.load()
        #expect(flow.phase == .ready, "\(world.server.requests.map(\.path)) \(String(describing: flow.lastProblem))")
        #expect(flow.nextCursor == "page-2")

        world.server.conversations = [conversation(id: "c-2"), conversation(id: "c-3")]
        await flow.loadMore()
        #expect(flow.conversations.map(\.id) == ["c-1", "c-2", "c-3"])
        #expect(flow.nextCursor == nil)
        #expect(world.server.requests.last?.path == listPath + "&cursor=page-2")
    }

    @Test("With nothing to reach, what was last read shows; with nothing read, the reason")
    func offlineReading() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1")]
        await makeFlow(world).load()

        world.server.down = true
        let away = makeFlow(world)
        await away.load()
        #expect(away.phase == .ready)
        #expect(away.conversations.map(\.id) == ["c-1"])
        #expect(away.lastCatchUp == nil, "the ledger could not be read")

        let other = try makeWorld()
        defer { try? FileManager.default.removeItem(at: other.root) }
        other.server.down = true
        let fresh = makeFlow(other)
        await fresh.load()
        #expect(fresh.phase == .failed(.offline))
    }

    @Test("The device losing access empties the list")
    func accessRemoved() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1")]
        let flow = makeFlow(world)
        await flow.load()
        world.server.status = 401
        world.server.refusal = "access-removed"
        await flow.load()
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.conversations.isEmpty, "what was read is not the person's to see any more")
    }

    @Test("A conversation's flow is one per conversation, with the list's word on whether it may be written")
    func children() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2", canWrite: false)]
        let flow = makeFlow(world)
        await flow.load()
        #expect(flow.conversation("c-2") === flow.conversation("c-2"))
        #expect(flow.conversation("c-1") !== flow.conversation("c-2"))
        #expect(flow.conversation("c-2").canWrite == false)
        #expect(flow.conversation("c-1").canWrite)
        #expect(flow.conversation("c-unlisted").canWrite, "not the list's to say: as the server answers it")
    }

    // MARK: - The events stream

    @Test("The events stream is read from where the ledger was left, marks what changes as it comes, and keeps the position as it goes")
    func watching() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2")]
        let flow = makeFlow(world)
        await flow.load()
        await flow.watch()
        defer { flow.unwatch() }
        #expect(flow.watching)
        try await waitUntil { world.server.opened.count == 1 }
        let opened = try #require(world.server.requests.last)
        #expect(opened.path == "/api/v1/events")
        #expect(opened.headers["accept"] == "text/event-stream")
        #expect(opened.headers["last-event-id"] == "0", "from where the ledger was left")
        let stream = try #require(world.server.opened.last)

        await stream.push(ServerEvent(name: "ready", data: "{}", id: "12"))
        await stream.push(changeEvent(change(13, .message, id: "m-1", conversation: "c-2")))
        await stream.push(changeEvent(change(14, .work, id: "w-1")))
        try await waitUntil { flow.durableSeq == 14 }
        #expect(flow.durableSeq == 14, "the ledger's latest at `ready`, then each change")
        #expect(flow.changed == ["c-2"], "a change to work is not this list's")
        #expect(try offline(world).durableSeq() == 14, "kept as it goes: a cut loses nothing")

        // The stream ends: it is opened again from where it got to.
        await stream.end()
        try await waitUntil { world.server.opened.count == 2 }
        let again = try #require(world.server.requests.last { $0.path == "/api/v1/events" })
        #expect(again.headers["last-event-id"] == "14")
        #expect(flow.watching)

        // The ledger no longer reaches back: everything is to be read anew.
        let secondStream = try #require(world.server.opened.last)
        await secondStream.push(ServerEvent(name: "reset", data: "{\"durableSeq\":900}"))
        try await waitUntil { flow.mustReload }
        #expect(flow.mustReload)
        #expect(flow.changed == ["c-1", "c-2"])
        #expect(flow.durableSeq == 900)
        #expect(try offline(world).durableSeq() == 900)

        flow.unwatch()
        #expect(!flow.watching)
        await secondStream.waitUntilClosed()
        try await Task.sleep(for: .milliseconds(30))
        #expect(world.server.requests.filter { $0.path == "/api/v1/events" }.count == 2, "and opened no more")
    }

    @Test("An events stream refused for good is said once and left; access-removed clears the list; one that dropped is opened again")
    func watchRefusals() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1")]
        let gone = makeFlow(world)
        await gone.load()
        #expect(gone.conversations.map(\.id) == ["c-1"])

        let removed = envelope("access-removed")
        world.server.streamRefusals = [StreamRefusal(status: 401, body: removed)]
        await gone.watch()
        defer { gone.unwatch() }
        try await waitUntil { !gone.watching }
        #expect(gone.watchProblem == .accessRemoved)
        #expect(gone.phase == .failed(.accessRemoved))
        #expect(gone.conversations.isEmpty, "visible list is cleared on stream access-removed")
        #expect(world.server.opened.isEmpty)

        world.server.streamRefusals = [StreamRefusal(status: 503, body: "{\"code\":\"api-unavailable\",\"error\":\"refused for the test\",\"requestId\":\"r-1\"}")]
        let flow = makeFlow(world)
        await flow.watch()
        defer { flow.unwatch() }
        try await waitUntil { world.server.opened.count == 1 }
        #expect(flow.watching, "the server failed: asked again")
        #expect(flow.watchProblem == .refused(code: "api-unavailable", message: "refused for the test", status: 503))
    }

    // MARK: - What waited

    @Test("Messages kept waiting in any conversation go when the list loads, under their own keys; the list's own answers stay")
    func flushesQueued() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1")]
        try offline(world).enqueueOutboundAction(OutboundActionDraft(
            idempotencyKey: "k-1", clientMessageId: "msg_1", kind: "message",
            path: "/api/v1/conversations/c-1/messages",
            payloadJSON: "{\"clientMessageId\":\"msg_1\",\"text\":\"From before\"}", enqueuedAtEpochMillis: 1
        ))
        try offline(world).enqueueOutboundAction(OutboundActionDraft(
            idempotencyKey: "k-2", clientMessageId: "msg_2", kind: "message",
            path: "/api/v1/conversations/c-unlisted/messages",
            payloadJSON: "{\"clientMessageId\":\"msg_2\",\"text\":\"Elsewhere\"}", enqueuedAtEpochMillis: 2
        ))
        try offline(world).enqueueOutboundAction(OutboundActionDraft(
            idempotencyKey: "k-3", clientMessageId: "dec_1", kind: "question_answer|question:q-1",
            path: "/api/v1/inbox/question%3Aq-1/answer", payloadJSON: "{}", enqueuedAtEpochMillis: 3
        ))
        let flow = makeFlow(world)
        await flow.load()

        let sent = world.server.answers("POST")
        #expect(sent.map(\.path) == ["/api/v1/conversations/c-1/messages", "/api/v1/conversations/c-unlisted/messages"], "before the list is read")
        #expect(sent.map(\.idempotencyKey) == ["k-1", "k-2"])
        #expect(world.server.requests.last?.path == listPath)
        #expect(flow.conversation("c-1").echoes.map(\.text) == ["From before"], "shown in its conversation until the record has it")
        #expect(flow.conversation("c-1").echoes.first?.id == "m-1")
        #expect(try offline(world).pendingOutboundActions().map(\.idempotencyKey) == ["k-3"], "the list's answer waits for the list")
    }

    @Test("A message the server refuses for good is dropped from the queue and said in its conversation")
    func flushRefused() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1")]
        world.server.refusalForAnswers = (403, "api-not-yours")
        try offline(world).enqueueOutboundAction(OutboundActionDraft(
            idempotencyKey: "k-1", clientMessageId: "msg_1", kind: "message",
            path: "/api/v1/conversations/c-1/messages",
            payloadJSON: "{\"clientMessageId\":\"msg_1\",\"text\":\"From before\"}", enqueuedAtEpochMillis: 1
        ))
        let flow = makeFlow(world)
        await flow.load()
        #expect(try offline(world).pendingOutboundActions().isEmpty)
        #expect(flow.conversation("c-1").lastProblem == .refused(code: "api-not-yours", message: "refused for the test", status: 403))
        #expect(flow.conversation("c-1").echoes.isEmpty)

        world.server.refusalForAnswers = (503, "api-unavailable")
        try offline(world).enqueueOutboundAction(OutboundActionDraft(
            idempotencyKey: "k-2", clientMessageId: "msg_2", kind: "message",
            path: "/api/v1/conversations/c-1/messages",
            payloadJSON: "{\"clientMessageId\":\"msg_2\",\"text\":\"Later\"}", enqueuedAtEpochMillis: 2
        ))
        await flow.load()
        #expect(try offline(world).pendingOutboundActions().map(\.idempotencyKey) == ["k-2"], "the server may take it later")
    }

    @Test("Loading the list updates canWrite on already-opened child conversation flows")
    func syncsCanWriteToExistingChildren() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        let child = flow.conversation("c-readonly")
        #expect(child.canWrite, "defaults to true before the list loads")

        world.server.conversations = [conversation(id: "c-readonly", canWrite: false)]
        await flow.load()
        #expect(!child.canWrite)
        #expect(flow.conversation("c-readonly") === child)
    }

    @Test("A personal Mac relay stream refusal on /events stops watching instead of looping as offline")
    func personalRelayWatchRefusedStops() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.streamErrors = [PersonalRelaySession.SessionError.streamRefused(status: 403, code: "api-forbidden")]
        let flow = makeFlow(world)
        await flow.watch()
        defer { flow.unwatch() }
        try await waitUntil { !flow.watching }
        #expect(flow.watchProblem == .refused(code: "api-forbidden", message: "", status: 403))
        #expect(world.server.requests.filter { $0.path == "/api/v1/events" }.count == 1)
    }

    @Test("HTTP catchUp never rewinds durableSeq when /events has already advanced ahead")
    func catchUpDoesNotRewindCursor() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        flow.apply(change(15, .message, id: "m-15", conversation: "c-1"))
        #expect(flow.durableSeq == 15)

        // An older HTTP catch-up snapshot reporting durableSeq 12 must not rewind the cursor to 12.
        world.server.changes = [Changes(items: [], durableSeq: 12, hasMore: false, reset: false)]
        _ = await flow.catchUp()
        #expect(flow.durableSeq == 15)
        #expect(try offline(world).durableSeq() == 15)
    }

    @Test("Explicit ledger reset persists a lower server baseline across relaunch while advanceDurableSeq stays monotonic")
    func ledgerResetPersistsLowerBaselineAcrossRelaunch() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        flow.apply(change(50, .message, id: "m-50", conversation: "c-1"))
        #expect(try offline(world).durableSeq() == 50)

        world.server.changes = [Changes(items: [], durableSeq: 7, hasMore: false, reset: true)]
        let result = await flow.catchUp()
        #expect(result == ConversationsFlow.CatchUp(changes: 0, reset: true))
        #expect(flow.durableSeq == 7)
        #expect(try offline(world).durableSeq() == 7, "reset must persist the lower server baseline")

        // Relaunch restores the lower baseline 7 rather than pre-reset 50.
        let relaunched = makeFlow(world)
        world.server.changes = [Changes(items: [], durableSeq: 9, hasMore: false, reset: false)]
        _ = await relaunched.catchUp()
        let changePaths = world.server.reads("/api/v1/changes").map(\.path)
        #expect(changePaths.last == "/api/v1/changes?since=7&limit=500")
    }

    @Test("A transient 503 during token refresh on /events does not stop watching")
    func transient503RefreshFailureRetriesWatch() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.streamErrors = [DeviceSessionError.temporarilyUnavailable(status: 503, code: "api-internal", message: "down")]
        let flow = makeFlow(world)
        await flow.watch()
        defer { flow.unwatch() }

        try await waitUntil { world.server.opened.count == 1 }
        #expect(flow.watching)
        #expect(world.server.requests.filter { $0.path == "/api/v1/events" }.count == 2)
    }
}
