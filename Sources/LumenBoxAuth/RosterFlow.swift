import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// An installation's agents and what each is doing (`INV-2697`): `/api/v1/agents` across its
/// pages, and the work in `doing`, read and cached. With these, the installation's conversations
/// and what waits in it, the app lays out its roster (`RosterPresentation`). The views read the
/// state and call the methods; nothing here touches SwiftUI, so the whole flow runs in `swift test`.
@MainActor
@Observable
public final class RosterFlow {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case ready
        case failed(InstallationProblem)
    }

    public private(set) var phase: Phase = .idle
    public private(set) var agents: [Agent] = []
    /// How much work each agent has in `doing` (`GET /work?state=doing`), by agent id.
    public private(set) var doing: [String: Int] = [:]
    /// Why the work in `doing` was not read, when the agents were and it was not.
    public private(set) var lastProblem: InstallationProblem?
    /// Which reading stands (`load()`): a page asked for by an earlier one is dropped.
    private var generation = 0

    public let connectionId: String
    private let store: InstallationStore
    private let transportProvider: @Sendable () async throws -> any APITransport
    private let pageLimit: Int
    private let maxPages: Int

    /// - Parameters:
    ///   - pageLimit: how many agents or cards of work to a page, 100 at most.
    ///   - maxPages: how many pages of each to read before the reading is called unfinished.
    public init(
        connectionId: String,
        store: InstallationStore,
        transportProvider: @escaping @Sendable () async throws -> any APITransport,
        pageLimit: Int = 100,
        maxPages: Int = 100
    ) {
        self.connectionId = connectionId
        self.store = store
        self.transportProvider = transportProvider
        self.pageLimit = max(1, min(pageLimit, 100))
        self.maxPages = max(1, maxPages)
    }

    // MARK: - Reading

    /// What was last read, from the encrypted cache.
    public func cachedAgents() -> [Agent] {
        guard let offline = try? store.offlineStore(forConnectionId: connectionId) else { return [] }
        return (try? offline.value([Agent].self, table: "roster", key: "agents")) ?? []
    }

    public func cachedDoing() -> [String: Int] {
        guard let offline = try? store.offlineStore(forConnectionId: connectionId) else { return [:] }
        return (try? offline.value([String: Int].self, table: "roster", key: "doing")) ?? [:]
    }

    /// The agents, then the work in `doing`. With nothing to reach, what was last read shows.
    /// The work is the status line's refinement: unreadable, what was read before stands and the
    /// agents still show.
    public func load() async {
        generation += 1
        let asked = generation
        if agents.isEmpty {
            agents = cachedAgents()
            doing = cachedDoing()
            phase = agents.isEmpty ? .loading : .ready
        }
        guard let transport = try? await transportProvider() else {
            guard asked == generation else { return }
            if agents.isEmpty { phase = .failed(.offline) }
            return
        }
        do {
            let read = try await everyPage(of: transport, list: "/api/v1/agents") { page in
                let agents = try JSONDecoder().decode(AgentPage.self, from: page)
                return (agents.items.map(\.id), agents.items, agents.nextCursor)
            }
            guard asked == generation else { return }
            agents = read
            phase = .ready
            lastProblem = nil
            remember()
        } catch {
            guard asked == generation else { return }
            failed(InstallationProblem.of(error))
            return
        }
        do {
            let read = try await everyPage(of: transport, list: "/api/v1/work", filter: "state=doing") { page in
                let work = try JSONDecoder().decode(WorkPage.self, from: page)
                return (work.items.map(\.id), work.items, work.nextCursor)
            }
            guard asked == generation else { return }
            var counted: [String: Int] = [:]
            for card in read {
                guard let agentId = card.agentId else { continue }
                counted[agentId, default: 0] += 1
            }
            doing = counted
            lastProblem = nil
            remember()
        } catch let problem as InstallationProblem where problem == .accessRemoved {
            guard asked == generation else { return }
            failed(problem)
        } catch {
            guard asked == generation else { return }
            lastProblem = InstallationProblem.of(error)
        }
    }

    // MARK: - Inside

    /// One list across its pages, an item taken once, until a page says there is no next. A page
    /// that names a cursor read before, or more pages than `maxPages`, is not a whole list either,
    /// and is not shown as one.
    ///
    /// - Parameters:
    ///   - filter: what the list is narrowed to, as the query already writes it (`state=doing`).
    private func everyPage<Item>(
        of transport: any APITransport,
        list: String,
        filter: String = "",
        decode: (Data) throws -> (ids: [String], items: [Item], next: String?)
    ) async throws -> [Item] {
        var loaded: [Item] = []
        var seen = Set<String>()
        var cursors = Set<String>()
        var cursor: String?
        var pages = 0
        while true {
            try Task.checkCancellation()
            let narrowed = filter.isEmpty ? "" : filter + "&"
            let path = "\(list)?\(narrowed)limit=\(pageLimit)" + (cursor.map { "&cursor=\(InboxFlow.component($0))" } ?? "")
            let response = try await transport.send(TransportRequest(method: "GET", path: path, headers: ["accept": "application/json"]))
            if let problem = InstallationProblem.check(response) { throw problem }
            let page = try decode(response.body)
            for (id, item) in zip(page.ids, page.items) where seen.insert(id).inserted {
                loaded.append(item)
            }
            pages += 1
            guard let next = page.next, !next.isEmpty else { break }
            guard pages < maxPages, cursors.insert(next).inserted else { throw InstallationProblem.unexpected }
            cursor = next
        }
        return loaded
    }

    private func failed(_ problem: InstallationProblem) {
        if case .accessRemoved = problem { agents = []; doing = [:] }
        if agents.isEmpty { phase = .failed(problem) }
        lastProblem = problem
    }

    private func remember() {
        guard let offline = try? store.offlineStore(forConnectionId: connectionId) else { return }
        try? offline.put(agents, table: "roster", key: "agents")
        try? offline.put(doing, table: "roster", key: "doing")
    }
}
