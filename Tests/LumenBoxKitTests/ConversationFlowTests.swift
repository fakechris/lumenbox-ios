import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// One conversation on the phone (`INV-2247`), over a scripted `/api/v1` with hand-fed streams: the
/// record read and cached, the agent's words as they come and what becomes of them, the person's
/// words sent once however the way behaves, and the stream's own life.
@Suite("A conversation", .timeLimit(.minutes(2)))
@MainActor
struct ConversationFlowTests {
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

    private func makeFlow(_ world: World, conversation: String = "c-1", canWrite: Bool = true) -> ConversationFlow {
        let server = world.server
        return ConversationFlow(
            connectionId: "org-acme",
            conversationId: conversation,
            canWrite: canWrite,
            store: world.store,
            transportProvider: { server as any StreamingTransport },
            reconnectDelay: { _ in 0 },
            now: { Date(timeIntervalSince1970: 1_795_856_400) }
        )
    }

    private func offline(_ world: World) throws -> ConnectionOfflineStore {
        try world.store.offlineStore(forConnectionId: "org-acme")
    }

    private func decode<T: Decodable>(_ type: T.Type, _ request: TransportRequest) throws -> T {
        try JSONDecoder().decode(type, from: try #require(request.body))
    }

    private var conversationPath: String { "/api/v1/conversations/c-1" }
    private var messagesPath: String { "/api/v1/conversations/c-1/messages" }
    private var streamPath: String { "/api/v1/conversations/c-1/stream" }
    private var stopPath: String { "/api/v1/conversations/c-1/stop" }
    private var cardActionsPath: String { "/api/v1/conversations/c-1/card-actions" }

    // MARK: - The record

    @Test("The record is read newest page first and written down; the page before it on demand")
    func reading() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-3", "Third"), message("m-4", "Fourth")]
        world.server.messageCursor = "page-2"
        world.server.older["c-1"] = [message("m-1", "First"), message("m-2", "Second")]
        let flow = makeFlow(world)

        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.messages.map(\.id) == ["m-3", "m-4"])
        #expect(flow.hasOlder)
        #expect(flow.cachedMessages().map(\.id) == ["m-3", "m-4"])
        #expect(world.server.reads(messagesPath + "?").map(\.path) == [messagesPath + "?limit=50"])

