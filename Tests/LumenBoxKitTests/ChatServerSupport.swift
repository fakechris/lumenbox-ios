import CryptoKit
import Foundation
import LumenBoxContract
import LumenBoxTransport

// MARK: - A scripted /api/v1 with streams, for the conversation flows

/// One stream the scripted server opened, which the test feeds by hand.
actor ScriptedStream: ServerEventStream {
    private var buffered: [ServerEvent] = []
    private var ended = false
    private var failure: Error?
    private var waiter: CheckedContinuation<ServerEvent?, any Error>?
    private var closedWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var closed = false

    func push(_ event: ServerEvent) {
        if let waiter {
            self.waiter = nil
            waiter.resume(returning: event)
        } else {
            buffered.append(event)
        }
    }

    /// The server ended the stream.
    func end() {
        ended = true
        waiter?.resume(returning: nil)
        waiter = nil
    }

    /// The wire broke.
    func fail(_ error: Error) {
        ended = true
        failure = error
        waiter?.resume(throwing: error)
        waiter = nil
    }

    func next() async throws -> ServerEvent? {
        if !buffered.isEmpty { return buffered.removeFirst() }
        if ended {
            if let failure { throw failure }
            return nil
        }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func close() async {
        closed = true
        ended = true
        waiter?.resume(returning: nil)
        waiter = nil
        buffered = []
        closedWaiters.forEach { $0.resume() }
        closedWaiters = []
    }

    /// Until the flow closed it.
    func waitUntilClosed() async {
        guard !closed else { return }
        await withCheckedContinuation { closedWaiters.append($0) }
    }
}

/// The `/api/v1` of a server with conversations, scripted by the test: the list, each
/// conversation's record, the change ledger, the streams (fed by hand) and what the POSTs answer.
final class ChatServer: StreamingTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [TransportRequest] = []
    private var streams: [ScriptedStream] = []
    private var sent = 0

    var conversations: [Conversation] = []
    var conversationCursor: String?
    /// Each conversation's newest page, and the page behind its cursor.
    var messages: [String: [Message]] = [:]
    var older: [String: [Message]] = [:]
    var messageCursor: String?
    /// What `GET /changes` answers, in order; the last one repeats.
    var changes: [Changes] = []
    var status = 200
    var refusal = ""
    /// A refusal for POSTs only, while reads still work.
    var refusalForAnswers: (status: Int, code: String)?
    /// What each `openEvents` throws, in order; once used up, the stream opens.
    var streamRefusals: [StreamRefusal] = []
    /// Arbitrary errors each `openEvents` throws, in order (checked after `streamRefusals`).
    var streamErrors: [any Error] = []
    /// The board, the work, and the deliverables, by path for their content.
    var board: Board?
    var work: [Work] = []
    var workCursor: String?
    var deliverables: [String: Deliverable] = [:]
    var content: [String: Data] = [:]
    var down = false

    // MARK: Reading

    var requests: [TransportRequest] {
        lock.withLock { asked }
    }

    var opened: [ScriptedStream] {
        lock.withLock { streams }
    }

    func answers(_ method: String = "POST", _ path: String? = nil) -> [TransportRequest] {
        requests.filter { $0.method == method && (path == nil || $0.path.hasPrefix(path!)) }
    }

    func reads(_ prefix: String) -> [TransportRequest] {
        requests.filter { $0.method == "GET" && $0.path.hasPrefix(prefix) }
    }

    // MARK: The transport

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        lock.withLock { asked.append(request) }
        if down { throw URLError(.notConnectedToInternet) }
        let refused = request.method == "POST" ? refusalForAnswers : nil
        if status != 200 || refused != nil {
            let envelope = ["code": refused?.code ?? refusal, "error": "refused for the test", "requestId": "r-1"] as [String: Any]
            return TransportResponse(statusCode: refused?.status ?? status, body: try JSONSerialization.data(withJSONObject: envelope))
        }
        if request.method == "GET" { return try read(request) }
        return try answer(request)
    }

    func openEvents(_ request: TransportRequest) async throws -> any ServerEventStream {
        lock.withLock { asked.append(request) }
        if down { throw URLError(.notConnectedToInternet) }
        let refusal: StreamRefusal? = lock.withLock {
            guard !streamRefusals.isEmpty else { return nil }
            return streamRefusals.removeFirst()
        }
        if let refusal { throw refusal }
        let error: (any Error)? = lock.withLock {
            guard !streamErrors.isEmpty else { return nil }
            return streamErrors.removeFirst()
        }
        if let error { throw error }
        // Validate exact OpenAPI stream paths: `/api/v1/events` or `/api/v1/conversations/{id}/stream`.
        let validEvents = request.path == "/api/v1/events" || request.path.hasPrefix("/api/v1/events?")
        let validConversationStream = Self.conversationAction(request.path, action: "stream") != nil
        guard validEvents || validConversationStream else {
            throw StreamRefusal(status: 404, body: envelope("api-not-found"))
        }
        let stream = ScriptedStream()
        lock.withLock { streams.append(stream) }
        return stream
    }

    private func read(_ request: TransportRequest) throws -> TransportResponse {
        let path = request.path
        let page: Encodable
        if path.hasPrefix("/api/v1/conversations?") {
            // The page behind the cursor is the last one, whatever the list's own cursor says.
            page = ConversationPage(items: conversations, nextCursor: path.contains("cursor=") ? nil : conversationCursor)
        } else if path.hasPrefix("/api/v1/changes?") {
            lock.lock()
            defer { lock.unlock() }
            page = changes.first ?? Changes(items: [], durableSeq: 0, hasMore: false, reset: false)
            if changes.count > 1 { changes.removeFirst() }
        } else if let (id, query) = Self.messagesRequest(path) {
            let cursor = Self.value(of: "cursor", in: query)
            let items = (cursor == nil ? messages[id] : older[id]) ?? []
            page = MessagePage(items: items, nextCursor: cursor == nil ? messageCursor : nil)
        } else if path.hasPrefix("/api/v1/board") {
            page = board ?? Board(columns: [])
        } else if path.hasPrefix("/api/v1/work?") {
            page = WorkPage(items: work, nextCursor: path.contains("cursor=") ? nil : workCursor)
        } else if path.hasPrefix("/api/v1/work/") {
            guard let found = work.first(where: { $0.id == String(path.dropFirst("/api/v1/work/".count)) }) else {
                return TransportResponse(statusCode: 404, body: Data(envelope("api-not-found").utf8))
            }
            page = found
        } else if path.hasPrefix("/api/v1/deliverables/"), !path.contains("/content") {
            guard let found = deliverables[String(path.dropFirst("/api/v1/deliverables/".count))] else {
                return TransportResponse(statusCode: 404, body: Data(envelope("api-not-found").utf8))
            }
            page = found
        } else if let bytes = content[path] {
            return TransportResponse(statusCode: 200, body: bytes)
        } else {
            return TransportResponse(statusCode: 404, body: Data(envelope("api-not-found").utf8))
        }
        return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(page))
    }

    private func answer(_ request: TransportRequest) throws -> TransportResponse {
        if request.path.hasPrefix("/api/v1/uploads?") {
            let query = String(request.path.dropFirst("/api/v1/uploads?".count))
            let upload = Upload(
                id: "up-\(request.body?.count ?? 0)", conversationId: Self.value(of: "conversationId", in: query) ?? "",
                name: Self.value(of: "name", in: query) ?? "", mimeType: request.headers["content-type"] ?? "",
                kind: .known(.file), sizeBytes: Int64(request.body?.count ?? 0), expiresAt: "2026-12-02T12:00:00Z"
            )
            return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(upload))
        }
        lock.lock()
        sent += 1
        let number = sent
        lock.unlock()
        let body: Encodable
        if let id = Self.conversationAction(request.path, action: "stop") {
            body = TurnStop(conversationId: id, stopped: true, at: "2026-12-01T12:00:00Z")
        } else if let id = Self.conversationAction(request.path, action: "card-actions") {
            let action = try JSONDecoder().decode(CardAction.self, from: request.body ?? Data())
            body = MessageSent(messageId: "m-\(number)", clientMessageId: action.clientMessageId, conversationId: id, acceptedAt: "2026-12-01T12:00:00Z")
        } else if let (id, _) = Self.messagesRequest(request.path) {
            let message = try JSONDecoder().decode(SendMessage.self, from: request.body ?? Data())
            body = MessageSent(messageId: "m-\(number)", clientMessageId: message.clientMessageId, conversationId: id, acceptedAt: "2026-12-01T12:00:00Z")
        } else {
            return TransportResponse(statusCode: 404, body: Data(envelope("api-not-found").utf8))
        }
        return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(body))
    }

    /// The conversation id of an exact `/api/v1/conversations/{id}/{action}` path.
    private static func conversationAction(_ path: String, action: String) -> String? {
        let bare = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let pieces = bare.split(separator: "/").map(String.init)
        guard pieces.count == 5, pieces[0] == "api", pieces[1] == "v1", pieces[2] == "conversations", pieces[4] == action else { return nil }
        return pieces[3].removingPercentEncoding ?? pieces[3]
    }

    /// The conversation id and query of a `/conversations/{id}/…` path.
    static func conversation(in path: String) -> String? {
        let pieces = path.split(separator: "?", maxSplits: 1).first?.split(separator: "/") ?? []
        guard pieces.count >= 4, pieces[0] == "api", pieces[1] == "v1", pieces[2] == "conversations" else { return nil }
        return String(pieces[3]).removingPercentEncoding
    }

    private static func messagesRequest(_ path: String) -> (String, String)? {
        let parts = path.split(separator: "?", maxSplits: 1).map(String.init)
        let pieces = parts[0].split(separator: "/").map(String.init)
        guard pieces.count == 5, pieces[2] == "conversations", pieces[4] == "messages" else { return nil }
        return (pieces[3].removingPercentEncoding ?? pieces[3], parts.count > 1 ? parts[1] : "")
    }

    private static func value(of name: String, in query: String) -> String? {
        for pair in query.split(separator: "&") {
            let pieces = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if pieces.first == name { return pieces.count > 1 ? pieces[1] : "" }
        }
        return nil
    }
}

