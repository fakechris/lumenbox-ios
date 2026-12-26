import LumenBoxHealth
import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// What one sending of the shares came to, for the app to say once (`INV-3048`).
public struct ShareOutboxReport: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        /// The agent, or the conversation, is gone or no longer this phone's to reach.
        case gone
        /// The server refused it for good, by its code.
        case refused(code: String)
        /// The server takes no upload of this file.
        case typeRefused
        /// Over what an upload may hold, as the server says.
        case tooLarge(kind: UploadPolicy.Kind)
        /// The files were no longer where they waited.
        case filesMissing
    }

    public struct Undelivered: Equatable, Sendable {
        /// What the person picked, by name.
        public let target: String
        public let reason: Reason

        public init(target: String, reason: Reason) {
            self.target = target
            self.reason = reason
        }
    }

    public var sent = 0
    /// What each one sent was sent to, oldest first — for the app to tell the system of the agents
    /// among them (`ShareSuggestions`).
    public var sentTo: [ShareTarget] = []
    public var undelivered: [Undelivered] = []

    public init(sent: Int = 0, sentTo: [ShareTarget] = [], undelivered: [Undelivered] = []) {
        self.sent = sent
        self.sentTo = sentTo
        self.undelivered = undelivered
    }

    /// Whether anything came of it.
    public var happened: Bool { sent > 0 || !undelivered.isEmpty }
}

/// The shares the sheet put in for an installation, sent by the app while it is in front
/// (`INV-3048`), oldest first, under the session of the installation the flow was made in: one put
/// in under another is not this one's to send (`INV-2994`).
///
/// To an agent, a share is one message in its own conversation — the contract's opening, with the
/// files uploaded to that conversation first and what was shared as `forwardedContext` before the
/// person's words. An agent with no conversation of its own yet has it opened by the words, and the
/// files follow as the next message; the opening is written down before it is asked for, and the
/// conversation it made once it is answered, so a later try asks for the same opening again and
/// never another. To a conversation the person picked, it is one message there. A file is uploaded
/// under a key kept from try to try, so that a message asked for again is the same one.
///
/// What cannot go now — nothing to reach, the server failing or asking to wait — waits for the next
/// sending, with everything behind it. What the server refuses for good is taken away, and said.
public final class ShareOutboxFlow: @unchecked Sendable {
    public let connectionId: String

    private let store: InstallationStore
    private let sessionID: UUID?
    private let transportProvider: @Sendable () async throws -> any APITransport
    private let journeys: Journeys
    private let openingWords: String
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var sending = false

    /// - Parameters:
    ///   - openingWords: what opens an agent's conversation when the person wrote none and there
    ///     are no words shared to open it with.
    public init(
        connectionId: String,
        store: InstallationStore,
        transportProvider: @escaping @Sendable () async throws -> any APITransport,
        openingWords: String,
        journeys: Journeys = .shared,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.connectionId = connectionId
        self.store = store
        sessionID = store.connection(byId: connectionId)?.installationSessionID
        self.transportProvider = transportProvider
        self.journeys = journeys
        self.openingWords = openingWords
        self.now = now
    }

    /// Sends what waits, oldest first, and says what came of it; nothing where nothing did — there
    /// was none, or none could go now. A sending already on its way is not made again: this one
    /// returns at once with nothing.
    public func send() async -> ShareOutboxReport? {
        let entered: Bool = lock.withLock {
            guard !sending else { return false }
            sending = true
            return true
        }
        guard entered else { return nil }
        defer { lock.withLock { sending = false } }
        let came = await drain()
        return came.happened ? came : nil
    }

    // MARK: - Inside

    private enum Stopped: Error {
        case filesMissing
        /// Another session of the installation stands now, with a share on its way.
        case sessionChanged
    }

    private enum Verdict {
        case sent
        case dropped(ShareOutboxReport.Reason)
        case waits
    }

    private func drain() async -> ShareOutboxReport {
        var came = ShareOutboxReport()
        guard let offline = try? store.offlineStore(forConnectionId: connectionId, underSession: sessionID) else { return came }
        let queue = ShareQueue(store: offline)
        guard let waiting = try? queue.pending() else { return came }
        for record in waiting {
            if Task.isCancelled { break }
            if record.sentAt != nil || record.sessionID != sessionID {
                journeys.finish(record.journeyID, record.sentAt != nil ? .success : .abandoned)
                // Sent already, and only to be taken away; or put in under another session of the
                // installation, which is not this one's to send.
                try? queue.remove(record.id)
                continue
            }
            switch await carry(record, queue: queue) {
            case .sent:
                journeys.finish(record.journeyID, .success)
                came.sent += 1
                came.sentTo.append(record.target)
            case .dropped(let reason):
                let result: JourneyResult = switch reason {
                case .gone: .unavailable
                case .refused: .other
                default: .invalid
                }
                journeys.finish(record.journeyID, result)
                came.undelivered.append(ShareOutboxReport.Undelivered(target: record.target.name, reason: reason))
                try? queue.remove(record.id)
            case .waits:
                return came
            }
        }
        return came
    }

