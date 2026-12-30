import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// An installation's agents and what each is doing (`INV-2697`): `/api/v1/agents` across its
/// pages, and the running work, read and cached. With these, the installation's conversations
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
    /// How much work each agent has running, by agent id.
    public private(set) var doing: [String: Int] = [:]
    /// The boxes the person holds (`GET /api/v1/boxes`, `INV-2995`), read with the agents and
    /// kept like them: on an organisation, the personal box they are the one member of. `nil`
    /// until read — and for a server from before the path, or one out of reach before anything
    /// was read.
    public private(set) var heldBoxes: [Box]?
    /// Their ids; `nil` as `heldBoxes` is. Whether a conversation is with an agent in the
    /// person's own sandbox is said by these (`ConversationAudience`).
    public var heldBoxIds: Set<String>? { heldBoxes.map { Set($0.map(\.id)) } }
    /// Why the running work was not read, when the agents were and it was not.
    public private(set) var lastProblem: InstallationProblem?
    /// One agent's work (`GET /work?agentId=`), every state, by agent id: what a conversation stands
    /// on beside its words (`AgentWork`, `INV-2698`) — its bar at the top, the cards of the files
    /// it sent, and the tasks its words name.
    public private(set) var agentWork: [String: WorkPage] = [:]
    /// The agent whose work is read again with the roster: the one whose conversation is on screen.
    private var followed: String?
    /// Which reading of an agent's work stands (`loadWork`), by agent: one asked for by an earlier
    /// call is dropped, so a slower older reading never writes over a newer one.
    private var workGenerations: [String: Int] = [:]
    /// Which reading stands (`load()`): a page asked for by an earlier one is dropped.
    private var generation = 0

    public let connectionId: String
    /// This flow's store, under the session the flow was made in (`INV-2994`): of none once
    /// another stands, so nothing of what this reads or keeps reaches a sign-in that replaced it.
    private let sessionStore: OfflineStoreOfSession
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
        self.sessionStore = OfflineStoreOfSession(store: store, connectionId: connectionId)
        self.transportProvider = transportProvider
        self.pageLimit = max(1, min(pageLimit, 100))
        self.maxPages = max(1, maxPages)
    }

    // MARK: - Reading

    /// What was last read, from the encrypted cache.
    public func cachedAgents() -> [Agent] {
        guard let offline = try? sessionStore.offline() else { return [] }
        return (try? offline.value([Agent].self, table: "roster", key: "agents")) ?? []
    }

    public func cachedDoing() -> [String: Int] {
        guard let offline = try? sessionStore.offline() else { return [:] }
        return (try? offline.value([String: Int].self, table: "roster", key: "running")) ?? [:]
    }

    /// What boxes were last read, from the encrypted cache.
    public func cachedBoxes() -> [Box]? {
        guard let offline = try? sessionStore.offline() else { return nil }
        return try? offline.value([Box].self, table: "roster", key: "boxes")
    }

    /// What was last read of one agent's work, from the encrypted cache.
    public func cachedWork(agentId: String) -> [Work] {
        cachedSnapshot(agentId: agentId).items
    }

    private func cachedSnapshot(agentId: String) -> WorkPage {
        guard let offline = try? sessionStore.offline() else { return WorkPage(items: []) }
        let key = "work:" + agentId
        if let page = try? offline.value(WorkPage.self, table: "roster", key: key) { return page }
        return WorkPage(items: (try? offline.value([Work].self, table: "roster", key: key)) ?? [])
    }

    /// The agents, then the running work. With nothing to reach, what was last read shows.
    /// The work is the status line's refinement: unreadable, what was read before stands and the
    /// agents still show.
    public func load() async {
        generation += 1
        let asked = generation
        if agents.isEmpty {
            agents = cachedAgents()
            doing = cachedDoing()
            if heldBoxes == nil { heldBoxes = cachedBoxes() }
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
        if await readBoxes(over: transport, asked: asked) { return }
        do {
            var target: Int?
            var found = Set<String>()
            var needsFilteredCounts = false
            let read = try await everyPage(of: transport, list: "/api/v1/work", includeCounts: true) { page in
                let work = try JSONDecoder().decode(WorkPage.self, from: page)
                let running = work.items.filter { $0.activity == "running" }
                found.formUnion(running.map(\.id))
                if let counts = work.counts {
                    target = counts.running
                    // Avoid walking a long history when it costs more than filtered counts.
                    let total = counts.running + counts.queued + counts.waiting + counts.blocked + counts.ended + counts.unknown
                    needsFilteredCounts = found.count < counts.running && total > pageLimit * min(maxPages, agents.count + 1)
                }
                let finished = needsFilteredCounts || found.count == target
                return (running.map(\.id), running.map(\.agentId), finished ? nil : work.nextCursor)
            }
            guard asked == generation else { return }
            var counted: [String: Int] = [:]
            for case let agentId? in read {
                counted[agentId, default: 0] += 1
            }
            if needsFilteredCounts {
                counted = [:]
                for agent in agents {
                    guard asked == generation else { return }
                    let path = "/api/v1/work?agentId=\(InboxFlow.component(agent.id))&limit=1&includeCounts=true"
                    let response = try await transport.send(TransportRequest(
                        method: "GET", path: path, headers: ["accept": "application/json"]
                    ))
                    if let problem = InstallationProblem.check(response) { throw problem }
                    guard let counts = try JSONDecoder().decode(WorkPage.self, from: response.body).counts else {
                        throw InstallationProblem.unexpected
                    }
                    if counts.running > 0 { counted[agent.id] = counts.running }
                }
                guard asked == generation else { return }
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
        if let followed { await loadWork(agentId: followed) }
    }

    /// The boxes the person holds, read after the agents and kept like them (`INV-2995`). A
    /// server from before `GET /boxes`, or one that refuses it, leaves what is known standing: with
    /// nothing known, nothing is said of a sandbox (`ConversationAudience`). Returns whether the
    /// device's access was removed, as the agents' own reading ends the whole of this one.
    private func readBoxes(over transport: any APITransport, asked: Int) async -> Bool {
        do {
            let response = try await transport.send(TransportRequest(
                method: "GET", path: "/api/v1/boxes", headers: ["accept": "application/json"]
            ))
            if let problem = InstallationProblem.check(response) { throw problem }
            let read = try JSONDecoder().decode(BoxList.self, from: response.body)
            guard asked == generation, !sessionStore.isReplaced else { return false }
            heldBoxes = read.items
            if let offline = try? sessionStore.offline() {
                try? offline.put(read.items, table: "roster", key: "boxes")
            }
        } catch {
            // The device's access removed comes as the session throws it (`DeviceSessionError`), or as
            // the server's refusal: taken as `InstallationProblem` either way.
            let problem = InstallationProblem.of(error)
            guard asked == generation, case .accessRemoved = problem else { return false }
            failed(problem)
            return true
        }
        return false
    }

    // MARK: - One agent's work

    /// Has the work of the agent whose conversation is on screen read again whenever the roster is
    /// (`INV-2698`): work that started or ended has the bar at the top of its conversation follow.
    public func follow(_ agentId: String?) {
        followed = agentId
    }

    /// One agent's work across its pages, every state, most recently changed first, kept for next
    /// time. With nothing to reach, or a reading that did not go through, what was read before
    /// stands; an installation gone takes it along. Two readings of one agent's work may be under
    /// way at once (the conversation's and one the roster's changes asked for): only the latest
    /// asked for is kept, whichever answers first.
    @discardableResult
    public func loadWork(agentId: String) async -> Bool {
        if agentWork[agentId] == nil {
            agentWork[agentId] = cachedSnapshot(agentId: agentId)
        }
        workGenerations[agentId, default: 0] += 1
        let asked = workGenerations[agentId]
        guard let transport = try? await transportProvider() else { return false }
        do {
            var counts: WorkCounts?
            let items = try await everyPage(of: transport, list: "/api/v1/work", includeCounts: true, filter: "agentId=\(InboxFlow.component(agentId))") { page in
                let work = try JSONDecoder().decode(WorkPage.self, from: page)
                counts = counts ?? work.counts
                return (work.items.map(\.id), work.items, work.nextCursor)
            }
            let read = WorkPage(items: items, counts: counts)
            guard workGenerations[agentId] == asked else { return false }
            agentWork[agentId] = read
            if let offline = try? sessionStore.offline() {
                try? offline.put(read, table: "roster", key: "work:" + agentId)
            }
            return true
        } catch let problem as InstallationProblem where problem == .accessRemoved {
            guard workGenerations[agentId] == asked else { return false }
            agentWork[agentId] = nil
            if let offline = try? sessionStore.offline() {
                try? offline.put([Work](), table: "roster", key: "work:" + agentId)
            }
        } catch {
            return false
        }
        return false
    }

    // MARK: - Inside

    /// One list across its pages, an item taken once, until a page says there is no next. A page
    /// that names a cursor read before, or more pages than `maxPages`, is not a whole list either,
    /// and is not shown as one.
    ///
    /// - Parameters:
    ///   - filter: what the list is narrowed to, as the query already writes it (`agentId=…`).
    private func everyPage<Item>(
        of transport: any APITransport,
        list: String,
        includeCounts: Bool = false,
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
            func get(_ path: String) async throws -> Data {
                let response = try await transport.send(TransportRequest(method: "GET", path: path, headers: ["accept": "application/json"]))
                if let problem = InstallationProblem.check(response) { throw problem }
                return response.body
            }
            let data: Data
            if includeCounts && cursor == nil {
                do {
                    data = try await get(path + "&includeCounts=true")
                } catch InstallationProblem.refused("api-param-unknown", _, 400) {
                    data = try await get(path)
                }
            } else {
                data = try await get(path)
            }
            let page = try decode(data)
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
        if case .accessRemoved = problem {
            agents = []
            doing = [:]
            agentWork = [:]
            heldBoxes = nil
            if let offline = try? sessionStore.offline() {
                try? offline.deleteRow(table: "roster", key: "boxes")
            }
        }
        if agents.isEmpty { phase = .failed(problem) }
        lastProblem = problem
    }

    private func remember() {
        guard let offline = try? sessionStore.offline() else { return }
        try? offline.put(agents, table: "roster", key: "agents")
        try? offline.put(doing, table: "roster", key: "running")
    }
}