// MARK: - Fixtures

func conversation(id: String, title: String = "Release notes", running: Bool = false, canWrite: Bool = true) -> Conversation {
    Conversation(id: id, agentId: "ag-1", agentName: "Ada", kind: .known(.main), title: title, updatedAt: "2026-12-01T11:00:00Z", running: running, canWrite: canWrite)
}

func message(_ id: String, _ text: String, in conversation: String = "c-1", kind: Message.Kind = .agent, at: String = "2026-12-01T11:00:00Z") -> Message {
    Message(id: id, conversationId: conversation, kind: .known(kind), at: at, text: text)
}

func change(_ seq: Int64, _ type: ChangeRecord.ChangeType, id: String, conversation: String? = nil) -> ChangeRecord {
    ChangeRecord(seq: seq, at: "2026-12-01T11:00:00Z", type: .known(type), id: id, op: .known(.upsert), conversationId: conversation)
}

func event(_ kind: ConversationEvent.Kind, _ field: String, _ json: String) -> ServerEvent {
    ServerEvent(name: kind.rawValue, data: "{\"kind\":\"\(kind.rawValue)\",\"\(field)\":\(json)}")
}

func textEvent(_ delta: String) -> ServerEvent { event(.text, "text", "{\"delta\":\(jsonString(delta))}") }
func turnEvent(_ state: StreamTurn.State) -> ServerEvent { event(.turn, "turn", "{\"state\":\"\(state.rawValue)\"}") }
func stepEvent(_ phrase: String, _ state: StreamStep.State, ok: Bool? = nil) -> ServerEvent {
    let outcome = ok.map { ",\"ok\":" + String($0) } ?? ""
    return event(.step, "step", "{\"phrase\":\(jsonString(phrase)),\"state\":\"\(state.rawValue)\"\(outcome)}")
}
func messageEvent(_ id: String) -> ServerEvent { event(.message, "message", "{\"id\":\(jsonString(id))}") }
func sentEvent(_ id: String) -> ServerEvent { event(.sent, "sent", "{\"id\":\(jsonString(id))}") }

