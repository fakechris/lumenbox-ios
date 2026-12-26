import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxHealth
@testable import LumenBoxContract
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// A scripted `/api/v1` for what shares ask of it: the list of an agent's conversations, uploads,
/// the opening of a conversation, and a message in one. What was asked, in order, is kept.
private final class ShareServer: APITransport, @unchecked Sendable {
    typealias Refusal = (status: Int, code: String, message: String)

    private let lock = NSLock()
    private var keptRequests: [TransportRequest] = []
    private var keptRefusals: [String: Refusal] = [:]
    private var numbered = 0
    private var uploaded = 0

    /// What `GET /conversations` answers.
    var conversations: [Conversation] = []
    /// The cursor the first page ends with, and the pages behind cursors.
    var conversationCursor: String?
    var conversationsByCursor: [String: ConversationPage] = [:]
    /// Agents the server knows nothing of.
    var missing: Set<String> = []
    var down = false

    var requests: [TransportRequest] { lock.withLock { keptRequests } }

    /// By the start of the path; where more than one fits, the longest.
    var refusals: [String: Refusal] {
        get { lock.withLock { keptRefusals } }
        set { lock.withLock { keptRefusals = newValue } }
    }
    /// Of an answer asked for with a method, by its path without the query.
    var answersRefused: [(method: String, path: String, refusal: Refusal)] = []

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        if down { throw URLError(.notConnectedToInternet) }
        lock.withLock { keptRequests.append(request) }
        if let start = refusals.keys.filter({ request.path.hasPrefix($0) }).max(by: { $0.count < $1.count }),
           let refusal = refusals[start] {
            return Self.refused(refusal)
        }
        if let refusal = answersRefused.first(where: {
            $0.method == request.method && $0.path == request.path.split(separator: "?").first.map(String.init)
        })?.refusal {
            return Self.refused(refusal)
        }
        do {
            return try respond(request)
        } catch {
            return Self.refused((400, "api-param-invalid", "A parameter has a value the operation does not take."))
        }
    }

    private func respond(_ request: TransportRequest) throws -> TransportResponse {
        let pieces = request.path.split(separator: "?", maxSplits: 1)
        let route = String(pieces[0])
        let query = pieces.count > 1 ? Self.query(String(pieces[1])) : [:]
        let encoder = JSONEncoder()
        func json<T: Encodable>(_ value: T) -> TransportResponse {
            TransportResponse(statusCode: 200, body: (try? encoder.encode(value)) ?? Data())
        }
        func number() -> Int { lock.withLock { numbered += 1; return numbered } }
        let prefix = "/api/v1/conversations/"

        switch (request.method, route) {
        case ("GET", "/api/v1/conversations"):
            let agentId = query["agentId"] ?? ""
            if missing.contains(agentId) { return Self.refused((404, "api-not-found", "No such resource")) }
            if let cursor = query["cursor"] {
                guard let page = conversationsByCursor[cursor] else { return Self.refused((400, "api-cursor-invalid", "The cursor is not one this list gave")) }
                return json(page)
            }
            return json(ConversationPage(items: conversations.filter { $0.agentId == agentId }, nextCursor: conversationCursor))
        case ("POST", "/api/v1/uploads"):
            let id = lock.withLock { uploaded += 1; return uploaded }
            return json(Upload(
                id: "u-\(id)", conversationId: query["conversationId"] ?? "", name: query["name"] ?? "",
                mimeType: request.headers["content-type"] ?? "", kind: .known(.file),
                sizeBytes: Int64(request.body?.count ?? 0), expiresAt: "2026-12-15T12:00:00Z"
            ))
        case ("POST", "/api/v1/conversations"):
            let start = try JSONDecoder().decode(StartConversation.self, from: request.body ?? Data())
            if missing.contains(start.agentId) { return Self.refused((404, "api-not-found", "No such resource")) }
            let conversation = Conversation(
                id: "c-opened", agentId: start.agentId, agentName: "Researcher", kind: .known(.main),
                title: "Researcher", running: false, canWrite: true
            )
            let sent = MessageSent(
                messageId: "m-\(number())", clientMessageId: start.clientMessageId, conversationId: "c-opened",
                acceptedAt: "2026-12-14T12:00:00Z"
            )
            let body = "{\"conversation\":" + String(decoding: try encoder.encode(conversation), as: UTF8.self)
                + ",\"sent\":" + String(decoding: try encoder.encode(sent), as: UTF8.self) + "}"
            return TransportResponse(statusCode: 200, body: Data(body.utf8))
        case ("POST", let route) where route.hasPrefix(prefix) && route.hasSuffix("/messages"):
            let conversationId = String(route.dropFirst(prefix.count).dropLast("/messages".count))
            let message = try JSONDecoder().decode(SendMessage.self, from: request.body ?? Data())
            return json(MessageSent(
                messageId: "m-\(number())", clientMessageId: message.clientMessageId, conversationId: conversationId,
                acceptedAt: "2026-12-14T12:00:00Z"
            ))
        default:
            return Self.refused((404, "api-not-found", "No such resource, or none the credential may read"))
        }
    }

    private static func refused(_ refusal: Refusal) -> TransportResponse {
        let body = (try? JSONSerialization.data(withJSONObject: ["code": refusal.code, "error": refusal.message, "requestId": "r-1"])) ?? Data()
        return TransportResponse(statusCode: refusal.status, body: body)
    }

    private static func query(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { String($0).removingPercentEncoding ?? String($0) }
            if parts.count == 2 { out[parts[0]] = parts[1] }
        }
        return out
    }
}

