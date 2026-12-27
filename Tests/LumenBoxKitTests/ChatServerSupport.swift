import CryptoKit
import Foundation
@testable import LumenBoxContract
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

/// A reusable async gate for deterministically overlapping in-flight requests in tests.
actor ChatGate {
    private var open = false
    private var arrivedCount = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        arrivedCount += 1
        let arrivals = arrivalWaiters
        arrivalWaiters = []
        arrivals.forEach { $0.resume() }
        guard !open else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitUntilArrived() async {
        guard arrivedCount == 0 else { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    /// Waits until `count` requests have arrived.
    func waitUntilArrived(_ count: Int) async {
        while arrivedCount < count {
            await withCheckedContinuation { arrivalWaiters.append($0) }
        }
    }

    /// Until a request has arrived, and no longer than `timeout`. One that does not come — as when
    /// the flow stalls before asking — is said here, as a failure, instead of waited for without end.
    func waitUntilArrived(within timeout: Duration, file: String = #fileID, line: Int = #line) async throws {
        let deadline = ContinuousClock.now + timeout
        while arrivedCount == 0 {
            if ContinuousClock.now >= deadline {
                throw WaitTimeoutError(description: "no request reached the gate within \(timeout), at \(file):\(line)")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func release() {
        open = true
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}

/// The `/api/v1` of a server with conversations, scripted by the test: the list, each
/// conversation's record, the change ledger, the streams (fed by hand) and what the POSTs answer.
final class ChatServer: StreamingTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [TransportRequest] = []
    private var streams: [ScriptedStream] = []
    private var sent = 0

    var sidechatDestination = "side"
    var conversations: [Conversation] = []
    var conversationCursor: String?
    /// The page behind a cursor of `/conversations`, by cursor: more than one page behind the first.
    /// A cursor not named here gets the list again, as the last page.
    var conversationsByCursor: [String: (items: [Conversation], nextCursor: String?)] = [:]
    /// What `GET /api/v1/inbox` answers: the newest page, and the page behind its cursor.
    var inbox: [InboxItem] = []
    var receipts: [InboxReceipt] = []
    var moreInbox: [InboxItem] = []
    var inboxCursor: String?
    /// Each conversation's newest page, and the page behind its cursor.
    var messages: [String: [Message]] = [:]
    var older: [String: [Message]] = [:]
    /// Optional multi-page cursor map `(items, nextCursor)` for gap-recovery tests.
    var olderByCursor: [String: (items: [Message], nextCursor: String?)] = [:]
    var messageCursor: String?
    /// What `GET /changes` answers, in order; the last one repeats.
    var changes: [Changes] = []
    var status = 200
    var refusal = ""
    /// A refusal for POSTs only, while reads still work.
    var refusalForAnswers: (status: Int, code: String)?
    /// Refusals for POSTs in the order they come, one each; once used up, `refusalForAnswers`.
    var nextAnswerRefusals: [(status: Int, code: String)] = []
    /// Optional refusal specifically for `/api/v1/work` reads so `/api/v1/board` can succeed.
    var workStatus: (status: Int, code: String)?
    /// Optional error thrown on the next `send` call (consumed once).
    var nextSendError: (any Error)?
    var nextMessageReceipt: MessageSent?
    /// What `POST …/messages/{id}/send-now` answers for a sent id, once; an id it does not name
    /// is taken as asked.
    var sendNowRefusals: [String: (status: Int, code: String)] = [:]
    /// Optional one-shot gate that holds the next POST `/messages` request.
    var holdNextAnswer: ChatGate?
    /// Optional one-shot gate that holds the next GET `/messages` request.
    var holdNextMessagesRead: ChatGate?
    /// Optional one-shot gate that holds the next GET `/conversations?…` (the first page or one behind a cursor).
    var holdNextListRead: ChatGate?

    /// Optional one-shot gate that holds the next GET `/api/v1/inbox` (no cursor).
    var holdNextInboxRead: ChatGate?
    var holdNextReceiptsRead: ChatGate?
    /// Optional one-shot gate that holds the next GET `/api/v1/work?...` list read.
    var holdNextWorkRead: ChatGate?
    /// Optional queued one-shot refusals for GET `/messages` reads.
    var nextMessagesReadRefusals: [(status: Int, code: String)] = []
    /// What each `openEvents` throws, in order; once used up, the stream opens.
    var streamRefusals: [StreamRefusal] = []
    /// Arbitrary errors each `openEvents` throws, in order (checked after `streamRefusals`).
    var streamErrors: [any Error] = []
    /// The board, the work, and the deliverables, by path for their content.
    var board: Board?
    var work: [Work] = []
    var workCursor: String?
    /// What `GET /api/v1/work/{id}/history` answers, by work id (`INV-2700`); with a page behind
    /// it in `workHistoryBehind`, the first page says so with a cursor.
    var workHistory: [String: [WorkChange]] = [:]
    var workHistoryBehind: [String: [WorkChange]] = [:]
    /// Pages of a history behind its first, by `"<work id>|<cursor>"`: the changes, and the cursor
    /// of the page behind that one. A first page whose id has an `h-1` page says that cursor.
    var workHistoryPages: [String: (changes: [WorkChange], next: String?)] = [:]
    /// Optional one-shot gate that holds the next GET `…/history` request.
    var holdNextHistoryRead: ChatGate?
    /// A refusal for `GET /api/v1/work/{id}` — one card read on its own — while lists still work.
    var cardStatus: (status: Int, code: String)?
    /// What `GET /api/v1/work?topLevelId=…` answers, by the top-level work's id.
    var workFamily: [String: [Work]] = [:]
    /// The pages behind `cursor=` of that, keyed `"<top>|<cursor>"`.
    var workFamilyPages: [String: (work: [Work], next: String?)] = [:]
    /// The cursor the first page of that ends with, by the top-level work's id.
    var workFamilyNext: [String: String] = [:]
    /// What `POST /api/v1/work/{id}/decisions` is refused with, by work id: the status and the
    /// server's own sentence.
    var decisionRefusals: [String: (status: Int, message: String)] = [:]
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
        // Taken as the request arrives, not as it is answered: one held at a gate below does not
        // take the refusal of one that came after it. Not taken while there is no line: that ask
        // fails before any answer.
        let nextAnswerRefusal = request.method == "POST" && !down
            ? lock.withLock { nextAnswerRefusals.isEmpty ? nil : nextAnswerRefusals.removeFirst() }
            : nil
        if request.method == "POST", let gate = lock.withLock({ let g = holdNextAnswer; holdNextAnswer = nil; return g }) {
            await gate.wait()
        }
        if request.method == "GET", request.path.hasPrefix("/api/v1/conversations?"),
           let gate = lock.withLock({ let g = holdNextListRead; holdNextListRead = nil; return g }) {
            let snapshot = try read(request)
            await gate.wait()
            return snapshot
        }
        if request.method == "GET", request.path.hasPrefix("/api/v1/inbox/receipts"),
           let gate = lock.withLock({ let g = holdNextReceiptsRead; holdNextReceiptsRead = nil; return g }) {
            let snapshot = try read(request)
            await gate.wait()
            return snapshot
        }
        if request.method == "GET", request.path.split(separator: "?").first == "/api/v1/inbox", !request.path.contains("cursor="),
           let gate = lock.withLock({ let g = holdNextInboxRead; holdNextInboxRead = nil; return g }) {
            let snapshot = try read(request)
            await gate.wait()
            return snapshot
        }
        if request.method == "GET", Self.messagesRequest(request.path) != nil,
           let gate = lock.withLock({ let g = holdNextMessagesRead; holdNextMessagesRead = nil; return g }) {
            let snapshot = try read(request)
            await gate.wait()
            return snapshot
        }
        if request.method == "GET", request.path.hasPrefix("/api/v1/work?"),
           let gate = lock.withLock({ let g = holdNextWorkRead; holdNextWorkRead = nil; return g }) {
            let snapshot = try read(request)
            await gate.wait()
            return snapshot
        }
        if request.method == "GET", Self.workAction(request.path, action: "history") != nil,
           let gate = lock.withLock({ let g = holdNextHistoryRead; holdNextHistoryRead = nil; return g }) {
            let snapshot = try read(request)
            await gate.wait()
            return snapshot
        }
        if request.method == "GET", Self.messagesRequest(request.path) != nil,
           let refused = lock.withLock({ nextMessagesReadRefusals.isEmpty ? nil : nextMessagesReadRefusals.removeFirst() }) {
            let body = ["code": refused.code, "error": "refused for the test", "requestId": "r-1"] as [String: Any]
            return TransportResponse(statusCode: refused.status, body: try JSONSerialization.data(withJSONObject: body))
        }
        if let err = lock.withLock({ let e = nextSendError; nextSendError = nil; return e }) {
            throw err
        }
        if down { throw URLError(.notConnectedToInternet) }
        if request.method == "GET", request.path.hasPrefix("/api/v1/work"), let workRefusal = workStatus {
            let envelope = ["code": workRefusal.code, "error": "refused for the test", "requestId": "r-1"] as [String: Any]
            return TransportResponse(statusCode: workRefusal.status, body: try JSONSerialization.data(withJSONObject: envelope))
        }
        let refused = nextAnswerRefusal ?? (request.method == "POST" ? refusalForAnswers : nil)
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
        if path == "/api/v1/me" {
            page = Me(id: "person", name: "Test", role: .known(.driver), credential: Credential(
                id: "device", kind: .known(.device), label: "Test", scopes: [], createdAt: "2026-12-01T12:00:00Z", expiresAt: "2027-12-01T12:00:00Z"
            ))
        } else if path.hasPrefix("/api/v1/conversations?") {
            if let cursor = Self.value(of: "cursor", in: String(path.dropFirst("/api/v1/conversations?".count))),
               let behind = conversationsByCursor[cursor] {
                page = ConversationPage(items: behind.items, nextCursor: behind.nextCursor)
            } else {
                // The page behind the cursor is the last one, whatever the list's own cursor says.
                page = ConversationPage(items: conversations, nextCursor: path.contains("cursor=") ? nil : conversationCursor)
            }
        } else if path.hasPrefix("/api/v1/changes?") {
            lock.lock()
            defer { lock.unlock() }
            page = changes.first ?? Changes(items: [], durableSeq: 0, hasMore: false, reset: false)
            if changes.count > 1 { changes.removeFirst() }
        } else if let (id, query) = Self.messagesRequest(path) {
            let cursor = Self.value(of: "cursor", in: query)
            page = lock.withLock {
                if let cursor, let scripted = olderByCursor[cursor] {
                    return MessagePage(items: scripted.items, nextCursor: scripted.nextCursor)
                }
                let items = (cursor == nil ? messages[id] : older[id]) ?? []
                return MessagePage(items: items, nextCursor: cursor == nil ? messageCursor : nil)
            }
        } else if path.hasPrefix("/api/v1/inbox/receipts") {
            page = InboxReceiptPage(items: receipts, durableSeq: Int64(receipts.count), hasMore: false, reset: false)
        } else if path.hasPrefix("/api/v1/inbox") {
            page = lock.withLock {
                InboxPage(items: path.contains("cursor=") ? moreInbox : inbox, nextCursor: path.contains("cursor=") ? nil : inboxCursor)
            }
        } else if path.hasPrefix("/api/v1/board") {
            page = board ?? Board(columns: [])
        } else if path.hasPrefix("/api/v1/work?"), let top = Self.value(of: "topLevelId", in: String(path.dropFirst("/api/v1/work?".count))) {
            if let cursor = Self.value(of: "cursor", in: path), let scripted = workFamilyPages["\(top)|\(cursor)"] {
                page = WorkPage(items: scripted.work, nextCursor: scripted.next)
            } else {
                page = WorkPage(items: workFamily[top] ?? [], nextCursor: workFamilyNext[top])
            }
        } else if path.hasPrefix("/api/v1/work?") {
            page = WorkPage(items: work, nextCursor: path.contains("cursor=") ? nil : workCursor)
        } else if let id = Self.workAction(path, action: "history") {
            let query = path.split(separator: "?", maxSplits: 1).last.map(String.init) ?? ""
            let cursor = path.contains("?") ? Self.value(of: "cursor", in: query) : nil
            if let cursor, let scripted = workHistoryPages["\(id)|\(cursor)"] {
                page = WorkChangePage(items: scripted.changes, nextCursor: scripted.next)
            } else if cursor == "history-2" {
                page = WorkChangePage(items: workHistoryBehind[id] ?? [], nextCursor: nil)
            } else if cursor != nil {
                return TransportResponse(statusCode: 404, body: Data(envelope("api-not-found").utf8))
            } else {
                guard let scripted = workHistory[id] else {
                    return TransportResponse(statusCode: 404, body: Data(envelope("api-not-found").utf8))
                }
                let behind = workHistoryPages["\(id)|h-1"] != nil ? "h-1" : (workHistoryBehind[id] == nil ? nil : "history-2")
                page = WorkChangePage(items: scripted, nextCursor: behind)
            }
        } else if path.hasPrefix("/api/v1/work/") {
            if let refused = cardStatus {
                return TransportResponse(statusCode: refused.status, body: Data(envelope(refused.code).utf8))
            }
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
        if request.path.hasSuffix("/sidechats") {
            let start = try JSONDecoder().decode(StartSidechat.self, from: request.body ?? Data())
            body = MessageSent(messageId: "first", clientMessageId: start.clientMessageId,
                               conversationId: sidechatDestination, acceptedAt: "2026-12-01T12:00:00Z")
        } else if let id = Self.conversationAction(request.path, action: "stop") {
            body = TurnStop(conversationId: id, stopped: true, at: "2026-12-01T12:00:00Z")
        } else if let id = Self.conversationAction(request.path, action: "card-actions") {
            let action = try JSONDecoder().decode(CardAction.self, from: request.body ?? Data())
            body = MessageSent(messageId: "m-\(number)", clientMessageId: action.clientMessageId, conversationId: id, acceptedAt: "2026-12-01T12:00:00Z")
        } else if let (id, _) = Self.messagesRequest(request.path) {
            let message = try JSONDecoder().decode(SendMessage.self, from: request.body ?? Data())
            body = nextMessageReceipt ?? MessageSent(messageId: "m-\(number)", clientMessageId: message.clientMessageId, conversationId: id, acceptedAt: "2026-12-01T12:00:00Z")
            nextMessageReceipt = nil
        } else if let (id, sentId) = Self.sendNowRequest(request.path) {
            if let refusal = lock.withLock({ sendNowRefusals.removeValue(forKey: sentId) }) {
                return TransportResponse(statusCode: refusal.status, body: Data(envelope(refusal.code).utf8))
            }
            body = SendNow(messageId: sentId, conversationId: id)
        } else if let id = Self.workAction(request.path, action: "decisions") {
            if let refusal = decisionRefusals[id] {
                return TransportResponse(
                    statusCode: refusal.status,
                    body: Data(envelope("decision-refused", message: refusal.message).utf8)
                )
            }
            let decision = try JSONDecoder().decode(WorkDecision.self, from: request.body ?? Data())
            let outcome: DecisionAck.Outcome
            switch decision.decision {
            case .known(.done): outcome = .done
            case .known(.keepOpen): outcome = .keptOpen
            case .known(.putOff): outcome = .putOff
            case .known(.stop): outcome = .stopped
            case .other: outcome = .done
            }
            body = DecisionAck(id: id, outcome: .known(outcome), at: "2026-12-04T12:00:00Z")
        } else {
            return TransportResponse(statusCode: 404, body: Data(envelope("api-not-found").utf8))
        }
        return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(body))
    }

    /// The work id of an exact `/api/v1/work/{id}/{action}` path.
    static func workAction(_ path: String, action: String) -> String? {
        let bare = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let pieces = bare.split(separator: "/").map(String.init)
        guard pieces.count == 5, pieces[0] == "api", pieces[1] == "v1", pieces[2] == "work", pieces[4] == action else { return nil }
        return pieces[3].removingPercentEncoding ?? pieces[3]
    }

    /// The conversation id of an exact `/api/v1/conversations/{id}/{action}` path.
    private static func conversationAction(_ path: String, action: String) -> String? {
        let bare = path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? path
        let pieces = bare.split(separator: "/").map(String.init)
        guard pieces.count == 5, pieces[0] == "api", pieces[1] == "v1", pieces[2] == "conversations", pieces[4] == action else { return nil }
        return pieces[3].removingPercentEncoding ?? pieces[3]
    }

    /// The conversation id and sent id of a `/conversations/{id}/messages/{messageId}/send-now` path.
    private static func sendNowRequest(_ path: String) -> (String, String)? {
        let pieces = path.split(separator: "/").map(String.init)
        guard pieces.count == 7, pieces[0] == "api", pieces[1] == "v1", pieces[2] == "conversations", pieces[4] == "messages", pieces[6] == "send-now" else { return nil }
        return (pieces[3].removingPercentEncoding ?? pieces[3], pieces[5].removingPercentEncoding ?? pieces[5])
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
        guard pieces.count == 5, pieces[0] == "api", pieces[1] == "v1", pieces[2] == "conversations", pieces[4] == "messages" else { return nil }
        return (pieces[3].removingPercentEncoding ?? pieces[3], parts.count > 1 ? parts[1] : "")
    }

    private static func value(of name: String, in query: String) -> String? {
        for pair in query.split(separator: "&") {
            let pieces = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if pieces.first == name {
                let raw = pieces.count > 1 ? pieces[1] : ""
                return raw.removingPercentEncoding ?? raw
            }
        }
        return nil
    }
}

// MARK: - Fixtures

func conversation(id: String, title: String = "Release notes", running: Bool = false, canWrite: Bool = true, unreadSentIds: [String]? = nil) -> Conversation {
    Conversation(id: id, agentId: "ag-1", agentName: "Ada", kind: .known(.main), title: title, updatedAt: "2026-12-01T11:00:00Z", running: running, canWrite: canWrite, unreadSentIds: unreadSentIds)
}

func message(_ id: String, _ text: String, in conversation: String = "c-1", kind: Message.Kind = .agent, at: String = "2026-12-01T11:00:00Z", sentIds: [String]? = nil) -> Message {
    Message(id: id, conversationId: conversation, kind: .known(kind), at: at, text: text, sentIds: sentIds)
}

/// An approval waiting on the person, as the inbox lists it.
func inboxItem(_ id: String, title: String = "Allow git push") -> InboxItem {
    InboxItem(
        id: "approval:\(id)", kind: .known(.approval), title: title, detail: "git push origin main",
        decision: true, actions: [.known(.allow), .known(.deny)], stepUpRequired: false,
        approval: InboxApproval(id: id, description: "git push origin main", scopes: [.known(.once), .known(.session)], requestedAt: "2026-12-01T11:00:00Z")
    )
}

func change(_ seq: Int64, _ type: ChangeRecord.ChangeType, id: String, conversation: String? = nil) -> ChangeRecord {
    ChangeRecord(seq: seq, at: "2026-12-01T11:00:00Z", type: .known(type), id: id, op: .known(.upsert), conversationId: conversation)
}

func event(_ kind: ConversationEvent.Kind, _ field: String, _ json: String) -> ServerEvent {
    ServerEvent(name: kind.rawValue, data: "{\"kind\":\"\(kind.rawValue)\",\"\(field)\":\(json)}")
}

/// The `turnId` member of an event, as a server that names its turns writes it (contract 1.11).
private func turnMember(_ turnId: String?) -> String {
    turnId.map { ",\"turnId\":" + jsonString($0) } ?? ""
}

/// `text` with no `turnId` is what a server that names no turns sends.
func textEvent(_ delta: String, turnId: String? = nil) -> ServerEvent {
    event(.text, "text", "{\"delta\":\(jsonString(delta))\(turnMember(turnId))}")
}
func turnEvent(_ state: StreamTurn.State, turnId: String? = nil) -> ServerEvent {
    event(.turn, "turn", "{\"state\":\"\(state.rawValue)\"\(turnMember(turnId))}")
}
func stepEvent(_ phrase: String, _ state: StreamStep.State, ok: Bool? = nil, turnId: String? = nil) -> ServerEvent {
    let outcome = ok.map { ",\"ok\":" + String($0) } ?? ""
    return event(.step, "step", "{\"phrase\":\(jsonString(phrase)),\"state\":\"\(state.rawValue)\"\(outcome)\(turnMember(turnId))}")
}
/// The stream's first event each time it opens: the turn running, or that none is.
func snapshotEvent(activeTurnId: String? = nil) -> ServerEvent {
    let snapshot = activeTurnId.map { "{\"activeTurnId\":\(jsonString($0))}" } ?? "{}"
    return event(.turnSnapshot, "turnSnapshot", snapshot)
}
func messageEvent(_ id: String) -> ServerEvent { event(.message, "message", "{\"id\":\(jsonString(id))}") }
func sentEvent(_ id: String) -> ServerEvent { event(.sent, "sent", "{\"id\":\(jsonString(id))}") }

func jsonString(_ string: String) -> String {
    let data = (try? JSONEncoder().encode([string])) ?? Data("[\"\"".utf8)
    return String(decoding: data.dropFirst().dropLast(), as: UTF8.self)
}

struct WaitTimeoutError: Error, CustomStringConvertible {
    let description: String
}

/// Lets the main actor run until the condition holds, throwing on deadline instead of letting
/// downstream indexing crash on an unmet expectation.
@MainActor
func waitUntil(
    timeout: Duration = .seconds(5),
    file: String = #fileID,
    line: Int = #line,
    _ condition: @MainActor () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        if ContinuousClock.now >= deadline {
            throw WaitTimeoutError(description: "waitUntil timed out at \(file):\(line)")
        }
        await Task.yield()
    }
}

/// A change as the ledger's stream carries it.
func changeEvent(_ change: ChangeRecord) -> ServerEvent {
    let data = (try? JSONEncoder().encode(change)) ?? Data("{}".utf8)
    return ServerEvent(name: "change", data: String(decoding: data, as: UTF8.self), id: String(change.seq))
}

/// An error envelope as the server writes it, for a refusal's body.
func envelope(_ code: String, message: String = "refused for the test") -> String {
    let data = (try? JSONSerialization.data(withJSONObject: ["code": code, "error": message, "requestId": "r-1"])) ?? Data("{}".utf8)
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
