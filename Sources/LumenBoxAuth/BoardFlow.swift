import CryptoKit
import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// An installation's board and work (`docs/106 §4.1`, `INV-2247`): read and cached; a card's
/// deliverable read on demand, and its bytes fetched for a preview, checked against the record's
/// digest. The views read the state and call the methods; nothing here touches SwiftUI, so the
/// whole flow runs in `swift test`. What it says to the person is the app's to say
/// (`App/Localization.swift`).
@MainActor
@Observable
public final class BoardFlow {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case ready
        case failed(InstallationProblem)
    }

    /// A file's bytes, as its record's link gave them.
    public struct File: Identifiable, Sendable {
        public let id: String
        public let name: String
        public let mimeType: String
        public let data: Data
    }

    public private(set) var phase: Phase = .idle
    public private(set) var board: Board?
    public private(set) var work: [Work] = []
    public private(set) var nextCursor: String?
    public private(set) var lastProblem: InstallationProblem?
    /// Which reading of the work stands (`load()`): a page asked for by an earlier one is dropped.
    private var generation = 0
    /// Counts each card read on its own (`reread`), and when: a list asked for before one of
    /// those reads, and answered after it, says the state before — a decision may have been taken
    /// while it was on its way — so the card read since is kept (`latest(_:since:)`).
    private var clock = 0
    private var rereadAt: [String: Int] = [:]
    private var activeReads: [String: UUID] = [:]
    private var cachedWorkIDs: Set<String> = []
    /// Counts the times the device's access was removed (`emptied`), and nothing else: a history
    /// or a family answered after one began is not the person's to see, while a reading that only
    /// crossed a refresh on the way (`load()`, which moves `generation`) is kept.
    private var revoked = 0
    /// Deliverables' bytes read in this visit, the oldest first. Kept in memory only.
    private var fetched: [(id: String, digest: String, file: File)] = []
    private static let fetchedAtMost = 12

    public let connectionId: String
    /// This flow's store, under the session the flow was made in (`INV-2994`): of none once
    /// another stands, so nothing of what this reads or keeps reaches a sign-in that replaced it.
    private let sessionStore: OfflineStoreOfSession
    private let transportProvider: @Sendable () async throws -> any APITransport

    public init(
        connectionId: String,
        store: InstallationStore,
        transportProvider: @escaping @Sendable () async throws -> any APITransport
    ) {
        self.connectionId = connectionId
        self.sessionStore = OfflineStoreOfSession(store: store, connectionId: connectionId)
        self.transportProvider = transportProvider
    }

    // MARK: - Reading

    /// What was last read, from the encrypted cache.
    public func cachedBoard() -> Board? {
        guard let offline = try? sessionStore.offline() else { return nil }
        return try? offline.value(Board.self, table: "board", key: "board")
    }

    public func cachedWork() -> [Work] {
        guard let offline = try? sessionStore.offline() else { return [] }
        return (try? offline.value([Work].self, table: "work", key: "list")) ?? []
    }

    /// The board, then the newest work. With nothing to reach, what was last read shows.
    /// If `/board` succeeds and `/work` fails transiently, the fresh board still shows.
    public func load() async {
        generation += 1
        let asked = generation
        let before = clock
        restoreCacheIfNeeded()
        if phase == .idle { phase = board == nil ? .loading : .ready }
        let transport: any APITransport
        do {
            transport = try await transportProvider()
            let fetchedBoard = try JSONDecoder().decode(Board.self, from: try await get("/api/v1/board?limit=200", over: transport))
            guard asked == generation else { return }
            board = Board(columns: fetchedBoard.columns.map { column in
                BoardColumn(
                    id: column.id,
                    title: column.title,
                    total: column.total,
                    cards: column.cards.map { latest($0, since: before) }
                )
            })
            phase = .ready
            lastProblem = nil
            remember()
        } catch {
            guard asked == generation else { return }
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem { emptied(by: problem) }
            if board == nil { phase = .failed(problem) }
            lastProblem = problem
            return
        }
        do {
            let page = try JSONDecoder().decode(WorkPage.self, from: try await get("/api/v1/work?limit=100", over: transport))
            guard asked == generation else { return }
            work = page.items.map { latest($0, since: before) }
            cachedWorkIDs.removeAll()
            nextCursor = page.nextCursor
            remember()
        } catch {
            guard asked == generation else { return }
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem { emptied(by: problem) }
            lastProblem = problem
        }
    }

    /// The next page of work.
    public func loadMore() async {
        guard let cursor = nextCursor else { return }
        let asked = generation
        let before = clock
        do {
            let transport = try await transportProvider()
            let page = try JSONDecoder().decode(WorkPage.self, from: try await get("/api/v1/work?limit=100&cursor=\(Self.query(cursor))", over: transport))
            guard asked == generation else { return }
            let known = Set(work.map(\.id))
            work += page.items.filter { !known.contains($0.id) }.map { latest($0, since: before) }
            nextCursor = page.nextCursor
            remember()
        } catch let problem as InstallationProblem {
            guard asked == generation else { return }
            if case .accessRemoved = problem { emptied(by: problem) }
            lastProblem = problem
        } catch {
            // Asked for again.
        }
    }

    /// One card: as this visit read it, else read (`GET /work/{id}`), falling back to disk when offline.
    public func card(_ id: String) async -> Work? {
        if let known = work.first(where: { $0.id == id }), !cachedWorkIDs.contains(id) { return known }
        if let read = await reread(id) { return read }
        guard lastRefreshProblem == .offline, cachedWorkIDs.contains(id) else { return nil }
        return work.first(where: { $0.id == id })
    }

    /// Why the last card read on its own did not go through (`refresh`): the decision it followed
    /// may have been taken all the same.
    public private(set) var lastRefreshProblem: InstallationProblem?

    /// One card read now (`GET /work/{id}`), in place of what was held — after a decision, when
    /// what was held says the state before it.
    public func refresh(_ id: String) async -> Work? {
        await reread(id)
    }

    private func reread(_ id: String) async -> Work? {
        restoreCacheIfNeeded()
        let asked = generation
        let ticket = UUID()
        activeReads[id] = ticket
        defer { if activeReads[id] == ticket { activeReads[id] = nil } }
        do {
            let transport = try await transportProvider()
            let read = try JSONDecoder().decode(Work.self, from: try await get("/api/v1/work/\(Self.component(id))", over: transport))
            guard asked == generation, !Task.isCancelled, read.id == id,
                  activeReads[id] == ticket else { return nil }
            clock += 1
            rereadAt[id] = clock
            cachedWorkIDs.remove(id)
            lastRefreshProblem = nil
            if let held = work.firstIndex(where: { $0.id == id }) {
                work[held] = read
            } else {
                work.append(read)
            }
            // The card on the board is the same work: it says the later moment too, in the column
            // it was read in — the board itself says where it stands now when read again.
            board = board.map { held in
                Board(columns: held.columns.map { column in
                    BoardColumn(
                        id: column.id,
                        title: column.title,
                        total: column.total,
                        cards: column.cards.map { $0.id == read.id ? read : $0 }
                    )
                })
            }
            remember()
            return read
        } catch {
            // A reading a `load()` superseded changes nothing — neither a card nor a failure,
            // which would say of a card the list has since read again that it was not read.
            guard asked == generation, !Task.isCancelled, activeReads[id] == ticket else { return nil }
            let problem = InstallationProblem.of(error)
            lastRefreshProblem = problem
            if case .accessRemoved = problem { emptied(by: problem) }
            lastProblem = problem
            return nil
        }
    }

    // MARK: - A task's page (`INV-2700`)

    /// What happened to a piece of work, oldest first, by its id (`GET /work/{id}/history`): who
    /// moved it, to which state, and what they said. Every page — the newest changes are on the
    /// last — within a bound of twenty, so a server with always another page does not keep the
    /// phone reading — and where that bound is reached with more behind, `historyCursor` says so
    /// and `loadMoreHistory` reads on.
    public private(set) var history: [String: [WorkChange]] = [:]
    /// Why the last reading of a piece's history did not go through, by its id.
    public private(set) var historyProblems: [String: InstallationProblem] = [:]
    /// Where a history's reading stopped with more behind it — its next page — when the bound was
    /// reached short of the end. Absent for a history read whole: nothing pretends it is whole.
    public private(set) var historyCursor: [String: String] = [:]
    /// Which reading of each task's history stands: a whole reading asked for after another
    /// supersedes it, whoever is answered last — the one asked for as the page opened must not
    /// stand over the one asked for after a decision. A continuation is part of the reading it
    /// continues.
    private var historyReadings: [String: Int] = [:]

    public func loadHistory(of workId: String) async {
        await readHistory(of: workId, from: nil)
    }

    /// The pages behind where a reading of a history stopped (`historyCursor`), within the same
    /// bound again.
    public func loadMoreHistory(of workId: String) async {
        await readHistory(of: workId, from: historyCursor[workId])
    }

    private func readHistory(of workId: String, from after: String?) async {
        let asked = revoked
        let reading: Int
        if after == nil {
            reading = (historyReadings[workId] ?? 0) &+ 1
            historyReadings[workId] = reading
        } else {
            reading = historyReadings[workId] ?? 0
        }
        do {
            let transport = try await transportProvider()
            var all: [WorkChange] = []
            var cursor = after
            var pages = 0
            repeat {
                var path = "/api/v1/work/\(Self.component(workId))/history?limit=100"
                if let cursor { path += "&cursor=\(Self.query(cursor))" }
                let page = try JSONDecoder().decode(WorkChangePage.self, from: try await get(path, over: transport))
                all += page.items
                cursor = page.nextCursor
                pages += 1
            } while cursor != nil && pages < 20
            // Answered after the device's access was removed on the way: not the person's to see.
            guard asked == revoked else { return }
            // Only the reading that stands writes: a whole reading asked for after this one has
            // superseded it, and a continuation belongs to the reading it continues — and to the
            // cursor it set out from, which two "read more"s under way together share.
            guard historyReadings[workId] == reading, after == nil || historyCursor[workId] == after else { return }
            history[workId] = (after == nil ? [] : history[workId] ?? []) + all
            historyCursor[workId] = cursor
            historyProblems[workId] = nil
        } catch {
            let problem = InstallationProblem.of(error)
            // The reading itself says the access is gone: everything goes, and nothing of it is
            // kept — not the reason, which the flow says as a whole.
            if case .accessRemoved = problem {
                emptied(by: problem)
                return
            }
            // The failure of a reading that no longer stands is not the page's to show.
            guard asked == revoked, historyReadings[workId] == reading else { return }
            historyProblems[workId] = problem
        }
    }

    /// What was read of the work made for a task: `work`, most recently changed first, and — when
    /// the bound of twenty pages stopped the reading short of the end — where the rest is.
    public struct FamilyRead: Equatable, Sendable {
        public let work: [Work]
        /// The cursor the rest is behind; nil when all of it was read.
        public let more: String?

        public init(work: [Work], more: String?) {
            self.work = work
            self.more = more
        }
    }

    /// A piece of work and everything made for it (`GET /work?topLevelId=`) — from the start, or
    /// from `after`, the cursor a reading stopped at — within a bound of twenty pages, so a server
    /// with always another page does not keep the phone reading; `more` says when that bound left
    /// some behind. Nil when it could not be read.
    public func family(of work: Work, from after: String? = nil) async -> FamilyRead? {
        let asked = revoked
        var all: [Work] = []
        var cursor = after
        var pages = 0
        do {
            let transport = try await transportProvider()
            repeat {
                var path = "/api/v1/work?topLevelId=\(Self.query(work.topLevelId))&limit=100"
                if let cursor { path += "&cursor=\(Self.query(cursor))" }
                let page = try JSONDecoder().decode(WorkPage.self, from: try await get(path, over: transport))
                let known = Set(all.map(\.id))
                all += page.items.filter { !known.contains($0.id) }
                cursor = page.nextCursor
                pages += 1
            } while cursor != nil && pages < 20
            guard asked == revoked else { return nil }
            return FamilyRead(work: all, more: cursor)
        } catch {
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem {
                emptied(by: problem)
                return nil
            }
            guard asked == revoked else { return nil }
            lastProblem = problem
            return nil
        }
    }

    /// The decision under way — one piece of work at a time.
    public private(set) var deciding: String?
    /// What the server did with the last decision that reached it.
    public private(set) var lastDecision: DecisionAck?
    /// Told, with the time, when a decision of the person's went through (`InboxFlow.onAnswered`,
    /// `INV-2701`).
    public var onDecided: (@MainActor (_ at: Date) -> Void)?
    /// Why the last decision did not go through.
    public private(set) var lastDecisionProblem: InstallationProblem?

    /// A decision about a piece of work (`POST /work/{id}/decisions`): counted as done, kept open,
    /// put off until a time, or stopped and dropped. The server's refusal comes back as it said it
    /// — `decision-refused`: something runs for it that cannot be stopped from here, and nothing
    /// was dropped. Either way the card is read again: what was held says the state before.
    public func decide(
        _ work: Work,
        _ decision: WorkDecision.Decision,
        until: Date? = nil,
        note: String? = nil
    ) async -> Bool {
        guard deciding == nil else {
            lastDecisionProblem = .busy
            return false
        }
        deciding = work.id
        defer { deciding = nil }
        lastDecisionProblem = nil
        // Put off with no time named: asked again tomorrow.
        let putOffUntil = decision == .putOff ? until ?? Date().addingTimeInterval(24 * 60 * 60) : nil
        do {
            let transport = try await transportProvider()
            let body = try JSONEncoder().encode(
                WorkDecision(decision: .known(decision), until: putOffUntil.map(InboxFlow.timestamp), note: note)
            )
            let response = try await transport.send(TransportRequest(
                method: "POST",
                path: "/api/v1/work/\(Self.component(work.id))/decisions",
                headers: ["content-type": "application/json", "accept": "application/json"],
                body: body,
                idempotencyKey: UUID().uuidString.lowercased()
            ))
            if let problem = InstallationProblem.check(response) { throw problem }
            lastDecision = try JSONDecoder().decode(DecisionAck.self, from: response.body)
            onDecided?(Date())
        } catch {
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem { emptied(by: problem) }
            lastDecisionProblem = problem
            _ = await reread(work.id)
            return false
        }
        _ = await reread(work.id)
        return true
    }

    /// The record as read in a list asked for at `before`, unless that work's card was read on
    /// its own since: that one says a later moment.
    private func latest(_ read: Work, since before: Int) -> Work {
        guard let at = rereadAt[read.id], at > before, let held = work.first(where: { $0.id == read.id }) else {
            return read
        }
        return held
    }

    /// The device's access is gone: what was read — the board, the work, every task's history —
    /// is not the person's to see any more, and whatever was asked for before is dropped on its
    /// way back.
    private func emptied(by problem: InstallationProblem) {
        generation += 1
        revoked += 1
        board = nil
        work = []
        cachedWorkIDs.removeAll()
        nextCursor = nil
        history = [:]
        historyCursor = [:]
        historyProblems = [:]
        phase = .failed(problem)
    }

    // MARK: - Files

    private static let attachmentLimit: Int64 = 25 * 1_024 * 1_024
    private static let attachmentMissing = InstallationProblem.refused(code: "attachment-missing", message: "", status: 404)
    private static let attachmentTooLarge = InstallationProblem.refused(code: "attachment-too-large", message: "", status: 413)

    /// The copy as sent, or the explicitly linked deliverable if the copy is gone.
    public func file(of attachment: MessageAttachment, in conversationId: String) async throws -> File {
        if attachment.unavailable != true {
            do {
                return try await sentFile(attachment.id, in: conversationId)
            } catch {
                guard case InstallationProblem.refused("attachment-missing", _, 404) = error,
                      attachment.deliverableId != nil else { throw error }
            }
        }
        guard let id = attachment.deliverableId else { throw Self.attachmentMissing }
        let record = try await deliverable(id)
        guard record.id == id, record.sizeBytes >= 0 else { throw InstallationProblem.unexpected }
        guard record.sizeBytes <= Self.attachmentLimit else { throw Self.attachmentTooLarge }
        let file = try await file(of: record)
        guard file.data.count <= Self.attachmentLimit else { throw Self.attachmentTooLarge }
        return file
    }

    private func sentFile(_ id: String, in conversationId: String) async throws -> File {
        let path = "/api/v1/attachments/\(Self.component(id))"
        do {
            let transport = try await transportProvider()
            let record = try JSONDecoder().decode(Attachment.self, from: try await get(path, over: transport))
            guard record.id == id, record.conversationId == conversationId else { throw InstallationProblem.unexpected }
            guard record.sizeBytes <= Self.attachmentLimit else { throw Self.attachmentTooLarge }
            let prefix = path + "/content?link="
            guard record.url.hasPrefix(prefix), record.sizeBytes >= 0 else { throw InstallationProblem.unexpected }
            let link = record.url.dropFirst(prefix.count)
            let linkCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
            guard !link.isEmpty, link.unicodeScalars.allSatisfy(linkCharacters.contains) else { throw InstallationProblem.unexpected }
            let response = try await transport.send(TransportRequest(method: "GET", path: record.url, requiresCredential: false))
            if let problem = InstallationProblem.check(response) { throw problem }
            guard response.body.count <= Self.attachmentLimit else { throw Self.attachmentTooLarge }
            guard response.body.count == record.sizeBytes, Self.matches(response.body, digest: record.sha256) else {
                throw InstallationProblem.unexpected
            }
            return File(id: id, name: record.name, mimeType: record.mimeType, data: response.body)
        } catch {
            throw InstallationProblem.of(error)
        }
    }

    /// A deliverable's record (`GET /deliverables/{id}`), with the link its bytes are at for five
    /// minutes.
    public func deliverable(_ id: String) async throws -> Deliverable {
        let transport = try await transportProvider()
        do {
            return try JSONDecoder().decode(Deliverable.self, from: try await get("/api/v1/deliverables/\(Self.component(id))", over: transport))
        } catch {
            throw InstallationProblem.of(error)
        }
    }

    /// A deliverable's bytes, read through the record's link and checked against its digest —
    /// once per deliverable per visit: a record read again with the same digest is not asked for
    /// again.
    public func file(of deliverable: Deliverable) async throws -> File {
        if let known = fetched.first(where: { $0.id == deliverable.id }) {
            if known.digest == deliverable.sha256 { return known.file }
            fetched.removeAll { $0.id == deliverable.id }
        }
        let transport = try await transportProvider()
        let response: TransportResponse
        do {
            response = try await transport.send(TransportRequest(method: "GET", path: deliverable.url))
        } catch {
            throw InstallationProblem.of(error)
        }
        if let problem = InstallationProblem.check(response) { throw problem }
        guard Self.matches(response.body, digest: deliverable.sha256) else { throw InstallationProblem.unexpected }
        let file = File(id: deliverable.id, name: deliverable.name, mimeType: deliverable.mimeType, data: response.body)
        fetched.append((deliverable.id, deliverable.sha256, file))
        if fetched.count > Self.fetchedAtMost { fetched.removeFirst() }
        return file
    }

    // MARK: - Inside

    private static func matches(_ bytes: Data, digest: String) -> Bool {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() == digest.lowercased()
    }

    private func get(_ path: String, over transport: any APITransport) async throws -> Data {
        let response = try await transport.send(TransportRequest(method: "GET", path: path, headers: ["accept": "application/json"]))
        if let problem = InstallationProblem.check(response) { throw problem }
        return response.body
    }

    private func remember() {
        guard let offline = try? sessionStore.offline() else { return }
        if let board { try? offline.put(board, table: "board", key: "board") }
        try? offline.put(work, table: "work", key: "list")
    }

    private func restoreCacheIfNeeded() {
        guard phase == .idle, board == nil, work.isEmpty else { return }
        board = cachedBoard()
        work = cachedWork()
        cachedWorkIDs = Set(work.map(\.id))
    }

    private static func component(_ id: String) -> String {
        ConversationFlow.component(id)
    }

    private static func query(_ value: String) -> String { component(value) }
}
