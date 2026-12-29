import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxPush
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// The first screen's roster, its box and the badge (`INV-2697`): the one order of what waits, what
/// the box makes of every installation's inbox, how an agent's line stands and sorts, what counts
/// as news in a conversation, and what a push may say of the badge.
@Suite("The roster and what waits", .timeLimit(.minutes(2)))
@MainActor
struct RosterTests {
    // MARK: - A scripted `/api/v1`

    private final class Server: StreamingTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        var agents: [(items: [Agent], next: String?)] = []
        var doing: [(items: [Work], next: String?)] = []
        var conversations: [Conversation] = []
        /// The ledger's answers, each to one reading.
        var changes: [Changes] = []
        var inbox: [InboxItem] = []
        /// The inbox page by page, when it has more than one.
        var inboxPages: [(items: [InboxItem], next: String?)] = []
        var agentsStatus = 200
        var workStatus = 200
        var counts: WorkCounts?
        var down = false

        func send(_ request: TransportRequest) async throws -> TransportResponse {
            lock.withLock { asked.append(request.path) }
            if down { throw URLError(.notConnectedToInternet) }
            let path = request.path
            let cursor = URLComponents(string: "https://box.example" + path)?.queryItems?.first { $0.name == "cursor" }?.value
            let page: any Encodable
            let status: Int
            if path.hasPrefix("/api/v1/agents") {
                (page, status) = Self.paged(agents, cursor: cursor, status: agentsStatus) { AgentPage(items: $0, nextCursor: $1) }
            } else if path.hasPrefix("/api/v1/work?agentId="), let counts {
                page = WorkPage(items: [], counts: counts)
                status = 200
            } else if path.hasPrefix("/api/v1/work?limit=") {
                (page, status) = Self.paged(doing, cursor: cursor, status: workStatus) { WorkPage(items: $0, nextCursor: $1, counts: self.counts) }
            } else if path.hasPrefix("/api/v1/conversations?") {
                page = ConversationPage(items: conversations)
                status = 200
            } else if path.hasPrefix("/api/v1/inbox"), !inboxPages.isEmpty {
                (page, status) = Self.paged(inboxPages, cursor: cursor, status: 200) { InboxPage(items: $0, nextCursor: $1) }
            } else if path.hasPrefix("/api/v1/inbox") {
                page = InboxPage(items: inbox)
                status = 200
            } else if path.hasPrefix("/api/v1/changes?") {
                page = lock.withLock {
                    changes.first ?? Changes(items: [], durableSeq: 0, hasMore: false, reset: false)
                }
                status = 200
            } else {
                return TransportResponse(statusCode: 404, body: Data(#"{"code":"api-not-found","error":"no such path","requestId":"r-1"}"#.utf8))
            }
            if status != 200 {
                let envelope = ["code": status == 401 ? "access-removed" : "server-failed", "error": "refused for the test", "requestId": "r-1"] as [String: Any]
                return TransportResponse(statusCode: status, body: try JSONSerialization.data(withJSONObject: envelope))
            }
            return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(page))
        }

        /// The page a cursor names, or the first.
        private static func paged<Item: Encodable>(
            _ pages: [(items: [Item], next: String?)],
            cursor: String?,
            status: Int,
            make: ([Item], String?) -> any Encodable
        ) -> (any Encodable, Int) {
            // The cursor names what is behind the page that gave it.
            let index = cursor.flatMap { named in pages.firstIndex { $0.next == named } }.map { $0 + 1 } ?? 0
            guard pages.indices.contains(index) else { return (make([], nil), status) }
            return (make(pages[index].items, pages[index].next), status)
        }

        /// Never asked for here: the tests that use this server do not open a stream.
        func openEvents(_ request: TransportRequest) async throws -> any ServerEventStream {
            throw URLError(.badServerResponse)
        }

        var agentReads: [String] {
            lock.withLock { asked.filter { $0.hasPrefix("/api/v1/agents") } }
        }

        var workReads: [String] {
            lock.withLock { asked.filter { $0.hasPrefix("/api/v1/work") } }
        }

        var inboxReads: [String] {
            lock.withLock { asked.filter { $0.hasPrefix("/api/v1/inbox") } }
        }
    }

    // MARK: - The world

    private struct World {
        let server: Server
        let store: InstallationStore
        let root: URL
    }

