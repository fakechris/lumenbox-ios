import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// Whether a task has returned, read by the test while that task stands.
private final class Returned: @unchecked Sendable {
    private let lock = NSLock()
    private var up = false

    var isUp: Bool { lock.withLock { up } }

    func raise() { lock.withLock { up = true } }
}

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
            connectionId: "org-acme", store: world.store, transportProvider: { server as any StreamingTransport },
            reconnectDelay: { _ in 0 }, refreshDelay: { 0.02 }
        )
    }

    private func offline(_ world: World) throws -> ConnectionOfflineStore {
        try world.store.offlineStore(forConnectionId: "org-acme")
    }

    private func ledger(_ world: World) -> [String] {
        world.server.reads("/api/v1/changes?").map(\.path)
    }

    private var listPath: String { "/api/v1/conversations?limit=50" }

    /// How many times the list's first page was asked for.
    private func firstPageReads(_ world: World) -> Int {
        world.server.requests.filter { $0.path == listPath }.count
    }

    private func gone(_ seq: Int64, _ id: String) -> ChangeRecord {
        ChangeRecord(seq: seq, at: "2026-12-01T11:00:00Z", type: .known(.conversation), id: id, op: .known(.delete))
    }

    @Test("Sidechat retries send only the cutoff and new question, never the source history")
    func sidechat() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "main"), conversation(id: "locked", canWrite: false)]
        let list = makeFlow(world)
        await list.load()
        #expect(await !list.supportsSidechat())
        let request = StartSidechat(sidePoint: String(repeating: "a", count: 32), text: "How long?")
        await #expect(throws: InstallationProblem.notWritable) {
            try await list.startSidechat(from: "locked", request: request)
        }
        world.server.refusalForAnswers = (404, "not-found")
        await #expect(throws: InstallationProblem.self) {
            try await list.startSidechat(from: "main", request: request)
        }
        world.server.refusalForAnswers = nil
        world.server.sidechatDestination = "main"
        await #expect(throws: InstallationProblem.unexpected) {
            try await list.startSidechat(from: "main", request: request)
        }
        world.server.sidechatDestination = "side"
        let id = try await list.startSidechat(from: "main", request: request)
        #expect(id == "side")
        #expect(list.conversation("main").echoes.isEmpty)
        #expect(list.conversation(id).echoes.first?.text == request.text)
        let writes = world.server.answers()
        #expect(writes.count == 3)
        for write in writes {
            #expect(write.path == "/api/v1/conversations/main/sidechats")
            #expect(write.idempotencyKey == request.clientMessageId)
            let body = try JSONDecoder().decode([String: String].self, from: #require(write.body))
            #expect(body == ["sidePoint": request.sidePoint, "text": request.text, "clientMessageId": request.clientMessageId])
        }
    }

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
        #expect(flow.firstPageReads == 1, "that there is a page behind is known: the first page was read from the server")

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
        #expect(away.firstPageReads == 0, "nothing read from the server in this run of the app: whether there is a page behind what it shows is not known")

        let other = try makeWorld()
        defer { try? FileManager.default.removeItem(at: other.root) }
        other.server.down = true
        let fresh = makeFlow(other)
        await fresh.load()
        #expect(fresh.phase == .failed(.offline))
    }

    @Test func composerTransportRevocationEndsAccess() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = ConversationsFlow(
            connectionId: "org-acme", store: world.store,
            transportProvider: { throw InstallationProblem.accessRemoved }
        )
        await #expect(throws: InstallationProblem.accessRemoved) {
            _ = try await flow.skills(for: "studio")
        }
        #expect(flow.phase == .failed(.accessRemoved))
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

    // MARK: - The list kept current (INV-2665)

    @Test("A conversation added or changed elsewhere shows as the events stream tells of it, once for a run of changes; a message change alone does not read the list again")
    func refreshesFromTheEventsStream() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2")]
        let flow = makeFlow(world)
        await flow.load()
        await flow.watch()
        defer { flow.unwatch() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.last)
        #expect(firstPageReads(world) == 1)

        // A message kept is its conversation's news, not a new conversation: the list stays as read.
        await stream.push(changeEvent(change(11, .message, id: "m-1", conversation: "c-2")))
        try await waitUntil { flow.durableSeq == 11 }
        try await Task.sleep(for: .milliseconds(80))
        #expect(firstPageReads(world) == 1)

        // One added and one retitled elsewhere, and a message kept, in one run: the first page once.
        world.server.conversations = [conversation(id: "c-3", title: "Made on the web"), conversation(id: "c-1", title: "Retitled"), conversation(id: "c-2")]
        await stream.push(changeEvent(change(12, .conversation, id: "c-3")))
        await stream.push(changeEvent(change(13, .conversation, id: "c-1")))
        await stream.push(changeEvent(change(14, .message, id: "m-2", conversation: "c-3")))
        try await waitUntil { flow.conversations.count == 3 }
        try await Task.sleep(for: .milliseconds(80))
        #expect(firstPageReads(world) == 2, "the first page, once for the run")
        #expect(world.server.reads(listPath + "&cursor=").isEmpty, "and nothing behind it")
        #expect(flow.conversations.map(\.id) == ["c-3", "c-1", "c-2"], "once each, where the server has them")
        #expect(flow.conversations.map(\.title) == ["Made on the web", "Retitled", "Release notes"])
        #expect(flow.changed == ["c-1", "c-2", "c-3"])
        #expect(flow.durableSeq == 14)
        // The events stream is the one that was opened, and the cursor is the whole read's.
        #expect(flow.watching)
        #expect(world.server.requests.filter { $0.path == "/api/v1/events" }.count == 1)
        #expect(flow.nextCursor == nil)
    }

    @Test("A conversation added while the phone was away shows once the ledger is caught up, without the list being read whole")
    func refreshesFromCatchUp() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1")]
        let flow = makeFlow(world)
        await flow.load()
        #expect(firstPageReads(world) == 1)

        // Only a conversation changed while the phone was away: no inbox change, no reset.
        world.server.conversations = [conversation(id: "c-2", title: "Made on the web"), conversation(id: "c-1")]
        world.server.changes = [Changes(items: [change(21, .conversation, id: "c-2")], durableSeq: 21, hasMore: false, reset: false)]
        let found = await flow.catchUp()
        #expect(found == ConversationsFlow.CatchUp(changes: 1, reset: false))
        try await waitUntil { flow.conversations.count == 2 }
        try await Task.sleep(for: .milliseconds(80))
        #expect(firstPageReads(world) == 2, "the first page again, once")
        #expect(world.server.requests.filter { $0.path.hasPrefix("/api/v1/changes?") }.count == 2, "and the ledger that said so")
        #expect(flow.conversations.map(\.id) == ["c-2", "c-1"])
        #expect(flow.changed == ["c-2"])
        #expect(flow.mustReload == false)
    }

    @Test("Reading the first page again keeps the pages read behind it: one that fell back a page is not lost, and one that moved up is shown once")
    func refreshKeepsPagesBehind() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2")]
        world.server.conversationCursor = "page-2"
        let flow = makeFlow(world)
        await flow.load()
        world.server.conversations = [conversation(id: "c-3")]
        await flow.loadMore()
        #expect(flow.conversations.map(\.id) == ["c-1", "c-2", "c-3"])

        // A new conversation on top pushes `c-2` off the server's first page, and `c-3` moves up into it.
        world.server.conversations = [conversation(id: "c-0"), conversation(id: "c-3")]
        world.server.changes = [Changes(items: [change(41, .conversation, id: "c-0"), change(42, .conversation, id: "c-3")], durableSeq: 42, hasMore: false, reset: false)]
        await flow.catchUp()
        try await waitUntil { flow.conversations.first?.id == "c-0" }
        try await Task.sleep(for: .milliseconds(80))
        #expect(flow.conversations.map(\.id) == ["c-0", "c-3", "c-1", "c-2"])
        #expect(flow.nextCursor == nil, "the pages behind are as they were read")
    }

    @Test("A first page asked for before a whole read of the list says nothing when it comes back; read while the next page loads, it loses no page")
    func refreshYieldsToWholeRead() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2")]
        world.server.conversationCursor = "page-2"
        let flow = makeFlow(world)
        await flow.load()

        // A change arrives and the first page is asked for — and held on the way back.
        let held = ChatGate()
        world.server.holdNextListRead = held
        world.server.changes = [Changes(items: [change(31, .conversation, id: "c-9")], durableSeq: 31, hasMore: false, reset: false)]
        await flow.catchUp()
        await held.waitUntilArrived()

        // Meanwhile the next page loads.
        world.server.conversations = [conversation(id: "c-3")]
        await flow.loadMore()
        #expect(flow.conversations.map(\.id) == ["c-1", "c-2", "c-3"])

        // The held page comes back: it stands in front of the page read behind it, and nothing is lost.
        await held.release()
        try await Task.sleep(for: .milliseconds(80))
        #expect(flow.conversations.map(\.id) == ["c-1", "c-2", "c-3"])

        // Again, and a whole read of the list begins meanwhile and finishes first.
        let heldAgain = ChatGate()
        world.server.holdNextListRead = heldAgain
        world.server.changes = [Changes(items: [change(32, .conversation, id: "c-9")], durableSeq: 32, hasMore: false, reset: false)]
        await flow.catchUp()
        await heldAgain.waitUntilArrived()
        world.server.conversations = [conversation(id: "c-0"), conversation(id: "c-1"), conversation(id: "c-2")]
        let before = firstPageReads(world)
        await flow.load()
        #expect(flow.conversations.map(\.id) == ["c-0", "c-1", "c-2"])
        #expect(firstPageReads(world) == before + 1, "the whole read does not wait for the held page, or ask twice")

        // The held page comes back after it: it says nothing.
        await heldAgain.release()
        try await Task.sleep(for: .milliseconds(80))
        #expect(flow.conversations.map(\.id) == ["c-0", "c-1", "c-2"], "an older page does not overwrite the whole read")
        #expect(firstPageReads(world) == before + 1)
    }

    @Test("A first page asked for before a conversation left does not bring it back; listed again, with the ledger saying so, it is back")
    func pageAskedBeforeALeavingDoesNotBringItBack() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2")]
        let flow = makeFlow(world)
        await flow.load()
        await flow.watch()
        defer { flow.unwatch() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.last)

        // A change: the first page is asked for, and held on the way back with both conversations on it.
        let held = ChatGate()
        world.server.holdNextListRead = held
        world.server.changes = [Changes(items: [change(31, .conversation, id: "c-1")], durableSeq: 31, hasMore: false, reset: false)]
        await flow.catchUp()
        await held.waitUntilArrived()

        // `c-2` is gone meanwhile; then the held page comes back.
        await stream.push(changeEvent(gone(32, "c-2")))
        try await waitUntil { flow.conversations.map(\.id) == ["c-1"] }
        await held.release()
        try await Task.sleep(for: .milliseconds(80))
        #expect(flow.conversations.map(\.id) == ["c-1"], "a page asked for before it left does not bring it back")
        #expect(flow.cachedConversations().map(\.id) == ["c-1"])

        // The server lists it again, and the ledger says so: it is back.
        world.server.conversations = [conversation(id: "c-2"), conversation(id: "c-1")]
        await stream.push(changeEvent(change(33, .conversation, id: "c-2")))
        try await waitUntil { flow.conversations.first?.id == "c-2" }
        #expect(flow.conversations.map(\.id) == ["c-2", "c-1"])
    }

    @Test("A first page that says nothing because a whole read began meanwhile is let go, and what changed during that read is still read after it")
    func refreshLetGoByAWholeReadAsksAgain() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2")]
        let flow = makeFlow(world)
        await flow.load()
        await flow.watch()
        defer { flow.unwatch() }

        // A refresh's page is held…
        let heldRefresh = ChatGate()
        world.server.holdNextListRead = heldRefresh
        world.server.changes = [Changes(items: [change(31, .conversation, id: "c-1")], durableSeq: 31, hasMore: false, reset: false)]
        await flow.catchUp()
        await heldRefresh.waitUntilArrived()

        // …and a whole read of the list begins meanwhile, its own page held too.
        let heldLoad = ChatGate()
        world.server.holdNextListRead = heldLoad
        let loading = Task { await flow.load() }
        await heldLoad.waitUntilArrived()

        // A conversation is added while that page is on its way.
        world.server.conversations = [conversation(id: "c-0"), conversation(id: "c-1"), conversation(id: "c-2")]
        world.server.changes = [Changes(items: [change(32, .conversation, id: "c-0")], durableSeq: 32, hasMore: false, reset: false)]
        await flow.catchUp()
        await heldLoad.release()
        await loading.value
        #expect(flow.conversations.map(\.id) == ["c-1", "c-2"], "the whole read's page was asked for before `c-0` was added")

        // The refresh's page comes back, says nothing — and the list is read once more, for `c-0`.
        await heldRefresh.release()
        try await waitUntil { flow.conversations.first?.id == "c-0" }
        try await Task.sleep(for: .milliseconds(80))
        #expect(flow.conversations.map(\.id) == ["c-0", "c-1", "c-2"])
        #expect(firstPageReads(world) == 4, "the first read, the held refresh, the whole read, and once more")
    }

    @Test("A whole read of the list that another superseded returns once that one has ended, to the list as it left it: not before, with the list still being read")
    func supersededLoadWaitsForTheOneThatStands() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1")]
        let flow = makeFlow(world)

        // The first read's page is on its way — and held…
        let heldFirst = ChatGate()
        world.server.holdNextListRead = heldFirst
        let firstReturned = Returned()
        let first = Task { await flow.load(); firstReturned.raise() }
        await heldFirst.waitUntilArrived()

        // …and a second whole read begins meanwhile, its page held too.
        let heldSecond = ChatGate()
        world.server.holdNextListRead = heldSecond
        let second = Task { await flow.load() }
        await heldSecond.waitUntilArrived()

        // The first page comes back. It says nothing, and the first read does not return yet: the
        // list is still being read by the second.
        await heldFirst.release()
        try await Task.sleep(for: .milliseconds(80))
        #expect(!firstReturned.isUp, "the first read waits for the second")
        #expect(flow.conversations.isEmpty, "the second read's page has not come: nothing was read")
        #expect(flow.firstPageReads == 0)

        // The second page comes back: the list is read once, and both return to it.
        await heldSecond.release()
        await second.value
        await first.value
        #expect(firstReturned.isUp)
        #expect(flow.firstPageReads == 1, "the first read's page said nothing; the second's is the list")
        #expect(flow.conversations.map(\.id) == ["c-1"])

        // A read superseded by one that ended before its own page came back has nothing to wait for.
        let heldThird = ChatGate()
        world.server.holdNextListRead = heldThird
        let thirdReturned = Returned()
        let third = Task { await flow.load(); thirdReturned.raise() }
        await heldThird.waitUntilArrived()
        await flow.load()
        #expect(!thirdReturned.isUp, "the third read's page is still on its way")
        await heldThird.release()
        await third.value
        #expect(thirdReturned.isUp)
        #expect(flow.firstPageReads == 2, "the second read's page and the fourth's: the others said nothing")
        #expect(firstPageReads(world) == 4, "each read asked for its page once")
    }

    @Test("A page behind the first, asked for before a whole read of the list began, returns once that read has ended")
    func supersededPageWaitsForTheWholeRead() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2")]
        world.server.conversationCursor = "page-2"
        let flow = makeFlow(world)
        await flow.load()

        // The page behind is asked for — and held, with another conversation on it…
        world.server.conversations = [conversation(id: "c-3")]
        let heldPage = ChatGate()
        world.server.holdNextListRead = heldPage
        let pageReturned = Returned()
        let paging = Task { await flow.loadMore(); pageReturned.raise() }
        await heldPage.waitUntilArrived()

        // …and a whole read begins meanwhile, its page held too.
        let heldWhole = ChatGate()
        world.server.holdNextListRead = heldWhole
        let whole = Task { await flow.load() }
        await heldWhole.waitUntilArrived()

        // The page comes back. It says nothing, and does not return while the whole read is under way.
        await heldPage.release()
        try await Task.sleep(for: .milliseconds(80))
        #expect(!pageReturned.isUp, "the page waits for the whole read")
        #expect(flow.conversations.map(\.id) == ["c-1", "c-2"], "neither the page nor the whole read has shown")

        // The whole read ends: the page returns too, to the list as that read left it, without its own rows.
        await heldWhole.release()
        await whole.value
        await paging.value
        #expect(pageReturned.isUp)
        #expect(flow.conversations.map(\.id) == ["c-3"], "the whole read's list, without what the page asked for before it held")
        #expect(flow.nextCursor == "page-2")
    }

    @Test("A page behind the first, asked for before the first was read again, keeps its rows and does not say again whether a conversation may be written")
    func staleNextPageDoesNotRewritePermissions() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2")]
        world.server.conversationCursor = "page-2"
        let flow = makeFlow(world)
        await flow.load()
        #expect(flow.conversation("c-2").canWrite)

        // The page behind is asked for — and held.
        world.server.conversations = [conversation(id: "c-2"), conversation(id: "c-3")]
        let held = ChatGate()
        world.server.holdNextListRead = held
        let loading = Task { await flow.loadMore() }
        await held.waitUntilArrived()

        // Meanwhile the first page is read again: `c-2` may no longer be written.
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2", canWrite: false)]
        world.server.changes = [Changes(items: [change(41, .conversation, id: "c-2")], durableSeq: 41, hasMore: false, reset: false)]
        await flow.catchUp()
        try await waitUntil { flow.conversations.last?.canWrite == false }
        #expect(flow.conversation("c-2").canWrite == false)

        // The held page comes back: its new row is kept, and its old word on `c-2` is not taken.
        await held.release()
        await loading.value
        #expect(flow.conversations.map(\.id) == ["c-1", "c-2", "c-3"], "the page behind is kept")
        #expect(flow.conversation("c-2").canWrite == false, "not said again by a page asked for earlier")
        #expect(flow.conversation("c-3").canWrite)
    }

    @Test("A conversation the ledger says is gone leaves the list and the cache, without the list being read again")
    func removedConversationLeaves() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2")]
        let flow = makeFlow(world)
        await flow.load()
        await flow.watch()
        defer { flow.unwatch() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.last)
        await stream.push(changeEvent(change(11, .message, id: "m-1", conversation: "c-2")))
        try await waitUntil { flow.changed == ["c-2"] }

        await stream.push(changeEvent(gone(12, "c-2")))
        try await waitUntil { flow.conversations.map(\.id) == ["c-1"] }
        try await Task.sleep(for: .milliseconds(80))
        #expect(flow.conversations.map(\.id) == ["c-1"])
        #expect(flow.changed.isEmpty, "what is gone has nothing new")
        #expect(flow.cachedConversations().map(\.id) == ["c-1"], "written down as it stands")
        #expect(firstPageReads(world) == 1)
    }

    // MARK: - What waits, kept current (INV-2664)

    /// The installation's inbox, over the same scripted server as its conversations.
    private func makeInbox(_ server: ChatServer, store: InstallationStore, connectionId: String = "org-acme") -> InboxFlow {
        InboxFlow(
            connectionId: connectionId, store: store,
            transportProvider: { server as any APITransport }, deviceId: { "dev-1" }, signer: nil
        )
    }

    private func inboxReads(_ server: ChatServer) -> Int {
        server.requests.filter { $0.method == "GET" && $0.path.hasPrefix("/api/v1/inbox") }.count
    }

    @Test("An item that arrived elsewhere or was answered elsewhere shows in the inbox as the events stream tells of it, once for a run of changes; other changes do not read it")
    func inboxFollowsTheEventsStream() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1")]
        world.server.inbox = [inboxItem("ap-1")]
        let flow = makeFlow(world)
        let inbox = makeInbox(world.server, store: world.store)
        flow.keepInboxCurrent(inbox, refreshDelay: 0.02)
        await inbox.load()
        await flow.load()
        await flow.watch()
        defer { flow.unwatch() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.last)
        #expect(inbox.items.map(\.id) == ["approval:ap-1"])
        #expect(inboxReads(world.server) == 1)

        // Work and a message kept are not the inbox's: it stays as read.
        await stream.push(changeEvent(change(11, .work, id: "w-1")))
        await stream.push(changeEvent(change(12, .message, id: "m-1", conversation: "c-1")))
        try await waitUntil { flow.durableSeq == 12 }
        try await Task.sleep(for: .milliseconds(80))
        #expect(inboxReads(world.server) == 1)

        // One arrived elsewhere and one was answered elsewhere, in one run: read once, as the server has it.
        world.server.inbox = [inboxItem("ap-2", title: "Deploy to production")]
        await stream.push(changeEvent(change(13, .inbox, id: "approval:ap-2")))
        await stream.push(changeEvent(change(14, .inbox, id: "approval:ap-1")))
        try await waitUntil { inbox.items.map(\.id) == ["approval:ap-2"] }
        try await Task.sleep(for: .milliseconds(80))
        #expect(inboxReads(world.server) == 2, "once for the run")
        #expect(try world.store.connection(byId: "org-acme")?.needsYouCount == 1, "the number the list of installations shows")
        // The events stream is the one that was opened: nothing was restarted to read the inbox.
        #expect(flow.watching)
        #expect(world.server.requests.filter { $0.path == "/api/v1/events" }.count == 1)
    }

    @Test("Caught up from the ledger after a drop, the inbox is read again too; a ledger reset reads it, as everything is to be read anew")
    func inboxFollowsCatchUpAndReset() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1")]
        world.server.inbox = [inboxItem("ap-1")]
        let flow = makeFlow(world)
        let inbox = makeInbox(world.server, store: world.store)
        flow.keepInboxCurrent(inbox, refreshDelay: 0.02)
        await inbox.load()
        await flow.load()
        await flow.watch()
        defer { flow.unwatch() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.last)

        // The stream dropped and the ledger was caught up from instead: an item arrived meanwhile,
        // and no inbox change on the stream.
        world.server.inbox = [inboxItem("ap-2"), inboxItem("ap-1")]
        world.server.changes = [Changes(items: [change(21, .inbox, id: "approval:ap-2"), change(22, .conversation, id: "c-1")], durableSeq: 22, hasMore: false, reset: false)]
        await flow.catchUp()
        try await waitUntil { inbox.items.count == 2 }
        try await Task.sleep(for: .milliseconds(80))
        #expect(inboxReads(world.server) == 2)
        #expect(inbox.items.map(\.id) == ["approval:ap-2", "approval:ap-1"])

        // The ledger no longer reaches back: everything is to be read anew, the inbox with it.
        world.server.inbox = [inboxItem("ap-3")]
        await stream.push(ServerEvent(name: "reset", data: "{\"durableSeq\":900}"))
        try await waitUntil { inbox.items.map(\.id) == ["approval:ap-3"] }
        #expect(inboxReads(world.server) == 3)
    }

    @Test("An inbox page asked for before another reading of the inbox says nothing when it comes back")
    func inboxRefreshYieldsToANewerReading() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation(id: "c-1")]
        world.server.inbox = [inboxItem("ap-1")]
        let flow = makeFlow(world)
        let inbox = makeInbox(world.server, store: world.store)
        flow.keepInboxCurrent(inbox, refreshDelay: 0.02)
        await inbox.load()
        await flow.load()
        await flow.watch()
        defer { flow.unwatch() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.last)

        // A change arrives, the inbox is asked for — and the page is held on the way back.
        let held = ChatGate()
        world.server.holdNextInboxRead = held
        world.server.inbox = [inboxItem("ap-2"), inboxItem("ap-1")]
        await stream.push(changeEvent(change(13, .inbox, id: "approval:ap-2")))
        await held.waitUntilArrived()

        // Meanwhile the list is read again from its own screen, and the item is gone by then.
        world.server.inbox = [inboxItem("ap-1")]
        await inbox.load()
        #expect(inbox.items.map(\.id) == ["approval:ap-1"])

        // The held page comes back after it: it says nothing.
        await held.release()
        try await Task.sleep(for: .milliseconds(80))
        #expect(inbox.items.map(\.id) == ["approval:ap-1"], "the older page does not overwrite the newer reading")
        #expect(try world.store.connection(byId: "org-acme")?.needsYouCount == 1)
    }

    @Test("A change of one installation reads that installation's inbox and its count, not another's")
    func inboxOfAnotherInstallationIsNotRead() async throws {
        let acme = try makeWorld()
        defer { try? FileManager.default.removeItem(at: acme.root) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        try store.addConnection(InstallationConnection(
            id: "org-globex", connId: "conn-globex", kind: .organisation,
            displayName: "Globex", serverOriginOrRelayURL: "https://box.globex.example"
        ))
        let globex = World(server: ChatServer(), store: store, root: root)
        acme.server.conversations = [conversation(id: "c-1")]
        globex.server.conversations = [conversation(id: "c-9")]
        acme.server.inbox = [inboxItem("ap-1")]
        globex.server.inbox = [inboxItem("gx-1")]

        let globexFlow = ConversationsFlow(
            connectionId: "org-globex", store: store, transportProvider: { globex.server as any StreamingTransport },
            reconnectDelay: { _ in 0 }
        )
        let acmeInbox = makeInbox(acme.server, store: acme.store)
        let globexInbox = makeInbox(globex.server, store: store, connectionId: "org-globex")
        let flow = makeFlow(acme)
        flow.keepInboxCurrent(acmeInbox, refreshDelay: 0.02)
        globexFlow.keepInboxCurrent(globexInbox, refreshDelay: 0.02)
        await acmeInbox.load()
        await globexInbox.load()
        await flow.load()
        await globexFlow.load()
        await flow.watch()
        await globexFlow.watch()
        defer { flow.unwatch(); globexFlow.unwatch() }
        try await waitUntil { acme.server.opened.count == 1 && globex.server.opened.count == 1 }

        acme.server.inbox = [inboxItem("ap-2"), inboxItem("ap-1")]
        await acme.server.opened[0].push(changeEvent(change(13, .inbox, id: "approval:ap-2")))
        try await waitUntil { acmeInbox.items.count == 2 }
        try await Task.sleep(for: .milliseconds(80))
        #expect(inboxReads(acme.server) == 2)
        #expect(inboxReads(globex.server) == 1, "the other installation's inbox is not read")
        #expect(globexInbox.items.map(\.id) == ["approval:gx-1"])
        #expect(try acme.store.connection(byId: "org-acme")?.needsYouCount == 2)
        #expect(try store.connection(byId: "org-globex")?.needsYouCount == 1, "and its number is its own")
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
