import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// The conversation's dock (`INV-2698`): what of an agent's waiting it holds and in what order,
/// what its card offers, how paging and answering move from one to the next, the line an answer
/// leaves, the height rules of the page, and what else the page stands on — the bar of the agent's
/// unfinished work and the tasks its words name.
@Suite("The conversation's dock", .timeLimit(.minutes(2)))
@MainActor
struct NeedDockTests {
    /// A scripted `/api/v1`: the inbox read and answered, the roster read, one agent's work paged.
    private final class Server: APITransport, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        var inbox: [InboxItem] = []
        /// The answers the server refuses for good, by item.
        var refused: Set<String> = []
        var work: [(items: [Work], next: String?)] = []
        var doing: [Work] = []
        var counts: WorkCounts?
        var rejectCounts = false
        /// Holds the next first page of one agent's work until the test lets it go.
        var holdNextWork: Gate?

        func send(_ request: TransportRequest) async throws -> TransportResponse {
            lock.withLock { asked.append(request.method + " " + request.path) }
            let path = request.path
            switch (request.method, path) {
            case ("GET", let p) where p.hasPrefix("/api/v1/inbox"):
                return try ok(InboxPage(items: inbox))
            case ("GET", let p) where p.hasPrefix("/api/v1/agents"):
                return try ok(AgentPage(items: [], nextCursor: nil))
            case ("GET", let p) where p.hasPrefix("/api/v1/work?limit="):
                return try ok(WorkPage(items: doing))
            case ("GET", let p) where p.hasPrefix("/api/v1/work?agentId="):
                let requestedCounts = p.contains("includeCounts=true")
                if requestedCounts && rejectCounts {
                    return TransportResponse(statusCode: 400, body: Data(#"{"code":"api-param-unknown","error":"Unknown parameter: includeCounts"}"#.utf8))
                }
                let cursor = URLComponents(string: "https://box.example" + p)?.queryItems?.first { $0.name == "cursor" }?.value
                // The cursor names what is behind the page that gave it.
                let index = cursor.flatMap { named in work.firstIndex { $0.next == named } }.map { $0 + 1 } ?? 0
                let page = WorkPage(items: work.indices.contains(index) ? work[index].items : [], nextCursor: work.indices.contains(index) ? work[index].next : nil, counts: requestedCounts ? counts : nil)
                // Answered from the work as it stood when it was asked, however long it is held.
                if cursor == nil, let gate = lock.withLock({ let held = holdNextWork; holdNextWork = nil; return held }) {
                    await gate.wait()
                }
                return try ok(page)
            case ("POST", let p) where p.hasPrefix("/api/v1/inbox/") && p.hasSuffix("/answer"):
                let id = String(p.dropFirst("/api/v1/inbox/".count).dropLast("/answer".count))
                if refused.contains(id) {
                    return TransportResponse(
                        statusCode: 403,
                        body: Data(#"{"code":"inbox-answer-invalid","error":"The server would not take it.","requestId":"r-1"}"#.utf8)
                    )
                }
                inbox.removeAll { $0.id == id }
                return try ok(DecisionAck(id: id, outcome: .known(.answered), at: "2026-12-04T14:32:00Z"))
            default:
                return TransportResponse(
                    statusCode: 404,
                    body: Data(#"{"code":"api-not-found","error":"no such path","requestId":"r-1"}"#.utf8)
                )
            }
        }

        private func ok(_ page: some Encodable) throws -> TransportResponse {
            TransportResponse(statusCode: 200, body: try JSONEncoder().encode(page))
        }

        /// What was asked for: the method and the path.
        var paths: [String] {
            lock.withLock { asked }
        }
    }

    /// Holds what reaches it until the test opens it.
    private actor Gate {
        private var held: [CheckedContinuation<Void, Never>] = []
        private var open = false

        func wait() async {
            if open { return }
            await withCheckedContinuation { held.append($0) }
        }

        func release() {
            open = true
            held.forEach { $0.resume() }
            held = []
        }
    }

    private struct World {
        let server: Server
        let store: InstallationStore
        let root: URL
    }

    private let agent = "ada"

    /// Lets the main actor turn for a while, until what is waited for has happened.
    private func until(_ happened: () -> Bool) async {
        for _ in 0..<300 where !happened() {
            try? await Task.sleep(for: .milliseconds(10))
        }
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

    private func makeInbox(_ world: World) -> InboxFlow {
        let server = world.server
        return InboxFlow(connectionId: "org-acme", store: world.store, transportProvider: { server }, deviceId: { nil }, signer: nil)
    }

    private func makeRoster(_ world: World) -> RosterFlow {
        let server = world.server
        return RosterFlow(connectionId: "org-acme", store: world.store, transportProvider: { server })
    }

    @Test("An item that ends an agent's pause offers resume: known as an action, and never answered from its card")
    func resumeIsNotAnAnswer() throws {
        // An agent LumenBox paused — its spend line, its probes — is listed as something to look at,
        // with `resume` (`src/web/client-api/inbox.ts`). It is resumed by `POST /agents/{id}/resume`,
        // from the Needs you list; the dock and the answers leave it be.
        let listed = "{\"id\":\"attention:9\",\"kind\":\"spend-limit\",\"title\":\"Daily spend line reached\","
            + "\"detail\":\"Ada spent what a day allows\",\"decision\":true,\"actions\":[\"resume\"],"
            + "\"stepUpRequired\":true,\"agentId\":\"ada\"}"
        let paused = try JSONDecoder().decode(InboxItem.self, from: Data(listed.utf8))

        #expect(paused.allows(.resume))
        #expect(!paused.allows(.allow))
        #expect(NeedDock.offers(of: paused).isEmpty)

        // `offers` leaves an unknown kind be before it looks at the actions: a known kind that
        // offers resume — a stopped chain, say — is not offered from its card either.
        let chain = item("paused:1", .paused, actions: [.resume], stepUp: true)
        #expect(chain.allows(.resume))
        #expect(NeedDock.offers(of: chain).isEmpty)
    }

    // MARK: - Builders

    private func item(
        _ id: String,
        _ kind: InboxItem.Kind,
        agent: String? = "ada",
        deadline: String? = nil,
        actions: [InboxAction] = [],
        stepUp: Bool = false,
        work: String? = nil,
        conversation: String? = nil,
        approval: InboxApproval? = nil,
        options: [String]? = nil
    ) -> InboxItem {
        InboxItem(
            id: id, kind: .known(kind), title: id, detail: "What " + id + " is about", decision: true,
            actions: actions.map { .known($0) }, stepUpRequired: stepUp, deadline: deadline, agentId: agent,
            workId: work, conversationId: conversation, approval: approval,
            question: kind == .question ? InboxQuestion(options: options) : nil
        )
    }

    private func question(_ id: String) -> InboxItem {
        item(id, .question, actions: [.answer])
    }

    private func approval(_ id: String, scopes: [ApprovalGrantScope] = [.once, .session], tier: InboxApproval.Tier? = nil) -> InboxItem {
        item(id, .approval, actions: [.allow, .deny], approval: InboxApproval(
            id: "ap-" + id, description: "post the issue", tier: tier.map { .known($0) },
            scopes: scopes.map { .known($0) }, requestedAt: "2026-12-01T10:00:00Z"
        ))
    }

    private func card(
        _ id: String,
        state: WorkState = .open,
        waits: Bool = false,
        conversation: String? = nil,
        deliverables: [DeliverableRef] = []
    ) -> Work {
        Work(
            id: id, title: "Task " + id, state: .known(state), topLevelId: id, agentId: agent,
            conversationId: conversation, waitsOnMe: waits, deliverableIds: deliverables.map(\.id),
            deliverables: deliverables, createdAt: "2026-12-01T10:00:00Z", updatedAt: "2026-12-01T10:00:00Z"
        )
    }

    private func conversation(_ id: String, agent: String, kind: Conversation.Kind) -> Conversation {
        Conversation(id: id, agentId: agent, agentName: agent.uppercased(), kind: .known(kind), title: id, updatedAt: nil, running: false, canWrite: true)
    }

    private func handed(_ id: String, name: String, at: String) -> DeliverableRef {
        DeliverableRef(id: id, name: name, sizeBytes: 1_024, at: at)
    }

    private let inline = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)

    // MARK: - What the dock holds

    @Test("The dock holds one agent's items in the one order of what waits; another agent's, and one with no agent, are the list's")
    func entries() {
        let soon = item("q-soon", .question, deadline: "2026-12-05T09:00:00Z")
        let asked = question("q-later")
        let consent = approval("c-1")
        let everything = [asked, item("q-bob", .question, agent: "bob"), soon, item("q-none", .question, agent: nil), consent]
        #expect(NeedDock.entries(for: agent, of: everything).map(\.id) == ["c-1", "q-soon", "q-later"])
        #expect(NeedDock.entries(for: "bob", of: everything).map(\.id) == ["q-bob"])
        #expect(NeedDock.entries(for: nil, of: everything).isEmpty)
    }

    @Test("What the card offers follows the item's actions: each one it lists, as the item says, and nothing it does not")
    func offersFollowActions() {
        #expect(NeedDock.offers(of: approval("c-1")) == [.allow(.once), .allow(.session), .refuse])
        #expect(NeedDock.offers(of: approval("c-1", scopes: [.once])) == [.allow(.once), .refuse])
        #expect(NeedDock.offers(of: item("q-1", .question, actions: [.answer], options: ["The red", "The blue"])) == [.option("The red"), .option("The blue"), .answer])
        #expect(NeedDock.offers(of: item("d-1", .outbox, actions: [.approve, .edit, .reject])) == [.send, .edit, .reject])
        #expect(NeedDock.offers(of: item("s-1", .secret, actions: [.save, .dismiss])) == [.provide, .dismiss])
        #expect(
            NeedDock.offers(of: item("w-1", .closeProposal, actions: [.done, .keepOpen, .putOff, .stop], work: "t1"))
                == [.decide(.done), .decide(.keepOpen), .decide(.putOff), .decide(.stop)]
        )
    }

    @Test("An item with nothing to do from here, or of a kind this app was not built with, offers nothing: it is read, not answered")
    func offersNothing() {
        #expect(NeedDock.offers(of: item("n-1", .nudged)).isEmpty)
        #expect(NeedDock.offers(of: item("n-2", .nudged, actions: [.openOnPage])).isEmpty)
        let unknown = InboxItem(
            id: "u-1", kind: .other("consent-folder"), title: "u-1", detail: "What u-1 is about", decision: true,
            actions: [.known(.allow), .other("something-new")], stepUpRequired: false, agentId: agent
        )
        #expect(NeedDock.offers(of: unknown).isEmpty)
        // An action this app was not built with is not offered either; the rest still are.
        #expect(NeedDock.offers(of: item("q-1", .question, actions: [.answer, .openOnPage])) == [.answer])
    }

    @Test("The line of fact is the item's own: whether it asks that it is the person, what class the action is in, and when it runs out")
    func facts() {
        let until = APITime.parse("2026-12-05T09:00:00Z")
        #expect(NeedDock.facts(of: approval("c-1", tier: .reach)) == [.tier(.reach)])
        #expect(NeedDock.facts(of: approval("c-2", tier: .self)) == [])
        let asked = InboxItem(
            id: "q-1", kind: .known(.question), title: "q-1", detail: "", decision: true,
            actions: [.known(.answer)], stepUpRequired: true, deadline: "2026-12-05T09:00:00Z", agentId: agent
        )
        #expect(NeedDock.facts(of: asked) == [.identity, .deadline(until!)])
        #expect(NeedDock.facts(of: question("q-2")) == [])
    }

    // MARK: - From one to the next

    @Test("Where the dock stands stays while what it shows still waits; paging goes round either end")
    func paging() {
        let dock = NeedDockState()
        let entries = [question("q-1"), question("q-2"), question("q-3")]
        #expect(dock.show(entries).item?.id == "q-1")
        #expect(dock.show(entries).position == "1/3")
        dock.page(entries, by: 1)
        dock.page(entries, by: 1)
        #expect(dock.show(entries).item?.id == "q-3")
        #expect(dock.show(entries).position == "3/3")
        dock.page(entries, by: 1)
        #expect(dock.standing(entries).item?.id == "q-1")
        dock.page(entries, by: -1)
        #expect(dock.standing(entries).item?.id == "q-3")
        // A newer, tighter one comes in front: what was paged to is still what is on.
        let grown = [approval("c-new")] + entries
        #expect(dock.show(grown).item?.id == "q-3")
        #expect(dock.show(grown).position == "4/4")
    }

    @Test("An answered one is replaced where it stood by the next in line; the last of them by the one before it")
    func theNextTakesItsPlace() {
        let dock = NeedDockState()
        let entries = [question("q-1"), question("q-2"), question("q-3")]
        dock.show(entries)
        dock.page(entries, by: 1)
        #expect(dock.standing(entries).item?.id == "q-2")
        // Answered on the Mac while it was on: the one after it is on now.
        #expect(dock.show([entries[0], entries[2]]).item?.id == "q-3")
        // The last of them answered: the one before it, still waiting.
        #expect(dock.show([entries[0]]).item?.id == "q-1")
        #expect(dock.show([entries[0]]).position == "1/1")
        // A list come back after nothing waited: the first, wherever the last one stood.
        dock.show([])
        #expect(dock.show(entries).item?.id == "q-1")
    }

    @Test("To the item a box named: on, and its card open — when it is this agent's")
    func locating() {
        let dock = NeedDockState()
        let entries = [question("q-1"), question("q-2")]
        dock.show(entries)
        #expect(dock.locate("q-2", in: entries))
        #expect(dock.isOpen)
        #expect(dock.show(entries).item?.id == "q-2")
        #expect(!dock.locate("q-bob", in: entries))
        #expect(dock.show(entries).item?.id == "q-2")
    }

    @Test("An answer made from the card leaves a line: what was decided, here, and when the server said it took it — its own time when it did, the phone's while it is still to go")
    func theLineAnAnswerLeaves() {
        let dock = NeedDockState()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let consent = approval("c-1")
        dock.show([consent])
        dock.open()
        let taken = DecisionAck(id: "ap-c-1", outcome: .known(.allowed), at: "2026-12-04T14:32:00Z")
        dock.answered(consent, as: .allowed(.once), acknowledgedBy: taken, now: now)
        #expect(dock.receipt == NeedDockState.Receipt(
            item: consent, answer: .allowed(.once), at: APITime.parse("2026-12-04T14:32:00Z")!, yetToGo: false
        ))
        #expect(!dock.isOpen)
        // The server said nothing of it: an acknowledgment left over from an earlier answer is
        // not this one's.
        let asked = question("q-1")
        dock.show([asked])
        #expect(dock.receipt == nil)
        dock.answered(asked, as: .answered, acknowledgedBy: taken, now: now)
        #expect(dock.receipt == NeedDockState.Receipt(item: asked, answer: .answered, at: now, yetToGo: true))
        dock.answered(asked, as: .answered, acknowledgedBy: nil, now: now)
        #expect(dock.receipt?.yetToGo == true)
        // A decision on work is acknowledged by the work's id.
        let proposal = item("w-1", .closeProposal, actions: [.done], work: "t1")
        dock.answered(proposal, as: .decided(.done), acknowledgedBy: DecisionAck(id: "t1", outcome: .known(.done), at: "2026-12-04T14:32:00Z"), now: now)
        #expect(dock.receipt?.yetToGo == false)
        #expect(dock.receipt?.answer == .decided(.done))
    }