func jsonString(_ string: String) -> String {
    let data = (try? JSONEncoder().encode([string])) ?? Data("[\"\"".utf8)
    return String(decoding: data.dropFirst().dropLast(), as: UTF8.self)
}

/// Lets the main actor run until the condition holds.
@MainActor
func waitUntil(_ condition: @MainActor () -> Bool) async {
    for _ in 0..<4_000 where !condition() { await Task.yield() }
}

/// A change as the ledger's stream carries it.
func changeEvent(_ change: ChangeRecord) -> ServerEvent {
    let data = (try? JSONEncoder().encode(change)) ?? Data("{}".utf8)
    return ServerEvent(name: "change", data: String(decoding: data, as: UTF8.self), id: String(change.seq))
}

/// An error envelope as the server writes it, for a refusal's body.
func envelope(_ code: String) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["code": code, "error": "refused for the test", "requestId": "r-1"])) ?? Data("{}".utf8)
    return String(decoding: data, as: UTF8.self)
}

func work(_ id: String, title: String, state: WorkState = .doing, deliverables: [DeliverableRef] = [], conversation: String? = nil) -> Work {
    Work(
        id: id, title: title, state: .known(state), topLevelId: id, agentId: "ag-1", agentName: "Ada", conversationId: conversation,
        waitsOnMe: false, summary: "So far", deliverableIds: deliverables.map(\.id), deliverables: deliverables,
        createdAt: "2026-12-01T11:00:00Z", updatedAt: "2026-12-01T11:00:00Z"
    )
}

func deliverable(_ id: String, work: String = "w-1", name: String = "notes.md", bytes: Data, link: String) -> Deliverable {
    let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    return Deliverable(
        id: id, workId: work, name: name, mimeType: "text/markdown", sizeBytes: Int64(bytes.count), sha256: digest,
        at: "2026-12-01T11:00:00Z", url: link, urlExpiresAt: "2026-12-01T11:05:00Z"
    )
}