    private func carry(_ record: ShareRecord, queue: ShareQueue) async -> Verdict {
        // Before anything is asked of the server: a share whose files are gone, or hold more than
        // an upload takes (`UploadPolicy`, as the plan held them to), can neither go nor be made
        // to, and is not worth an opening.
        for file in record.files {
            guard let url = try? queue.fileURL(record.id, slot: file.slot), Self.stillThere(url) else {
                return .dropped(.filesMissing)
            }
            if case .tooLarge(let kind, _)? = UploadPolicy.refusal(bytes: file.byteCount, mimeType: file.mimeType) {
                return .dropped(.tooLarge(kind: kind))
            }
        }
        do {
            switch record.target {
            case .agent(let agentId, _):
                try await toTheAgent(record, agentId: agentId, queue: queue)
            case .conversation(let conversationId, _):
                let attachments = try await upload(record, to: conversationId, queue: queue)
                let _: MessageSent = try await send(
                    ConversationFlow.messagesPath(conversationId),
                    SendMessage(
                        clientMessageId: record.clientMessageId, text: ShareComposition.message(record), attachmentIds: attachments
                    ),
                    key: record.clientMessageId
                )
            }
        } catch let refusal as UploadRefused {
            switch refusal.reason {
            case .typeRefused: return .dropped(.typeRefused)
            case .tooLarge(let kind, _): return .dropped(.tooLarge(kind: kind))
            case .boxNotRunning: return .waits
            }
        } catch Stopped.filesMissing {
            return .dropped(.filesMissing)
        } catch Stopped.sessionChanged {
            // Left where it is: the next sending takes it away, as one put in under another session.
            return .waits
        } catch {
            switch InstallationProblem.of(error) {
            case .refused("api-not-found", _, 404):
                return .dropped(.gone)
            case let problem where InstallationProblem.isFinal(problem) && problem != .accessRemoved:
                if case .refused(let code, _, _) = problem { return .dropped(.refused(code: code)) }
                return .waits
            default:
                return .waits
            }
        }
        var sent = record
        sent.sentAt = now()
        try? queue.save(sent)
        try? queue.remove(record.id)
        return .sent
    }

    private func toTheAgent(_ record: ShareRecord, agentId: String, queue: ShareQueue) async throws {
        if record.files.isEmpty {
            let _: ConversationStarted = try await send(
                "/api/v1/conversations", ShareComposition.opening(record), key: record.clientMessageId
            )
            return
        }
        if let opened = record.openedConversationId {
            try await follow(record, to: opened, queue: queue)
            return
        }
        if let opening = record.opening {
            // Asked for before, and the conversation it made not written down: asked for again word
            // for word under the same key, which the server answers with that conversation.
            try await openThenFollow(record, by: opening, queue: queue)
            return
        }
        if let own = try await ownConversation(of: agentId) {
            let attachments = try await upload(record, to: own, queue: queue)
            let _: ConversationStarted = try await send(
                "/api/v1/conversations", ShareComposition.opening(record, attachmentIds: attachments), key: record.clientMessageId
            )
            return
        }
        // No conversation of the agent's own yet: the words open it, and the files follow. Which
        // opening that is — word for word — is written down before it is asked for, so that a try
        // again asks for the same one, and never — with the conversation since come into the list —
        // a different request under the same key. The conversation it makes is written down before
        // the files are asked for.
        let opening = ShareOpening(text: record.words.isEmpty ? openingWords : record.words)
        var begun = record
        begun.opening = opening
        try queue.save(begun)
        try await openThenFollow(begun, by: opening, queue: queue)
    }

    /// Asks for the opening, writes down the conversation it made, and sends the files after it there.
    private func openThenFollow(_ record: ShareRecord, by opening: ShareOpening, queue: ShareQueue) async throws {
        let started: ConversationStarted = try await send(
            "/api/v1/conversations", ShareComposition.opening(record, words: opening.text), key: record.clientMessageId
        )
        var opened = record
        opened.openedConversationId = started.conversation.id
        try queue.save(opened)
        try await follow(record, to: started.conversation.id, queue: queue)
    }