        await flow.loadOlder()
        #expect(flow.messages.map(\.id) == ["m-1", "m-2", "m-3", "m-4"])
        #expect(!flow.hasOlder, "the last page")
        #expect(world.server.reads(messagesPath + "?").last?.path == messagesPath + "?limit=50&cursor=page-2")
    }

    @Test("With nothing to reach, what was last read shows; with nothing read, the reason")
    func offlineReading() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Hello")]
        await makeFlow(world).load()

        world.server.down = true
        let away = makeFlow(world)
        await away.load()
        #expect(away.phase == .ready)
        #expect(away.messages.map(\.id) == ["m-1"], "from the cache")
        #expect(away.lastProblem == .offline)

        let other = makeFlow(world, conversation: "c-2")
        await other.load()
        #expect(other.phase == .failed(.offline))
    }

    @Test("The device losing access empties the record")
    func accessRemoved() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Hello")]
        let flow = makeFlow(world)
        await flow.load()
        world.server.down = true
        await flow.send("Still here?")
        #expect(flow.pending.count == 1)

        world.server.down = false
        world.server.status = 401
        world.server.refusal = "access-removed"
        await flow.load()
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.messages.isEmpty, "what was read is not the person's to see any more")
        #expect(flow.pending.isEmpty)
    }

    // MARK: - The stream

    @Test("Composing samples long text, never steps, terminal text or the next turn")
    func composing() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.first)
        flow.setComposing(true)
        let start = String(repeating: "中文", count: 200)
        await stream.push(textEvent(start))
        try await waitUntil { flow.displayedLive.text == start }
        await stream.push(textEvent("甲"))
        await stream.push(textEvent("乙"))
        try await waitUntil { flow.live.text == start + "甲乙" }
        #expect(flow.displayedLive.text == start)
        try await waitUntil { flow.displayedLive == flow.live }

        await stream.push(textEvent("丙"))
        try await waitUntil { flow.live.text.hasSuffix("丙") }
        flow.setComposing(false)
        #expect(flow.displayedLive == flow.live)
        flow.setComposing(true)
        await stream.push(textEvent("丁"))
        await stream.push(stepEvent("Reading", .started))
        try await waitUntil { flow.live.steps.count == 1 }
        #expect(flow.displayedLive == flow.live)
        await stream.push(textEvent("完成"))
        await stream.push(turnEvent(.stopped))
        try await waitUntil { !flow.live.running && !flow.messages.isEmpty }
        #expect(flow.messages.last?.text == start + "甲乙丙丁完成")
        #expect(flow.displayedLive == ConversationFlow.Live())
        await stream.push(textEvent("新一轮"))
        try await waitUntil { flow.displayedLive.text == "新一轮" }
        await stream.push(turnEvent(.failed))
        try await waitUntil { !flow.live.running }
        #expect(flow.displayedLive == ConversationFlow.Live())
    }

    @Test("A saved prefix never duplicates a reply that is still growing")
    func earlyRecord() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.first)
        await stream.push(turnEvent(.started))
        await stream.push(textEvent("First"))
        try await waitUntil { flow.live.text == "First" }
        let row = flow.liveRowID
        world.server.messages["c-1"] = [message("answer", "First")]
        await stream.push(messageEvent("answer"))
        await stream.push(textEvent(" and last"))
        try await waitUntil { flow.displayedLive.text == "First and last" }
        #expect(flow.displayedMessages.isEmpty)
        #expect(flow.messages.first?.text == "First")
        await stream.push(turnEvent(.ended))
        try await waitUntil { !flow.live.running && world.server.reads(messagesPath + "?").count >= 3 }
        #expect(flow.displayedMessages.map(\.id) == [row])
        await stream.push(turnEvent(.started))
        await stream.push(textEvent("Second"))
        try await waitUntil { flow.live.text == "Second" }
        let secondRow = flow.liveRowID
        try await flow.refreshNewest()
        #expect(flow.displayedMessages.map(\.text) == ["First and last"])
        #expect(flow.messages.map(\.text) == ["First"])
        world.server.messages["c-1"] = [message("answer", "First"), message("other", "Second")]
        try await flow.refreshNewest()
        #expect(flow.displayedMessages.map(\.id) == [row])
        await stream.push(turnEvent(.ended))
        try await waitUntil { flow.savedRowIDs["other"] == secondRow }
        #expect(flow.displayedMessages.map(\.text) == ["First and last", "Second"])
        world.server.messages["c-1"] = [message("answer", "First and last"), message("other", "Second")]
        await stream.push(messageEvent("answer"))
        try await waitUntil { flow.displayedMessages.first?.id == "answer" }
        #expect(flow.displayedMessages.map(\.id) == ["answer", "other"])
        #expect(flow.savedRowIDs["answer"] == row)
        #expect(flow.liveRowID != row)
    }

    @Test("A file-bearing aside replaces a matching stand-in; commentary does not")
    func fileBearingAside() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.first)
        let row = flow.liveRowID
        await stream.push(turnEvent(.started))
        await stream.push(textEvent("See notes"))
        await stream.push(turnEvent(.ended))
        try await waitUntil { flow.messages.last?.id == row }
        let note = Message(id: "note", conversationId: "c-1", kind: .known(.agent), text: "Thinking", aside: true)
        world.server.messages["c-1"] = [note]
        try await flow.refreshNewest()
        #expect(flow.messages.last?.id == row)
        let answer = Message(id: "file", conversationId: "c-1", kind: .known(.agent),
                             text: "See notes", aside: true, files: ["notes.md"])
        world.server.messages["c-1"] = [note, answer]
        try await flow.refreshNewest()
        #expect(flow.messages.map(\.id) == ["note", "file"])
        #expect(flow.savedRowIDs["file"] == row)
    }

    @Test("The agent's words show as they come, and stand in for the message that keeps them until the server says it is kept")
    func streaming() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Hello")]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        #expect(flow.streaming)
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.first)
        let opened = try #require(world.server.requests.last)
        #expect(opened.path == streamPath)
        #expect(opened.method == "GET")
        #expect(opened.headers["accept"] == "text/event-stream")

        await stream.push(turnEvent(.started))
        await stream.push(textEvent("Hel"))
        await stream.push(textEvent("lo"))
        await stream.push(stepEvent("Reading the notes", .started))
        await stream.push(stepEvent("Reading the notes", .ended, ok: true))
        await stream.push(event(.step, "step", "{\"phrase\":\"Unknown one\",\"state\":\"later\"}"))
        try await waitUntil { flow.live.text == "Hello" && flow.live.steps.count == 1 && flow.live.steps[0].ended }
        #expect(flow.live.text == "Hello")
        #expect(flow.live.running)
        #expect(flow.live.steps.map(\.phrase) == ["Reading the notes"])
        #expect(flow.live.steps.map(\.ended) == [true])
        #expect(flow.live.steps.map(\.ok) == [true], "a step state this app was not built with changes nothing")
        #expect(flow.messages.map(\.id) == ["m-1"], "nothing kept yet")

        // The turn ends: the words stand in, not written down, until the server says the message is kept.
        await stream.push(turnEvent(.ended))
        // The record is read at the turn's end, and the list after it (`INV-2667`): the list's reading
        // — the second, after the turn's start — says the record's has landed before the record changes.
        try await waitUntil {
            flow.messages.count == 2 && !flow.live.running
                && world.server.reads(messagesPath + "?").count == 2 && world.server.reads(listPath).count == 2
        }
        let standIn = try #require(flow.messages.last)
        #expect(standIn.id.hasPrefix(ConversationFlow.standInPrefix))
        #expect(standIn.text == "Hello")
        #expect(standIn.kind == .known(.agent))
        #expect(standIn.steps == ["Reading the notes"])
        #expect(standIn.at == "2026-11-28T09:00:00Z", "as of this flow's clock")
        #expect(flow.cachedMessages().map(\.id) == ["m-1"], "a stand-in is not the record")
        #expect(flow.live == ConversationFlow.Live())

        world.server.messages["c-1"] = [message("m-1", "Hello"), message("m-2", "Hello")]
        await stream.push(messageEvent("m-2"))
        try await waitUntil { flow.messages.map(\.id) == ["m-1", "m-2"] }
        #expect(flow.messages.map(\.id) == ["m-1", "m-2"], "the record in the stand-in's place")
        #expect(world.server.reads(messagesPath + "?").count == 3, "at the turn's end, and when the message is kept")

        // A kept message while nothing stands in: read, and that is all.
        world.server.messages["c-1"] = [message("m-1", "Hello"), message("m-2", "Hello"), message("m-3", "Again", kind: .person)]
        await stream.push(sentEvent("m-3"))
        try await waitUntil { flow.messages.count == 3 }
        #expect(flow.messages.map(\.id) == ["m-1", "m-2", "m-3"])

        flow.stop()
        #expect(!flow.streaming)
        await stream.waitUntilClosed()
        #expect(await stream.closed)
    }

    @Test("The stream says whether it stands open: not before it opens, not while the server is down, not after it stops")
    func streamConnectedFollowsTheStream() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Hello")]
        let flow = makeFlow(world)
        #expect(!flow.streamConnected)
        #expect(!flow.isPersonalMac, "an organisation's conversation is not a personal Mac's")
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        try await waitUntil { flow.streamConnected }
        #expect(flow.streaming)

        // The line drops while the server cannot be reached: not open, and it says so at once,
        // whatever the stream last said.
        world.server.down = true
        await world.server.opened[0].close()
        try await waitUntil { !flow.streamConnected }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!flow.streamConnected)

        // The server is back: a new stream, caught up, and open again — until it stops, which
        // says so at once, without waiting for the socket to close.
        world.server.down = false
        try await waitUntil { flow.streamConnected }
        #expect(world.server.opened.count == 2)
        flow.stop()
        #expect(!flow.streamConnected)

        let personal = ConversationFlow(
            connectionId: PersonalRelaySession.installationId, conversationId: "c-1", canWrite: true,
            store: world.store, transportProvider: { world.server as any StreamingTransport }, reconnectDelay: { _ in 0 }
        )
        #expect(personal.isPersonalMac)
    }

    @Test("Access removed while the stream stands open ends the stream at once, and a later start() begins again")
    func accessRemovedEndsTheStream() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Hello")]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.first)
        try await waitUntil { flow.streamConnected }

        // A read of the record finds access gone: the stream is not the person's to read either.
        world.server.status = 401
        world.server.refusal = "access-removed"
        await flow.load()
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(!flow.streaming, "a later start() must be able to begin again")
        #expect(!flow.streamConnected)
        #expect(flow.live == ConversationFlow.Live())
        await stream.waitUntilClosed()
        #expect(await stream.closed)

        // Access back: a new run opens a new stream and says so.
        world.server.status = 200
        world.server.refusal = ""
        await flow.start()
        try await waitUntil { world.server.opened.count == 2 }
        try await waitUntil { flow.streamConnected }
        flow.stop()
        #expect(!flow.streamConnected)
    }

    @Test("Access removed while a catch-up page is on its way ends the stream's run: the page's return does not say the host is reachable")
    func accessRemovedDuringCatchUpEndsTheStream() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Hello")]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        try await waitUntil { flow.streamConnected }
        let firstStream = try #require(world.server.opened.first)

        // The line drops; the stream after the reconnect stands open, and its catch-up read is
        // still on its way.
        let gate = ChatGate()
        world.server.holdNextMessagesRead = gate
        await firstStream.end()
        try await waitUntil { world.server.opened.count == 2 }
        await gate.waitUntilArrived()
        #expect(!flow.streamConnected, "open, but nothing is caught up yet")

        // Access is gone, found by a read of the record meanwhile.
        world.server.status = 401
        world.server.refusal = "access-removed"
        await flow.load()
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(!flow.streaming, "the stream's run is over")
        #expect(!flow.streamConnected)

        // The page comes back all the same: it says nothing.
        await gate.release()
        try await Task.sleep(for: .milliseconds(50))
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(!flow.streaming)
        #expect(!flow.streamConnected, "a catch-up page that outlived its run does not mark the host reachable")
        #expect(flow.messages.isEmpty)
        let secondStream = try #require(world.server.opened.last)
        await secondStream.waitUntilClosed()
        #expect(await secondStream.closed)
    }

    @Test("A turn that ends with nothing said leaves nothing behind")
    func emptyTurn() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Hello")]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.first)

        await stream.push(turnEvent(.started))
        await stream.push(turnEvent(.failed))
        try await waitUntil { world.server.reads(messagesPath + "?").count == 2 }
        #expect(world.server.reads(messagesPath + "?").count == 2, "record is still read when an empty/failed turn ends")
        #expect(flow.messages.map(\.id) == ["m-1"])
        #expect(!flow.live.running)
    }

    @Test("A drop reopens the stream first, then reads the record so nothing in between is missed")
    func reconnecting() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Hello")]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let first = try #require(world.server.opened.first)

        // The server ended the stream: reopen the stream first, then read the record so no events are missed in between.
        let beforeDrop = world.server.requests.count
        await first.end()
        try await waitUntil { world.server.opened.count == 2 && world.server.reads(messagesPath + "?").count == 2 }
        let afterDropPaths = world.server.requests.dropFirst(beforeDrop).map(\.path)
        #expect(afterDropPaths == [streamPath, messagesPath + "?limit=50"], "stream reopens before record catch-up")

        // The wire broke.
        let secondStream = try #require(world.server.opened.last)
        await secondStream.fail(URLError(.networkConnectionLost))
        try await waitUntil { world.server.opened.count == 3 && world.server.reads(messagesPath + "?").count == 3 && flow.lastProblem == nil }
        #expect(flow.lastProblem == nil, "cleared once reconnect catch-up succeeds")
        #expect(world.server.reads(messagesPath + "?").count == 3)
        #expect(flow.streaming, "still on screen: still read")
    }

    // MARK: - The turn the stream opens onto (`turn_snapshot`, `turnId`; INV-2663)

    @Test("A turn that ended while the line was down gives way to the record when the stream opens again: no half answer left, nothing to stop")
    func turnEndedDuringDrop() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Hello")]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let first = try #require(world.server.opened.first)

        // Idle when the stream opened; then a turn, which the server names.
        await first.push(snapshotEvent())
        await first.push(turnEvent(.started, turnId: "t-1"))
        await first.push(textEvent("Hel", turnId: "t-1"))
        await first.push(textEvent("lo", turnId: "t-1"))
        try await waitUntil { flow.live.text == "Hello" }
        #expect(flow.live.turnId == "t-1")
        #expect(flow.live.running)
        #expect(!flow.live.missedWords, "the turn began while the stream stood open: nothing of it was missed")

        // The line drops, and the turn ends and is kept while it is down.
        world.server.messages["c-1"] = [message("m-1", "Hello"), message("m-2", "Hello world")]
        await first.end()
        try await waitUntil { world.server.opened.count == 2 && flow.streamConnected }
        let second = try #require(world.server.opened.last)

        // The stream's first event: no turn is running. The half answer is gone, and with it the
        // Stop button and the working word; the record's message is shown once.
        await second.push(snapshotEvent())
        try await waitUntil { !flow.live.running }
        #expect(flow.live == ConversationFlow.Live())
        #expect(flow.messages.map(\.id) == ["m-1", "m-2"])
        #expect(flow.messages.filter { $0.text == "Hello world" }.count == 1, "the kept answer, once")

        // What the server says it kept changes nothing more.
        await second.push(messageEvent("m-2"))
        try await waitUntil { world.server.reads(messagesPath + "?").count == 3 }
        #expect(flow.messages.map(\.id) == ["m-1", "m-2"])
        #expect(flow.live == ConversationFlow.Live())
    }

    @Test("A turn still under way when the line comes back keeps its words, says that some are missing, and takes only its own turn's events")
    func turnStillRunningAfterDrop() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Hello")]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let first = try #require(world.server.opened.first)

        await first.push(snapshotEvent())
        await first.push(turnEvent(.started, turnId: "t-1"))
        await first.push(textEvent("Hel", turnId: "t-1"))
        try await waitUntil { flow.live.text == "Hel" }

        // The line drops and comes back while the turn runs on.
        await first.end()
        try await waitUntil { world.server.opened.count == 2 && flow.streamConnected }
        let second = try #require(world.server.opened.last)
        await second.push(snapshotEvent(activeTurnId: "t-1"))
        try await waitUntil { flow.live.missedWords }
        #expect(flow.live.text == "Hel", "what was shown stands")
        #expect(flow.live.turnId == "t-1")
        #expect(flow.live.running)
        #expect(flow.messages.map(\.id) == ["m-1"], "nothing of this turn is kept yet")

        // The turn's own start, said again once the snapshot named it, is not a new page.
        await second.push(turnEvent(.started, turnId: "t-1"))
        try await Task.sleep(for: .milliseconds(30))
        #expect(flow.live.text == "Hel" && flow.live.missedWords && flow.live.running)

        // Events of another turn that came late: not shown, and they do not end this one.
        await second.push(textEvent("stale", turnId: "t-0"))
        await second.push(stepEvent("A step of another turn", .started, turnId: "t-0"))
        await second.push(turnEvent(.ended, turnId: "t-0"))
        try await Task.sleep(for: .milliseconds(50))
        #expect(flow.live.text == "Hel" && flow.live.steps.isEmpty && flow.live.running)

        // This turn's words go on where they stood, and a server that names no turn is still read.
        await second.push(textEvent("lo", turnId: "t-1"))
        await second.push(stepEvent("Reading the notes", .started, turnId: "t-1"))
        await second.push(textEvent("!"))
        try await waitUntil { flow.live.text == "Hello!" && flow.live.steps.count == 1 }
        #expect(flow.live.missedWords, "said for as long as the turn runs")
        #expect(flow.incompleteStandIns.isEmpty)

        // The turn ends with the record not yet showing its message: the stand-in keeps saying
        // that its words are incomplete, until the record's whole ones take its place.
        await second.push(turnEvent(.ended, turnId: "t-1"))
        try await waitUntil { flow.messages.count == 2 && !flow.live.running }
        let standIn = try #require(flow.messages.last)
        #expect(standIn.id.hasPrefix(ConversationFlow.standInPrefix))
        #expect(standIn.text == "Hello!")
        #expect(flow.incompleteStandIns == [standIn.id])
        #expect(flow.live == ConversationFlow.Live(), "nothing is under way")

        world.server.messages["c-1"] = [message("m-1", "Hello"), message("m-2", "Hello, world!")]
        await second.push(messageEvent("m-2"))
        try await waitUntil { flow.messages.map(\.id) == ["m-1", "m-2"] }
        #expect(flow.incompleteStandIns.isEmpty, "the record's words are whole: nothing is said to be missing")
    }

    @Test("Opening onto a turn under way says so at once, before a word of it arrives, with the words from before missing; idle says nothing")
    func openedOntoATurn() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Hello")]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let idle = try #require(world.server.opened.first)

        // Idle: nothing is under way, and nothing is said.
        await idle.push(snapshotEvent())
        try await Task.sleep(for: .milliseconds(30))
        #expect(flow.live == ConversationFlow.Live())

        // The turn begins while this stream stands open: followed from its first word, whole.
        await idle.push(turnEvent(.started, turnId: "t-1"))
        await idle.push(textEvent("From the start", turnId: "t-1"))
        try await waitUntil { flow.live.text == "From the start" }
        #expect(!flow.live.missedWords)

        // Another screen opens the same conversation while that turn runs: the stream's first event
        // names the turn, so the Stop button and the working word are true before any word arrives.
        let joined = makeFlow(world)
        await joined.start()
        defer { joined.stop() }
        try await waitUntil { world.server.opened.count == 2 }
        let late = try #require(world.server.opened.last)
        await late.push(snapshotEvent(activeTurnId: "t-1"))
        try await waitUntil { joined.live.running }
        #expect(joined.live.turnId == "t-1")
        #expect(joined.live.text.isEmpty && joined.live.steps.isEmpty)
        #expect(joined.live.missedWords, "what was said before is not here")

        await late.push(textEvent("and the rest", turnId: "t-1"))
        try await waitUntil { joined.live.text == "and the rest" }
        #expect(joined.live.missedWords)

        await late.push(turnEvent(.ended, turnId: "t-1"))
        try await waitUntil { joined.messages.count == 2 && !joined.live.running }
        let standIn = try #require(joined.messages.last)
        #expect(standIn.text == "and the rest")
        #expect(joined.incompleteStandIns == [standIn.id])
        #expect(flow.incompleteStandIns.isEmpty, "the screen that saw the whole turn says nothing is missing")
    }

    @Test("A turn that began while the line was down is the one shown from its first word here; the half answer of the turn before is the record's")
    func anotherTurnAfterDrop() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Hello")]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let first = try #require(world.server.opened.first)

        await first.push(snapshotEvent())
        await first.push(turnEvent(.started, turnId: "t-1"))
        await first.push(textEvent("Half of", turnId: "t-1"))
        try await waitUntil { flow.live.text == "Half of" }

        // `t-1` ends and is kept, and `t-2` begins, while the line is down.
        world.server.messages["c-1"] = [message("m-1", "Hello"), message("m-2", "Half of it is done")]
        await first.end()
        try await waitUntil { world.server.opened.count == 2 && flow.streamConnected }
        let second = try #require(world.server.opened.last)
        await second.push(snapshotEvent(activeTurnId: "t-2"))
        try await waitUntil { flow.live.turnId == "t-2" }
        #expect(flow.live.text.isEmpty, "not shown twice: the record has the turn before")
        #expect(flow.live.running && flow.live.missedWords)
        #expect(flow.messages.map(\.id) == ["m-1", "m-2"])
        #expect(flow.incompleteStandIns.isEmpty)

        await second.push(textEvent("and now", turnId: "t-2"))
        await second.push(textEvent(" late", turnId: "t-1"))
        try await waitUntil { flow.live.text == "and now" }
        try await Task.sleep(for: .milliseconds(30))
        #expect(flow.live.text == "and now", "a late word of the turn before is not tacked on")
    }

    @Test("A stream this credential may not read is refused once, said, and not asked for again")
    func streamRefused() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.streamRefusals = [StreamRefusal(status: 403, body: "{\"code\":\"api-forbidden\",\"error\":\"refused for the test\",\"requestId\":\"r-1\"}")]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { !flow.streaming }
        #expect(flow.lastProblem == .refused(code: "api-forbidden", message: "refused for the test", status: 403))
        #expect(world.server.opened.isEmpty)
        try await Task.sleep(for: .milliseconds(30))
        #expect(world.server.requests.filter { $0.path == streamPath }.count == 1)
    }

    @Test("Stopping drops what was on the wire")
    func stopping() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.first)
        await stream.push(textEvent("Half a thought"))
        try await waitUntil { flow.live.text == "Half a thought" }

        flow.stop()
        #expect(flow.live == ConversationFlow.Live())
        await stream.waitUntilClosed()
        #expect(await stream.closed)
        await stream.push(textEvent(" after the stop"))
        try await Task.sleep(for: .milliseconds(30))
        #expect(flow.live.text.isEmpty)
    }

    // MARK: - The person's words

    @Test("A message is sent under its own id as the key, shows at once, and leaves once the record has it")
    func sending() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()

        let sent = await flow.send("  Ship it?  ")
        #expect(sent == nil)
        let post = try #require(world.server.answers("POST", messagesPath).first)
        #expect(post.idempotencyKey?.isEmpty == false)
        let body = try decode(SendMessage.self, post)
        #expect(body.text == "Ship it?", "trimmed")
        #expect(body.attachmentIds == nil)
        #expect(post.idempotencyKey == body.clientMessageId, "the same on every attempt")
        #expect(flow.pending.isEmpty, "taken")
        #expect(flow.echoes.map(\.text) == ["Ship it?"], "shown as the record will show it")
        #expect(flow.echoes.first?.kind == .known(.person))
        #expect(flow.echoes.first?.id == "m-1")
        #expect(flow.messages.isEmpty, "not in the record yet")
        #expect(flow.queued == 0)

        // The record shows it: the echo goes.
        world.server.messages["c-1"] = [message("m-1", "Ship it?", kind: .person)]
        try await flow.refreshNewest()
        #expect(flow.echoes.isEmpty)
        #expect(flow.messages.map(\.id) == ["m-1"])

        // A file goes along by its upload id.
        let withFile = await flow.send("Look", attachmentIds: ["up-3"])
        #expect(withFile == nil)
        #expect(try decode(SendMessage.self, try #require(world.server.answers("POST", messagesPath).last)).attachmentIds == ["up-3"])
    }

    @Test("With no line, a message waits in the queue and goes under the same key when the line is back — after a relaunch too")
    func queuedUntilLater() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        world.server.down = true

        let fixture = JourneyFixture(world.root)
        fixture.trace()
        flow.journeys = fixture.store
        let kept = await flow.send("Ship it?")
        #expect(kept == nil, "kept to go: nothing for the person to do")
        #expect(flow.pending.map(\.state) == [.queued])
        #expect(flow.echoes.isEmpty)
        #expect(flow.queued == 1)
        let waiting = try #require(try offline(world).pendingOutboundActions().first)
        #expect(waiting.kind == "message")
        #expect(waiting.path == messagesPath)
        #expect(waiting.idempotencyKey == flow.pending[0].id)
        #expect(waiting.clientMessageId == flow.pending[0].id)
        #expect(try JSONDecoder().decode(SendMessage.self, from: Data(waiting.payloadJSON.utf8)).text == "Ship it?")

        let trace = try #require(fixture.store.sendTrace(for: waiting.idempotencyKey))
        // A relaunch: nothing in memory but the queue.
        world.server.down = false
        let relaunched = makeFlow(world)
        relaunched.journeys = fixture.store
        await relaunched.load()
        #expect(relaunched.pending.isEmpty)
        #expect(relaunched.echoes.map(\.text) == ["Ship it?"], "the queued words, shown as the record will show them")
        let post = try #require(world.server.answers("POST", messagesPath).last)
        #expect(post.idempotencyKey == waiting.idempotencyKey)
        let https = DirectHTTPSTransport(baseURL: URL(string: "https://org.example")!, connectionId: "org-acme",
                                         store: world.store, initialAccessToken: "test")
        let wire = try https.urlRequest(for: post)
        #expect(wire.value(forHTTPHeaderField: "X-LumenBox-Send-Trace") == trace)
        #expect(wire.value(forHTTPHeaderField: "Authorization") == "Bearer test")
        #expect(wire.value(forHTTPHeaderField: "Idempotency-Key") == waiting.idempotencyKey)
        #expect(wire.httpBody == Data(waiting.payloadJSON.utf8))
        let plain = DirectHTTPSTransport(baseURL: URL(string: "https://org.example")!, connectionId: "org-acme", store: world.store)
        #expect(try plain.urlRequest(for: post).value(forHTTPHeaderField: "X-LumenBox-Send-Trace") == nil)
        fixture.trace(false)
        #expect(try https.urlRequest(for: post).value(forHTTPHeaderField: "X-LumenBox-Send-Trace") == nil)
        #expect(try offline(world).pendingOutboundActions().isEmpty)
        #expect(relaunched.queued == 0)
        #expect(world.server.requests.last?.method == "GET", "the record is read after what waited went")
    }

    @Test("A refusal marks a message failed and drops it; a server failure keeps it waiting")
    func refusals() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()

        world.server.refusalForAnswers = (403, "api-forbidden")
        let refused = await flow.send("One")
        #expect(refused == .refused(code: "api-forbidden", message: "refused for the test", status: 403))
        #expect(flow.pending.map(\.state) == [.failed(.refused(code: "api-forbidden", message: "refused for the test", status: 403))])
        #expect(flow.lastProblem == refused)
        #expect(try offline(world).pendingOutboundActions().isEmpty, "not tried again: the server will not take it")
        #expect(flow.queued == 0)

        world.server.refusalForAnswers = (503, "api-unavailable")
        let kept = await flow.send("Two")
        #expect(kept == nil)
        #expect(flow.pending.last?.state == .queued, "the server may take it later")
        #expect(flow.queued == 1)
        #expect(try offline(world).pendingOutboundActions().count == 1)
    }

    @Test("Where the credential may not write nothing is sent and the words are said to stay; blank words too")
    func notWritable() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let readOnly = makeFlow(world, canWrite: false)
        await readOnly.load()
        let readOnlyProblem = await readOnly.send("Hi")
        #expect(readOnlyProblem == .notWritable)
        #expect(readOnly.pending.isEmpty)

        let flow = makeFlow(world)
        await flow.load()
        let blank = await flow.send("   ")
        #expect(blank == .wordsMissing)
        let empty = await flow.send("", attachmentIds: [])
        #expect(empty == .wordsMissing)
        flow.update(canWrite: false)
        let withdrawn = await flow.send("Hi")
        #expect(withdrawn == .notWritable)
        #expect(flow.pending.isEmpty)
        #expect(world.server.answers().isEmpty)
    }

    @Test("Only this conversation's waiting messages are counted and sent")
    func onlyItsOwn() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        try offline(world).enqueueOutboundAction(OutboundActionDraft(
            idempotencyKey: "k-other", clientMessageId: "msg_other", kind: "message",
            path: "/api/v1/conversations/c-2/messages", payloadJSON: "{\"clientMessageId\":\"msg_other\",\"text\":\"Elsewhere\"}", enqueuedAtEpochMillis: 1
        ))
        try offline(world).enqueueOutboundAction(OutboundActionDraft(
            idempotencyKey: "k-inbox", clientMessageId: "dec_1", kind: "question_answer|question:q-1",
            path: "/api/v1/inbox/question%3Aq-1/answer", payloadJSON: "{}", enqueuedAtEpochMillis: 2
        ))
        let flow = makeFlow(world)
        await flow.load()
        #expect(flow.queued == 0)
        #expect(world.server.answers().isEmpty, "the other conversation's and the list's wait for their own flows")
        #expect(try offline(world).pendingOutboundActions().count == 2)
    }

    // MARK: - Acting

    @Test("The agent is asked to stop, and a card's button pressed under a key of its own")
    func acting() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()

        await flow.stopTurn()
        let stop = try #require(world.server.answers("POST", stopPath).first)
        #expect(stop.path == stopPath)
        #expect(stop.body == nil)
        #expect(stop.idempotencyKey?.hasPrefix("stop_") == true)
        #expect(flow.lastProblem == nil)

        await flow.act(surfaceId: "card-1", action: "pick", contextJson: "{\"choice\":\"blue\"}")
        let pressed = try #require(world.server.answers("POST", cardActionsPath).first)
        #expect(pressed.path == cardActionsPath)
        let action = try decode(CardAction.self, pressed)
        #expect(action.surfaceId == "card-1")
        #expect(action.action == "pick")
        #expect(action.contextJson == "{\"choice\":\"blue\"}")
        #expect(pressed.idempotencyKey == action.clientMessageId)
        #expect(action.clientMessageId.hasPrefix("act_"))

        // A refusal is said, and nothing else happens.
        world.server.refusalForAnswers = (409, "turn-not-running")
        await flow.stopTurn()
        #expect(flow.lastProblem == .refused(code: "turn-not-running", message: "refused for the test", status: 409))
    }

    @Test("A file is put where a message's attachments go, as it is, with its own type")
    func uploading() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()

        let upload = try await flow.upload(Data([1, 2, 3]), name: "notes & co.png", mimeType: "image/png")
        let put = try #require(world.server.answers("POST", "/api/v1/uploads?").first)
        #expect(put.path == "/api/v1/uploads?conversationId=c-1&name=notes%20%26%20co.png")
        #expect(put.headers["content-type"] == "image/png")
        #expect(put.idempotencyKey?.hasPrefix("up_") == true)
        #expect(put.body == Data([1, 2, 3]))
        #expect(upload.id == "up-3")
        #expect(upload.name == "notes & co.png")
        #expect(upload.conversationId == "c-1")

        world.server.refusalForAnswers = (413, "api-too-large")
        do {
            _ = try await flow.upload(Data([1]), name: "big.bin", mimeType: "application/octet-stream")
            Issue.record("The upload was expected to be refused")
        } catch let problem as InstallationProblem {
            #expect(problem == .refused(code: "api-too-large", message: "refused for the test", status: 413))
        }

        // The server's own three refusals of an upload come back as what they are, by the type
        // sent (`INV-2666`).
        let megabyte = 1024 * 1024
        let refusals: [(scripted: (Int, String), name: String, type: String, reason: UploadRefused.Reason)] = [
            ((413, "upload-too-large"), "big.png", "image/png", .tooLarge(kind: .image, limitBytes: 10 * megabyte)),
            ((415, "upload-type-refused"), "odd.png", "image/png", .typeRefused),
            ((503, "box-not-running"), "notes.txt", "text/plain", .boxNotRunning),
        ]
        for refusal in refusals {
            world.server.refusalForAnswers = refusal.scripted
            do {
                _ = try await flow.upload(Data([1]), name: refusal.name, mimeType: refusal.type)
                Issue.record("The upload was expected to be refused: \(refusal.reason)")
            } catch let refused as UploadRefused {
                #expect(refused == UploadRefused(reason: refusal.reason))
            }
        }

        // Over what its kind may be: refused here, and nothing asked of the server.
        let asked = world.server.answers("POST", "/api/v1/uploads?").count
        let oversized: [(bytes: Int, name: String, type: String, reason: UploadRefused.Reason)] = [
            (10 * megabyte + 1, "big.png", "image/png", .tooLarge(kind: .image, limitBytes: 10 * megabyte)),
            (20 * megabyte + 1, "long.m4a", "audio/m4a", .tooLarge(kind: .voiceNote, limitBytes: 20 * megabyte)),
            (20 * megabyte + 1, "big.bin", "application/octet-stream", .tooLarge(kind: .file, limitBytes: 20 * megabyte)),
        ]
        for file in oversized {
            do {
                _ = try await flow.upload(Data(repeating: 0, count: file.bytes), name: file.name, mimeType: file.type)
                Issue.record("The upload was expected to be refused here: \(file.reason)")
            } catch let refused as UploadRefused {
                #expect(refused == UploadRefused(reason: file.reason))
            }
        }
        #expect(world.server.answers("POST", "/api/v1/uploads?").count == asked, "asked of no server")
    }

    @Test(arguments: [true, false])
    func retryPreservesTheFileAndUsesTheRightRequestKey(serverAnswered: Bool) async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        let upload = ConversationUpload(data: Data([1, 2, 3]), name: "notes.txt", mimeType: "text/plain")
        if serverAnswered {
            world.server.refusalForAnswers = (503, "api-unavailable")
        } else {
            world.server.down = true
        }
        var retry: ConversationUpload?
        do {
            _ = try await flow.upload(upload)
            Issue.record("The first attempt should fail")
        } catch {
            retry = UploadPolicy.retry(upload, after: error)
        }

        world.server.refusalForAnswers = nil
        world.server.down = false
        let saved = try await flow.upload(try #require(retry))
        let attempts = world.server.answers("POST", "/api/v1/uploads?")
        #expect(attempts.count == 2)
        #expect(attempts.allSatisfy { $0.body == upload.data })
        #expect((attempts.first?.idempotencyKey != attempts.last?.idempotencyKey) == serverAnswered)
        #expect(saved.name == upload.name)
    }

    @Test("A conversation id that needs encoding travels encoded, and comes back from a queued path")
    func encodedId() {
        #expect(ConversationFlow.conversationPath("c/1") == "/api/v1/conversations/c%2F1")
        #expect(ConversationFlow.messagesPath("c/1") == "/api/v1/conversations/c%2F1/messages")
        #expect(ConversationFlow.messagesPath("c-1") == messagesPath)
        #expect(ConversationFlow.conversationId(inMessagesPath: "/api/v1/conversations/c%2F1/messages") == "c/1")
        #expect(ConversationFlow.conversationId(inMessagesPath: messagesPath) == "c-1")
        #expect(ConversationFlow.conversationId(inMessagesPath: "/api/v1/inbox/question%3Aq-1/answer") == nil)
        #expect(ConversationFlow.conversationId(inMessagesPath: streamPath) == nil)
    }

    @Test("Refreshing newest messages after loading older pages preserves older messages and does not re-enable pagination")
    func refreshPreservesOlderPagination() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-3", "Third"), message("m-4", "Fourth")]
        world.server.messageCursor = "page-2"
        world.server.older["c-1"] = [message("m-1", "First"), message("m-2", "Second")]
        let flow = makeFlow(world)

        await flow.load()
        #expect(flow.hasOlder)
        await flow.loadOlder()
        #expect(flow.messages.map(\.id) == ["m-1", "m-2", "m-3", "m-4"])
        #expect(!flow.hasOlder)

        world.server.messages["c-1"] = [message("m-3", "Third"), message("m-4", "Fourth"), message("m-5", "Fifth")]
        try await flow.refreshNewest()
        #expect(flow.messages.map(\.id) == ["m-1", "m-2", "m-3", "m-4", "m-5"])
        #expect(!flow.hasOlder, "newest page's cursor must not overwrite an already-exhausted older cursor")
    }

    @Test("Flushing queued messages stops on the first transient failure so message order is preserved")
    func flushPreservesOrderOnTransientFailure() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()

        world.server.down = true
        await flow.send("First")
        await flow.send("Second")
        #expect(flow.queued == 2)

        world.server.down = false
        world.server.refusalForAnswers = (503, "api-unavailable")
        let before = world.server.answers("POST", messagesPath).count
        await flow.flush()
        let attempts = Array(world.server.answers("POST", messagesPath).dropFirst(before))
        #expect(attempts.count == 1, "stopped at First instead of delivering Second out of order")
        #expect(try decode(SendMessage.self, try #require(attempts.first)).text == "First")
        #expect(flow.queued == 2)
    }

    @Test("A personal Mac relay stream refusal (403) stops retrying instead of looping as offline")
    func personalRelayStreamRefusedStops() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.streamErrors = [PersonalRelaySession.SessionError.streamRefused(status: 403, code: "api-forbidden")]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { !flow.streaming }
        #expect(flow.lastProblem == .refused(code: "api-forbidden", message: "", status: 403))
        #expect(world.server.requests.filter { $0.path == streamPath }.count == 1)
    }

    @Test("A slower older newest-page response never overwrites a newer snapshot or reorders messages")
    func olderNewestRefreshIsDiscarded() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "One"), message("m-2", "Two")]
        let flow = makeFlow(world)
        await flow.load()

        let slowGate = ChatGate()
        world.server.holdNextMessagesRead = slowGate
        let slow = Task { try await flow.refreshNewest() }
        await slowGate.waitUntilArrived()

        // Newer snapshot arrives and commits while the earlier refresh is still in flight.
        world.server.messages["c-1"] = [message("m-1", "One"), message("m-2", "Two"), message("m-3", "Three")]
        try await flow.refreshNewest()
        #expect(flow.messages.map(\.id) == ["m-1", "m-2", "m-3"])

        // Releasing the slower earlier snapshot must not put m-3 before m-1.
        await slowGate.release()
        try await slow.value
        #expect(flow.messages.map(\.id) == ["m-1", "m-2", "m-3"])
        #expect(flow.cachedMessages().map(\.id) == ["m-1", "m-2", "m-3"])
    }

    @Test("Stream 401 access-removed and DeviceSessionError.accessRemoved clear visible messages")
    func streamAndSessionAccessRemovedClearRecord() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Secret")]
        world.server.streamRefusals = [StreamRefusal(status: 401, body: envelope("access-removed"))]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { !flow.streaming }
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.messages.isEmpty)

        // DeviceSessionError.accessRemoved on load also clears the visible record instead of falling back to .offline.
        world.server.streamRefusals = []
        await flow.load()
        #expect(flow.messages.map(\.id) == ["m-1"])
        world.server.nextSendError = DeviceSessionError.accessRemoved
        await flow.load()
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.messages.isEmpty)
    }

    @Test("Recovering after a multi-page stream drop pages back to meet known history")
    func multiPageDropRecovery() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "One"), message("m-2", "Two")]
        world.server.messageCursor = "older-1"
        world.server.older["c-1"] = [message("m-0", "Zero")]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        await flow.loadOlder()
        #expect(flow.messages.map(\.id) == ["m-0", "m-1", "m-2"])
        #expect(!flow.hasOlder)

        // While the stream drops, two pages arrive so the newest page alone does not overlap m-2.
        world.server.messages["c-1"] = [message("m-5", "Five"), message("m-6", "Six")]
        world.server.messageCursor = "gap-1"
        world.server.olderByCursor["gap-1"] = (items: [message("m-2", "Two"), message("m-3", "Three"), message("m-4", "Four")], nextCursor: nil)
        let first = try #require(world.server.opened.first)
        await first.end()
        try await waitUntil { flow.messages.map(\.id) == ["m-0", "m-1", "m-2", "m-3", "m-4", "m-5", "m-6"] }
        #expect(!flow.hasOlder)
    }

    @Test("Concurrent sends in one conversation stay strictly serialized behind an in-flight message")
    func serializedSendsPerConversation() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()

        let gate = ChatGate()
        world.server.holdNextAnswer = gate
        let firstTask = Task { await flow.send("First") }
        await gate.waitUntilArrived()

        // While First is in flight, send Second and trigger a concurrent flush; Second must wait.
        let secondTask = Task { await flow.send("Second") }
        let flushTask = Task { await flow.flush() }
        try await Task.sleep(for: .milliseconds(30))
        #expect(world.server.answers("POST", messagesPath).count == 1, "Second must not overtake in-flight First")

        // First hits 503: Second must stay queued and never leapfrog First.
        world.server.refusalForAnswers = (503, "api-unavailable")
        await gate.release()
        _ = await firstTask.value
        _ = await secondTask.value
        await flushTask.value

        let posts = world.server.answers("POST", messagesPath)
        #expect(posts.count == 1)
        #expect(try decode(SendMessage.self, try #require(posts.first)).text == "First")
        #expect(flow.queued == 2)
    }

    @Test("Failed initial load recovers on Try again (start) and on stream reconnect without spawning a second reader")
    func failedInitialLoadRecovers() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Back online")]
        world.server.down = true
        let flow = makeFlow(world)

        await flow.start()
        defer { flow.stop() }
        #expect(flow.phase == .failed(.offline))
        #expect(flow.streaming)

        world.server.down = false
        // Try again calls start() while already streaming: retries load() without leaking a second stream.
        await flow.start()
        #expect(flow.phase == .ready)
        #expect(flow.messages.map(\.id) == ["m-1"])
        try await waitUntil { world.server.opened.count == 1 }
    }

    @Test("Reconnecting retries queued offline messages and a person's .sent event does not prematurely drop an agent stand-in")
    func reconnectFlushesQueuedAndStandInSurvivesUnrelatedSent() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-seed", "Hello")]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.first)

        // Agent finishes a turn; its stand-in stays visible even if a person's .sent triggers a refresh before the agent message persists.
        await stream.push(turnEvent(.started))
        await stream.push(textEvent("Agent draft"))
        await stream.push(turnEvent(.ended))
        try await waitUntil { flow.messages.last?.id.hasPrefix(ConversationFlow.standInPrefix) == true && world.server.reads(messagesPath + "?").count == 2 }
        world.server.messages["c-1"] = [message("m-seed", "Hello"), message("m-person", "Quick note", kind: .person)]
        await stream.push(sentEvent("m-person"))
        try await waitUntil { flow.messages.contains(where: { $0.id == "m-person" }) }
        #expect(flow.messages.last?.id.hasPrefix(ConversationFlow.standInPrefix) == true, "unrelated .sent must not drop the agent's stand-in")

        // Queue a message while offline, then drop the stream and restore connectivity: reconnect drains the queue automatically.
        world.server.down = true
        await flow.send("Queued while offline")
        #expect(flow.queued == 1)
        world.server.down = false
        await stream.end()
        try await waitUntil { flow.queued == 0 && world.server.opened.count == 2 }
        #expect(flow.queued == 0)
        #expect(flow.echoes.map(\.text) == ["Queued while offline"])
    }

    @Test("send() returns .accessRemoved to the composer on both HTTP 401 access-removed and thrown DeviceSessionError.accessRemoved")
    func sendReturnsAccessRemovedToComposer() async throws {
        let world1 = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world1.root) }
        world1.server.refusalForAnswers = (401, "access-removed")
        let flow1 = makeFlow(world1)
        let httpResult = await flow1.send("Draft one")
        #expect(httpResult == .accessRemoved)
        #expect(flow1.pending.isEmpty)
        #expect(flow1.phase == .failed(.accessRemoved))

        let world2 = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world2.root) }
        world2.server.nextSendError = DeviceSessionError.accessRemoved
        let flow2 = makeFlow(world2)
        let thrownResult = await flow2.send("Draft two")
        #expect(thrownResult == .accessRemoved)
        #expect(flow2.pending.isEmpty)
        #expect(flow2.phase == .failed(.accessRemoved))
    }

    @Test("loadOlder() access-removed invalidates an earlier in-flight refreshNewest() so revoked messages are not restored")
    func loadOlderAccessRemovedDiscardsInFlightRefreshNewest() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-2", "Newest")]
        world.server.messageCursor = "older-1"
        let flow = makeFlow(world)
        await flow.load()
        #expect(flow.messages.map(\.id) == ["m-2"])

        let gate = ChatGate()
        world.server.holdNextMessagesRead = gate
        let refreshTask = Task { try await flow.refreshNewest() }
        await gate.waitUntilArrived()

        world.server.nextSendError = DeviceSessionError.accessRemoved
        await flow.loadOlder()
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.messages.isEmpty)

        await gate.release()
        try await refreshTask.value
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.messages.isEmpty, "in-flight refreshNewest must not restore revoked messages")
    }

    @Test("Reconnect retries catch-up when the first post-drop /messages read returns 503")
    func reconnectRetriesCatchUpAfter503() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.messages["c-1"] = [message("m-1", "Before drop")]
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let firstStream = try #require(world.server.opened.first)

        world.server.messages["c-1"] = [message("m-1", "Before drop"), message("m-missed", "Arrived during drop")]
        world.server.nextMessagesReadRefusals = [(503, "api-unavailable")]
        await firstStream.end()

        try await waitUntil { flow.messages.map(\.id) == ["m-1", "m-missed"] && flow.lastProblem == nil }
        #expect(flow.messages.map(\.id) == ["m-1", "m-missed"])
        #expect(world.server.opened.count >= 3, "failed catch-up re-entered backoff and retried until catch-up succeeded")
    }

    // MARK: - What the agent has not taken in yet (`INV-2667`)

    private var sendNowPath: String { "/api/v1/conversations/c-1/messages" }
    private var listPath: String { "/api/v1/conversations?limit=100" }

    /// A person's message of the record as the server writes one: an id of its own, by its place
    /// in the conversation, and — in `sentIds` — the ids the server answered its sends with.
    private func personsMessage(_ sentIds: [String], text: String, place: Int = 3) -> Message {
        Message(
            id: "m_bax1H0tFx0ONfktIE_7_\(place)_0", conversationId: "c-1", kind: .known(.person),
            at: "2026-12-01T11:00:00Z", text: text, sentIds: sentIds
        )
    }

    @Test("What a person sent that the agent has not taken in yet is marked as the list says of it, and only a person's message is")
    func unreadFollowsTheList() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()

        // Sent elsewhere, on the page, while the agent was busy.
        let asked = personsMessage(["v1-a", "v1-b"], text: "The blue one.")
        world.server.messages["c-1"] = [asked, message("m-2", "Looking")]
        try await flow.refreshNewest()
        #expect(!flow.isUnread(asked), "the list has not said yet")

        flow.follow(conversation(id: "c-1", unreadSentIds: ["v1-a"]))
        #expect(flow.isUnread(asked))
        #expect(flow.queuedSentId(for: asked) == "v1-a", "the oldest of what it sent that is queued")
        #expect(!flow.wasAskedToReadNow(asked))
        #expect(!flow.isUnread(try #require(flow.messages.last)), "the agent's own words are never queued")
        #expect(flow.queuedSentId(for: message("m-9", "From a chat", kind: .person)) == nil, "a person's message with no send behind it")
        #expect(flow.pending.isEmpty && flow.queued == 0, "delivered: so not one of the words waiting to go from here")

        // Read: the list no longer names it.
        flow.follow(conversation(id: "c-1"))
        #expect(!flow.isUnread(asked))
        #expect(flow.queuedSentId(for: asked) == nil)
    }

    @Test("The list tells each conversation it has open what the agent has not taken in yet, as often as it is read")
    func theListTellsItsConversations() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let server = world.server
        let list = ConversationsFlow(connectionId: "org-acme", store: world.store, transportProvider: { server as any StreamingTransport })
        let open = list.conversation("c-1")

        world.server.conversations = [conversation(id: "c-1", unreadSentIds: ["v1-a"]), conversation(id: "c-2", unreadSentIds: ["v1-x"])]
        await list.load()
        #expect(open.unreadSentIds == ["v1-a"])

        world.server.conversations = [conversation(id: "c-1", unreadSentIds: ["v1-a", "v1-b"])]
        await list.load()
        #expect(open.unreadSentIds == ["v1-a", "v1-b"], "oldest first, as the server lists them")
        #expect(!open.sendNowUnsupported)

        world.server.conversations = [conversation(id: "c-1")]
        await list.load()
        #expect(open.unreadSentIds.isEmpty)
        #expect(list.conversation("c-2").unreadSentIds.isEmpty, "opened after the list stopped naming anything")
    }

    @Test("Sent from here while the agent is working, it is marked at once; the record's message keeps the mark by its sent ids; a turn's end says when it is read")
    func sentWhileTheAgentWorks() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        world.server.messages["c-1"] = [message("m-0", "Looking into it")]
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.first)
        try await waitUntil { flow.streamConnected }
        await stream.push(snapshotEvent())

        await stream.push(turnEvent(.started))
        try await waitUntil { flow.live.running }
        _ = await flow.send("Ship it?")
        let echo = try #require(flow.echoes.first)
        #expect(flow.isUnread(echo), "queued behind the turn under way")
        #expect(flow.queuedSentId(for: echo) == echo.id, "an echo is asked for by the id the server answered its send with")
        #expect(flow.pending.isEmpty, "delivered: so not one of the words waiting to go from here")
        #expect(!flow.isUnread(try #require(flow.messages.first)), "what was in the record before is not")

        // The record shows it, with the sent id on it: the echo goes, and the mark stays with it.
        let kept = personsMessage([echo.id], text: "Ship it?", place: 4)
        world.server.messages["c-1"] = [message("m-0", "Looking into it"), kept]
        try await flow.refreshNewest()
        #expect(flow.echoes.isEmpty, "the record's message stands for the echo by its sentIds, as the server writes them")
        #expect(flow.messages.map(\.id) == ["m-0", kept.id])
        #expect(flow.isUnread(kept))
        #expect(flow.queuedSentId(for: kept) == echo.id, "by the sent id the record names")

        // The turn ended on it: the list no longer names it.
        world.server.conversations = [conversation(id: "c-1")]
        let listReads = world.server.reads(listPath).count
        await stream.push(turnEvent(.ended))
        try await waitUntil { world.server.reads(listPath).count > listReads }
        try await waitUntil { !flow.isUnread(kept) }
        #expect(!flow.live.running)
    }

    @Test("While the agent is not working, what is sent is not said to be queued: the server's word comes with the list")
    func sentWhileIdleIsNotMarked() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()

        _ = await flow.send("Ship it?")
        #expect(flow.unreadSentIds.isEmpty, "nothing is known to be queued: an idle agent takes it in at once")
        #expect(!flow.isUnread(try #require(flow.echoes.first)))

        // The list says otherwise — the agent was busy after all, or the stream was down.
        flow.follow(conversation(id: "c-1", unreadSentIds: ["m-1"]))
        #expect(flow.isUnread(try #require(flow.echoes.first)))
    }

    @Test("Each time the stream opens, and at a turn's start, what is queued is read again")
    func readsWhatIsQueued() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.first)
        try await waitUntil { flow.streamConnected }
        // The stream's first event is its snapshot: opening reads the list, onto no turn.
        world.server.conversations = [conversation(id: "c-1", unreadSentIds: ["v1-open"])]
        await stream.push(snapshotEvent())
        try await waitUntil { flow.unreadSentIds == ["v1-open"] }
        let before = world.server.reads(listPath).count

        // Opened again: read again.
        world.server.conversations = [conversation(id: "c-1", unreadSentIds: ["v1-a"])]
        await stream.push(snapshotEvent())
        try await waitUntil { flow.unreadSentIds == ["v1-a"] }
        #expect(world.server.reads(listPath).count == before + 1, "what was queued while the line was down")

        // A turn begins on what is queued: read again, and the list now says nothing is.
        world.server.conversations = [conversation(id: "c-1")]
        await stream.push(turnEvent(.started))
        try await waitUntil { flow.unreadSentIds.isEmpty }
        #expect(world.server.reads(listPath).count == before + 2, "the turn began on it")
        // Each by the list's newest page alone: nothing behind it was asked for.
        #expect(world.server.reads(listPath).map(\.path).allSatisfy { $0 == listPath })
    }

    @Test("A conversation that has sunk behind the list's newest page is found on the pages behind it")
    func aConversationBehindTheNewestPage() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        // Two pages of newer conversations, and the conversation's is on the third.
        world.server.conversations = [conversation(id: "c-9")]
        world.server.conversationCursor = "page-2"
        world.server.conversationsByCursor["page-2"] = ([conversation(id: "c-8")], "page-3")
        world.server.conversationsByCursor["page-3"] = ([conversation(id: "c-1", unreadSentIds: ["v1-a"])], nil)

        await flow.refreshQueued()
        #expect(flow.unreadSentIds == ["v1-a"])
        #expect(world.server.reads(listPath).map(\.path) == [listPath, listPath + "&cursor=page-2", listPath + "&cursor=page-3"])
    }

    @Test("Past a thousand conversations it is not looked for: ten pages are read, and no more")
    func notLookedForPastAThousand() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        world.server.conversations = [conversation(id: "c-9")]
        world.server.conversationCursor = "page-2"
        for page in 2...12 {
            world.server.conversationsByCursor["page-\(page)"] = ([conversation(id: "c-\(page)")], "page-\(page + 1)")
        }

        await flow.refreshQueued()
        #expect(flow.unreadSentIds.isEmpty)
        let paths = world.server.reads(listPath).map(\.path)
        #expect(paths.count == 10, "\(paths)")
        #expect(paths.first == listPath && paths.last == listPath + "&cursor=page-10")
    }

    @Test("A reading of the list begun before another says nothing once that other has landed")
    func anOlderReadingSaysNothing() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        world.server.conversations = [conversation(id: "c-1", unreadSentIds: ["v1-a"])]

        // The older reading's page, held on the way back, says v1-a is queued.
        let held = ChatGate()
        world.server.holdNextListRead = held
        let older = Task { await flow.refreshQueued() }
        await held.waitUntilArrived()

        // The newer reading lands first, with a page that says nothing is.
        world.server.conversations = [conversation(id: "c-1")]
        await flow.refreshQueued()
        #expect(flow.unreadSentIds.isEmpty)

        await held.release()
        await older.value
        #expect(flow.unreadSentIds.isEmpty, "a page of a reading begun earlier is of no account")
    }

    @Test("A reading of the list that was on its way when the message was sent keeps its mark: that page could not have held it")
    func aReadingUnderWayKeepsWhatWasSent() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.first)
        try await waitUntil { flow.streamConnected }
        // The stream's first event is its snapshot: opening reads the list.
        world.server.conversations = [conversation(id: "c-1", unreadSentIds: ["v1-open"])]
        await stream.push(snapshotEvent())
        try await waitUntil { flow.unreadSentIds == ["v1-open"] }
        world.server.conversations = [conversation(id: "c-1")]

        // The turn begins, and the page its reading asks for is held on the way back.
        let held = ChatGate()
        world.server.holdNextListRead = held
        await stream.push(turnEvent(.started))
        try await waitUntil { flow.live.running && world.server.reads(listPath).count == 2 }
        _ = await flow.send("Ship it?")
        _ = await flow.send("And this")
        let sent = flow.echoes.map(\.id)
        #expect(sent.count == 2)
        #expect(flow.unreadSentIds == ["v1-open"] + sent, "marked at once, after what the list named, in the order sent")

        // The pages come back without them, as they could not have had them.
        await held.release()
        await stream.push(textEvent("Working"))
        try await waitUntil { flow.live.text == "Working" }
        #expect(flow.unreadSentIds == sent, "the page began before the sends: not the server's word that they are read")

        // The list's own reading, which cannot say when it began, keeps them, oldest first; one of
        // this flow's, begun after the sends, is the server's word.
        flow.follow(conversation(id: "c-1"))
        #expect(flow.unreadSentIds == sent, "the list's reading may have begun before the sends; the oldest is asked for first")
        await flow.refreshQueued()
        #expect(flow.unreadSentIds.isEmpty)
    }

    @Test("A step's end reads what is queued again while anything is marked, and reads nothing while nothing is")
    func aStepsEndReadsWhatIsQueued() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.start()
        defer { flow.stop() }
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.first)
        try await waitUntil { flow.streamConnected }
        // The stream's first event is its snapshot: opening reads the list.
        world.server.conversations = [conversation(id: "c-1", unreadSentIds: ["v1-open"])]
        await stream.push(snapshotEvent())
        try await waitUntil { flow.unreadSentIds == ["v1-open"] }
        world.server.conversations = [conversation(id: "c-1")]

        // Nothing is marked: a step's end has nothing to learn. The words after it are read once
        // the step's end is seen to, so they say no reading was begun.
        await stream.push(turnEvent(.started))
        try await waitUntil { flow.live.running && world.server.reads(listPath).count == 2 }
        await stream.push(stepEvent("Reading the notes", .started))
        await stream.push(stepEvent("Reading the notes", .ended, ok: true))
        await stream.push(textEvent("Working"))
        try await waitUntil { flow.live.text == "Working" }
        #expect(flow.live.steps.last?.ended == true)
        #expect(world.server.reads(listPath).count == 2, "nothing marked: nothing read")

        // Something is marked, and a step ends ("send now" interrupts the step for it): the server's word follows.
        flow.follow(conversation(id: "c-1", unreadSentIds: ["v1-a"]))
        await stream.push(stepEvent("Checking the build", .started))
        await stream.push(stepEvent("Checking the build", .ended, ok: false))
        try await waitUntil { world.server.reads(listPath).count == 3 }
        try await waitUntil { flow.unreadSentIds.isEmpty }
    }

    @Test("\"Send now\" asks for the oldest still queued with a key of its own, is taken as asked while the server lists it, and is over when it stops")
    func sendNow() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        let kept = personsMessage(["v1-a", "v1-b"], text: "Both")
        world.server.messages["c-1"] = [kept]
        try await flow.refreshNewest()
        world.server.conversations = [conversation(id: "c-1", unreadSentIds: ["v1-a", "v1-b"])]
        flow.follow(try #require(world.server.conversations.first))

        // Not marked: not asked for.
        await flow.sendNow(sentId: "v1-zz")
        #expect(world.server.answers("POST", sendNowPath).isEmpty)

        await flow.sendNow(sentId: "v1-a")
        let ask = try #require(world.server.answers("POST", sendNowPath).first)
        #expect(ask.path == "/api/v1/conversations/c-1/messages/v1-a/send-now")
        #expect(ask.idempotencyKey?.isEmpty == false, "a key of its own")
        #expect(ask.body == nil)
        #expect(flow.sendingNow == nil, "done")
        #expect(flow.sendNowFailure == nil)
        #expect(flow.askedToReadNow == ["v1-a"], "taken as asked, and the server still lists it")
        #expect(!flow.wasAskedToReadNow(kept), "the other sent id of the same message is not asked for yet")
        #expect(flow.queuedSentId(for: kept) == "v1-b", "the one asked for is not offered again; the next is")

        await flow.sendNow(sentId: "v1-b")
        let keys = world.server.answers("POST", sendNowPath).compactMap(\.idempotencyKey)
        #expect(keys.count == 2 && Set(keys).count == 2, "each ask with its own key")
        #expect(flow.wasAskedToReadNow(kept), "asked for all of it, and the server still lists it")
        #expect(flow.queuedSentId(for: kept) == nil, "nothing of it left to ask for")

        // Read, one after the other: the list stops naming each, and each is over.
        flow.follow(conversation(id: "c-1", unreadSentIds: ["v1-b"]))
        #expect(flow.unreadSentIds == ["v1-b"])
        flow.follow(conversation(id: "c-1"))
        #expect(flow.unreadSentIds.isEmpty && flow.askedToReadNow.isEmpty)
        #expect(!flow.wasAskedToReadNow(kept) && !flow.isUnread(kept))
        #expect(flow.queuedSentId(for: kept) == nil)
    }

    @Test("A refused \"send now\" is said by its message and it stays queued; the server's own 404 means it is no longer queued; any other 404 is a server without it")
    func sendNowRefusals() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        let kept = personsMessage(["v1-role", "v1-busy", "v1-gone", "v1-old", "v1-page"], text: "All of them")
        world.server.messages["c-1"] = [kept]
        try await flow.refreshNewest()
        let queued = ["v1-role", "v1-busy", "v1-gone", "v1-old", "v1-page"]
        flow.follow(conversation(id: "c-1", unreadSentIds: queued))

        world.server.sendNowRefusals["v1-role"] = (403, "api-role-needed")
        await flow.sendNow(sentId: "v1-role")
        #expect(flow.sendNowFailure == ConversationFlow.SendNowFailure(
            sentId: "v1-role", problem: .refused(code: "api-role-needed", message: "refused for the test", status: 403)
        ))
        #expect(flow.isUnread(kept), "still queued, so still marked")
        #expect(!flow.wasAskedToReadNow(kept))
        #expect(flow.queuedSentId(for: kept) == "v1-role", "to be asked again")

        world.server.sendNowRefusals["v1-busy"] = (429, "api-rate-limited")
        await flow.sendNow(sentId: "v1-busy")
        #expect(flow.sendNowFailure?.problem == .refused(code: "api-rate-limited", message: "refused for the test", status: 429))
        #expect(flow.sendNowFailure?.sentId == "v1-busy", "the one before is not kept")

        world.server.sendNowRefusals["v1-gone"] = (409, "api-idempotency-conflict")
        await flow.sendNow(sentId: "v1-gone")
        #expect(flow.sendNowFailure?.problem == .refused(code: "api-idempotency-conflict", message: "refused for the test", status: 409))

        // The server's own 404: read already, or never this person's to send. The mark goes; nothing is said.
        world.server.sendNowRefusals["v1-old"] = (404, "api-not-found")
        await flow.sendNow(sentId: "v1-old")
        #expect(!flow.unreadSentIds.contains("v1-old"))
        #expect(flow.sendNowFailure == nil)
        #expect(!flow.sendNowUnsupported)

        // Any other 404 is a server without the operation: not asked again, the marks staying.
        world.server.sendNowRefusals["v1-page"] = (404, "api-operation-unknown")
        await flow.sendNow(sentId: "v1-page")
        #expect(flow.sendNowUnsupported)
        #expect(flow.isUnread(kept), "it is still the server's word that the rest is queued")
        let asks = world.server.answers("POST", sendNowPath).count
        await flow.sendNow(sentId: "v1-role")
        #expect(world.server.answers("POST", sendNowPath).count == asks, "nothing is asked of it any more")
    }

    @Test("One \"send now\" at a time: a second ask while one is under way is dropped")
    func oneSendNowAtATime() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        flow.follow(conversation(id: "c-1", unreadSentIds: ["v1-a", "v1-b"]))

        let gate = ChatGate()
        world.server.holdNextAnswer = gate
        let first = Task { await flow.sendNow(sentId: "v1-a") }
        await gate.waitUntilArrived()
        #expect(flow.sendingNow == "v1-a")
        await flow.sendNow(sentId: "v1-b")
        #expect(world.server.answers("POST", sendNowPath).count == 1)

        await gate.release()
        await first.value
        #expect(flow.sendingNow == nil)
        #expect(flow.askedToReadNow == ["v1-a"])
        #expect(flow.unreadSentIds == ["v1-a", "v1-b"], "the list said nothing: an empty one names no conversation")
    }

    @Test("With no line, \"send now\" is said and nothing is taken as asked")
    func sendNowOffline() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        flow.follow(conversation(id: "c-1", unreadSentIds: ["v1-a"]))

        world.server.down = true
        await flow.sendNow(sentId: "v1-a")
        #expect(flow.sendNowFailure == ConversationFlow.SendNowFailure(sentId: "v1-a", problem: .offline))
        #expect(flow.askedToReadNow.isEmpty)
        #expect(flow.isUnread(personsMessage(["v1-a"], text: "Still")))
    }

    @Test("What the list stops naming while the ask is on its way is not taken as asked: it was read already")
    func notAskedForWhatWasReadMeanwhile() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        await flow.load()
        let kept = personsMessage(["v1-a"], text: "Read while asked for")
        world.server.messages["c-1"] = [kept]
        try await flow.refreshNewest()
        flow.follow(conversation(id: "c-1", unreadSentIds: ["v1-a"]))

        // The answer is held on the way back; meanwhile the list says it was read.
        let gate = ChatGate()
        world.server.holdNextAnswer = gate
        let asking = Task { await flow.sendNow(sentId: "v1-a") }
        await gate.waitUntilArrived()
        flow.follow(conversation(id: "c-1"))
        #expect(flow.unreadSentIds.isEmpty)

        await gate.release()
        await asking.value
        #expect(flow.askedToReadNow.isEmpty, "not asked for: it is not marked at all")
        #expect(!flow.wasAskedToReadNow(kept))
    }

    @Test("The record may have the message before its send is answered: by the sent id it names, and then no echo is added")
    func theRecordBeforeTheAnswer() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        world.server.messages["c-1"] = [message("m-0", "Looking into it")]
        await flow.load()

        // The send's answer is held on the way back; the record already shows the message.
        let gate = ChatGate()
        world.server.holdNextAnswer = gate
        let sending = Task { _ = await flow.send("Ship it?") }
        await gate.waitUntilArrived()
        let kept = personsMessage(["m-1"], text: "Ship it?", place: 2)
        world.server.messages["c-1"] = [message("m-0", "Looking into it"), kept]
        try await flow.refreshNewest()
        #expect(flow.messages.map(\.id) == ["m-0", kept.id])

        await gate.release()
        await sending.value
        #expect(flow.echoes.isEmpty, "the record's message stands for the send: nothing is shown twice")
        #expect(flow.messages.map(\.id) == ["m-0", kept.id])
    }
}