    private func makeWorld() throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        try store.addConnection(InstallationConnection(
            id: "org-acme", connId: "conn-acme", kind: .organisation,
            displayName: "Acme", serverOriginOrRelayURL: "https://box.example"
        ))
        return World(server: Server(), store: store, root: root)
    }

    private func remove(_ world: World) {
        try? FileManager.default.removeItem(at: world.root)
    }

    private func makeRoster(_ world: World, pageLimit: Int = 100, maxPages: Int = 100) -> RosterFlow {
        let server = world.server
        return RosterFlow(
            connectionId: "org-acme", store: world.store, transportProvider: { server },
            pageLimit: pageLimit, maxPages: maxPages
        )
    }

    private func makeConversations(_ world: World) -> ConversationsFlow {
        let server = world.server
        return ConversationsFlow(
            connectionId: "org-acme", store: world.store, transportProvider: { server },
            reconnectDelay: { _ in 0 }, refreshDelay: { 0.02 }
        )
    }

    /// Lets the main actor turn for a while, until what is waited for has happened.
    private func until(_ happened: () -> Bool) async {
        for _ in 0..<300 where !happened() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Builders

    private func item(
        _ id: String,
        _ kind: InboxItem.Kind,
        deadline: String? = nil,
        agent: String? = nil,
        decision: Bool = true
    ) -> InboxItem {
        InboxItem(
            id: id, kind: .known(kind), title: id, detail: "", decision: decision, actions: [],
            stepUpRequired: false, deadline: deadline, agentId: agent
        )
    }

    private func agent(_ id: String, teams: [String] = [], working: Bool = false, title: String? = nil) -> Agent {
        Agent(
            id: id, name: id.uppercased(), title: title, boxId: "box", boxName: "Box", teams: teams,
            status: working ? .known(.working) : .known(.idle), isHome: false
        )
    }

    private func conversation(
        _ id: String,
        agent: String,
        kind: Conversation.Kind = .main,
        updatedAt: String? = "2026-12-01T10:00:00Z",
        running: Bool = false
    ) -> Conversation {
        Conversation(
            id: id, agentId: agent, agentName: agent.uppercased(), kind: .known(kind), title: id,
            updatedAt: updatedAt, running: running, canWrite: true
        )
    }

    private func card(_ id: String, agent: String?, activity: String? = "running") -> Work {
        Work(
            id: id, title: id, state: .known(.doing), topLevelId: id, agentId: agent,
            waitsOnMe: false, activity: activity, deliverableIds: [], createdAt: "2026-12-01T10:00:00Z", updatedAt: "2026-12-01T10:00:00Z"
        )
    }

    private func change(_ seq: Int64, _ type: ChangeRecord.ChangeType, id: String, conversation: String? = nil) -> ChangeRecord {
        ChangeRecord(seq: seq, at: "2026-12-01T11:00:00Z", type: .known(type), id: id, op: .known(.upsert), conversationId: conversation)
    }

    private func share(
        _ installation: String,
        _ items: [InboxItem],
        _ reach: NeedsYouShare.Reach = .counted
    ) -> NeedsYouShare {
        NeedsYouShare(installationId: installation, installationName: installation, items: items, reach: reach)
    }

    // MARK: - The one order of what waits

    @Test("Confirmations come before questions before the rest; within a level the sooner deadline first, and equals keep their order")
    func ordering() {
        let later = item("approval-later", .approval, deadline: "2026-12-03T12:00:00Z")
        let sooner = item("approval-sooner", .approval, deadline: "2026-12-02T09:00:00Z")
        let undated = item("approval-undated", .approval)
        let draft = item("draft", .outbox)
        let question = item("question", .question, deadline: "2026-12-05T12:00:00Z")
        let questionUndated = item("question-undated", .question)
        let secret = item("secret", .secret)
        let notice = item("notice", .nudged, decision: false)
        // A kind this app was not built with.
        let tomorrow = InboxItem(id: "tomorrow", kind: .other("tomorrow"), title: "tomorrow", detail: "", decision: true, actions: [], stepUpRequired: false)
        let unreadable = item("unreadable-deadline", .question, deadline: "whenever")

        let sorted = NeedsYouOrdering.sorted([tomorrow, secret, question, notice, later, questionUndated, draft, undated, sooner, unreadable])
        #expect(sorted.map(\.id) == [
            "approval-sooner", "approval-later", "draft", "approval-undated",
            "question", "secret", "question-undated", "unreadable-deadline",
            "tomorrow", "notice",
        ], "within a level: a deadline that can be read first, soonest first; the rest as the server listed them")
        #expect(NeedsYouOrdering.level(of: draft) == .confirmation)
        #expect(NeedsYouOrdering.level(of: notice) == .rest, "a notice is still something that waits")
        #expect(NeedsYouOrdering.tightest(of: [secret, later, question])?.id == "approval-later")
        // Reading the same list again never moves anything.
        #expect(NeedsYouOrdering.sorted(sorted).map(\.id) == sorted.map(\.id))
    }

    @Test func macUrgencyTiers() {
        func tagged(_ tag: String) -> InboxItem {
            InboxItem(id: tag, kind: .other(tag), title: tag, detail: "", decision: true, actions: [], stepUpRequired: false)
        }
        let items = [
            item("notice", .nudged, deadline: "2026-12-01T00:00:00Z"),
            tagged("spend-limit"), item("paused", .paused), item("routine-paused", .routinePaused),
            tagged("handover"), tagged("credentials"), item("secret", .secret), item("approval", .approval),
        ]
        #expect(NeedsYouOrdering.sorted(items).map(\.id) == [
            "approval", "handover", "credentials", "secret", "spend-limit", "paused", "routine-paused", "notice",
        ])
    }

    @Test("The box and the list read the same order: what the box counts, item for item, is the list in its order")
    func boxAndListShareTheOrder() {
        let home = [
            item("home-approval", .approval, agent: "a-1"),
            item("home-question", .question, deadline: "2026-12-02T12:00:00Z"),
            item("home-secret", .secret),
        ]
        let work = [
            item("work-approval", .approval, deadline: "2026-12-01T12:00:00Z"),
            item("work-approval-2", .approval),
            item("work-question", .question),
        ]
        let shares = [
            share("Personal Mac", NeedsYouOrdering.sorted(home)),
            share("Acme", NeedsYouOrdering.sorted(work)),
        ]
        let box = NeedsYouBox(shares: shares)
        let list = NeedsYouOrdering.sorted(home + work)
        #expect(box.entries.map(\.item) == list, "one function gives both their order")
        #expect(box.entries.map(\.installationName) == ["Acme", "Personal Mac", "Acme", "Personal Mac", "Personal Mac", "Acme"])
    }

    // MARK: - The box across installations

    @Test("What waits is counted across installations, each item with where it waits; the box shows three and says how many more")
    func boxCounts() {
        let shares = [
            share("Acme", [item("a-1", .approval), item("a-2", .question), item("a-3", .secret)]),
            share("Personal Mac", [item("m-1", .approval), item("m-2", .review)]),
        ]
        let box = NeedsYouBox(shares: shares)
        #expect(box.count == 5)
        #expect(box.isWaiting)
        #expect(box.tightest.map(\.item.id) == ["a-1", "m-1", "a-2"], "confirmations from both installations, then the question")
        #expect(box.tightest.map(\.installationName) == ["Acme", "Personal Mac", "Acme"])
        #expect(box.overflow == 2)
        #expect(box.entries.map(\.id) == ["Acme/a-1", "Personal Mac/m-1", "Acme/a-2", "Acme/a-3", "Personal Mac/m-2"])
        #expect(Set(box.entries.map(\.id)).count == 5, "the same item id in two installations is two entries")
    }

    @Test("Three or fewer are all shown, with nothing behind them; nothing waiting is no wait")
    func boxEdges() {
        let three = NeedsYouBox(shares: [share("Acme", [item("1", .approval), item("2", .question), item("3", .secret)])])
        #expect(three.tightest.count == 3)
        #expect(three.overflow == 0)
        let one = NeedsYouBox(shares: [share("Acme", [item("1", .approval)])])
        #expect(one.tightest.map(\.item.id) == ["1"])
        #expect(one.overflow == 0)
        let none = NeedsYouBox(shares: [share("Acme", [])])
        #expect(none.count == 0)
        #expect(!none.isWaiting)
        #expect(none.isConfirmedEmpty)
        let away = NeedsYouBox(shares: [share("Personal Mac", [], .unreachable)])
        #expect(!away.isConfirmedEmpty)
        #expect(away.unreachable == ["Personal Mac"])
        #expect(none.tightest.isEmpty)
    }

    @Test("An unread installation prevents a confirmed zero or exact count")
    func unreadInboxIsNotCountedAsEmpty() {
        let unread = share("Loading", [], .unknown)
        let empty = share("Acme", [])
        let waiting = share("Acme", [item("1", .approval)])
        let onlyUnread = NeedsYouBox(shares: [unread])
        #expect(!onlyUnread.isWaiting)
        #expect(!onlyUnread.isConfirmedEmpty)
        #expect(!NeedsYouBox(shares: [unread, empty]).isConfirmedEmpty)
        let partial = NeedsYouBox(shares: [unread, waiting])
        #expect(partial.count == 1)
        #expect(!partial.isCountConfirmed)
        #expect(NeedsYouBox(shares: [empty, share("Loading", [])]).isConfirmedEmpty)
    }

    @Test("An installation that could not be asked is left out and named; one not answered yet is left out and not named")
    func boxUnreachable() {
        let box = NeedsYouBox(shares: [
            share("Acme", [item("a-1", .approval)]),
            share("Old org", [item("stale", .approval)], .unreachable),
            share("New org", [], .unknown),
            share("Personal Mac", [item("m-1", .question)], .unreachable),
        ])
        #expect(box.count == 1, "what an unreachable installation had is not guessed at")
        #expect(box.entries.map(\.item.id) == ["a-1"])
        #expect(box.unreachable == ["Old org", "Personal Mac"], "named, in the order the installations are listed")
    }

    // MARK: - How an agent stands

    @Test("Its tightest item has it waiting; else the work it is doing; else what is new; else idle")
    func standing() {
        let agents = [agent("waiting"), agent("counting"), agent("in-turn"), agent("news"), agent("idle"), agent("silent")]
        let conversations = [
            conversation("c-waiting", agent: "waiting", updatedAt: "2026-12-01T09:00:00Z"),
            conversation("c-counting", agent: "counting"),
            conversation("c-in-turn", agent: "in-turn", running: true),
            conversation("c-news", agent: "news", updatedAt: "2026-12-01T11:00:00Z"),
            conversation("c-idle", agent: "idle"),
        ]
        let inbox = [
            item("asks", .question, agent: "waiting"),
            item("confirms", .approval, agent: "waiting"),
            // Someone else's item is not this agent's, and an item with no agent is no one's.
            item("elsewhere", .approval, agent: "nobody-listed"),
            item("loose", .approval),
        ]
        let rows = RosterPresentation.rows(
            agents: agents, conversations: conversations, inbox: inbox,
            doing: ["counting": 2], news: ["c-news"]
        )
        let byId = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        #expect(byId["waiting"]?.standing == .waiting(.known(.approval)), "its tightest item, in the shared order")
        #expect(byId["waiting"]?.presence == .waiting)
        #expect(byId["waiting"]?.waitingItem?.id == "confirms")
        #expect(byId["counting"]?.standing == .working(count: 2))
        #expect(byId["in-turn"]?.standing == .working(count: 0), "a turn with no card of its own")
        #expect(byId["news"]?.standing == .news)
        #expect(byId["idle"]?.standing == .idle)
        #expect(byId["silent"]?.standing == .idle)
        #expect(byId["silent"]?.mainConversation == nil, "not in the list: there is nothing a tap could open")
        // Waiting outranks the rest, whatever else is true of the agent.
        let both = RosterPresentation.rows(
            agents: [agent("busy", working: true)], conversations: [conversation("c", agent: "busy")],
            inbox: [item("asks", .secret, agent: "busy")], doing: ["busy": 3], news: ["c"]
        )
        #expect(both.first?.standing == .waiting(.known(.secret)))
    }

    @Test("What waits on the person first, then what is being worked on, then what is new, then the rest; the latest written first; equals never jump")
    func rosterOrder() {
        let agents = [
            agent("idle-old"), agent("idle-new"), agent("idle-same-b"), agent("idle-same-a"),
            agent("news"), agent("working"), agent("waiting"), agent("never-written"),
        ]
        let conversations = [
            conversation("c-idle-old", agent: "idle-old", updatedAt: "2026-11-01T10:00:00Z"),
            conversation("c-idle-new", agent: "idle-new", updatedAt: "2026-12-01T10:00:00Z"),
            conversation("c-same-b", agent: "idle-same-b", updatedAt: "2026-12-01T08:00:00Z"),
            conversation("c-same-a", agent: "idle-same-a", updatedAt: "2026-12-01T08:00:00Z"),
            conversation("c-news", agent: "news", updatedAt: "2026-11-30T10:00:00Z"),
            conversation("c-working", agent: "working"),
            conversation("c-waiting", agent: "waiting", updatedAt: "2026-10-01T10:00:00Z"),
        ]
        let inbox = [item("asks", .question, agent: "waiting")]
        let news: Set<String> = ["c-news"]
        let expected = ["waiting", "working", "news", "idle-new", "idle-same-a", "idle-same-b", "idle-old", "never-written"]

        let rows = RosterPresentation.rows(agents: agents, conversations: conversations, inbox: inbox, doing: ["working": 1], news: news)
        #expect(rows.map(\.id) == expected)
        // However the server lists them, the roster is the same list.
        let shuffled = RosterPresentation.rows(agents: agents.reversed(), conversations: conversations, inbox: inbox, doing: ["working": 1], news: news)
        #expect(shuffled.map(\.id) == expected, "same `updatedAt`: a fixed order, not the order they came in")
    }

    @Test("A row opens the agent's own conversation, not a chat's; the teams are each listed once")
    func rowDetails() {
        let agents = [agent("a", teams: ["Research", "Docs"]), agent("b", teams: ["Docs"]), agent("c")]
        let conversations = [
            conversation("chat", agent: "a", kind: .chat, updatedAt: "2026-12-02T10:00:00Z"),
            conversation("main", agent: "a", updatedAt: "2026-12-01T10:00:00Z"),
        ]
        let rows = RosterPresentation.rows(agents: agents, conversations: conversations, inbox: [], doing: [:], news: [])
        #expect(rows.first { $0.id == "a" }?.mainConversation?.id == "main")
        #expect(RosterPresentation.teams(of: rows) == ["Docs", "Research"])
        // The same conversation on its own (`INV-2688`: a line chosen beside the roster stands it
        // there): the agent's own where the list has it — never a chat's, nor another agent's.
        #expect(RosterPresentation.mainConversation(of: "a", in: conversations)?.id == "main")
        #expect(RosterPresentation.mainConversation(of: "b", in: conversations) == nil)
        #expect(RosterPresentation.mainConversation(of: "c", in: []) == nil)
    }

    // MARK: - Reading the agents and the work

    @Test("A long ended history cannot hide running work beyond the roster page cap")
    func longWorkHistory() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.agents = [([agent("a-1")], next: nil)]
        world.server.doing = [([card("old", agent: "a-1", activity: "ended")], next: "older")]
        world.server.counts = try JSONDecoder().decode(WorkCounts.self, from: Data(
            #"{"running":1,"queued":0,"waiting":0,"blocked":0,"ended":12000,"unknown":0,"waitsOnMe":0}"#.utf8
        ))
        let flow = makeRoster(world, pageLimit: 1, maxPages: 1)
        await flow.load()
        #expect(flow.doing == ["a-1": 1])
        #expect(world.server.workReads.last == "/api/v1/work?agentId=a-1&limit=1&includeCounts=true")
    }

    @Test("The agents across their pages, each once, and the running activity counted per agent; both kept for next time")
    func readingTheRoster() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.agents = [
            (["a-1", "a-2"].map { agent($0) }, next: "agents-2"),
            (["a-2", "a-3"].map { agent($0) }, next: nil),
        ]
        world.server.doing = [
            ([card("w-1", agent: "a-1"), card("w-2", agent: "a-1")], next: "work-2"),
            ([card("w-3", agent: "a-2"), card("w-4", agent: nil),
              card("blocked", agent: "a-1", activity: "blocked"), card("legacy", agent: "a-1", activity: nil)], next: nil),
        ]
        let flow = makeRoster(world, pageLimit: 2)
        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.agents.map(\.id) == ["a-1", "a-2", "a-3"])
        #expect(flow.doing == ["a-1": 2, "a-2": 1], "work with no agent named counts for no one")
        #expect(flow.lastProblem == nil)
        #expect(world.server.agentReads == ["/api/v1/agents?limit=2", "/api/v1/agents?limit=2&cursor=agents-2"])
        #expect(world.server.workReads == [
            "/api/v1/work?limit=2&includeCounts=true",
            "/api/v1/work?limit=2&cursor=work-2",
        ], "one list for every agent, not one reading per agent")

        // The next launch: what was read, before anything is asked.
        let relaunched = makeRoster(world)
        #expect(relaunched.cachedAgents().map(\.id) == ["a-1", "a-2", "a-3"])
        #expect(relaunched.cachedDoing() == ["a-1": 2, "a-2": 1])
        world.server.down = true
        await relaunched.load()
        #expect(relaunched.phase == .ready, "with nothing to reach, what was last read shows")
        #expect(relaunched.agents.map(\.id) == ["a-1", "a-2", "a-3"])
    }

    @Test("With nothing to reach and nothing read before, it could not be read")
    func rosterUnreachable() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.agents = [([agent("a-1")], next: nil)]
        world.server.down = true
        let flow = makeRoster(world)
        await flow.load()
        #expect(flow.phase == .failed(.offline))
        #expect(flow.agents.isEmpty)
    }

    @Test("An installation gone empties the roster; work that cannot be read leaves the agents and says why")
    func rosterFailures() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.agents = [([agent("a-1")], next: nil)]
        world.server.agentsStatus = 401
        let flow = makeRoster(world)
        await flow.load()
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.agents.isEmpty)

        world.server.agentsStatus = 200
        world.server.workStatus = 500
        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.agents.map(\.id) == ["a-1"])
        #expect(flow.lastProblem == .refused(code: "server-failed", message: "refused for the test", status: 500))
    }

    @Test("More pages than are read whole is not shown as a list")
    func rosterTooManyPages() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.agents = [(["a-1", "a-2"].map { agent($0) }, next: "p2"), (["a-3", "a-4"].map { agent($0) }, next: "p3"), ([agent("a-5")], next: nil)]
        let flow = makeRoster(world, pageLimit: 2, maxPages: 2)
        await flow.load()
        #expect(flow.phase == .failed(.unexpected))
    }

    @Test("A page that names a cursor read before is not a whole list, and is not shown as one")
    func rosterRepeatedCursor() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.agents = [
            (["a-1", "a-2"].map { agent($0) }, next: "again"),
            (["a-3"].map { agent($0) }, next: "again"),
        ]
        let flow = makeRoster(world, pageLimit: 2)
        await flow.load()
        #expect(flow.phase == .failed(.unexpected), "two pages were read and the third was the second again")
        #expect(world.server.agentReads == ["/api/v1/agents?limit=2", "/api/v1/agents?limit=2&cursor=again"])
    }

    @Test("Work that started or ended, or an agent that changed, has the roster read again — once for a run; other changes do not")
    func rosterFollowsChanges() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.agents = [([agent("a-1")], next: nil)]
        world.server.doing = [([card("w-1", agent: "a-1")], next: nil)]
        world.server.conversations = [conversation("c-1", agent: "a-1")]
        let roster = makeRoster(world)
        let list = makeConversations(world)
        list.keepRosterCurrent(roster, refreshDelay: 0.02)
        await list.load()
        #expect(world.server.agentReads.isEmpty, "nothing changed: nothing is read")

        world.server.changes = [Changes(items: [
            change(1, .work, id: "w-9"),
            change(2, .agent, id: "a-1"),
            change(3, .message, id: "m-1", conversation: "c-1"),
        ], durableSeq: 3, hasMore: false, reset: false)]
        await list.catchUp()
        // The agents make it ready; the work is asked for after, and the reading is not over before it.
        await until { roster.phase == .ready && world.server.workReads.count >= 1 }
        #expect(roster.phase == .ready)
        #expect(world.server.agentReads.count == 1, "one reading for the run")
        #expect(world.server.workReads.count == 1)

        // A message is the conversation's own news; the roster's lists did not change.
        world.server.changes = [Changes(items: [change(4, .message, id: "m-2", conversation: "c-1")], durableSeq: 4, hasMore: false, reset: false)]
        await list.catchUp()
        try await Task.sleep(for: .milliseconds(150))
        #expect(world.server.agentReads.count == 1)
    }

    // MARK: - What is new in a conversation

    @Test("News is what was written since the conversation was last opened here; a first listing counts from where it stands")
    func news() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation("c-1", agent: "a-1", updatedAt: "2026-12-01T10:00:00Z"), conversation("c-2", agent: "a-2")]
        let flow = makeConversations(world)
        await flow.load()
        #expect(!flow.hasNews(flow.conversations[0]), "listed for the first time: nothing is new yet")
        #expect(!flow.hasNews(flow.conversations[1]), "never written in")

        world.server.conversations[0] = conversation("c-1", agent: "a-1", updatedAt: "2026-12-01T10:05:00Z")
        await flow.load()
        #expect(flow.hasNews(flow.conversations[0]))

        // Opened: what it holds now is read.
        flow.markOpened(flow.conversations[0])
        #expect(!flow.hasNews(flow.conversations[0]))

        // A time that cannot be read is compared as written.
        #expect(!ConversationsFlow.isLater("later", than: "later"))
        #expect(ConversationsFlow.isLater("later", than: "earlier"))
        #expect(!ConversationsFlow.isLater(nil, than: "earlier"))
        #expect(!ConversationsFlow.isLater("2026-12-01T10:00:00Z", than: nil))
        #expect(ConversationsFlow.isLater("2026-12-01T10:00:00.500Z", than: "2026-12-01T10:00:00Z"))

        // The next launch remembers what was opened.
        world.server.conversations[0] = conversation("c-1", agent: "a-1", updatedAt: "2026-12-01T10:30:00Z")
        let relaunched = makeConversations(world)
        await relaunched.load()
        #expect(relaunched.hasNews(relaunched.conversations[0]), "written in after it was opened, by this phone's own record")
        relaunched.markOpened(relaunched.conversations[0])
        #expect(!relaunched.hasNews(relaunched.conversations[0]))
    }

    @Test("A conversation gone takes its record along")
    func newsOfTheGone() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation("c-1", agent: "a-1")]
        let flow = makeConversations(world)
        await flow.load()
        #expect(flow.openedAt == ["c-1": "2026-12-01T10:00:00Z"])
        flow.apply(ChangeRecord(seq: 2, at: "2026-12-01T11:00:00Z", type: .known(.conversation), id: "c-1", op: .known(.delete)))
        #expect(flow.conversations.isEmpty)
        #expect(flow.openedAt.isEmpty)
    }

    // MARK: - What one inbox contributes, and the badge

    @Test("What one inbox contributes across installations, by how its last reading went")
    func inboxShare() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.inbox = [item("asks", .question), item("confirms", .approval)]
        let server = world.server
        let flow = InboxFlow(
            connectionId: "org-acme", store: world.store, transportProvider: { server },
            deviceId: { nil }, signer: nil
        )
        #expect(flow.share(installationId: "org-acme", installationName: "Acme").reach == .unknown, "nothing read yet, nothing read before")

        await flow.load()
        let counted = flow.share(installationId: "org-acme", installationName: "Acme")
        #expect(counted.reach == .counted)
        #expect(counted.items.map(\.id) == ["confirms", "asks"], "in the shared order")
        #expect(counted.installationName == "Acme")

        server.down = true
        await flow.load()
        #expect(flow.share(installationId: "org-acme", installationName: "Acme").reach == .counted, "read before, and still what was waiting")

        let fresh = InboxFlow(connectionId: "org-acme", store: world.store, transportProvider: { server }, deviceId: { nil }, signer: nil)
        #expect(fresh.share(installationId: "org-acme", installationName: "Acme").reach == .unknown)
    }

    @Test("An inbox the first screen counts is read behind its first page: every page, until a cursor comes round again")
    func inboxReadBehindTheFirstPage() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.inboxPages = [
            ([item("i-1", .question)], next: "p2"),
            ([item("i-2", .approval), item("i-3", .secret)], next: "p3"),
            ([item("i-4", .review)], next: nil),
        ]
        let server = world.server
        let flow = InboxFlow(
            connectionId: "org-acme", store: world.store, transportProvider: { server },
            deviceId: { nil }, signer: nil
        )
        await flow.load()
        #expect(flow.items.map(\.id) == ["i-1"], "as before: the first page, with the rest behind a button")
        #expect(flow.nextCursor == "p2")

        flow.readsBehindFirstPage = true
        await flow.load()
        #expect(flow.items.map(\.id) == ["i-1", "i-2", "i-3", "i-4"])
        #expect(flow.nextCursor == nil)
        #expect(flow.share(installationId: "org-acme", installationName: "Acme").items.count == 4, "what the box and the badge count")
        #expect(world.server.inboxReads == [
            "/api/v1/inbox", "/api/v1/inbox", "/api/v1/inbox?cursor=p2", "/api/v1/inbox?cursor=p3",
        ])

        // A cursor that comes round again: what was read stands, and the page is still one to ask for.
        world.server.inboxPages = [
            ([item("i-1", .question)], next: "p2"),
            ([item("i-2", .approval)], next: "p2"),
        ]
        await flow.load()
        #expect(flow.items.map(\.id) == ["i-1", "i-2"])
        #expect(flow.nextCursor == "p2")
        #expect(world.server.inboxReads.suffix(2) == ["/api/v1/inbox", "/api/v1/inbox?cursor=p2"])
    }

    @Test("Every page is read, the tightest found on the last of them; past the thousandth the reading stops, and the count says at least")
    func inboxFarBehindTheFirstPage() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        let server = world.server
        let flow = InboxFlow(
            connectionId: "org-acme", store: world.store, transportProvider: { server },
            deviceId: { nil }, signer: nil
        )
        flow.readsBehindFirstPage = true

        /// `count` pages of one item each; `last` is the item the last page holds.
        func pages(_ count: Int, last: InboxItem = item("last", .secret)) -> [(items: [InboxItem], next: String?)] {
            (0..<count).map { page in
                ([page == count - 1 ? last : item("i-\(page)", .secret)], next: page < count - 1 ? "p\(page + 1)" : nil)
            }
        }

        world.server.inboxPages = pages(42)
        await flow.load()
        #expect(flow.items.count == 42)
        #expect(flow.nextCursor == nil)
        #expect(world.server.inboxReads.count == 42)

        // The one confirmation in the inbox is on the hundred-and-first page: still the tightest.
        world.server.inboxPages = pages(101, last: item("confirm", .approval))
        var askedBefore = world.server.inboxReads.count
        await flow.load()
        #expect(world.server.inboxReads.count - askedBefore == 101, "each page once")
        #expect(Set(world.server.inboxReads.suffix(101)).count == 101, "no page asked for twice")
        let whole = flow.share(installationId: "org-acme", installationName: "Acme")
        #expect(whole.items.count == 101)
        #expect(whole.isWhole)
        #expect(NeedsYouBox(shares: [whole]).tightest.first?.item.id == "confirm", "read to its last page, so found")
        #expect(NeedsYouBox(shares: [whole]).isWhole)

        // More pages than one reading goes on to: the first thousand stand, and the count is at least.
        world.server.inboxPages = pages(1_001, last: item("confirm", .approval))
        askedBefore = world.server.inboxReads.count
        await flow.load()
        #expect(world.server.inboxReads.count - askedBefore == 1_000, "each page once, and there it stops")
        #expect(Set(world.server.inboxReads.suffix(1_000)).count == 1_000, "no page asked for twice")
        #expect(world.server.inboxReads.last == "/api/v1/inbox?cursor=p999")
        #expect(flow.items.count == 1_000)
        #expect(flow.nextCursor == "p1000")
        let short = flow.share(installationId: "org-acme", installationName: "Acme")
        #expect(short.items.count == 1_000)
        #expect(!short.isWhole)
        let box = NeedsYouBox(shares: [short])
        #expect(!box.isWhole)
        #expect(box.count == 1_000)
        #expect(!box.tightest.map(\.item.id).contains("confirm"), "a page still behind: not claimed to be known")

        // The person asks for the rest: the page behind is read, and the count is whole again.
        await flow.loadMore()
        #expect(flow.items.count == 1_001)
        #expect(flow.share(installationId: "org-acme", installationName: "Acme").isWhole)
    }

    @Test("An inbox whose reading did not go through, with nothing read before, is unreachable")
    func inboxUnreachable() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        let server = world.server
        server.down = true
        let flow = InboxFlow(connectionId: "org-acme", store: world.store, transportProvider: { server }, deviceId: { nil }, signer: nil)
        await flow.load()
        let share = flow.share(installationId: "org-acme", installationName: "Acme")
        #expect(share.reach == .unreachable)
        #expect(share.items.isEmpty)
    }

    @Test("The badge's share of one installation: what this phone knows waits there, and the item just named when it is not among them")
    func badgeShare() throws {
        let world = try makeWorld()
        defer { remove(world) }
        let acme = try #require(world.store.connection(byId: "org-acme"))
        try InboxCache.write([item("i-1", .approval), item("i-2", .question)], to: world.store.offlineStore(forConnectionId: "org-acme"))
        try world.store.addConnection(InstallationConnection(
            id: "org-other", connId: "conn-other", kind: .organisation,
            displayName: "Other", serverOriginOrRelayURL: "https://other.example"
        ))
        let other = try #require(world.store.connection(byId: "org-other"))

        #expect(NeedsYouBadgeShare.of(acme, in: world.store) == 2)
        #expect(NeedsYouBadgeShare.of(acme, in: world.store, arrived: "i-1") == 2, "already among them")
        #expect(NeedsYouBadgeShare.of(acme, in: world.store, arrived: "i-3") == 3)
        #expect(NeedsYouBadgeShare.of(other, in: world.store) == 0, "nothing was ever read there")
        #expect(NeedsYouBadgeShare.of(other, in: world.store, arrived: "i-9") == 1)

        // A copy that cannot be read is not known to be nothing.
        try world.store.offlineStore(forConnectionId: "org-other").put(Data("not what was written".utf8), table: "inbox", key: "items")
        #expect(NeedsYouBadgeShare.of(other, in: world.store) == nil)
        #expect(NeedsYouBadgeShare.of(other, in: world.store, arrived: "i-9") == nil)
    }

    @Test("A banner that was fetched carries that installation's share; one that was not leaves the badge alone")
    func bannerBadge() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        try InboxCache.write([item("i-1", .approval)], to: world.store.offlineStore(forConnectionId: "org-acme"))
        let summary = NotificationSummary(
            seq: 42, itemId: "i-2", kind: .known(.approval), title: "Run the deploy", body: "Allow", at: "2026-12-01T12:00:00Z"
        )
        let answered = try JSONEncoder().encode(summary)
        let ended = try JSONEncoder().encode(NotificationSummary(
            seq: 43, itemId: "w-7", kind: .known(.work), title: "Done", body: "The report", at: "2026-12-01T12:00:00Z",
            work: NotificationWork(id: "w-7", state: .known(.done))
        ))
        let fetched = WakeNotificationResolver(store: world.store, fallbackBody: "later") { _ in
            TransportStub { request in
                TransportResponse(statusCode: 200, body: request.path.hasSuffix("43") ? ended : answered)
            }
        }
        let item = await fetched.resolve(WakePayload(connId: "conn-acme", seq: 42))
        #expect(item.badge == 2, "what this phone knows waits, and the item named")
        #expect(!item.usedFallback)
        let work = await fetched.resolve(WakePayload(connId: "conn-acme", seq: 43))
        #expect(work.badge == 1, "ended work is not something waiting")

        try world.store.setLockScreenRedaction(true, forConnectionId: "org-acme")
        let redacted = WakeNotificationResolver(store: world.store, fallbackBody: "later") { _ in
            TransportStub { _ in TransportResponse(statusCode: 200, body: answered) }
        }
        let hidden = await redacted.resolve(WakePayload(connId: "conn-acme", seq: 42))
        #expect(hidden.usedFallback == false && hidden.body == "later")
        #expect(hidden.badge == 2, "what the lock screen may not show does not change what is counted")

        // This phone's copy of what waits there cannot be read: not known to be nothing.
        try world.store.addConnection(InstallationConnection(
            id: "org-other", connId: "conn-other", kind: .organisation,
            displayName: "Other", serverOriginOrRelayURL: "https://other.example"
        ))
        try world.store.offlineStore(forConnectionId: "org-other").put(Data("not what was written".utf8), table: "inbox", key: "items")
        let other = try #require(world.store.connection(byId: "org-other"))
        let unreadable = WakeNotificationResolver(store: world.store, fallbackBody: "later") { _ in
            TransportStub { _ in TransportResponse(statusCode: 200, body: ended) }
        }
        let kept = await unreadable.resolve(WakePayload(connId: other.connId, seq: 43))
        #expect(kept.badge == nil, "the badge is not cleared on a guess")

        let offline = WakeNotificationResolver(store: world.store, fallbackBody: "later") { _ in nil }
        let fallback = await offline.resolve(WakePayload(connId: "conn-acme", seq: 44))
        #expect(fallback.usedFallback)
        #expect(fallback.badge == nil, "nothing was learned: the badge is not touched")
        let unknown = await offline.resolve(WakePayload(connId: "conn-nobody", seq: 44))
        #expect(unknown.badge == nil)
    }

    private struct TransportStub: APITransport {
        let answer: @Sendable (TransportRequest) -> TransportResponse

        func send(_ request: TransportRequest) async throws -> TransportResponse {
            answer(request)
        }
    }
}