    @Test("Answered from the card over the line: the next of the agent's takes its place; one the server refused stays where it was, to be tried again; the last leaves its line")
    func answeringFromTheCard() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        let server = world.server
        server.inbox = [question("q-1"), question("q-2"), question("q-3")]
        let flow = makeInbox(world)
        await flow.load()
        let dock = NeedDockState()
        var entries = NeedDock.entries(for: agent, of: flow.items)
        let first = dock.show(entries).item!
        #expect(first.id == "q-1")

        // Refused for good: it stays in the inbox, and the card stays on it.
        server.refused = ["q-1"]
        let refusal = await flow.answer(first, with: "the blue one")
        #expect(refusal == .refused(code: "inbox-answer-invalid", message: "The server would not take it.", status: 403))
        entries = NeedDock.entries(for: agent, of: flow.items)
        #expect(entries.map(\.id) == ["q-1", "q-2", "q-3"])
        #expect(dock.show(entries).item?.id == "q-1")
        #expect(flow.lastAnswerProblem?.itemId == "q-1")

        // Taken: the next takes its place, and there is a card rather than a line.
        server.refused = []
        let second = await flow.answer(first, with: "the red one")
        #expect(second == nil)
        #expect(flow.lastAnswerProblem == nil)
        dock.answered(first, as: .answered, acknowledgedBy: flow.lastOutcome, now: Date())
        entries = NeedDock.entries(for: agent, of: flow.items)
        #expect(dock.show(entries).item?.id == "q-2")
        #expect(dock.receipt == nil)

