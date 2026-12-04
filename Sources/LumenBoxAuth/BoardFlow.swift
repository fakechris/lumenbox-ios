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

    /// A deliverable's bytes, as its record's link gave them.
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
    /// Deliverables' bytes read in this visit, the oldest first. What was handed over does not
    /// change (`DeliverableRef`: copied when it was handed over), so bytes once checked against a
    /// record's digest are that deliverable's — an image drawn inline in a conversation is read
    /// again each time its row comes back into view. Kept to a short run of them, in memory only.
    private var fetched: [(id: String, digest: String, file: File)] = []
    private static let fetchedAtMost = 12

    public let connectionId: String
    private let store: InstallationStore
    private let transportProvider: @Sendable () async throws -> any APITransport

    public init(
        connectionId: String,
        store: InstallationStore,
        transportProvider: @escaping @Sendable () async throws -> any APITransport
    ) {
        self.connectionId = connectionId
        self.store = store
        self.transportProvider = transportProvider
    }

    // MARK: - Reading

    /// What was last read, from the encrypted cache.
    public func cachedBoard() -> Board? {
        guard let offline = try? store.offlineStore(forConnectionId: connectionId) else { return nil }
        return try? offline.value(Board.self, table: "board", key: "board")
    }

    public func cachedWork() -> [Work] {
        guard let offline = try? store.offlineStore(forConnectionId: connectionId) else { return [] }
        return (try? offline.value([Work].self, table: "work", key: "list")) ?? []
    }

    /// The board, then the newest work. With nothing to reach, what was last read shows.
    /// If `/board` succeeds and `/work` fails transiently, the fresh board still shows.
    public func load() async {
        generation += 1
        let asked = generation
        if board == nil, work.isEmpty {
            board = cachedBoard()
            work = cachedWork()
            phase = board == nil ? .loading : .ready
        }
        let transport: any APITransport
        do {
            transport = try await transportProvider()
            let fetchedBoard = try JSONDecoder().decode(Board.self, from: try await get("/api/v1/board?limit=200", over: transport))
            guard asked == generation else { return }
            board = fetchedBoard
            phase = .ready
            lastProblem = nil
            remember()
        } catch {
            guard asked == generation else { return }
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem { board = nil; work = []; nextCursor = nil }
            if board == nil { phase = .failed(problem) }
            lastProblem = problem
            return
        }
        do {
            let page = try JSONDecoder().decode(WorkPage.self, from: try await get("/api/v1/work?limit=100", over: transport))
            guard asked == generation else { return }
            work = page.items
            nextCursor = page.nextCursor
            remember()
        } catch {
            guard asked == generation else { return }
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem {
                board = nil
                work = []
                nextCursor = nil
                phase = .failed(problem)
            }
            lastProblem = problem
        }
    }

    /// The next page of work.
    public func loadMore() async {
        guard let cursor = nextCursor else { return }
        let asked = generation
        do {
            let transport = try await transportProvider()
            let page = try JSONDecoder().decode(WorkPage.self, from: try await get("/api/v1/work?limit=100&cursor=\(Self.query(cursor))", over: transport))
            guard asked == generation else { return }
            let known = Set(work.map(\.id))
            work += page.items.filter { !known.contains($0.id) }
            nextCursor = page.nextCursor
            remember()
        } catch let problem as InstallationProblem {
            guard asked == generation else { return }
            if case .accessRemoved = problem {
                generation += 1
                board = nil
                work = []
                nextCursor = nil
                phase = .failed(problem)
            }
            lastProblem = problem
        } catch {
            // Asked for again.
        }
    }

    /// One card: as the lists hold it, else read (`GET /work/{id}`), kept with the rest, and cached.
    public func card(_ id: String) async -> Work? {
        if let known = work.first(where: { $0.id == id }) { return known }
        return await reread(id)
    }

    /// One card read now (`GET /work/{id}`), in place of what was held — after a decision, when
    /// what was held says the state before it.
    public func refresh(_ id: String) async -> Work? {
        await reread(id)
    }

    private func reread(_ id: String) async -> Work? {
        let asked = generation
        do {
            let transport = try await transportProvider()
            let read = try JSONDecoder().decode(Work.self, from: try await get("/api/v1/work/\(Self.component(id))", over: transport))
            guard asked == generation else { return nil }
            if let held = work.firstIndex(where: { $0.id == id }) {
                work[held] = read
            } else {
                work.append(read)
            }
            remember()
            return read
        } catch {
            guard asked == generation else { return nil }
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem {
                generation += 1
                board = nil
                work = []
                nextCursor = nil
                phase = .failed(problem)
            }
            lastProblem = problem
            return nil
        }
    }

    // MARK: - A task's page (`INV-2700`)

    /// What happened to a piece of work, oldest first, by its id (`GET /work/{id}/history`): who
    /// moved it, to which state, and what they said.
    public private(set) var history: [String: [WorkChange]] = [:]
    /// Why the last reading of a piece's history did not go through, by its id.
    public private(set) var historyProblems: [String: InstallationProblem] = [:]

    public func loadHistory(of workId: String) async {
        do {
            let transport = try await transportProvider()
            let page = try JSONDecoder().decode(
                WorkChangePage.self,
                from: try await get("/api/v1/work/\(Self.component(workId))/history", over: transport)
            )
            history[workId] = page.items
            historyProblems[workId] = nil
        } catch {
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem { emptied(by: problem) }
            historyProblems[workId] = problem
        }
    }

    /// A piece of work and everything made for it (`GET /work?topLevelId=`), every page — a bound
    /// of twenty, so a server with always another page does not keep the phone reading — most
    /// recently changed first. Nil when it could not be read.
    public func family(of work: Work) async -> [Work]? {
        var all: [Work] = []
        var cursor: String?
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
            return all
        } catch {
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem { emptied(by: problem) }
            lastProblem = problem
            return nil
        }
    }

    /// The decision under way — one piece of work at a time.
    public private(set) var deciding: String?
    /// What the server did with the last decision that reached it.
    public private(set) var lastDecision: DecisionAck?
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

    /// The device's access is gone: what was read is not the person's to see any more.
    private func emptied(by problem: InstallationProblem) {
        generation += 1
        board = nil
        work = []
        nextCursor = nil
        phase = .failed(problem)
    }

    // MARK: - Deliverables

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
        let digest = SHA256.hash(data: response.body).map { String(format: "%02x", $0) }.joined()
        guard digest.lowercased() == deliverable.sha256.lowercased() else { throw InstallationProblem.unexpected }
        let file = File(id: deliverable.id, name: deliverable.name, mimeType: deliverable.mimeType, data: response.body)
        fetched.append((deliverable.id, deliverable.sha256, file))
        if fetched.count > Self.fetchedAtMost { fetched.removeFirst() }
        return file
    }

    // MARK: - Inside

    private func get(_ path: String, over transport: any APITransport) async throws -> Data {
        let response = try await transport.send(TransportRequest(method: "GET", path: path, headers: ["accept": "application/json"]))
        if let problem = InstallationProblem.check(response) { throw problem }
        return response.body
    }

    private func remember() {
        guard let offline = try? store.offlineStore(forConnectionId: connectionId) else { return }
        if let board { try? offline.put(board, table: "board", key: "board") }
        try? offline.put(work, table: "work", key: "list")
    }

    private static func component(_ id: String) -> String {
        ConversationFlow.component(id)
    }

    private static func query(_ value: String) -> String { component(value) }
}
