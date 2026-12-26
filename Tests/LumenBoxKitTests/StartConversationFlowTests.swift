import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxHealth
@testable import LumenBoxContract
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// Scripted `/api/v1` server for in-app new conversation start tests (`POST /api/v1/conversations`,
/// idempotency replay, SSE initial streaming, and shared-conversation message attribution).
private final class StartConversationServer: StreamingTransport, @unchecked Sendable {
    struct StartRecord: Sendable {
        let idempotencyKey: String?
        let body: StartConversation
        let trace: String?
    }

    private let lock = NSLock()
    private var startLog: [StartRecord] = []
    private var byIdempotencyKey: [String: ConversationStarted] = [:]
    private var storedConversations: [Conversation] = []
    private var storedMessages: [String: [Message]] = [:]
    private var openedStreams: [String: [ScriptedStream]] = [:]
    private var nextMessageSeq = 0

    var down = false
    /// Scripted failure for the next `POST /api/v1/conversations` calls (FIFO); when empty, succeeds.
    var nextStartResponses: [TransportResponse] = []
    /// Optional gate to hold an in-flight `POST /api/v1/conversations` for duplicate-submit tests.
    var holdNextStart: ChatGate?
    /// Whether newly started conversations report `running: true`.
    var startAsRunning = true

    var startRequests: [StartRecord] {
        lock.withLock { startLog }
    }

    var uniqueDeliveries: Int {
        lock.withLock { byIdempotencyKey.count }
    }

    func setMessages(_ messages: [Message], for conversationId: String) {
        lock.withLock { storedMessages[conversationId] = messages }
    }

    func appendMessage(_ message: Message, for conversationId: String) {
        lock.withLock { storedMessages[conversationId, default: []].append(message) }
    }

    func streams(for conversationId: String) -> [ScriptedStream] {
        lock.withLock { openedStreams[conversationId] ?? [] }
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        if down { throw URLError(.notConnectedToInternet) }

        if request.method == "POST", request.path == "/api/v1/conversations" {
            let gate = lock.withLock { () -> ChatGate? in
                let g = holdNextStart
                holdNextStart = nil
                return g
            }
            if let gate {
                await gate.wait()
            }
            if down { throw URLError(.notConnectedToInternet) }

            let body = try JSONDecoder().decode(StartConversation.self, from: request.body ?? Data())
            lock.withLock {
                startLog.append(StartRecord(idempotencyKey: request.idempotencyKey, body: body, trace: request.sendTrace))
            }

            let scripted = lock.withLock { () -> TransportResponse? in
                guard !nextStartResponses.isEmpty else { return nil }
                return nextStartResponses.removeFirst()
            }
            if let scripted {
                return scripted
            }

            let key = request.idempotencyKey ?? body.clientMessageId
            let started: ConversationStarted = lock.withLock {
                if let existing = byIdempotencyKey[key] {
                    return existing
                }
                nextMessageSeq += 1
                let conversationId = "\(body.agentId):main"
                let messageId = "srv-msg-\(nextMessageSeq)"
                let acceptedAt = "2026-12-17T09:00:0\(nextMessageSeq)Z"
                let conversation = Conversation(
                    id: conversationId,
                    agentId: body.agentId,
                    agentName: "Ada",
                    kind: .known(.main),
                    title: "Ada",
                    updatedAt: acceptedAt,
                    running: startAsRunning,
                    canWrite: true
                )
                let sent = MessageSent(
                    messageId: messageId,
                    clientMessageId: body.clientMessageId,
                    conversationId: conversationId,
                    acceptedAt: acceptedAt
                )
                let result = ConversationStarted(conversation: conversation, sent: sent)
                byIdempotencyKey[key] = result
                storedConversations.removeAll { $0.id == conversationId }
                storedConversations.insert(conversation, at: 0)
                let record = Message(
                    id: "rec-\(nextMessageSeq)",
                    conversationId: conversationId,
                    kind: .known(.person),
                    at: acceptedAt,
                    text: body.text,
                    sentIds: [messageId]
                )
                storedMessages[conversationId, default: []].append(record)
                return result
            }
            return try jsonResponse(201, started)
        }

        if request.method == "GET", request.path.hasPrefix("/api/v1/changes") {
            return try jsonResponse(200, Changes(items: [], durableSeq: 0, hasMore: false, reset: false))
        }

        if request.method == "GET", request.path.hasPrefix("/api/v1/conversations?") {
            let items = lock.withLock { storedConversations }
            return try jsonResponse(200, ConversationPage(items: items, nextCursor: nil))
        }

        if request.method == "GET", request.path.hasPrefix("/api/v1/conversations/"),
           request.path.contains("/messages") {
            let id = conversationId(from: request.path, suffix: "/messages")
            let items = lock.withLock { storedMessages[id] ?? [] }
            return try jsonResponse(200, MessagePage(items: items, nextCursor: nil))
        }

        if request.method == "POST", request.path.hasSuffix("/read") {
            return TransportResponse(statusCode: 204, body: Data())
        }

        return TransportResponse(statusCode: 404, body: Data(envelope("api-not-found").utf8))
    }