/// The shares the sheet put in, sent by the app (`INV-3048`): to an agent as one message in its own
/// conversation, the files uploaded first and what was shared put before the words; to a
/// conversation the person picked as one message there; what cannot go now waits, with everything
/// behind it; what is refused for good is taken away and said.
@Suite("The share outbox") struct ShareOutboxTests {
    private struct World {
        let root: URL
        let store: InstallationStore
        let server: ShareServer
    }

    private typealias Share = (record: ShareRecord, staged: [(slot: Int, bytes: String)])

    private let researcher = ShareTarget.agent(id: "agent-1", name: "Researcher")
    private let material = ShareMaterial(sourceApp: "Safari", title: "A page", url: "https://example.net/a", text: nil)

    private func makeWorld() throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        try store.addConnection(InstallationConnection(
            id: "org-acme", connId: "conn-acme", kind: .organisation,
            displayName: "Acme", serverOriginOrRelayURL: "https://acme.example.net"
        ))
        return World(root: root, store: store, server: ShareServer())
    }

    private func flow(_ world: World) -> ShareOutboxFlow {
        ShareOutboxFlow(
            connectionId: "org-acme", store: world.store, transportProvider: { world.server as any APITransport },
            openingWords: "看看这些文件"
        )
    }

    private func queue(_ world: World) throws -> ShareQueue {
        ShareQueue(store: try world.store.offlineStore(forConnectionId: "org-acme"))
    }

    /// A share as the sheet puts it in, under the session that stands: `files` by name, type and
    /// bytes.
    private func share(
        _ world: World, _ id: String = "s-1", to target: ShareTarget? = nil, words: String = "帮我总结",
        material what: ShareMaterial? = nil, files: [(String, String, String)] = [], ofAnotherSession: Bool = false,
        sent: Bool = false
    ) -> Share {
        var record = ShareRecord(
            id: id, target: target ?? researcher, words: words, material: what ?? material,
            files: files.enumerated().map { ShareFile(name: $1.0, mimeType: $1.1, byteCount: $1.2.utf8.count, slot: $0) },
            notices: [], clientMessageId: "client-" + id, fileMessageId: "files-" + id,
            sessionID: ofAnotherSession ? UUID() : session(world), at: Date(timeIntervalSince1970: Double(Int(id.suffix(1)) ?? 0))
        )
        if sent { record.sentAt = Date(timeIntervalSince1970: 1) }
        return (record, files.enumerated().map { (slot: $0, bytes: $1.2) })
    }

    @discardableResult
    private func put(_ world: World, _ share: Share) throws -> ShareQueue {
        let queue = try queue(world)
        for file in share.staged {
            let url = world.root.appendingPathComponent("handed-" + UUID().uuidString)
            try Data(file.bytes.utf8).write(to: url)
            _ = try queue.stage(share.record.id, slot: file.slot, from: url)
        }
        try queue.commit(share.record)
        return queue
    }

    private func session(_ world: World) -> UUID? {
        world.store.connection(byId: "org-acme")?.installationSessionID
    }

    /// What was asked, as `METHOD /path` without the query.
    private func asked(_ world: World) -> [String] {
        world.server.requests.map { request in
            "\(request.method) \(request.path.split(separator: "?").first.map(String.init) ?? "")"
        }
    }

    private func opening(_ request: TransportRequest) throws -> StartConversation {
        try JSONDecoder().decode(StartConversation.self, from: request.body ?? Data())
    }

    private func message(_ request: TransportRequest) throws -> SendMessage {
        try JSONDecoder().decode(SendMessage.self, from: request.body ?? Data())
    }

    private func conversation(_ id: String, agent: String, kind: Conversation.Kind = .main, canWrite: Bool = true) -> Conversation {
        Conversation(
            id: id, agentId: agent, agentName: "Researcher", kind: .known(kind), title: "Researcher",
            running: false, canWrite: canWrite
        )
    }

    private func shareDirectory(_ world: World, _ id: String) -> URL {
        world.root.appendingPathComponent("org-acme/shared/" + id)
    }

    @Test func importWaitsForAcceptanceAcrossOfflineRetry() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let fixture = JourneyFixture(world.root)
        var item = share(world)
        item.record.journeyID = fixture.store.begin(.share)
        try put(world, item)
        let sender = ShareOutboxFlow(
            connectionId: "org-acme", store: world.store, transportProvider: { world.server as any APITransport },
            openingWords: "open", journeys: fixture.store
        )
        world.server.down = true
        _ = await sender.send()
        #expect(fixture.next?.result == nil)
        world.server.down = false
        _ = await sender.send()
        #expect(fixture.next?.result == .success)
        #expect(fixture.next?.id == item.record.journeyID)
    }

    // MARK: - To an agent

    @Test("To an agent, a share is one message in its own conversation: what was shared before the person's words, asked for once")
    func toAnAgentWithoutFiles() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let queue = try put(world, share(world))
        let came = await flow(world).send()
        #expect(came == ShareOutboxReport(sent: 1, sentTo: [researcher]))
        #expect(asked(world) == ["POST /api/v1/conversations"])
        let request = try #require(world.server.requests.first)
        #expect(request.idempotencyKey == "client-s-1")
        #expect(try opening(request) == StartConversation(
            clientMessageId: "client-s-1", agentId: "agent-1", text: "帮我总结", attachmentIds: nil,
            forwardedContext: ForwardedContext(sourceApp: "Safari", title: "A page", url: "https://example.net/a", records: nil)
        ))
        #expect(try queue.pending().isEmpty)
    }

    @Test("With files, they are uploaded to the agent's own conversation first — the one this phone may write in — and go with the one message")
    func filesIntoTheAgentsOwn() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [
            conversation("c-chat", agent: "agent-1", kind: .chat), conversation("c-main", agent: "agent-1"),
            conversation("c-other", agent: "agent-2"),
        ]
        let queue = try put(world, share(world, files: [("photo.png", "image/png", "png-bytes"), ("Holiday.pdf", "application/pdf", "pdf-bytes")]))
        #expect(await flow(world).send() == ShareOutboxReport(sent: 1, sentTo: [researcher]))

        #expect(asked(world) == [
            "GET /api/v1/conversations", "POST /api/v1/uploads", "POST /api/v1/uploads", "POST /api/v1/conversations",
        ])
        #expect(world.server.requests[0].path == "/api/v1/conversations?agentId=agent-1&limit=100")
        #expect(world.server.requests[1].path == "/api/v1/uploads?conversationId=c-main&name=photo.png")
        #expect(world.server.requests[1].headers["content-type"] == "image/png")
        #expect(world.server.requests[1].body == Data("png-bytes".utf8))
        // Kept across tries, so that a try again is answered with the same uploads and the message is the same one.
        #expect(world.server.requests[1].idempotencyKey == "up_s-1_0")
        #expect(world.server.requests[2].idempotencyKey == "up_s-1_1")
        #expect(world.server.requests[2].path == "/api/v1/uploads?conversationId=c-main&name=Holiday.pdf")
        #expect(try opening(world.server.requests[3]) == StartConversation(
            clientMessageId: "client-s-1", agentId: "agent-1", text: "帮我总结", attachmentIds: ["u-1", "u-2"],
            forwardedContext: ForwardedContext(sourceApp: "Safari", title: "A page", url: "https://example.net/a", records: nil)
        ))
        #expect(try queue.pending().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: shareDirectory(world, "s-1").path))
    }

    @Test("An agent with no conversation of its own yet: the words open it, and the files follow as the next message")
    func agentWithNoConversationYet() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation("c-chat", agent: "agent-1", kind: .chat)]
        try put(world, share(world, files: [("photo.png", "image/png", "png-bytes")]))
        #expect(await flow(world).send() == ShareOutboxReport(sent: 1, sentTo: [researcher]))

        #expect(asked(world) == [
            "GET /api/v1/conversations", "POST /api/v1/conversations", "POST /api/v1/uploads",
            "POST /api/v1/conversations/c-opened/messages",
        ])
        #expect(try opening(world.server.requests[1]).text == "帮我总结")
        #expect(try opening(world.server.requests[1]).attachmentIds == nil)
        #expect(world.server.requests[2].path == "/api/v1/uploads?conversationId=c-opened&name=photo.png")
        let last = world.server.requests[3]
        #expect(last.idempotencyKey == "files-s-1")
        #expect(try message(last) == SendMessage(clientMessageId: "files-s-1", text: "", attachmentIds: ["u-1"]))
    }

    @Test func splitShareTracesOnlyTheTwoMessagesAndReusesTheRetry() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let fixture = JourneyFixture(world.root)
        fixture.trace()
        let item = share(world, files: [("photo.png", "image/png", "png-bytes")])
        fixture.store.submitted(item.record.clientMessageId)
        fixture.store.submitted(item.record.fileMessageId)
        try put(world, item)
        let sender = ShareOutboxFlow(
            connectionId: "org-acme", store: world.store, transportProvider: { world.server as any APITransport },
            openingWords: "open", journeys: fixture.store
        )
        world.server.refusals = ["/api/v1/conversations/c-opened/messages": (503, "unavailable", "Try again")]
        _ = await sender.send()
        world.server.refusals = [:]
        #expect(await sender.send()?.sent == 1)
        let traced = world.server.requests.filter { $0.sendTrace != nil }
        #expect(traced.compactMap(\.idempotencyKey) == ["client-s-1", "files-s-1", "files-s-1"])
        try #require(traced.count == 3)
        #expect(traced[0].sendTrace != traced[1].sendTrace)
        #expect(traced[1].sendTrace == traced[2].sendTrace)
    }

    @Test("Where the person wrote nothing and nothing was shared to open with, the app's own words open it")
    func openingWords() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        try put(world, share(world, words: "", material: ShareMaterial(), files: [("photo.png", "image/png", "png-bytes")]))
        #expect(await flow(world).send()?.sent == 1)
        #expect(asked(world).dropFirst().first == "POST /api/v1/conversations")
        #expect(try opening(world.server.requests[1]) == StartConversation(
            clientMessageId: "client-s-1", agentId: "agent-1", text: "看看这些文件", attachmentIds: nil, forwardedContext: nil
        ))
    }

    @Test("A conversation the phone may not write in is not taken for the agent's own: one is opened instead")
    func notWritableIsNotItsOwn() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = [conversation("c-main", agent: "agent-1", canWrite: false)]
        try put(world, share(world, files: [("photo.png", "image/png", "png-bytes")]))
        #expect(await flow(world).send()?.sent == 1)
        #expect(asked(world).dropFirst() == [
            "POST /api/v1/conversations", "POST /api/v1/uploads", "POST /api/v1/conversations/c-opened/messages",
        ])
    }

    // MARK: - To a conversation the person picked

    @Test("To a conversation the person picked: its files uploaded to it, then one message with the words and what was shared as one text")
    func toAConversation() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let queue = try put(world, share(world, to: .conversation(id: "c-7", title: "Tuesday's launch"), files: [("photo.png", "image/png", "png-bytes")]))
        #expect(await flow(world).send() == ShareOutboxReport(sent: 1, sentTo: [.conversation(id: "c-7", title: "Tuesday's launch")]))

        #expect(asked(world) == ["POST /api/v1/uploads", "POST /api/v1/conversations/c-7/messages"])
        #expect(world.server.requests[0].path == "/api/v1/uploads?conversationId=c-7&name=photo.png")
        let last = world.server.requests[1]
        #expect(last.idempotencyKey == "client-s-1")
        #expect(try message(last) == SendMessage(
            clientMessageId: "client-s-1", text: "帮我总结\n\nA page\nhttps://example.net/a", attachmentIds: ["u-1"]
        ))
        #expect(try queue.pending().isEmpty)
    }

    // MARK: - What waits

    @Test("A stop between the opening and the files: the conversation it made is written down, and the next sending does not open another")
    func stoppedAfterTheOpening() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let queue = try put(world, share(world, files: [("photo.png", "image/png", "png-bytes"), ("notes.pdf", "application/pdf", "pdf-bytes")]))
        world.server.refusals["/api/v1/uploads"] = (503, "box-not-running", "The box is not running")

        #expect(await flow(world).send() == nil)
        #expect(try queue.pending().first?.openedConversationId == "c-opened")
        #expect(asked(world) == ["GET /api/v1/conversations", "POST /api/v1/conversations", "POST /api/v1/uploads"])

        // The files again under the keys they were asked by, so that the message is the same one.
        #expect(world.server.requests[2].idempotencyKey == "up_s-1_0")

        world.server.refusals = [:]
        #expect(await flow(world).send() == ShareOutboxReport(sent: 1, sentTo: [researcher]))
        #expect(asked(world) == [
            "GET /api/v1/conversations", "POST /api/v1/conversations", "POST /api/v1/uploads",
            "POST /api/v1/uploads", "POST /api/v1/uploads", "POST /api/v1/conversations/c-opened/messages",
        ])
        #expect(world.server.requests[3].idempotencyKey == "up_s-1_0")
        #expect(world.server.requests[4].idempotencyKey == "up_s-1_1")
        #expect(try queue.pending().isEmpty)
    }

    @Test("A share whose id is very short still uploads under keys the contract takes: eight characters at least, and the same ones again")
    func shortShareId() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        try put(world, share(world, "a", files: [("photo.png", "image/png", "png-bytes"), ("Holiday.pdf", "application/pdf", "pdf-bytes")]))

        #expect(await flow(world).send() == ShareOutboxReport(sent: 1, sentTo: [researcher]))
        // `up_a_0` is six: made eight.
        #expect(world.server.requests.filter { $0.path.hasPrefix("/api/v1/uploads") }.map(\.idempotencyKey) == ["up_a_0..", "up_a_1.."])
        #expect(ShareOutboxFlow.uploadKey(shareId: "ab", slot: 1) == "up_ab_1.")

        // A key that is eight already is left as it was.
        #expect(ShareOutboxFlow.uploadKey(shareId: "s-1", slot: 0) == "up_s-1_0")
        #expect(ShareOutboxFlow.uploadKey(shareId: "ab", slot: 12) == "up_ab_12")
    }

    @Test("The opening is written down before it is asked for")
    func openingWrittenDownFirst() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let queue = try put(world, share(world, files: [("photo.png", "image/png", "png-bytes")]))
        // The opening itself is refused for now; the list before it answers.
        world.server.answersRefused = [(method: "POST", path: "/api/v1/conversations", refusal: (503, "box-not-running", ""))]
        #expect(await flow(world).send() == nil)
        #expect(try queue.pending().first?.opening == ShareOpening(text: "帮我总结"))
    }

    @Test("An opening asked for before, whose conversation was not written down, is asked for again word for word — not chosen again from the list")
    func openingAskedForAgain() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        // The list has known the agent's own conversation since the opening was asked for.
        world.server.conversations = [conversation("c-opened", agent: "agent-1")]
        var share = share(world, files: [("photo.png", "image/png", "png-bytes")])
        share.record.opening = ShareOpening(text: "Earlier words")
        try put(world, share)
        #expect(await flow(world).send() == ShareOutboxReport(sent: 1, sentTo: [researcher]))

        // The words-only opening again under the same key — the list is not even read — not a
        // message with the files in it.
        #expect(asked(world) == [
            "POST /api/v1/conversations", "POST /api/v1/uploads", "POST /api/v1/conversations/c-opened/messages",
        ])
        let again = try opening(world.server.requests[0])
        #expect(again.text == "Earlier words")
        #expect(again.attachmentIds == nil)
        #expect(world.server.requests[0].idempotencyKey == "client-s-1")
        #expect(try message(world.server.requests[2]) == SendMessage(clientMessageId: "files-s-1", text: "", attachmentIds: ["u-1"]))
        #expect(try queue(world).pending().isEmpty)
    }

    @Test("An agent's own conversation may be past the first page of its list: read on until it is found")
    func ownPastTheFirstPage() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversations = (0..<100).map { conversation("c-chat-\($0)", agent: "agent-1", kind: .chat) }
        world.server.conversationCursor = "page-2"
        world.server.conversationsByCursor["page-2"] = ConversationPage(
            items: [conversation("c-main", agent: "agent-1"), conversation("c-chat-100", agent: "agent-1", kind: .chat)],
            nextCursor: "page-3"
        )
        try put(world, share(world, files: [("photo.png", "image/png", "png-bytes")]))
        #expect(await flow(world).send() == ShareOutboxReport(sent: 1, sentTo: [researcher]))

        #expect(asked(world) == [
            "GET /api/v1/conversations", "GET /api/v1/conversations", "POST /api/v1/uploads", "POST /api/v1/conversations",
        ])
        #expect(world.server.requests[1].path == "/api/v1/conversations?agentId=agent-1&limit=100&cursor=page-2")
        #expect(world.server.requests[2].path == "/api/v1/uploads?conversationId=c-main&name=photo.png")
    }

    @Test("No conversation of its own in five pages: opened by the words, as one with none")
    func noOwnInFivePages() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.conversationCursor = "p1"
        for n in 1...8 { world.server.conversationsByCursor["p\(n)"] = ConversationPage(items: [], nextCursor: "p\(n + 1)") }
        try put(world, share(world, files: [("photo.png", "image/png", "png-bytes")]))
        #expect(await flow(world).send()?.sent == 1)
        #expect(world.server.requests.filter { $0.method == "GET" }.count == 5)
        #expect(asked(world).dropFirst(5).first == "POST /api/v1/conversations")
    }

    @Test("What cannot go now waits for the next sending, and nothing is said of it")
    func waitsForTheNextSending() async throws {
        let refusals: [(String, ShareServer.Refusal)] = [
            ("not running", (503, "box-not-running", "")), ("limited", (429, "api-rate-limited", "")),
            ("failed", (500, "api-internal", "")), ("timed out", (504, "http-504", "")),
        ]
        for (named, refusal) in refusals {
            let world = try makeWorld()
            defer { try? FileManager.default.removeItem(at: world.root) }
            let queue = try put(world, share(world))
            world.server.refusals["/api/v1/conversations"] = refusal
            #expect(await flow(world).send() == nil, "\(named)")
            #expect(try queue.pending().count == 1, "\(named)")

            world.server.refusals = [:]
            #expect(await flow(world).send()?.sent == 1, "\(named)")
        }
    }

    @Test("Nothing to reach: everything waits, and nothing behind a waiting share is asked for")
    func offline() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let queue = try put(world, share(world))
        try put(world, share(world, "s-2"))
        world.server.down = true
        #expect(await flow(world).send() == nil)
        #expect(try queue.pending().map(\.id) == ["s-1", "s-2"])
        #expect(world.server.requests.isEmpty)

        world.server.down = false
        let came = try #require(await flow(world).send())
        #expect(came.sent == 2)
        // What each was sent to, oldest first: the agents among them are what the system is told of.
        #expect(came.sentTo == [researcher, researcher])
        #expect(try queue.pending().isEmpty)
    }

    @Test("Nothing behind a share that waits is asked for")
    func nothingBehindAWaitingShare() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let queue = try put(world, share(world, "s-1", files: [("photo.png", "image/png", "png-bytes")]))
        try put(world, share(world, "s-2", to: .conversation(id: "c-7", title: "Tuesday's launch")))
        world.server.refusals["/api/v1/conversations?agentId=agent-1"] = (503, "box-not-running", "")

        #expect(await flow(world).send() == nil)
        #expect(world.server.requests.map(\.path) == ["/api/v1/conversations?agentId=agent-1&limit=100"])
        #expect(try queue.pending().map(\.id) == ["s-1", "s-2"])
    }

    // MARK: - What is taken away

    @Test("An agent the server knows nothing of: taken away and said, and what is behind it still goes")
    func gone() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let queue = try put(world, share(world, "s-1", to: .agent(id: "agent-9", name: "Ghost")))
        try put(world, share(world, "s-2"))
        world.server.missing = ["agent-9"]
        #expect(await flow(world).send() == ShareOutboxReport(
            sent: 1, sentTo: [researcher], undelivered: [ShareOutboxReport.Undelivered(target: "Ghost", reason: .gone)]
        ))
        #expect(try queue.pending().isEmpty)
    }

    @Test("Refused for good by its code: taken away, and the code said")
    func refusedForGood() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let queue = try put(world, share(world))
        world.server.refusals["/api/v1/conversations"] = (403, "api-scope-needed", "The token does not carry the scope")
        #expect(await flow(world).send() == ShareOutboxReport(
            undelivered: [ShareOutboxReport.Undelivered(target: "Researcher", reason: .refused(code: "api-scope-needed"))]
        ))
        #expect(try queue.pending().isEmpty)
    }

    @Test("A file the server takes no upload of, or one it says is too large: taken away, and said which")
    func uploadRefusedForGood() async throws {
        for (refusal, reason) in [
            (ShareServer.Refusal(415, "upload-type-refused", ""), ShareOutboxReport.Reason.typeRefused),
            (ShareServer.Refusal(413, "upload-too-large", ""), .tooLarge(kind: .image)),
        ] {
            let world = try makeWorld()
            defer { try? FileManager.default.removeItem(at: world.root) }
            let queue = try put(world, share(world, to: .conversation(id: "c-7", title: "Tuesday's launch"), files: [("photo.png", "image/png", "png-bytes")]))
            world.server.refusals["/api/v1/uploads"] = refusal
            #expect(await flow(world).send() == ShareOutboxReport(
                undelivered: [ShareOutboxReport.Undelivered(target: "Tuesday's launch", reason: reason)]
            ))
            #expect(try queue.pending().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: shareDirectory(world, "s-1").path))
            #expect(asked(world) == ["POST /api/v1/uploads"])
        }
    }

    @Test("A file past what an upload may hold is refused here, as the plan would have, before the server is asked")
    func overLimitRefusedHere() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        // Put straight into the queue, past the plan: one byte over what an image may hold.
        var tooLarge = share(world, files: [("photo.png", "image/png", "png")])
        let staged = world.root.appendingPathComponent("handed-" + UUID().uuidString)
        try Data(repeating: 1, count: UploadPolicy.imageLimit + 1).write(to: staged)
        let queue = try queue(world)
        _ = try queue.stage(tooLarge.record.id, slot: 0, from: staged)
        tooLarge.record = ShareRecord(
            id: "s-1", target: researcher, words: "帮我总结", material: material,
            files: [ShareFile(name: "photo.png", mimeType: "image/png", byteCount: UploadPolicy.imageLimit + 1, slot: 0)],
            notices: [], clientMessageId: "client-s-1", fileMessageId: "files-s-1", sessionID: session(world),
            at: Date(timeIntervalSince1970: 0)
        )
        try queue.commit(tooLarge.record)

        #expect(await flow(world).send() == ShareOutboxReport(
            undelivered: [.init(target: "Researcher", reason: .tooLarge(kind: .image))]
        ))
        #expect(world.server.requests.isEmpty)
        #expect(try queue.pending().isEmpty)
    }

    @Test("A file no longer where it waited: taken away and said, before anything is asked of the server")
    func filesMissing() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let queue = try put(world, share(world, files: [("photo.png", "image/png", "png-bytes")]))
        try FileManager.default.removeItem(at: try queue.fileURL("s-1", slot: 0))
        #expect(await flow(world).send() == ShareOutboxReport(undelivered: [.init(target: "Researcher", reason: .filesMissing)]))
        #expect(try queue.pending().isEmpty)
        #expect(world.server.requests.isEmpty)
    }

    @Test("Sent already, it is only taken away: nothing is asked of the server, and nothing said")
    func sentAlready() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let queue = try put(world, share(world, sent: true))
        #expect(await flow(world).send() == nil)
        #expect(try queue.pending().isEmpty)
        #expect(world.server.requests.isEmpty)
    }

    // MARK: - Sessions

    @Test("A share put in under another session of the installation is not this one's to send: taken away, unsent")
    func anotherSessionsShare() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let queue = try put(world, share(world, ofAnotherSession: true))
        #expect(await flow(world).send() == nil)
        #expect(try queue.pending().isEmpty)
        #expect(world.server.requests.isEmpty)
    }

    @Test("Once another session stands for the installation, one made under the old sends nothing and takes nothing")
    func replacedSession() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let queue = try put(world, share(world))
        let made = flow(world)
        let old = try #require(world.store.connection(byId: "org-acme"))
        let anew = InstallationConnection(
            id: old.id, connId: old.connId, kind: old.kind, displayName: old.displayName,
            serverOriginOrRelayURL: old.serverOriginOrRelayURL, installationSessionID: UUID()
        )
        #expect(try world.store.replaceConnectionSession(anew, matchingSessionID: old.installationSessionID))

        #expect(await made.send() == nil)
        #expect(world.server.requests.isEmpty)
        #expect(try queue.pending().count == 1)
    }

    @Test("A share put in under the session that stands is sent; nil sessions match")
    func sameSession() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        try put(world, share(world))
        #expect(await flow(world).send()?.sent == 1)
    }

    @Test("Another session of the installation stands while a share is on its way: the rest of it is not sent under the new one")
    func sessionChangedMidway() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        // The agent's own conversation is found first; the change comes between it and the first upload.
        world.server.conversations = [conversation("c-own", agent: "agent-1")]
        let queue = try put(world, share(world, files: [("photo.png", "image/png", "png-bytes"), ("Holiday.pdf", "application/pdf", "pdf-bytes")]))
        let old = try #require(world.store.connection(byId: "org-acme"))
        let anew = InstallationConnection(
            id: old.id, connId: old.connId, kind: old.kind, displayName: old.displayName,
            serverOriginOrRelayURL: old.serverOriginOrRelayURL, installationSessionID: UUID()
        )
        let flow = ShareOutboxFlow(
            connectionId: "org-acme", store: world.store,
            transportProvider: {
                // The person signs in again between the list and the first upload.
                if world.server.requests.count == 1 {
                    try world.store.replaceConnectionSession(anew, matchingSessionID: old.installationSessionID)
                }
                return world.server as any APITransport
            },
            openingWords: "看看这些文件"
        )

        // Nothing is said of it, and nothing more is asked: it waits, for the next sending to take away.
        #expect(await flow.send() == nil)
        #expect(asked(world) == ["GET /api/v1/conversations"])
        #expect(try queue.pending().count == 1)
    }

    @Test("A sending already on its way is not made again")
    func notTwice() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        try put(world, share(world))
        let once = flow(world)
        async let first = once.send()
        async let second = once.send()
        let (a, b) = await (first, second)
        #expect([a?.sent, b?.sent].compactMap { $0 }.reduce(0, +) == 1)
        #expect(world.server.requests.count == 1)
    }
}
