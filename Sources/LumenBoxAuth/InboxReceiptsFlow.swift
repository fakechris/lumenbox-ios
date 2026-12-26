import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// What became of what waited on the person (`GET /api/v1/inbox/receipts`; `INV-2997`). The server
/// answers from a place forward — the `durableSeq` of its last answer, kept here in the
/// installation's own store — so a reading asks only for what is new, and goes on while the server
/// says more follow. What was read is kept, the newest thousand, to be read again while the
/// installation cannot be reached.
@MainActor
@Observable
public final class InboxReceiptsFlow {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case ready
        case failed(InboxFlow.Problem)
    }

    public typealias Problem = InboxFlow.Problem

    /// A page as this asks for it; the contract takes 100 at most.
    public static let pageSize = 100
    /// The most kept here, the oldest dropped first: what is older is still the server's to read,
    /// for the thirty days it keeps receipts.
    public static let keptAtMost = 1_000
    /// The pages one reading reads before it stops and says more follow: a list is brought up to
    /// date at once, and a server that always has another page does not keep the phone reading.
    public static let pagesAtOnce = 10

    static let table = "inboxReceipts"
    static let listKey = "list"
    static let placeKey = "place"

    /// The place the last reading ended, as it is kept.
    private struct Place: Codable {
        let seq: Int64
    }

    public private(set) var phase = Phase.idle
    /// Newest first.
    public private(set) var receipts: [InboxReceipt] = []
    var onPage: (([InboxReceipt]) -> Void)?
    var onAccessRemoved: (() -> Void)?
    /// Whether more follow what was read: read on (`loadMore`) and they come.
    public private(set) var hasMore = false
    /// The server let go of what came before its answer (`reset`): what was kept here of that was
    /// dropped with it, and the list is now what the server still has.
    public private(set) var wasReset = false
    /// Why the latest reading did not go through, when it did not: what was kept still stands.
    public private(set) var lastProblem: Problem?

    /// What was read, oldest first, as the server lists it.
    private var kept: [InboxReceipt] = []
    /// The place after the last receipt read: where the next reading begins.
    private var place: Int64?
    /// Whether a reading is under way: one at a time, so what one reads is not undone by what
    /// another read before it.
    private var reading = false
    private var revoked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    let connectionId: String
    private let sessionStore: OfflineStoreOfSession
    private let transportProvider: @Sendable () async throws -> any APITransport

    public init(
        connectionId: String,
        store: InstallationStore,
        transportProvider: @escaping @Sendable () async throws -> any APITransport
    ) {
        self.connectionId = connectionId
        sessionStore = OfflineStoreOfSession(store: store, connectionId: connectionId)
        self.transportProvider = transportProvider
    }

    /// What was last read, from the installation's store: shown before anything is asked.
    public func cached() -> [InboxReceipt] {
        guard !revoked else { return [] }
        readKept()
        return kept.reversed()
    }

    /// Inbox refresh must not replay an offline answer ahead of a receipt already in flight.
    func synchronize() async {
        if reading {
            await withCheckedContinuation { waiters.append($0) }
        } else {
            await load()
        }
    }

    private func finishReading() {
        reading = false
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }

    /// Brings the list up to date: what was kept is shown at once, then what is new is read from
    /// the place the last reading ended, page by page, until the server has no more or
    /// `pagesAtOnce` are read.
    public func load() async {
        guard !reading, !revoked else { return }
        reading = true
        defer { finishReading() }
        if kept.isEmpty { readKept() }
        wasReset = false
        lastProblem = nil
        phase = kept.isEmpty ? .loading : .ready
        for _ in 0 ..< Self.pagesAtOnce {
            // A page that did not come through ends the reading: what was kept still stands.
            guard await readOnePage() else { return }
            if !hasMore { break }
        }
    }

    /// Reads on from where the last reading stopped, one page.
    public func loadMore() async {
        guard hasMore, !reading, case .ready = phase else { return }
        reading = true
        defer { finishReading() }
        _ = await readOnePage()
    }

    /// Whether the page came through.
    private func readOnePage() async -> Bool {
        // Of a sign-in that was replaced: nothing is asked or kept for it (`INV-2994`).
        guard !sessionStore.isReplaced else {
            phase = .failed(.notAllowedHere)
            return false
        }
        guard let offline = try? sessionStore.offline() else {
            phase = .failed(.unexpected)
            return false
        }
        phase = kept.isEmpty ? .loading : .ready
        do {
            let transport = try await transportProvider()
            // The sign-in can be replaced while the transport is got.
            guard !sessionStore.isReplaced else {
                phase = .failed(.notAllowedHere)
                return false
            }
            let response = try await transport.send(TransportRequest(
                method: "GET",
                path: "/api/v1/inbox/receipts?since=\(place ?? 0)&limit=\(Self.pageSize)",
                headers: ["accept": "application/json"]
            ))
            guard !revoked else { return false }
            if let problem = Problem.check(response) { throw problem }
            let page = try JSONDecoder().decode(InboxReceiptPage.self, from: response.body)
            guard !sessionStore.isReplaced else {
                phase = .failed(.notAllowedHere)
                return false
            }
            if page.reset {
                kept = []
                wasReset = true
            }
            var known = Set(kept.map(\.id))
            kept += page.items.filter { known.insert($0.id).inserted }
            if kept.count > Self.keptAtMost { kept.removeFirst(kept.count - Self.keptAtMost) }
            place = page.durableSeq
            hasMore = page.hasMore
            // Kept for a reading while the installation cannot be reached; a keeping that fails
            // is not the reading's failure.
            try? offline.put(kept, table: Self.table, key: Self.listKey)
            try? offline.put(Place(seq: page.durableSeq), table: Self.table, key: Self.placeKey)
            receipts = kept.reversed()
            onPage?(page.items)
            lastProblem = nil
            phase = .ready
            return true
        } catch let problem as Problem {
            failed(problem)
        } catch {
            failed(Problem.of(error))
        }
        return false
    }

    func clear() {
        revoked = true
        if let offline = try? sessionStore.offline() {
            try? offline.deleteRow(table: Self.table, key: Self.listKey)
            try? offline.deleteRow(table: Self.table, key: Self.placeKey)
        }
        kept = []
        receipts = []
        place = nil
        hasMore = false
        lastProblem = .accessRemoved
        phase = .failed(.accessRemoved)
    }

    private func failed(_ problem: Problem) {
        guard !revoked else { return }
        if problem == .accessRemoved {
            clear()
            onAccessRemoved?()
            return
        }
        lastProblem = problem
        phase = kept.isEmpty ? .failed(problem) : .ready
    }

    private func readKept() {
        guard let offline = try? sessionStore.offline() else { return }
        kept = (try? offline.value([InboxReceipt].self, table: Self.table, key: Self.listKey)) ?? []
        place = (try? offline.value(Place.self, table: Self.table, key: Self.placeKey))?.seq
        receipts = kept.reversed()
    }
}