    /// The files of a share whose conversation was opened before, as the next message in it.
    private func follow(_ record: ShareRecord, to conversationId: String, queue: ShareQueue) async throws {
        let attachments = try await upload(record, to: conversationId, queue: queue)
        let _: MessageSent = try await send(
            ConversationFlow.messagesPath(conversationId),
            SendMessage(clientMessageId: record.fileMessageId, text: "", attachmentIds: attachments),
            key: record.fileMessageId
        )
    }

    /// How many pages of the list are read for the agent's own conversation.
    private static let listPages = 5

    /// The agent's own conversation, as the list knows it: the `main` one this phone may write in.
    /// The list is by what was written last, so the one may be past the first page: read on, a few
    /// pages, until it is found or no page is left.
    private func ownConversation(of agentId: String) async throws -> String? {
        let agent = await ConversationFlow.query(agentId)
        var cursor: String?
        for _ in 0..<Self.listPages {
            var path = "/api/v1/conversations?agentId=\(agent)&limit=100"
            if let cursor { path += "&cursor=\(await ConversationFlow.query(cursor))" }
            let page: ConversationPage = try await get(path)
            if let own = page.items.first(where: { $0.kind == .known(.main) && $0.canWrite })?.id { return own }
            guard let next = page.nextCursor else { return nil }
            cursor = next
        }
        return nil
    }

    /// The key of one file's upload: from the share's id and the file's slot, so that asked for
    /// again it is the same upload. The contract takes eight to 128 characters; a key that falls
    /// short — a share's id of one or two letters — is made long enough with full stops, which no
    /// share's id holds, so no two files come by one key.
    static func uploadKey(shareId: String, slot: Int) -> String {
        let key = "up_\(shareId)_\(slot)"
        return key.count < 8 ? key + String(repeating: ".", count: 8 - key.count) : key
    }

    /// Each file where a file sent in the conversation goes (`POST /uploads`); the ids to send with.
    private func upload(_ record: ShareRecord, to conversationId: String, queue: ShareQueue) async throws -> [String] {
        var ids: [String] = []
        for file in record.files {
            guard let bytes = try? Data(contentsOf: try queue.fileURL(record.id, slot: file.slot)) else {
                throw Stopped.filesMissing
            }
            if let reason = UploadPolicy.refusal(bytes: bytes.count, mimeType: file.mimeType) {
                throw UploadRefused(reason: reason)
            }
            let transport = try await transportProvider()
            try stillThisSession()
            let response = try await transport.send(TransportRequest(
                method: "POST",
                path: "/api/v1/uploads?conversationId=\(ConversationFlow.query(conversationId))&name=\(ConversationFlow.query(file.name))",
                headers: ["content-type": file.mimeType],
                body: bytes,
                // Kept from try to try: asked for again, the server answers with the same upload, and
                // the message that names it is the same one.
                idempotencyKey: Self.uploadKey(shareId: record.id, slot: file.slot)
            ))
            if let problem = InstallationProblem.check(response) {
                throw UploadRefused.of(problem, mimeType: file.mimeType) ?? problem
            }
            ids.append(try JSONDecoder().decode(Upload.self, from: response.body).id)
        }
        return ids
    }

    /// The installation is still under the session this sending began with. Signed in again, or
    /// paired with another Mac, while a share was on its way, the rest of it is not sent under the
    /// new one: what was put in before belongs to the session it was put in under. Asked after the
    /// transport was made, which is where the app picks the session that stands.
    private func stillThisSession() throws {
        guard store.connection(byId: connectionId)?.installationSessionID == sessionID else { throw Stopped.sessionChanged }
    }

    private static func stillThere(_ url: URL?) -> Bool {
        url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    private func send<Answer: Decodable, Body: Encodable & Sendable>(
        _ path: String, _ body: Body, key: String?
    ) async throws -> Answer {
        let transport = try await transportProvider()
        try stillThisSession()
        let response = try await transport.send(TransportRequest(
            method: "POST", path: path, headers: ["content-type": "application/json", "accept": "application/json"],
            body: try JSONEncoder().encode(body), idempotencyKey: key
        ).tracingSends(in: journeys))
        if let problem = InstallationProblem.check(response) { throw problem }
        return try JSONDecoder().decode(Answer.self, from: response.body)
    }

    private func get<Answer: Decodable>(_ path: String) async throws -> Answer {
        let transport = try await transportProvider()
        try stillThisSession()
        let response = try await transport.send(TransportRequest(method: "GET", path: path, headers: ["accept": "application/json"]))
        if let problem = InstallationProblem.check(response) { throw problem }
        return try JSONDecoder().decode(Answer.self, from: response.body)
    }
}