        let third = await flow.answer(entries[0], with: "yes")
        #expect(third == nil)
        entries = NeedDock.entries(for: agent, of: flow.items)
        #expect(dock.show(entries).item?.id == "q-3")
        #expect(dock.show(entries).position == "1/1")

        // The last of them, its card open: the card goes, and its line stands, at the server's own
        // time — the acknowledgment names the item.
        let final = entries[0]
        dock.open()
        let last = await flow.answer(final, with: "no")
        #expect(last == nil)
        #expect(flow.lastOutcome == DecisionAck(id: "q-3", outcome: .known(.answered), at: "2026-12-04T14:32:00Z"))
        entries = NeedDock.entries(for: agent, of: flow.items)
        #expect(entries.isEmpty)
        #expect(dock.show(entries).item == nil)
        #expect(!dock.isOpen)
        dock.answered(final, as: .answered, acknowledgedBy: flow.lastOutcome, now: Date())
        #expect(dock.receipt == NeedDockState.Receipt(
            item: final, answer: .answered, at: APITime.parse("2026-12-04T14:32:00Z")!, yetToGo: false
        ))
        // The inbox was read once, at the start: each answer stood on what was read, and what the
        // server did to the list is the next reading's to tell.
        #expect(server.paths.filter { $0 == "GET /api/v1/inbox" }.count == 1)
        #expect(server.paths.filter { $0.hasPrefix("POST /api/v1/inbox/") }.count == 4, "the refused one was tried again, once")
    }

    // MARK: - The height rules

    @Test("The keyboard up makes the dock one line and puts the top bar away, whether or not anything waits, and an open card waits folded; open, the card takes the composer's lines; folded, two; nothing waiting, no dock")
    func layout() {
        let up = NeedDockLayout.resolve(waiting: 2, opened: true, keyboardUp: true)
        #expect(up == NeedDockLayout.Layout(dock: .line, topBarShown: false, composerOneLine: false))
        let open = NeedDockLayout.resolve(waiting: 2, opened: true, keyboardUp: false)
        #expect(open == NeedDockLayout.Layout(dock: .open, topBarShown: true, composerOneLine: true))
        let folded = NeedDockLayout.resolve(waiting: 2, opened: false, keyboardUp: false)
        #expect(folded == NeedDockLayout.Layout(dock: .folded, topBarShown: true, composerOneLine: false))
        // The keyboard's room comes first, whether or not anything waits.
        let none = NeedDockLayout.resolve(waiting: 0, opened: true, keyboardUp: true)
        #expect(none == NeedDockLayout.Layout(dock: .none, topBarShown: false, composerOneLine: false))
        #expect(NeedDockLayout.resolve(waiting: 0, opened: true, keyboardUp: false) == NeedDockLayout.Layout(dock: .none, topBarShown: true, composerOneLine: false))
        #expect(NeedDockLayout.resolve(waiting: 1, opened: false, keyboardUp: true).dock == .line)
    }

    @Test("The bounds: one line 44, folded 72, and an open card never more than 45 hundredths of the height on show")
    func bounds() {
        #expect(NeedDockLayout.lineAtMost == 44)
        #expect(NeedDockLayout.foldedAtMost == 72)
        // The page of a 393 × 852 phone, between its bars: 715.
        #expect(NeedDockLayout.openAtMost(visibleHeight: 715) == 321)
        #expect(NeedDockLayout.openAtMost(visibleHeight: 200) == 90)
        for height in [CGFloat(100), 321, 563, 715, 1_024] {
            #expect(NeedDockLayout.openAtMost(visibleHeight: height) <= height * 0.45)
        }
    }

    @Test("An answer typed for a card is typed in the card's own sheet, which takes the keyboard; the rest are taps on the card")
    func whereAnAnswerIsTyped() {
        let typed: [NeedDock.Offer] = [.refuse, .answer, .edit, .reject, .provide]
        for offer in typed { #expect(offer.needsWords) }
        let taps: [NeedDock.Offer] = [.allow(.once), .allow(.session), .option("Yes"), .send, .dismiss, .decide(.done), .decide(.keepOpen), .decide(.putOff), .decide(.stop)]
        for offer in taps { #expect(!offer.needsWords) }
    }

    // MARK: - What else the page stands on

    @Test("Legacy work without activity keeps unfinished tasks accessible")
    func theBarAtTheTop() {
        let work = [
            card("t1", state: .doing, waits: true),
            card("t2", state: .done),
            card("t3", state: .blocked, waits: true),
            card("t4", state: .dropped),
            card("t5", state: .review),
            card("t6", state: .open, waits: true),
        ]
        #expect(AgentWork.unfinished(work).map(\.id) == ["t1", "t3", "t5", "t6"])
        #expect(AgentWork.isFinished(.known(.done)))
        #expect(AgentWork.isFinished(.known(.dropped)))
        #expect(!AgentWork.isFinished(.other("archived")))
        #expect(AgentWork.unfinished([card("t2", state: .done)]).isEmpty)
    }

    @Test("A task is named in the words by its id as a whole word; inside a longer word it is not named, and an id that reads as a word is not looked for")
    func tasksNamedInTheWords() {
        let work = [card("t1"), card("task_9x"), card("plan"), card("a.b")]
        let text = "t1 is done, t12 is not; task_9x waits on (task_9x). A plan and a.b, t1."
        let named = AgentWork.mentions(in: text, of: work).map { String(text[$0.range]) + ":" + $0.work.id }
        #expect(named == ["t1:t1", "task_9x:task_9x", "task_9x:task_9x", "t1:t1"])
        #expect(AgentWork.mentions(in: "Nothing here.", of: work).isEmpty)
        #expect(AgentWork.mentions(in: "t1", of: []).isEmpty)
    }

    @Test("Every task the words name is a link to it; code and the agent's own links are left alone, and the words are not changed")
    func linksToTasks() throws {
        let work = [card("t1"), card("t2")]
        let words = try AttributedString(markdown: "See `t1` for **t2**, and [t1](https://example.invalid/t1) too: t12.", options: inline)
        let linked = AgentWork.linking(words, to: work)
        #expect(String(linked.characters) == String(words.characters))
        // The agent's own link is left where it wrote it; the rest are this app's.
        #expect(links(in: linked) == ["task:///work/t2", "https://example.invalid/t1"])
        #expect(AgentWork.linking(AttributedString("Nothing named."), to: work) == AttributedString("Nothing named."))
        #expect(AgentWork.linking(AttributedString("t1 t2"), to: []) == AttributedString("t1 t2"))
    }

    @Test("An item's card stands in the conversation its answer goes into when the list has it, else in its agent's own; with neither there, it is the list's")
    func whereACardStands() {
        let main = conversation("c-main", agent: "ada", kind: .main)
        let chat = conversation("c-chat", agent: "ada", kind: .chat)
        let bobs = conversation("c-bob", agent: "bob", kind: .main)
        let list = [main, chat, bobs]
        #expect(NeedDock.conversation(for: question("q-1"), in: list)?.id == "c-main")
        #expect(NeedDock.conversation(for: item("q-2", .question, conversation: "c-chat"), in: list)?.id == "c-chat")
        #expect(NeedDock.conversation(for: item("q-3", .question, conversation: "c-gone"), in: list)?.id == "c-main")
        #expect(NeedDock.conversation(for: item("q-4", .question, agent: "cy"), in: list) == nil)
        #expect(NeedDock.conversation(for: item("q-5", .question, agent: nil), in: list) == nil)
        #expect(NeedDock.conversation(for: question("q-6"), in: [chat]) == nil, "the agent's own only: a chat's is not where a card stands")
    }

    @Test("An image is drawn as itself when it is small enough; anything else, and an image over the limit, is a card")
    func inlineImages() {
        let limit = AgentWork.inlineImageAtMostBytes
        #expect(AgentWork.showsInline(name: "shot.PNG", sizeBytes: 1_024))
        #expect(AgentWork.showsInline(name: "out/cover.heic", sizeBytes: limit))
        #expect(!AgentWork.showsInline(name: "cover.png", sizeBytes: limit + 1))
        #expect(!AgentWork.showsInline(name: "cover.png", sizeBytes: nil))
        #expect(!AgentWork.showsInline(name: "report.pdf", sizeBytes: 1_024))
        #expect(!AgentWork.showsInline(name: "notes", sizeBytes: 1_024))
    }

    @Test("The address a task is linked by names it, and only such an address names one")
    func addresses() {
        let address = AgentWork.address(of: "task_9x")
        #expect(address?.absoluteString == "task:///work/task_9x")
        #expect(AgentWork.workId(at: address!) == "task_9x")
        #expect(AgentWork.workId(at: URL(string: "task:///work/")!) == nil)
        #expect(AgentWork.workId(at: URL(string: "https://example.invalid/work/t1")!) == nil)
        // This app's own scheme is known by itself, whatever it names — one an agent wrote too.
        #expect(AgentWork.isTaskAddress(URL(string: "task:///work/t1")!))
        #expect(AgentWork.isTaskAddress(URL(string: "task:///nowhere")!))
        // A scheme reads the same in any case it is written in.
        #expect(AgentWork.isTaskAddress(URL(string: "TASK:///work/missing")!))
        #expect(AgentWork.isTaskAddress(URL(string: "Task:///work/t1")!))
        #expect(AgentWork.workId(at: URL(string: "TASK:///work/t1")!) == "t1")
        #expect(!AgentWork.isTaskAddress(URL(string: "https://example.invalid/work/t1")!))
    }

    @Test("Shared Work fixture: counts belong to the filtered snapshot, not to its pages")
    func filteredSnapshot() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        let server = world.server
        let data = try ContractPackageFiles.data("examples/responses/listWork.json")
        let captured = try JSONDecoder().decode(WorkPage.self, from: data)
        let blocked = try #require(captured.items.first { $0.activity == "blocked" })
        let id = try #require(blocked.agentId)
        #expect(blocked.displayState == "answer" && blocked.waitsOnMe)
        #expect(captured.items.last?.displayState == "answer" && captured.items.last?.waitsOnMe == false)
        server.work = [([blocked], "p2"), ([], nil)]
        let counts = Data(#"{"running":0,"queued":3,"waiting":1,"blocked":2,"ended":4,"unknown":0,"waitsOnMe":1}"#.utf8)
        server.counts = try JSONDecoder().decode(WorkCounts.self, from: counts)
        let roster = makeRoster(world)
        await roster.loadWork(agentId: id)
        let page = try #require(roster.agentWork[id])
        #expect(page.counts == server.counts)
        #expect(page.items == [blocked])
        let query = "GET /api/v1/work?agentId=\(id)&limit=100"
        #expect(server.paths == [query + "&includeCounts=true", query + "&cursor=p2"])

        let offline = RosterFlow(connectionId: "org-acme", store: world.store, transportProvider: { throw InstallationProblem.offline })
        await offline.loadWork(agentId: id)
        #expect(offline.agentWork[id] == page)

        server.rejectCounts = true
        server.work = [([card("legacy")], nil)]
        await roster.loadWork(agentId: id)
        #expect(Array(server.paths.suffix(2)) == [query + "&includeCounts=true", query])
        #expect(roster.agentWork[id]?.items.first?.id == "legacy")
        #expect(roster.agentWork[id]?.counts == nil)
    }

    @Test("One agent's work is read across its pages, every state, and kept for next time; the agent followed has it read again with the roster")
    func oneAgentsWork() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        let server = world.server
        server.doing = [card("t-doing", state: .doing)]
        server.work = [
            (items: [card("t1"), card("t-done", state: .done)], next: "p2"),
            (items: [card("t2", state: .review)], next: nil),
        ]
        let roster = makeRoster(world)
        await roster.loadWork(agentId: agent)
        #expect(roster.agentWork[agent]?.items.map(\.id) == ["t1", "t-done", "t2"])
        #expect(server.paths.filter { $0.hasPrefix("GET /api/v1/work?agentId=") } == [
            "GET /api/v1/work?agentId=ada&limit=100&includeCounts=true",
            "GET /api/v1/work?agentId=ada&limit=100&cursor=p2",
        ])
        // Followed: read again whenever the roster is.
        roster.follow(agent)
        server.work = [(items: [card("t3")], next: nil)]
        await roster.load()
        #expect(roster.agentWork[agent]?.items.map(\.id) == ["t3"])
        #expect(server.paths.contains { $0.hasPrefix("GET /api/v1/work?limit=") }, "the roster was read again with it")
        // Kept for next time.
        #expect(makeRoster(world).cachedWork(agentId: agent).map(\.id) == ["t3"])
    }

    /// Where the words link, in order.
    @Test("Two readings of one agent's work under way at once: only the latest asked for is kept, and written down, whichever answers first")
    func overlappingReadings() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        let server = world.server
        let roster = makeRoster(world)
        let gate = Gate()
        server.holdNextWork = gate
        server.work = [(items: [card("t-old", state: .doing)], next: nil)]
        let older = Task { await roster.loadWork(agentId: agent) }
        await until { server.paths.contains { $0.hasPrefix("GET /api/v1/work?agentId=") } }

        // Asked for again before the first answered, with the work since ended.
        server.work = [(items: [card("t-old", state: .done)], next: nil)]
        await roster.loadWork(agentId: agent)
        #expect(roster.agentWork[agent]?.items.map(\.state) == [.known(.done)])

        // The older reading answers now: it is not this agent's work any more, and says nothing.
        await gate.release()
        await older.value
        #expect(roster.agentWork[agent]?.items.map(\.state) == [.known(.done)])
        #expect(makeRoster(world).cachedWork(agentId: agent).map(\.state) == [.known(.done)])
    }

    @Test("A record is later than another by the time the server wrote it; one whose time cannot be read is not later than one whose can")
    func laterRecords() {
        func record(_ id: String, at updatedAt: String) -> Work {
            Work(id: id, title: id, state: .known(.open), topLevelId: id, agentId: agent, waitsOnMe: false, deliverableIds: [], createdAt: "", updatedAt: updatedAt)
        }
        let earlier = record("earlier", at: "2026-12-04T10:00:00Z")
        #expect(AgentWork.isLater(record("later", at: "2026-12-04T10:00:01Z"), than: earlier))
        #expect(!AgentWork.isLater(record("same", at: "2026-12-04T10:00:00Z"), than: earlier))
        #expect(!AgentWork.isLater(record("earlier", at: "2026-12-04T10:00:00Z"), than: record("later", at: "2026-12-04T10:00:01Z")))
        #expect(AgentWork.isLater(earlier, than: record("unreadable", at: "yesterday")))
        #expect(!AgentWork.isLater(record("unreadable", at: "yesterday"), than: earlier))
        #expect(AgentWork.isLater(record("unreadable", at: "today"), than: record("unreadable", at: "yesterday")))
        #expect(!AgentWork.isLater(record("same", at: ""), than: record("same", at: "")))
    }

    @Test("The record a work page shows: the later of the one it was opened with and the board's; at the same moment each fills the other in — what was handed over above all, which a list may leave out")
    func reconciledRecords() {
        let at = "2026-12-04T10:00:00Z"
        let notes = handed("dl-1", name: "notes.md", at: "2026-12-01T10:00:00Z")
        let plan = handed("dl-2", name: "plan.md", at: "2026-12-01T10:00:00Z")
        func record(_ state: WorkState, _ updatedAt: String = at, conversation: String? = nil, summary: String? = nil, ids: [String] = [], handed: [DeliverableRef]? = nil) -> Work {
            Work(
                id: "t1", title: "Task", state: .known(state), topLevelId: "t1", agentId: agent,
                conversationId: conversation, waitsOnMe: false, summary: summary, deliverableIds: ids,
                deliverables: handed, createdAt: "2026-12-01T09:00:00Z", updatedAt: updatedAt
            )
        }

        let waiting = Work(
            id: "t1", title: "Task", state: .known(.blocked), topLevelId: "t1", waitsOnMe: false,
            displayState: "handoff", activity: "blocked", stage: "waiting", needsPerson: true, waitReason: "handoff", waitEndsWhen: "person-decides",
            settled: "answered", settledAt: at, deliverableIds: [], createdAt: at, updatedAt: at
        )
        let combined = AgentWork.reconciled(record(.blocked), with: waiting)
        #expect(combined.activity == "blocked")
        #expect(combined.displayState == "handoff")
        #expect(combined.waitReason == "handoff")
        #expect(combined.waitEndsWhen == "person-decides")
        #expect(combined.stage == "waiting")
        #expect(combined.needsPerson == true)
        #expect(combined.settled == "answered")
        #expect(combined.settledAt == at)
        #expect(AgentWork.reconciled(waiting, with: record(.blocked)).waitReason == "handoff")

        // The later one is the record, whole, whichever side it is on.
        let ended = record(.done, "2026-12-04T10:00:01Z")
        #expect(AgentWork.reconciled(record(.doing), with: ended) == ended)
        #expect(AgentWork.reconciled(ended, with: record(.doing)) == ended)

        // The same moment: the board knows what was handed over and the page was opened without
        // it — the ids were there, the files were not.
        let opened = record(.done, conversation: "c-main", ids: ["dl-1", "dl-2"])
        let fromBoard = record(.done, summary: "So far", ids: ["dl-1"], handed: [notes])
        let same = AgentWork.reconciled(opened, with: fromBoard)
        #expect(same.deliverables == [notes])
        #expect(same.conversationId == "c-main", "what the page was opened with is kept")
        #expect(same.summary == "So far", "and what only the board knows is filled in")
        #expect(same.deliverableIds == ["dl-1", "dl-2"])
        #expect(same.state == .known(.done) && same.waitsOnMe == false)

        // The other way round, and where both know: each file once.
        #expect(AgentWork.reconciled(fromBoard, with: opened).deliverables == [notes])
        let both = AgentWork.reconciled(record(.done, handed: [notes]), with: record(.done, handed: [notes, plan]))
        #expect(both.deliverables == [notes, plan])
        #expect(AgentWork.reconciled(record(.done, handed: [notes]), with: record(.done, handed: [notes])) == record(.done, handed: [notes]))

        // Neither knows: still not known.
        #expect(AgentWork.reconciled(record(.done), with: record(.done)).deliverables == nil)
    }

    private func links(in words: AttributedString) -> [String] {
        words.runs.compactMap { $0.link?.absoluteString }
    }
}