    func openEvents(_ request: TransportRequest) async throws -> any ServerEventStream {
        if down { throw URLError(.notConnectedToInternet) }
        let stream = ScriptedStream()
        let id = conversationId(from: request.path, suffix: "/stream")
        lock.withLock { openedStreams[id, default: []].append(stream) }
        return stream
    }

    private func conversationId(from path: String, suffix: String) -> String {
        let trimmed = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let prefix = "/api/v1/conversations/"
        guard trimmed.hasPrefix(prefix), trimmed.hasSuffix(suffix) else { return "" }
        let raw = String(trimmed.dropFirst(prefix.count).dropLast(suffix.count))
        return raw.removingPercentEncoding ?? raw
    }

    private func jsonResponse<T: Encodable>(_ status: Int, _ value: T) throws -> TransportResponse {
        TransportResponse(statusCode: status, body: try JSONEncoder().encode(value))
    }
}

@Suite("In-app new conversation start", .timeLimit(.minutes(2)))
@MainActor
struct StartConversationFlowTests {
    private struct World {
        let server: StartConversationServer
        let store: InstallationStore
        let root: URL
    }

    private func makeWorld(kind: InstallationConnection.Kind = .organisation) throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        try store.addConnection(InstallationConnection(
            id: "org-acme",
            connId: "conn-acme",
            kind: kind,
            displayName: "Acme",
            serverOriginOrRelayURL: "https://box.example.net"
        ))
        return World(server: StartConversationServer(), store: store, root: root)
    }

    private func makeFlow(_ world: World) -> ConversationsFlow {
        let server = world.server
        return ConversationsFlow(
            connectionId: "org-acme",
            store: world.store,
            transportProvider: { server as any StreamingTransport },
            reconnectDelay: { _ in 0 },
            refreshDelay: { 0.02 }
        )
    }

    private func makeAgent(id: String = "ag-1", name: String = "Ada", boxId: String = "box-1") -> Agent {
        Agent(
            id: id,
            name: name,
            title: "Researcher",
            boxId: boxId,
            boxName: "Sandbox 1",
            teams: ["Core"],
            status: .known(.idle),
            isHome: false
        )
    }

    @Test func firstReplyRequiresTheOpeningQuestionAndAnAnswer() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let list = makeFlow(world)
        let fixture = JourneyFixture(world.root)
        list.journeys = fixture.store
        world.server.down = true
        _ = await list.startConversation(agentId: "ag-1", text: "private")
        let attempt = try #require(fixture.next)
        #expect(attempt.event == .firstReply)
        world.server.down = false
        guard case .started(let started) = await list.retryPendingStart(for: "ag-1") else {
            Issue.record("Expected queued opening to be accepted")
            return
        }
        let id = started.conversation.id
        let flow = list.conversation(id)
        world.server.appendMessage(Message(id: "aside", conversationId: id, kind: .known(.agent),
                                           text: "progress", aside: true), for: id)
        await flow.load()
        #expect(fixture.next?.result == nil)
        world.server.appendMessage(Message(id: "reply", conversationId: id, kind: .known(.agent), text: "answer"), for: id)
        try await flow.refreshNewest()
        #expect(fixture.next?.result == .success)
        #expect(fixture.next?.id == attempt.id)
        let data = try Data(contentsOf: world.root.appending(path: "journeys/journal"))
        let journal = String(decoding: data, as: UTF8.self)
        for value in ["private", "answer", id, started.sent.messageId, started.sent.clientMessageId] {
            #expect(!journal.contains(value))
        }
    }

    @Test("Zero-conversation member starts a conversation using StartConversation and idempotency key")
    func zeroConversationStart() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let list = makeFlow(world)

        await list.load()
        #expect(list.conversations.isEmpty)

        let outcome = await list.startConversation(agentId: "ag-1", text: "  Summarize Q4 metrics  ", canWrite: true)
        guard case .started(let started) = outcome else {
            Issue.record("expected .started, got \(outcome)")
            return
        }

        #expect(started.conversation.id == "ag-1:main")
        #expect(started.conversation.agentId == "ag-1")
        #expect(list.conversations.map(\.id) == ["ag-1:main"])
        #expect(list.cachedConversations().map(\.id) == ["ag-1:main"])
        #expect(list.pendingStarts.isEmpty)

        let sent = try #require(world.server.startRequests.first)
        #expect(world.server.startRequests.count == 1)
        #expect(sent.body.agentId == "ag-1")
        #expect(sent.body.text == "Summarize Q4 metrics")
        #expect(sent.idempotencyKey == sent.body.clientMessageId)
        #expect(sent.body.clientMessageId == started.sent.clientMessageId)

        let flow = list.conversation(started.conversation.id)
        #expect(flow.echoes.count == 1)
        #expect(flow.echoes[0].text == "Summarize Q4 metrics")
        #expect(flow.wasSentFromHere(flow.echoes[0]))
    }

    @Test("Identity and audience context before a conversation exists distinguishes personal, own sandbox, and shared org agent")
    func audienceContextBeforeStart() {
        let agent = makeAgent(id: "ag-1", name: "Ada", boxId: "box-dee")
        #expect(
            ConversationAudience.forStarting(installation: .personalMac, agent: agent, heldBoxIds: ["box-dee"])
                == .owner
        )
        #expect(
            ConversationAudience.forStarting(installation: .organisation, agent: agent, heldBoxIds: ["box-dee"])
                == .membersWithAccess(agentName: "Ada", inOwnBox: true)
        )
        #expect(
            ConversationAudience.forStarting(installation: .organisation, agent: agent, heldBoxIds: ["box-other"])
                == .membersWithAccess(agentName: "Ada", inOwnBox: false)
        )
        #expect(
            ConversationAudience.forStarting(installation: .organisation, agent: agent, heldBoxIds: nil)
                == .membersWithAccess(agentName: "Ada", inOwnBox: false)
        )
    }

    @Test("Empty/whitespace input and final server refusals fail cleanly without leaving queued actions")
    func emptyAndErrorStates() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let list = makeFlow(world)

        let empty = await list.startConversation(agentId: "ag-1", text: "   \n\t ", canWrite: true)
        #expect(empty == .failed(.wordsMissing))
        #expect(world.server.startRequests.isEmpty)
        #expect(list.pendingStarts.isEmpty)

        world.server.nextStartResponses = [
            TransportResponse(statusCode: 404, body: Data(envelope("api-not-found", message: "Agent not found").utf8)),
        ]
        let missing = await list.startConversation(agentId: "ag-missing", text: "Hello", canWrite: true)
        #expect(missing == .failed(.refused(code: "api-not-found", message: "Agent not found", status: 404)))
        #expect(list.pendingStarts.isEmpty)
        let offline = try world.store.offlineStore(forConnectionId: "org-acme")
        #expect(try offline.pendingOutboundActions().isEmpty)

        world.server.nextStartResponses = [
            TransportResponse(statusCode: 401, body: Data(envelope("access-removed", message: "Revoked").utf8)),
        ]
        let revoked = await list.startConversation(agentId: "ag-1", text: "Hello", canWrite: true)
        #expect(revoked == .failed(.accessRemoved))
        #expect(list.conversations.isEmpty)
        #expect(list.pendingStarts.isEmpty)
    }

    @Test("Read-only member restrictions block starting a conversation locally and handle 403 api-role-needed")
    func readOnlyMemberRestrictions() async throws {
        let viewer = Me(
            id: "vic",
            name: "Vic",
            role: .known(.viewer),
            credential: Credential(id: "c-vic", kind: .known(.device), label: "Vic's phone", scopes: ["chat:read", "chat:write"], createdAt: "2026-12-01T00:00:00Z", expiresAt: "2027-01-01T00:00:00Z")
        )
        let readOnlyDriver = Me(
            id: "sam",
            name: "Sam",
            role: .known(.driver),
            credential: Credential(id: "c-sam", kind: .known(.device), label: "Sam's phone", scopes: ["chat:read"], createdAt: "2026-12-01T00:00:00Z", expiresAt: "2027-01-01T00:00:00Z")
        )
        let writer = Me(
            id: "dee",
            name: "Dee",
            role: .known(.driver),
            credential: Credential(id: "c-dee", kind: .known(.device), label: "Dee's phone", scopes: ["chat:read", "chat:write"], createdAt: "2026-12-01T00:00:00Z", expiresAt: "2027-01-01T00:00:00Z")
        )
        let admin = Me(
            id: "roy",
            name: "Roy",
            role: .known(.admin),
            credential: Credential(id: "c-roy", kind: .known(.device), label: "Roy's phone", scopes: ["chat:read", "chat:write"], createdAt: "2026-12-01T00:00:00Z", expiresAt: "2027-01-01T00:00:00Z")
        )

        #expect(!viewer.canWriteConversations)
        #expect(!readOnlyDriver.canWriteConversations)
        #expect(writer.canWriteConversations)
        #expect(admin.canWriteConversations)

        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let list = makeFlow(world)

        let blocked = await list.startConversation(agentId: "ag-1", text: "Hello", canWrite: viewer.canWriteConversations)
        #expect(blocked == .failed(.notWritable))
        #expect(world.server.startRequests.isEmpty)
        #expect(list.pendingStarts.isEmpty)

        // Even if /me was not yet loaded and the request reached the server, a 403 role refusal is final.
        world.server.nextStartResponses = [
            TransportResponse(statusCode: 403, body: Data(envelope("api-role-needed", message: "Viewer cannot write").utf8)),
        ]
        let refused = await list.startConversation(agentId: "ag-1", text: "Hello", canWrite: true)
        #expect(refused == .failed(.refused(code: "api-role-needed", message: "Viewer cannot write", status: 403)))
        #expect(list.pendingStarts.isEmpty)
    }

    @Test("Initial text streaming works immediately after starting a new conversation")
    func initialTextStreaming() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let list = makeFlow(world)

        let outcome = await list.startConversation(agentId: "ag-1", text: "Draft the release notes", canWrite: true)
        guard case .started(let started) = outcome else {
            Issue.record("expected .started, got \(outcome)")
            return
        }

        let flow = list.conversation(started.conversation.id)
        await flow.start()
        defer { flow.stop() }

        try await waitUntil { !world.server.streams(for: started.conversation.id).isEmpty }
        let stream = try #require(world.server.streams(for: started.conversation.id).first)

        await stream.push(snapshotEvent(activeTurnId: "turn-1"))
        await stream.push(textEvent("Release ", turnId: "turn-1"))
        await stream.push(textEvent("notes ready.", turnId: "turn-1"))
        try await waitUntil { flow.live.text == "Release notes ready." }
        #expect(flow.live.running)
        #expect(flow.live.turnId == "turn-1")

        let reply = Message(
            id: "rec-agent-1",
            conversationId: started.conversation.id,
            kind: .known(.agent),
            at: "2026-12-17T09:00:05Z",
            text: "Release notes ready."
        )
        world.server.appendMessage(reply, for: started.conversation.id)
        await stream.push(turnEvent(.ended, turnId: "turn-1"))
        try await waitUntil { !flow.live.running && flow.messages.contains(where: { $0.id == "rec-agent-1" }) }
        #expect(flow.messages.last?.text == "Release notes ready.")
    }

    @Test("Duplicate submission while in-flight is rejected and sends only one POST")
    func duplicateSubmissionProtection() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let list = makeFlow(world)

        let gate = ChatGate()
        world.server.holdNextStart = gate

        let first = Task { await list.startConversation(agentId: "ag-1", text: "First send", canWrite: true) }
        try await gate.waitUntilArrived(within: .seconds(2))
        #expect(list.isStartingConversation(for: "ag-1"))

        let duplicate = await list.startConversation(agentId: "ag-1", text: "First send", canWrite: true)
        #expect(duplicate == .failed(.busy))

        await gate.release()
        let outcome = await first.value
        guard case .started = outcome else {
            Issue.record("expected first attempt to succeed, got \(outcome)")
            return
        }
        #expect(world.server.startRequests.count == 1)
        #expect(world.server.uniqueDeliveries == 1)
    }

    @Test("Reconnect and app restart replay a queued start under the exact same Idempotency-Key")
    func reconnectAndRestartRecovery() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let list = makeFlow(world)

        let fixture = JourneyFixture(world.root)
        fixture.trace()
        list.journeys = fixture.store
        // First attempt hits a transient 503: stays queued durably.
        world.server.nextStartResponses = [
            TransportResponse(statusCode: 503, body: Data(envelope("unavailable", message: "Try again").utf8)),
        ]
        let queued = await list.startConversation(agentId: "ag-1", text: "Survive restart", canWrite: true)
        guard case .queued(let pending) = queued else {
            Issue.record("expected .queued, got \(queued)")
            return
        }
        #expect(pending.state == .queued)
        #expect(list.pendingStart(for: "ag-1")?.id == pending.id)

        // Simulate app restart: brand new ConversationsFlow on the same InstallationStore.
        let relaunched = makeFlow(world)
        relaunched.journeys = fixture.store
        let restored = try #require(relaunched.pendingStart(for: "ag-1"))
        #expect(restored.id == pending.id)
        #expect(restored.text == "Survive restart")
        #expect(restored.state == .queued)

        // Reconnect triggers load() -> flushPendingStarts() under the exact same clientMessageId / Idempotency-Key.
        await relaunched.load()
        #expect(relaunched.pendingStarts.isEmpty)
        #expect(relaunched.conversations.map(\.id) == ["ag-1:main"])

        #expect(world.server.startRequests.count == 2)
        let trace = try #require(world.server.startRequests[0].trace)
        #expect(world.server.startRequests[1].trace == trace)
        #expect(world.server.startRequests[0].idempotencyKey == pending.id)
        #expect(world.server.startRequests[1].idempotencyKey == pending.id)
        #expect(world.server.startRequests[0].body.clientMessageId == pending.id)
        #expect(world.server.startRequests[1].body.clientMessageId == pending.id)
        #expect(world.server.uniqueDeliveries == 1)

        // Attribution for the opening message also survives the restart replay.
        let flow = relaunched.conversation("ag-1:main")
        await flow.load()
        let opening = try #require(flow.messages.first)
        #expect(flow.wasSentFromHere(opening))
        #expect(MessageSpeaker.of(opening, on: .organisation, sentFromHere: flow.wasSentFromHere(opening)) == .me)
    }

    @Test("Own opening message vs colleague message attribution in a newly started shared conversation")
    func ownVsColleagueAttribution() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let list = makeFlow(world)

        let outcome = await list.startConversation(agentId: "ag-1", text: "Dee's opening note", canWrite: true)
        guard case .started(let started) = outcome else {
            Issue.record("expected .started, got \(outcome)")
            return
        }

        let colleague = Message(
            id: "rec-colleague-1",
            conversationId: started.conversation.id,
            kind: .known(.person),
            at: "2026-12-17T09:01:00Z",
            text: "Roy's follow-up",
            sentIds: ["roy-msg-99"]
        )
        world.server.appendMessage(colleague, for: started.conversation.id)

        let flow = list.conversation(started.conversation.id)
        await flow.load()

        let mine = try #require(flow.messages.first { $0.text == "Dee's opening note" })
        let theirs = try #require(flow.messages.first { $0.id == "rec-colleague-1" })

        #expect(flow.wasSentFromHere(mine))
        #expect(!flow.wasSentFromHere(theirs))
        #expect(MessageSpeaker.of(mine, on: .organisation, sentFromHere: flow.wasSentFromHere(mine)) == .me)
        #expect(MessageSpeaker.of(theirs, on: .organisation, sentFromHere: flow.wasSentFromHere(theirs)) == .member)

        // Fresh flow after restart still distinguishes own opening message from colleague message.
        let relaunched = makeFlow(world)
        let relaunchedFlow = relaunched.conversation(started.conversation.id)
        await relaunchedFlow.load()
        let mineAfterRestart = try #require(relaunchedFlow.messages.first { $0.text == "Dee's opening note" })
        let theirsAfterRestart = try #require(relaunchedFlow.messages.first { $0.id == "rec-colleague-1" })
        #expect(relaunchedFlow.wasSentFromHere(mineAfterRestart))
        #expect(!relaunchedFlow.wasSentFromHere(theirsAfterRestart))
        #expect(MessageSpeaker.of(mineAfterRestart, on: .organisation, sentFromHere: relaunchedFlow.wasSentFromHere(mineAfterRestart)) == .me)
        #expect(MessageSpeaker.of(theirsAfterRestart, on: .organisation, sentFromHere: relaunchedFlow.wasSentFromHere(theirsAfterRestart)) == .member)
    }

    @Test("Final refusal on retry or automatic replay records failedStart so the sender can recover their text")
    func refusedReplayPreservesTextForRecovery() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let list = makeFlow(world)

        world.server.nextStartResponses = [
            TransportResponse(statusCode: 503, body: Data(envelope("unavailable", message: "Try again").utf8)),
            TransportResponse(statusCode: 403, body: Data(envelope("api-role-needed", message: "Viewer cannot write").utf8)),
        ]

        let queued = await list.startConversation(agentId: "ag-1", text: "Important opening draft", canWrite: true)
        guard case .queued = queued else {
            Issue.record("expected .queued, got \(queued)")
            return
        }

        await list.flushPendingStarts()
        #expect(list.pendingStarts.isEmpty)
        let failure = try #require(list.failedStart(for: "ag-1"))
        #expect(failure.text == "Important opening draft")
        #expect(failure.problem == .refused(code: "api-role-needed", message: "Viewer cannot write", status: 403))

        list.clearFailedStart(for: "ag-1")
        #expect(list.failedStart(for: "ag-1") == nil)
    }

    @Test("Discarding a queued start while another start is flushing skips the discarded agent")
    func discardedStartIsNotReplayedMidFlush() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let list = makeFlow(world)

        world.server.nextStartResponses = [
            TransportResponse(statusCode: 503, body: Data(envelope("unavailable").utf8)),
            TransportResponse(statusCode: 503, body: Data(envelope("unavailable").utf8)),
        ]
        _ = await list.startConversation(agentId: "ag-1", text: "Keep me", canWrite: true)
        _ = await list.startConversation(agentId: "ag-2", text: "Discard me", canWrite: true)
        #expect(list.pendingStarts.count == 2)

        let gate = ChatGate()
        world.server.holdNextStart = gate
        let flushTask = Task { await list.flushPendingStarts() }
        try await gate.waitUntilArrived(within: .seconds(2))

        // Discard ag-2 while ag-1 is in flight.
        list.discardPendingStart(for: "ag-2")
        await gate.release()
        await flushTask.value

        #expect(list.conversations.map(\.agentId) == ["ag-1"])
        #expect(list.pendingStarts.isEmpty)
        // ag-2 was only sent during the initial 503 attempt, never replayed after discard.
        let ag2Requests = world.server.startRequests.filter { $0.body.agentId == "ag-2" }
        #expect(ag2Requests.count == 1)
    }
}
