import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// What the list of what waits is asked for, besides its pages (`GET /api/v1/inbox`; `INV-2997`).
public struct InboxFilter: Equatable, Sendable {
    /// Only what waits on one agent.
    public var agentId: String?
    /// Only one kind of thing, by its name as the contract writes it (`approval`, `question`, …).
    public var kind: String?
    /// Only what is merely to read, each with its default, and nothing that needs the person.
    public var onlyToRead: Bool
    /// Words looked for in what waits: the contract takes 200 characters.
    public var words: String

    public init(agentId: String? = nil, kind: String? = nil, onlyToRead: Bool = false, words: String = "") {
        self.agentId = agentId
        self.kind = kind
        self.onlyToRead = onlyToRead
        self.words = words
    }

    /// The list as it is, asked for by nothing.
    public static let none = InboxFilter()

    /// Whether anything is asked for beyond the list itself.
    public var isEmpty: Bool {
        (agentId ?? "").isEmpty && (kind ?? "").isEmpty && !onlyToRead && sought.isEmpty
    }

    /// The words as they are asked for: what was typed, without the ends, to the contract's length.
    public var sought: String {
        InboxFlow.limited(words.trimmingCharacters(in: .whitespacesAndNewlines), scalarsAtMost: 200)
    }

    /// The parameters of the list asked for with this filter, `?` first.
    func query(limit: Int) -> String {
        // What is only to read comes with the rest: a kind looked for may be one of those.
        var parts = ["include=information"]
        if let agentId, !agentId.isEmpty { parts.append("agentId=\(InboxFlow.query(agentId))") }
        if let kind, !kind.isEmpty { parts.append("kind=\(InboxFlow.query(kind))") }
        if onlyToRead { parts.append("decision=false") }
        if !sought.isEmpty { parts.append("q=\(InboxFlow.query(sought))") }
        parts.append("limit=\(limit)")
        return "?" + parts.joined(separator: "&")
    }
}

/// The list of what waits, read with a filter (`INV-2997`): to look through it — by agent, by
/// kind, by words — and not to answer from. Nothing of it is kept: an item found here is answered
/// where it waits (`InboxFlow`), which reads the list without a filter and keeps it.
@MainActor
@Observable
public final class InboxFilteredFlow {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case ready
        case failed(InboxFlow.Problem)
    }

    public typealias Problem = InboxFlow.Problem

    /// A page as this asks for it; the contract takes 100 at most.
    public static let pageSize = 100

    public private(set) var phase = Phase.idle
    public private(set) var items: [InboxItem] = []
    public private(set) var nextCursor: String?
    /// What the list as it stands was asked with.
    public private(set) var filter = InboxFilter.none
    /// Which reading stands: a page or a failure of one before it is dropped.
    private var generation = 0
    /// Whether the page behind is being read: one at a time, so no cursor is asked for twice.
    private var readingBehind = false
    private let sessionStore: OfflineStoreOfSession
    private let transportProvider: @Sendable () async throws -> any APITransport

    public init(
        connectionId: String,
        store: InstallationStore,
        transportProvider: @escaping @Sendable () async throws -> any APITransport
    ) {
        sessionStore = OfflineStoreOfSession(store: store, connectionId: connectionId)
        self.transportProvider = transportProvider
    }

    /// Reads the first page of what the filter asks for. With nothing asked for, it is the list itself.
    public func load(_ filter: InboxFilter) async {
        generation += 1
        let asked = generation
        self.filter = filter
        phase = .loading
        // Of a sign-in that was replaced: nothing is asked for it (`INV-2994`).
        guard !sessionStore.isReplaced else {
            phase = .failed(.notAllowedHere)
            return
        }
        do {
            let transport = try await transportProvider()
            guard asked == generation else { return }
            // The sign-in can be replaced while the transport is got.
            guard !sessionStore.isReplaced else {
                phase = .failed(.notAllowedHere)
                return
            }
            let page = try JSONDecoder().decode(InboxPage.self, from: try await get("/api/v1/inbox\(filter.query(limit: Self.pageSize))", over: transport))
            guard asked == generation else { return }
            items = page.items
            nextCursor = page.nextCursor
            phase = .ready
        } catch let problem as Problem {
            guard asked == generation else { return }
            // A cursor belongs to the list it was read under: none is kept for one that did not come.
            nextCursor = nil
            phase = .failed(problem)
        } catch {
            guard asked == generation else { return }
            nextCursor = nil
            phase = .failed(Problem.of(error))
        }
    }

    /// Reads the page behind the one shown, under the filter it was asked with. A cursor belongs
    /// to one list: asked for under another, the server refuses it, and the reading fails with
    /// why — what was shown still stands, and the page is asked for again (`loadMore`) rather
    /// than the list from its first.
    public func loadMore() async {
        // One page at a time; a page that did not come through is asked for again.
        guard let cursor = nextCursor, !readingBehind, phase == .ready || phase.isAFailure else { return }
        // Of a sign-in that was replaced: nothing is asked for it (`INV-2994`).
        guard !sessionStore.isReplaced else {
            phase = .failed(.notAllowedHere)
            return
        }
        readingBehind = true
        defer { readingBehind = false }
        let asked = generation
        do {
            let transport = try await transportProvider()
            guard asked == generation else { return }
            // The sign-in can be replaced while the transport is got.
            guard !sessionStore.isReplaced else {
                phase = .failed(.notAllowedHere)
                return
            }
            let page = try JSONDecoder().decode(
                InboxPage.self,
                from: try await get("/api/v1/inbox\(filter.query(limit: Self.pageSize))&cursor=\(InboxFlow.query(cursor))", over: transport)
            )
            guard asked == generation else { return }
            let known = Set(items.map(\.id))
            items += page.items.filter { !known.contains($0.id) }
            nextCursor = page.nextCursor
            phase = .ready
        } catch let problem as Problem {
            guard asked == generation else { return }
            phase = .failed(problem)
        } catch {
            guard asked == generation else { return }
            phase = .failed(Problem.of(error))
        }
    }

    /// The reading under way is not this screen's any more: whatever it has to say is dropped.
    public func cancel() {
        generation += 1
    }

    private func get(_ path: String, over transport: any APITransport) async throws -> Data {
        let response = try await transport.send(TransportRequest(method: "GET", path: path, headers: ["accept": "application/json"]))
        if let problem = Problem.check(response) { throw problem }
        return response.body
    }
}

extension InboxFilteredFlow.Phase {
    /// A reading that did not go through: what was shown before it may still stand.
    var isAFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}
