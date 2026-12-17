import CryptoKit
import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// The scripted server, asked only once a gate lets the request through: what it answers is what
/// holds when the request arrives, not when it was asked for.
private final class AfterTheGate: APITransport, @unchecked Sendable {
    private let server: any APITransport
    private let gate: ChatGate
    private let held: (TransportRequest) -> Bool

    init(_ server: any APITransport, gate: ChatGate, held: @escaping (TransportRequest) -> Bool) {
        self.server = server
        self.gate = gate
        self.held = held
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        if held(request) { await gate.wait() }
        return try await server.send(request)
    }
}

/// True the first time it is asked, false after: for holding one request alone.
private final class FirstOnly: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func take() -> Bool {
        lock.withLock {
            defer { taken = true }
            return !taken
        }
    }
}

/// The board and the work of an installation on the phone (`INV-2247`), over a scripted `/api/v1`:
/// read and cached, a card read on demand, and a deliverable's bytes fetched through its link and
/// checked against its digest. And a card the agent drew, as far as a phone reads it.
@Suite("The board, the work and the deliverables", .timeLimit(.minutes(2)))
@MainActor
struct BoardFlowTests {
    private struct World {
        let server: ChatServer
        let store: InstallationStore
        let root: URL
    }

    private func makeWorld() throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        try store.addConnection(InstallationConnection(
            id: "org-acme", connId: "conn-acme", kind: .organisation,
            displayName: "Acme", serverOriginOrRelayURL: "https://box.example.net"
        ))
        return World(server: ChatServer(), store: store, root: root)
    }

    private func makeFlow(_ world: World) -> BoardFlow {
        let server = world.server
        return BoardFlow(connectionId: "org-acme", store: world.store, transportProvider: { server as any APITransport })
    }

    // MARK: A task's page (`INV-2700`)

    @Test("A task's history is read oldest first; what is not there is said; the device losing access empties the board")
    func history() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let oldest = WorkChange(at: "2026-12-04T09:00:00Z", byKind: .known(.person), byName: "Ada", state: .known(.open))
        let newest = WorkChange(at: "2026-12-04T10:00:00Z", byKind: .known(.agent), byId: "ag-1", state: .known(.doing), note: "Starting")
        world.server.workHistory["w-1"] = [oldest, newest]
        let flow = makeFlow(world)

        await flow.loadHistory(of: "w-1")

        #expect(flow.history["w-1"] == [oldest, newest])
        #expect(flow.historyProblems["w-1"] == nil)
        #expect(world.server.reads("/api/v1/work/w-1/history").count == 1)

        // Nothing to answer with.
        world.server.down = true
        await flow.loadHistory(of: "w-2")
        #expect(flow.history["w-2"] == nil)
        #expect(flow.historyProblems["w-2"] == .offline)
        #expect(flow.history["w-1"] == [oldest, newest], "what was read of another stays")
    }

    @Test("A task's history is read whole: the newest changes are on the last page")
    func historyReadsEveryPage() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let oldest = WorkChange(at: "2026-12-04T09:00:00Z", byKind: .known(.person), byName: "Ada", state: .known(.open))
        let newest = WorkChange(at: "2026-12-04T10:00:00Z", byKind: .known(.agent), byId: "ag-1", state: .known(.doing))
        world.server.workHistory["w-1"] = [oldest]
        world.server.workHistoryBehind["w-1"] = [newest]
        let flow = makeFlow(world)

        await flow.loadHistory(of: "w-1")

        #expect(flow.history["w-1"] == [oldest, newest])
        #expect(world.server.reads("/api/v1/work/w-1/history").map(\.path) == [
            "/api/v1/work/w-1/history?limit=100",
            "/api/v1/work/w-1/history?limit=100&cursor=history-2",
        ])
    }

    @Test("A history read to its bound says that more is behind it, and reads on from there")
    func historyCutAtItsBound() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        func change(_ at: Int) -> WorkChange {
            WorkChange(at: "2026-12-04T09:00:00Z", byKind: .known(.system), state: .known(.open), note: "change \(at)")
        }
        world.server.workHistory["w-1"] = [change(0)]
        for at in 1...25 {
            world.server.workHistoryPages["w-1|h-\(at)"] = (changes: [change(at)], next: at < 25 ? "h-\(at + 1)" : nil)
        }
        let flow = makeFlow(world)

        await flow.loadHistory(of: "w-1")

        // Twenty pages at most in one reading — and the twenty-first is said to be behind.
        #expect(flow.history["w-1"]?.count == 20)
        #expect(flow.history["w-1"]?.last?.note == "change 19")
        #expect(flow.historyCursor["w-1"] == "h-20")

        await flow.loadMoreHistory(of: "w-1")

        #expect(flow.history["w-1"]?.count == 26)
        #expect(flow.history["w-1"]?.last?.note == "change 25")
        #expect(flow.historyCursor["w-1"] == nil)
        #expect(world.server.reads("/api/v1/work/w-1/history").last?.path == "/api/v1/work/w-1/history?limit=100&cursor=h-25")
    }

    @Test("Two \"read more\"s under way together add the pages behind the bound once")
    func readMoreOnce() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        func change(_ at: Int) -> WorkChange {
            WorkChange(at: "2026-12-04T09:00:00Z", byKind: .known(.system), state: .known(.open), note: "change \(at)")
        }
        world.server.workHistory["w-1"] = [change(0)]
        for at in 1...25 {
            world.server.workHistoryPages["w-1|h-\(at)"] = (changes: [change(at)], next: at < 25 ? "h-\(at + 1)" : nil)
        }
        // The first page of a continuation waits until both continuations have asked for it.
        let gate = ChatGate()
        let server = world.server
        let flow = BoardFlow(
            connectionId: "org-acme", store: world.store,
            transportProvider: {
                AfterTheGate(server, gate: gate) { $0.path.hasSuffix("cursor=h-20") } as any APITransport
            }
        )
        await flow.loadHistory(of: "w-1")
        #expect(flow.history["w-1"]?.count == 20)
        #expect(flow.historyCursor["w-1"] == "h-20")

        let first = Task { await flow.loadMoreHistory(of: "w-1") }
        let second = Task { await flow.loadMoreHistory(of: "w-1") }
        await gate.waitUntilArrived(2)
        await gate.release()
        _ = await (first.value, second.value)

        #expect(flow.history["w-1"]?.count == 26, "twenty pages, then the six behind them — once")
        #expect(flow.history["w-1"]?.last?.note == "change 25")
        #expect(flow.historyCursor["w-1"] == nil)
        #expect(Set(flow.history["w-1"]?.map(\.note) ?? []).count == 26, "no change twice")
    }

    @Test("A card read that a load() superseded changes nothing — not even its failure")
    func supersededRefreshLeavesNoFailure() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let running = work("w-1", title: "Release notes")
        world.server.board = Board(columns: [BoardColumn(id: .known(.doing), title: "In progress", total: 1, cards: [running])])
        let gate = ChatGate()
        let server = world.server
        let flow = BoardFlow(
            connectionId: "org-acme", store: world.store,
            transportProvider: {
                AfterTheGate(server, gate: gate) { $0.path == "/api/v1/work/w-1" } as any APITransport
            }
        )
        await flow.load()
        #expect(flow.phase == .ready)

        // The card is asked for on its own, and waits; a refresh of the board and the list begins
        // and ends meanwhile; then the card's reading fails.
        let refreshing = Task { await flow.refresh("w-1") }
        await gate.waitUntilArrived()
        await flow.load()
        world.server.cardStatus = (status: 503, code: "busy")
        await gate.release()

        #expect(await refreshing.value == nil)
        #expect(flow.lastRefreshProblem == nil, "a reading a load() superseded says nothing")
        #expect(flow.lastProblem == nil)
        #expect(flow.phase == .ready)
        #expect(flow.board?.columns.first?.cards.map(\.id) == ["w-1"], "what the list read since stands")
    }

    @Test("A history read asked for as the page opened does not stand over the one asked for after a decision, whichever is answered last")
    func historyAskedForFirstDoesNotStandOver() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        func change(_ at: String, _ note: String) -> WorkChange {
            WorkChange(at: at, byKind: .known(.person), byName: "Ada", state: .known(.open), note: note)
        }
        let before = change("2026-12-04T09:00:00Z", "asked")
        let after = change("2026-12-04T10:00:00Z", "counted as done")
        world.server.workHistory["w-1"] = [before]
        // The reading asked for as the page opened is held with what it read then.
        let gate = ChatGate()
        world.server.holdNextHistoryRead = gate
        let flow = makeFlow(world)

        let opening = Task { await flow.loadHistory(of: "w-1") }
        await gate.waitUntilArrived()
        // The decision is taken, and its reading asked for and answered meanwhile.
        world.server.workHistory["w-1"] = [before, after]
        await flow.loadHistory(of: "w-1")
        #expect(flow.history["w-1"] == [before, after])

        await gate.release()
        await opening.value
        #expect(flow.history["w-1"] == [before, after], "the reading asked for first does not stand over it")
        #expect(flow.historyProblems["w-1"] == nil)
    }

    @Test("A history read a later whole reading superseded leaves no failure behind either")
    func historySupersededLeavesNoFailure() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let before = WorkChange(at: "2026-12-04T09:00:00Z", byKind: .known(.person), byName: "Ada", state: .known(.open))
        world.server.workHistory["w-1"] = [before]
        // The first reading reaches the server only once let go — by then it is down.
        let gate = ChatGate()
        let first = FirstOnly()
        let server = world.server
        let flow = BoardFlow(
            connectionId: "org-acme", store: world.store,
            transportProvider: {
                AfterTheGate(server, gate: gate) { $0.path.hasPrefix("/api/v1/work/w-1/history") && first.take() } as any APITransport
            }
        )

        let opening = Task { await flow.loadHistory(of: "w-1") }
        await gate.waitUntilArrived()
        await flow.loadHistory(of: "w-1")
        #expect(flow.history["w-1"] == [before])
        world.server.down = true
        await gate.release()
        await opening.value

        #expect(flow.history["w-1"] == [before], "kept")
        #expect(flow.historyProblems["w-1"] == nil, "the failure of a reading that no longer stands is not the page's to show")
    }

    @Test("A family read to its bound says that more is behind it, and reads on from there")
    func familyCutAtItsBound() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let root = work("top", title: "Ship it", state: .open)
        func child(_ at: Int) -> Work {
            Work(
                id: "c-\(at)", title: "Notes \(at)", state: .known(.doing), topLevelId: "top", parentId: "top", agentId: "ag-1",
                waitsOnMe: true, waitKind: .known(.review), deliverableIds: [], createdAt: "2026-12-01T10:00:00Z", updatedAt: "2026-12-01T10:00:00Z"
            )
        }
        world.server.workFamily["top"] = [root, child(0)]
        world.server.workFamilyNext["top"] = "f-1"
        for at in 1...25 {
            world.server.workFamilyPages["top|f-\(at)"] = (work: [child(at)], next: at < 25 ? "f-\(at + 1)" : nil)
        }
        let flow = makeFlow(world)

        let read = try #require(await flow.family(of: root))
        // Twenty pages at most in one reading — and the twentieth says more is behind.
        #expect(read.work.map(\.id) == ["top"] + (0..<20).map { "c-\($0)" })
        #expect(read.more == "f-20", "said, instead of passing for the whole of it")

        let rest = try #require(await flow.family(of: root, from: read.more))
        #expect(rest.work.map(\.id) == (20...25).map { "c-\($0)" })
        #expect(rest.more == nil)
        #expect(world.server.reads("/api/v1/work?topLevelId=top").map(\.path).last == "/api/v1/work?topLevelId=top&limit=100&cursor=f-25")

        // A family that fits is said to be whole: nothing is behind it.
        world.server.workFamilyNext["top"] = nil
        #expect(try #require(await flow.family(of: root)).more == nil)
    }

    @Test("A history goes with the board and the work when the device loses access")
    func historyGoneWithAccess() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let oldest = WorkChange(at: "2026-12-04T09:00:00Z", byKind: .known(.person), byName: "Ada", state: .known(.open))
        world.server.workHistory["w-1"] = [oldest]
        for at in 1...22 {
            world.server.workHistoryPages["w-1|h-\(at)"] = (
                changes: [WorkChange(at: "2026-12-04T10:00:00Z", byKind: .known(.system), note: "change \(at)")],
                next: at < 22 ? "h-\(at + 1)" : nil
            )
        }
        let flow = makeFlow(world)
        await flow.loadHistory(of: "w-1")
        #expect(flow.history["w-1"]?.count == 20, "cut at the bound")
        #expect(flow.historyCursor["w-1"] == "h-20", "with more behind, said")

        world.server.status = 401
        world.server.refusal = "access-removed"
        await flow.load()

        #expect(flow.history.isEmpty)
        #expect(flow.historyCursor.isEmpty)
        #expect(flow.historyProblems.isEmpty)
    }

    @Test("A history answered after a refresh began on the way is kept: only revoked access drops it")
    func historyAnsweredAfterARefreshBegan() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let oldest = WorkChange(at: "2026-12-04T09:00:00Z", byKind: .known(.person), byName: "Ada", state: .known(.open))
        world.server.workHistory["w-1"] = [oldest]
        let gate = ChatGate()
        world.server.holdNextHistoryRead = gate
        let flow = makeFlow(world)

        let reading = Task { await flow.loadHistory(of: "w-1") }
        await gate.waitUntilArrived()
        // A refresh begins meanwhile — the list and the board read again — and ends first.
        world.server.board = Board(columns: [])
        await flow.load()
        #expect(flow.phase == .ready)

        await gate.release()
        await reading.value
        #expect(flow.history["w-1"] == [oldest], "kept: nothing was revoked")
        #expect(flow.historyProblems["w-1"] == nil)
    }

    @Test("A history whose own reading says the access is gone: everything goes, and nothing of it is kept")
    func historySayingAccessRemoved() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let oldest = WorkChange(at: "2026-12-04T09:00:00Z", byKind: .known(.person), byName: "Ada", state: .known(.open))
        world.server.workHistory["w-1"] = [oldest]
        let flow = makeFlow(world)
        await flow.loadHistory(of: "w-1")
        #expect(flow.history["w-1"] == [oldest])

        world.server.status = 401
        world.server.refusal = "access-removed"
        await flow.loadHistory(of: "w-1")

        #expect(flow.phase == .failed(.accessRemoved), "said as a whole")
        #expect(flow.history.isEmpty)
        #expect(flow.historyCursor.isEmpty)
        #expect(flow.historyProblems.isEmpty, "the reason is not kept beside what it emptied")
    }

    @Test("A history that says the access is gone only after a refresh began on the way still empties everything")
    func historySayingAccessRemovedAfterARefreshBegan() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let oldest = WorkChange(at: "2026-12-04T09:00:00Z", byKind: .known(.person), byName: "Ada", state: .known(.open))
        world.server.workHistory["w-1"] = [oldest]
        let gate = ChatGate()
        let server = world.server
        let flow = BoardFlow(
            connectionId: "org-acme", store: world.store,
            transportProvider: {
                AfterTheGate(server, gate: gate) { $0.path.hasPrefix("/api/v1/work/w-1/history") } as any APITransport
            }
        )

        let reading = Task { await flow.loadHistory(of: "w-1") }
        await gate.waitUntilArrived()
        world.server.board = Board(columns: [])
        await flow.load()
        #expect(flow.phase == .ready)
        world.server.status = 401
        world.server.refusal = "access-removed"

        await gate.release()
        await reading.value
        #expect(flow.phase == .failed(.accessRemoved), "the refusal is not dropped for the refresh's sake")
        #expect(flow.history.isEmpty)
        #expect(flow.historyProblems.isEmpty)
    }

    @Test("A history answered after the device's access was removed on the way is dropped")
    func historyAnsweredAfterRemoval() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let secret = WorkChange(at: "2026-12-04T09:00:00Z", byKind: .known(.person), byName: "Ada", note: "Private words")
        world.server.workHistory["w-1"] = [secret]
        let gate = ChatGate()
        world.server.holdNextHistoryRead = gate
        let flow = makeFlow(world)

        let reading = Task { await flow.loadHistory(of: "w-1") }
        await gate.waitUntilArrived()
        world.server.status = 401
        world.server.refusal = "access-removed"
        await flow.load()
        #expect(flow.phase == .failed(.accessRemoved))

        await gate.release()
        await reading.value
        #expect(flow.history["w-1"] == nil, "what came back after is not the person's to see")
    }

    @Test("A list asked for before a decision, and answered after the card was read again, does not undo it")
    func staleListDoesNotUndoADecision() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let running = work("w-1", title: "Ship it", state: .doing)
        world.server.board = Board(columns: [BoardColumn(id: .known(.doing), title: "In progress", total: 1, cards: [running])])
        world.server.work = [running]
        let gate = ChatGate()
        world.server.holdNextWorkRead = gate
        let flow = makeFlow(world)

        // The list is on its way, saying the task as it ran.
        let loading = Task { await flow.load() }
        await gate.waitUntilArrived()
        // The person stops it meanwhile, and the card is read again with that.
        world.server.work = [work("w-1", title: "Ship it", state: .dropped)]
        #expect(await flow.decide(running, .stop))
        #expect(flow.work.map(\.state) == [.known(.dropped)])

        // The list lands with what it read before.
        await gate.release()
        await loading.value
        #expect(flow.work.map(\.state) == [.known(.dropped)], "the card read since says the later moment")
        #expect(flow.board?.columns.first?.cards.map(\.state) == [.known(.dropped)])
        #expect(flow.cachedWork().map(\.state) == [.known(.dropped)], "and that is what is written down")
    }

    @Test("A decision taken though its card could not be read again: said apart from the decision, and read again on its own")
    func decisionTakenCardUnread() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.work = [work("w-1", title: "Release notes", state: .review)]
        world.server.cardStatus = (503, "api-internal")
        let flow = makeFlow(world)
        let piece = work("w-1", title: "Release notes", state: .review)

        #expect(await flow.decide(piece, .done))
        #expect(flow.lastDecision?.outcome == .known(.done), "the server took it")
        #expect(flow.lastDecisionProblem == nil)
        #expect(flow.lastRefreshProblem == .refused(code: "api-internal", message: "refused for the test", status: 503))
        // Without sending the decision again.
        world.server.cardStatus = nil
        world.server.work = [work("w-1", title: "Release notes", state: .done)]
        #expect(await flow.refresh("w-1")?.state == .known(.done))
        #expect(flow.lastRefreshProblem == nil)
        #expect(world.server.answers("POST", "/api/v1/work/w-1/decisions").count == 1)
    }

    @Test("The work made for a task is read whole, with every page, in the order read")
    func family() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let root = work("top", title: "Ship it", state: .open)
        let child = Work(
            id: "c-1", title: "Notes", state: .known(.doing), topLevelId: "top", parentId: "top", agentId: "ag-1",
            waitsOnMe: true, waitKind: .known(.review), deliverableIds: [], createdAt: "2026-12-01T10:00:00Z", updatedAt: "2026-12-01T10:00:00Z"
        )
        world.server.workFamily["top"] = [root, child]
        let flow = makeFlow(world)

        #expect(await flow.family(of: root) == BoardFlow.FamilyRead(work: [root, child], more: nil))
        #expect(world.server.reads("/api/v1/work?topLevelId=top").map(\.path) == ["/api/v1/work?topLevelId=top&limit=100"])

        let tree = WorkTree.of(root: root, family: [root, child])
        #expect(tree.children.map(\.id) == ["c-1"])

        world.server.down = true
        #expect(await flow.family(of: root) == nil)
        #expect(flow.lastProblem == .offline)
    }

    @Test("A breakdown whose own reading says the access is gone: everything goes, and nothing of it is kept")
    func familySayingAccessRemoved() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let root = work("top", title: "Ship it", state: .open)
        let child = Work(
            id: "c-1", title: "Notes", state: .known(.doing), topLevelId: "top", parentId: "top", agentId: "ag-1",
            waitsOnMe: true, waitKind: .known(.review), deliverableIds: [], createdAt: "2026-12-01T10:00:00Z", updatedAt: "2026-12-01T10:00:00Z"
        )
        world.server.board = Board(columns: [BoardColumn(id: .known(.open), title: "Open", total: 1, cards: [root])])
        world.server.workFamily["top"] = [root, child]
        let oldest = WorkChange(at: "2026-12-04T09:00:00Z", byKind: .known(.person), byName: "Ada", state: .known(.open))
        world.server.workHistory["top"] = [oldest]
        let flow = makeFlow(world)
        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.board?.columns.first?.cards.map(\.id) == ["top"])
        await flow.loadHistory(of: "top")
        #expect(flow.history["top"] == [oldest])

        world.server.status = 401
        world.server.refusal = "access-removed"
        #expect(await flow.family(of: root) == nil)

        #expect(flow.phase == .failed(.accessRemoved), "said as a whole")
        #expect(flow.board == nil)
        #expect(flow.work.isEmpty)
        #expect(flow.history.isEmpty)
        #expect(flow.lastProblem == nil, "the reason is not kept beside what it emptied")
    }

    @Test("A decision about a task goes through under a key, and the card is read again after it")
    func decisions() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.work = [work("w-1", title: "Release notes", state: .review)]
        let flow = makeFlow(world)
        let piece = work("w-1", title: "Release notes", state: .review)
        let tomorrow = Date(timeIntervalSince1970: 1_767_400_000)

        #expect(await flow.decide(piece, .putOff, until: tomorrow))
        #expect(flow.lastDecisionProblem == nil)
        #expect(flow.lastDecision?.outcome == .known(.putOff))
        let sent = world.server.answers("POST", "/api/v1/work/w-1/decisions")
        #expect(sent.count == 1)
        #expect(sent.first?.idempotencyKey?.isEmpty == false)
        #expect(sent.first?.idempotencyKey == sent.first?.idempotencyKey?.lowercased())
        let body = try JSONDecoder().decode(WorkDecision.self, from: sent.first?.body ?? Data())
        #expect(body.decision == .known(.putOff))
        #expect(body.until == InboxFlow.timestamp(tomorrow))
        #expect(body.note == nil)

        // Put off with no time named: asked again tomorrow.
        #expect(await flow.decide(piece, .putOff, note: "Later"))
        let untimed = try JSONDecoder().decode(WorkDecision.self, from: world.server.answers("POST").last?.body ?? Data())
        let untilText = try #require(untimed.until)
        let until = try #require(APITime.parse(untilText))
        #expect(until.timeIntervalSinceNow > 23 * 60 * 60)
        #expect(untimed.note == "Later")
    }

    @Test("A decision that went through is told with its time; one the server refused, or that could not be sent, is not")
    func decisionsAreTold() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let running = work("w-1", title: "Release notes")
        world.server.board = Board(columns: [BoardColumn(id: .known(.doing), title: "In progress", total: 1, cards: [running])])
        let flow = makeFlow(world)
        await flow.load()
        let told = Told()
        flow.onDecided = { at in told.times.append(at) }

        #expect(await flow.decide(running, .done))
        #expect(told.times.count == 1)

        world.server.decisionRefusals["w-1"] = (status: 409, message: "Something still runs for it.")
        #expect(await flow.decide(running, .stop) == false)
        #expect(told.times.count == 1, "refused: no decision was made")

        world.server.down = true
        #expect(await flow.decide(running, .keepOpen) == false)
        #expect(told.times.count == 1)
    }

    /// What the flow told, and when: for 我 to count loop ① (`INV-2701`).
    private final class Told {
        var times: [Date] = []
    }

    @Test("Stopping what cannot be stopped from here: the server's sentence comes back, and nothing is dropped")
    func decisionRefused() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.work = [work("w-1", title: "Running", state: .doing)]
        let serverSays = "Something is running for it that cannot be stopped from here."
        world.server.decisionRefusals["w-1"] = (409, serverSays)
        let flow = makeFlow(world)

        #expect(await flow.decide(work("w-1", title: "Running", state: .doing), .stop) == false)
        #expect(flow.lastDecisionProblem == .refused(code: "decision-refused", message: serverSays, status: 409))
        #expect(flow.lastDecision == nil)
        // Read again either way: what was held says the state before.
        #expect(world.server.reads("/api/v1/work/w-1").count == 1)
    }

    @Test("A decision that could not be sent is said; the device losing access empties the board")
    func decisionNotSent() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.work = [work("w-1", title: "Release notes", state: .review)]
        let flow = makeFlow(world)
        let piece = work("w-1", title: "Release notes", state: .review)

        world.server.down = true
        #expect(await flow.decide(piece, .done) == false)
        #expect(flow.lastDecisionProblem == .offline)

        world.server.down = false
        world.server.status = 401
        world.server.refusal = "access-removed"
        #expect(await flow.decide(piece, .done) == false)
        #expect(flow.lastDecisionProblem == .accessRemoved)
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.work.isEmpty)
    }

    @Test("The board and the newest work are read and written down; the next page of work on demand")
    func reading() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let handover = DeliverableRef(id: "d-1", name: "notes.md", sizeBytes: 10, at: "2026-12-01T11:00:00Z")
        world.server.board = Board(columns: [
            BoardColumn(id: .known(.doing), title: "In progress", total: 2, cards: [work("w-1", title: "Release notes", deliverables: [handover])]),
            BoardColumn(id: .known(.open), title: "Ready", total: 1, cards: [work("w-2", title: "Write the post", state: .open)]),
        ])
        world.server.work = world.server.board?.columns.flatMap(\.cards) ?? []
        world.server.workCursor = "page-2"
        let flow = makeFlow(world)

        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.board?.columns.map(\.title) == ["In progress", "Ready"])
        #expect(flow.work.map(\.id) == ["w-1", "w-2"])
        #expect(flow.nextCursor == "page-2")
        #expect(flow.cachedBoard()?.columns.count == 2)
        #expect(flow.cachedWork().map(\.id) == ["w-1", "w-2"])
        #expect(world.server.reads("/api/v1/board").map(\.path) == ["/api/v1/board?limit=200"])
        #expect(world.server.reads("/api/v1/work").map(\.path) == ["/api/v1/work?limit=100"])

        world.server.work = [work("w-3", title: "Third", state: .review)]
        await flow.loadMore()
        #expect(flow.work.map(\.id) == ["w-1", "w-2", "w-3"])
        #expect(flow.nextCursor == nil)
        #expect(world.server.requests.last?.path == "/api/v1/work?limit=100&cursor=page-2")
    }

    @Test("With nothing to reach, what was last read shows; with nothing read, the reason; the device losing access empties it")
    func offlineAndRemoved() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.board = Board(columns: [])
        await makeFlow(world).load()

        world.server.down = true
        let away = makeFlow(world)
        await away.load()
        #expect(away.phase == .ready, "the board from the cache")
        #expect(away.lastProblem == .offline)

        let other = try makeWorld()
        defer { try? FileManager.default.removeItem(at: other.root) }
        other.server.down = true
        let fresh = makeFlow(other)
        await fresh.load()
        #expect(fresh.phase == .failed(.offline))

        world.server.down = false
        world.server.status = 401
        world.server.refusal = "access-removed"
        await away.load()
        #expect(away.phase == .failed(.accessRemoved))
        #expect(away.board == nil, "what was read is not the person's to see any more")

        // DeviceSessionError.accessRemoved also clears the visible board instead of falling back to .offline.
        world.server.status = 200
        world.server.board = Board(columns: [BoardColumn(id: .known(.doing), title: "In progress", total: 1, cards: [work("w-1", title: "Live")])])
        await away.load()
        #expect(away.board != nil)
        world.server.nextSendError = DeviceSessionError.accessRemoved
        await away.load()
        #expect(away.phase == .failed(.accessRemoved))
        #expect(away.board == nil)
    }

    @Test("A fresh board still shows when the work-list request fails transiently")
    func boardSurvivesWorkFailure() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.board = Board(columns: [
            BoardColumn(id: .known(.doing), title: "In progress", total: 1, cards: [work("w-1", title: "Release notes")]),
        ])
        world.server.workStatus = (503, "api-unavailable")
        let flow = makeFlow(world)

        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.board?.columns.count == 1)
        #expect(flow.lastProblem == .refused(code: "api-unavailable", message: "refused for the test", status: 503))
    }

    @Test("A card is had from the list, or read and cached; one that is gone is said so")
    func readingOne() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.work = [work("w-1", title: "Known")]
        let flow = makeFlow(world)
        await flow.load()

        let known = await flow.card("w-1")
        #expect(known?.title == "Known")
        #expect(world.server.reads("/api/v1/work/").isEmpty, "no need to ask")
        world.server.work.append(work("w-9", title: "Read on demand"))
        let read = await flow.card("w-9")
        #expect(read?.title == "Read on demand")
        #expect(world.server.requests.last?.path == "/api/v1/work/w-9")
        #expect(flow.work.map(\.id) == ["w-1", "w-9"], "kept with the rest")
        #expect(flow.cachedWork().map(\.id) == ["w-1", "w-9"], "persisted for offline relaunch")

        let missing = await flow.card("w-missing")
        #expect(missing == nil)
        #expect(flow.lastProblem == .refused(code: "api-not-found", message: "refused for the test", status: 404))
    }

    @Test func refreshingATaskOnColdLaunchPreservesOtherCachedTasks() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.work = [work("w-1", title: "Before completion"), work("w-2", title: "Other task")]
        await makeFlow(world).load()

        let handedOver = DeliverableRef(id: "file-1", name: "notes.txt", sizeBytes: 10, at: "2026-12-01T11:00:00Z")
        world.server.work = [
            work("w-1", title: "Completed"),
            work("w-2", title: "Other task", deliverables: [handedOver]),
        ]
        let cold = makeFlow(world)
        #expect(cold.work.isEmpty)
        #expect(await cold.refresh("w-1")?.title == "Completed")
        #expect(cold.cachedWork().map(\.title) == ["Completed", "Other task"])
        #expect(await cold.card("w-2")?.deliverables?.map(\.id) == ["file-1"])
        #expect(world.server.reads("/api/v1/work/w-2").count == 1)

        world.server.down = true
        let offline = makeFlow(world)
        await offline.load()
        #expect(offline.work.map(\.id) == ["w-1", "w-2"])
        #expect(await offline.card("w-2")?.deliverables?.map(\.id) == ["file-1"])
    }

    @Test("A deliverable's record is read, then its bytes through its link, checked against the digest")
    func deliverables() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let bytes = Data("# Notes\n\nWritten on the Mac.\n".utf8)
        let link = "/api/v1/deliverables/d-1/content?link=s3cret"
        let record = deliverable("d-1", bytes: bytes, link: link)
        world.server.deliverables["d-1"] = record
        world.server.content[link] = bytes
        let flow = makeFlow(world)

        #expect(try await flow.deliverable("d-1") == record)
        let file = try await flow.file(of: record)
        #expect(file.id == "d-1")
        #expect(file.name == "notes.md")
        #expect(file.mimeType == "text/markdown")
        #expect(file.data == bytes)
        #expect(world.server.requests.last?.path == link, "the link as the record gave it")
        #expect(world.server.requests.last?.method == "GET")

        // Read again — the same record, as a link read anew gives it — the bytes are not asked for
        // again (`INV-2698`: an image drawn inline comes round again as the stream scrolls).
        let again = deliverable("d-1", bytes: bytes, link: "/api/v1/deliverables/d-1/content?link=renewed")
        #expect(try await flow.file(of: again).data == bytes)
        #expect(world.server.reads("/api/v1/deliverables/d-1/content").count == 1)

        // Bytes that are not what the record says are not shown.
        let other = deliverable("d-2", name: "other.md", bytes: Data("something else".utf8), link: "/api/v1/deliverables/d-2/content?link=x")
        world.server.content["/api/v1/deliverables/d-2/content?link=x"] = bytes
        do {
            _ = try await flow.file(of: other)
            Issue.record("The digest was expected to be checked")
        } catch let problem as InstallationProblem {
            #expect(problem == .unexpected)
        }

        // A link that stopped working.
        let expired = deliverable("d-3", name: "gone.md", bytes: bytes, link: "/api/v1/deliverables/d-3/content?link=old")
        do {
            _ = try await flow.file(of: expired)
            Issue.record("The refusal was expected")
        } catch let problem as InstallationProblem {
            #expect(problem == .refused(code: "api-not-found", message: "refused for the test", status: 404))
        }
    }

    @Test("A card the agent drew (A2UI v0.9 updateComponents envelopes) is read as far as its text and its buttons; scalar context never crashes")
    func cardMessages() {
        let a2ui = """
        [
          {"createSurface": {"surfaceId": "s-1", "catalogId": "v0.9"}},
          {"updateComponents": {"surfaceId": "s-1", "components": [
            {"id": "root", "component": "Column", "children": ["title", "pick"]},
            {"id": "title", "component": "Text", "text": "Which cover?", "variant": "h3"},
            {"id": "body", "component": "Text", "text": "Pick one; the rest is set."},
            {"id": "pick", "component": "Button", "child": "pick-label", "action": {"event": {"name": "pick", "context": {"choice": "blue"}}}},
            {"id": "plain", "component": "Button", "text": "Skip", "action": {"event": {"name": "skip"}}},
            {"id": "pick-label", "component": "Text", "text": "Blue"},
            {"id": "later", "component": "Slider", "value": 3}
          ]}},
          {"updateDataModel": {"surfaceId": "s-1", "path": "/", "value": {}}}
        ]
        """
        let card = CardMessages(a2ui: a2ui)
        #expect(card.texts == [CardMessages.Text(text: "Which cover?", heading: true), CardMessages.Text(text: "Pick one; the rest is set.", heading: false)])
        #expect(card.buttons == [
            CardMessages.Button(label: "Blue", action: "pick", contextJson: "{\"choice\":\"blue\"}"),
            CardMessages.Button(label: "Skip", action: "skip", contextJson: nil),
        ])

        // A button whose label is missing says its action; a scalar event.context is ignored safely
        // instead of crashing JSONSerialization; a button with no event is no button.
        let odd = CardMessages(a2ui: #"[{"updateComponents":{"surfaceId":"s-2","components":[{"id":"b","component":"Button","child":"gone","action":{"event":{"name":"go","context":"scalar"}}},{"id":"c","component":"Button","text":"Nothing"}]}}]"#)
        #expect(odd.buttons == [CardMessages.Button(label: "go", action: "go", contextJson: nil)])

        // deleteSurface clears earlier components before a replacement updateComponents.
        let replaced = CardMessages(a2ui: #"[{"updateComponents":{"surfaceId":"s-3","components":[{"id":"old","component":"Text","text":"Old"}]}},{"deleteSurface":{"surfaceId":"s-3"}},{"updateComponents":{"surfaceId":"s-3","components":[{"id":"new","component":"Text","text":"Fresh"}]}}]"#)
        #expect(replaced.texts == [CardMessages.Text(text: "Fresh", heading: false)])

        // Not a card this app can read: nothing in it, and nothing thrown.
        #expect(CardMessages(a2ui: "{not json").texts.isEmpty)
        #expect(CardMessages(a2ui: "{not json").buttons.isEmpty)
        #expect(CardMessages(a2ui: "").texts.isEmpty)
    }

    @Test("Access removal during card() invalidates an in-flight /work load so cleared work cannot be restored")
    func cardAccessRemovedDiscardsInFlightWorkLoad() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let w = work("w-1", title: "Ship it")
        world.server.board = Board(columns: [BoardColumn(id: .known(.open), title: "Open", total: 1, cards: [w])])
        world.server.work = [w]
        let gate = ChatGate()
        world.server.holdNextWorkRead = gate

        let flow = makeFlow(world)
        let loading = Task { await flow.load() }
        await gate.waitUntilArrived()
        #expect(flow.board != nil)

        world.server.nextSendError = DeviceSessionError.accessRemoved
        let card = await flow.card("w-missing")
        #expect(card == nil)
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.board == nil)
        #expect(flow.work.isEmpty)

        await gate.release()
        await loading.value
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.board == nil)
        #expect(flow.work.isEmpty, "the stale /work response must not restore cleared work")
    }

    @Test("Transient 5xx/429 DeviceSessionError remains retryable (not final 403)")
    func transientDeviceSessionRefreshFailureIsNonFinal() {
        let unavailable = InstallationProblem.of(DeviceSessionError.temporarilyUnavailable(status: 503, code: "api-internal", message: "try later"))
        #expect(unavailable == .refused(code: "api-internal", message: "try later", status: 503))
        #expect(!InstallationProblem.isFinal(unavailable))

        let rateLimited = InstallationProblem.of(DeviceSessionError.temporarilyUnavailable(status: 429, code: "api-rate-limited", message: ""))
        #expect(rateLimited == .refused(code: "api-rate-limited", message: "", status: 429))
        #expect(!InstallationProblem.isFinal(rateLimited))
    }
}
