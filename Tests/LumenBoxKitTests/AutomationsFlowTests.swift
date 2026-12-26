import Foundation
import LumenBoxAuth
import LumenBoxContract
import LumenBoxTransport
import Testing

private typealias Refusal = (status: Int, code: String, message: String)

/// The `/api/v1` of a server with automations, scripted by the test: each GET is answered by its
/// path. Everything is read and written under the lock: the flow asks on the main actor while a
/// held request answers on its own.
private final class AutomationServer: APITransport, @unchecked Sendable {
    private let lock = NSLock()
    private var keptRequests: [TransportRequest] = []
    private var keptAnswers: [String: Data] = [:]
    private var keptRefusals: [String: Refusal] = [:]
    private var keptBareStatus: Int?
    private var keptDown = false
    private var keptHolds: [String: ChatGate] = [:]

    var requests: [TransportRequest] { lock.withLock { keptRequests } }
    var answers: [String: Data] {
        get { lock.withLock { keptAnswers } }
        set { lock.withLock { keptAnswers = newValue } }
    }
    var refusals: [String: Refusal] {
        get { lock.withLock { keptRefusals } }
        set { lock.withLock { keptRefusals = newValue } }
    }
    /// A read answered with this status and no body at all — a server from before the envelope.
    var bareStatus: Int? {
        get { lock.withLock { keptBareStatus } }
        set { lock.withLock { keptBareStatus = newValue } }
    }
    var down: Bool {
        get { lock.withLock { keptDown } }
        set { lock.withLock { keptDown = newValue } }
    }
    /// The next GET whose path begins with a key is held, on its way back, until the gate lets go.
    var holds: [String: ChatGate] {
        get { lock.withLock { keptHolds } }
        set { lock.withLock { keptHolds = newValue } }
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        lock.withLock { keptRequests.append(request) }
        if down { throw URLError(.notConnectedToInternet) }
        // The answer is made as the request arrives; a gate holds it on the way back, so that what
        // the server says since does not reach the request held.
        let answer = respond(request)
        if let gate = takeHold(for: request.path) { await gate.wait() }
        return answer
    }

    private func respond(_ request: TransportRequest) -> TransportResponse {
        if let status = bareStatus { return TransportResponse(statusCode: status) }
        if let refusal = refusals[request.path] { return Self.refused(refusal) }
        if let body = answers[request.path] { return TransportResponse(statusCode: 200, body: body) }
        return Self.refused((404, "api-not-found", "No such resource, or none the credential may read"))
    }

    private func takeHold(for path: String) -> ChatGate? {
        lock.withLock {
            guard let prefix = keptHolds.keys.first(where: { path.hasPrefix($0) }) else { return nil }
            return keptHolds.removeValue(forKey: prefix)
        }
    }

    private static func refused(_ refusal: Refusal) -> TransportResponse {
        let body = (try? JSONSerialization.data(withJSONObject: ["code": refusal.code, "error": refusal.message, "requestId": "r-1"])) ?? Data()
        return TransportResponse(statusCode: refusal.status, body: body)
    }
}

/// The automations the person may see (`AutomationsFlow`, `INV-2996`): listed, and each one's
/// history — its latest windows, and what stops it now.
@MainActor
struct AutomationsFlowTests {
    private struct World {
        let server: AutomationServer
    }

    private func member(_ role: PersonRole = .driver, scopes: [String] = ["work:decide"]) -> Me {
        Me(id: "member", name: "Member", role: .known(role), homeAgentId: "writer",
           credential: Credential(id: "device", kind: .known(.device), label: "Phone",
                                  scopes: scopes, createdAt: "2026-01-01", expiresAt: "2027-01-01"))
    }

    @Test func onlyDriversAndAdminsWithDecisionScopeCanSwitch() {
        #expect(!AutomationsFlow.mayChange(nil))
        #expect(!AutomationsFlow.mayChange(member(.viewer)))
        #expect(!AutomationsFlow.mayChange(member(.admin, scopes: ["work:read"])))
        #expect(AutomationsFlow.mayChange(member(.admin)))
        #expect(AutomationsFlow.mayChange(member()))
    }

    @Test func pauseUsesOnlyEnabledAndRefreshesHistory() async throws {
        let world = makeWorld()
        let path = "/api/v1/routines/digest"
        world.server.answers["/api/v1/routines"] = try ContractPackageFiles.data("examples/responses/listRoutines.json")
        world.server.answers[path] = try ContractPackageFiles.data("examples/responses/updateRoutine.json")
        world.server.answers[path + "/runs?limit=50"] = try history()
        let flow = makeFlow(world)
        await flow.load()
        await flow.setEnabled(false, for: "digest", as: member(.viewer))
        #expect(world.server.requests.count == 1)
        await flow.setEnabled(false, for: "digest", as: member())
        let patch = try #require(world.server.requests.first { $0.method == "PATCH" })
        #expect(patch.path == path)
        #expect(patch.body == Data(#"{"enabled":false}"#.utf8))
        #expect(flow.routines.first?.enabled == false)
        #expect(flow.readings["digest"] == .ready)
        world.server.refusals[path] = (409, "skill-placeholders", "Fill in the placeholders.")
        await flow.setEnabled(true, for: "digest", as: member())
        #expect(flow.routines.first?.enabled == false)
        #expect(flow.changeProblems["digest"] != nil)
        #expect(flow.changing == nil)
    }

    @Test func duplicateAndLateWritesDoNotSurviveRevocation() async throws {
        let world = makeWorld()
        let gate = ChatGate()
        let path = "/api/v1/routines/digest"
        world.server.holds[path] = gate
        world.server.answers["/api/v1/routines"] = try ContractPackageFiles.data("examples/responses/listRoutines.json")
        world.server.answers[path] = try ContractPackageFiles.data("examples/responses/updateRoutine.json")
        let flow = makeFlow(world)
        await flow.load()
        let pending = Task { await flow.setEnabled(false, for: "digest", as: member()) }
        try await gate.waitUntilArrived(within: .seconds(5))
        await flow.setEnabled(false, for: "digest", as: member())
        flow.invalidate()
        await gate.release()
        await pending.value
        #expect(world.server.requests.count == 2)
        #expect(flow.routines.isEmpty)
        #expect(flow.changing == nil)
        #expect(flow.phase == .failed(.accessRemoved))
    }

    @Test("The automations are listed as the Automations page lists them")
    func automationsAreListed() async throws {
        let world = makeWorld()
        world.server.answers["/api/v1/routines"] = try ContractPackageFiles.data("examples/responses/listRoutines.json")
        let flow = makeFlow(world)

        await flow.load()

        #expect(flow.phase == .ready)
        #expect(flow.routines.map(\.id) == ["digest", "unfilled"])
        #expect(flow.lastProblem == nil)
        #expect(world.server.requests.map(\.path) == ["/api/v1/routines"])
    }

    @Test("An automation's history is read from it: its latest windows, newest first, with what stops it now")
    func historyIsReadFromTheAutomation() async throws {
        let world = makeWorld()
        world.server.answers["/api/v1/routines/digest/runs?limit=50"] = try history(
            stall: ["count": 4, "since": "2026-11-28T05:00:00Z", "latestAt": "2026-11-28T08:00:00Z", "code": "member_paused",
                    "reason": "Writer is paused", "by": "Ann", "wayOut": "Turn Writer on, and the routine runs at its next window.", "held": false],
            hold: ["at": "2026-12-01T09:00:00Z", "by": "host", "code": "failures", "reason": "Too many failed runs in a row."]
        )
        let flow = makeFlow(world)

        await flow.loadHistory(of: "digest")

        #expect(world.server.requests.map(\.path) == ["/api/v1/routines/digest/runs?limit=50"])
        let history = try #require(flow.histories["digest"])
        #expect(history.runs.map(\.outcome) == ["failed", "unchanged", "done"], "newest first, as the server lists them")
        #expect(history.runs.first?.reason == "the mailing list API answered 500")
        #expect(history.stall?.code == "member_paused")
        #expect(history.stall?.count == 4)
        #expect(history.stall?.by == "Ann")
        #expect(history.stall?.wayOut == "Turn Writer on, and the routine runs at its next window.")
        #expect(history.hold?.reason == "Too many failed runs in a row.")
        world.server.answers["/api/v1/routines"] = try ContractPackageFiles.data("examples/responses/listRoutines.json")
        await flow.load()
        let routine = try #require(flow.routines.first)
        #expect(flow.currentHold(for: routine) == nil)
        await flow.loadHistory(of: routine.id)
        #expect(flow.currentHold(for: routine)?.reason == history.hold?.reason)
        #expect(history.failures == 1)
        #expect(history.doneMeans == "Done means the run ended, not that its work was accepted.")
        #expect(flow.readings["digest"] == .ready)
    }

    @Test("An id is one path piece whatever it holds, and a history is kept by the automation it is of")
    func idsAreOnePathPiece() async throws {
        let world = makeWorld()
        world.server.answers["/api/v1/routines/a%2Fb/runs?limit=50"] = try history()
        world.server.answers["/api/v1/routines/digest/runs?limit=50"] = try history()
        let flow = makeFlow(world)

        await flow.loadHistory(of: "a/b")
        await flow.loadHistory(of: "digest")

        #expect(world.server.requests.map(\.path) == ["/api/v1/routines/a%2Fb/runs?limit=50", "/api/v1/routines/digest/runs?limit=50"])
        #expect(flow.histories.keys.sorted() == ["a/b", "digest"])
        #expect(flow.readings["a/b"] == .ready)
        #expect(flow.readings["digest"] == .ready)
    }

    @Test("A server without automations has none to show, and nothing the matter; so has one without a history to read")
    func aServerWithoutAutomationsHasNoneToShow() async throws {
        let world = makeWorld()
        let flow = makeFlow(world)

        // The server's own 404, then a bare one from a server from before the envelope.
        await flow.load()
        #expect(flow.phase == .none)
        #expect(flow.routines.isEmpty)
        #expect(flow.lastProblem == nil)
        world.server.bareStatus = 404
        await flow.load()
        #expect(flow.phase == .none)
        #expect(flow.lastProblem == nil)

        world.server.bareStatus = nil
        await flow.loadHistory(of: "gone")
        #expect(flow.readings["gone"] == AutomationsFlow.Reading.none)
        #expect(flow.histories["gone"] == nil)

        // What was read before is not kept standing over a 404 read again.
        world.server.answers["/api/v1/routines"] = try ContractPackageFiles.data("examples/responses/listRoutines.json")
        world.server.bareStatus = nil
        await flow.load()
        #expect(flow.phase == .ready)
        world.server.bareStatus = 404
        await flow.load()
        #expect(flow.phase == .none)
        #expect(flow.routines.isEmpty)
    }

    @Test("Another refusal is said with why, and it can be read again; what was read stays while it is")
    func anotherRefusalIsSaidAndCanBeReadAgain() async throws {
        let world = makeWorld()
        world.server.answers["/api/v1/routines"] = try ContractPackageFiles.data("examples/responses/listRoutines.json")
        world.server.answers["/api/v1/routines/digest/runs?limit=50"] = try history()
        let flow = makeFlow(world)
        await flow.load()
        await flow.loadHistory(of: "digest")

        world.server.refusals["/api/v1/routines"] = (500, "api-internal", "not just now")
        world.server.refusals["/api/v1/routines/digest/runs?limit=50"] = (500, "api-internal", "not just now")
        await flow.load()
        await flow.loadHistory(of: "digest")
        #expect(flow.phase == .failed(.refused(code: "api-internal", message: "not just now", status: 500)))
        #expect(flow.lastProblem == .refused(code: "api-internal", message: "not just now", status: 500))
        #expect(flow.routines.map(\.id) == ["digest", "unfilled"], "what was listed is still what was")
        #expect(flow.readings["digest"] == .failed(.refused(code: "api-internal", message: "not just now", status: 500)))
        #expect(flow.histories["digest"] != nil, "and so is what was read of its history")

        world.server.refusals = [:]
        world.server.down = true
        await flow.load()
        await flow.loadHistory(of: "digest")
        #expect(flow.phase == .failed(.offline))
        #expect(flow.readings["digest"] == .failed(.offline))

        world.server.down = false
        await flow.load()
        await flow.loadHistory(of: "digest")
        #expect(flow.phase == .ready)
        #expect(flow.lastProblem == nil)
        #expect(flow.readings["digest"] == .ready)
    }

    @Test("A 404 read again after a refusal leaves nothing the matter")
    func aNotFoundAfterARefusalLeavesNothingTheMatter() async throws {
        let world = makeWorld()
        world.server.refusals["/api/v1/routines"] = (500, "api-internal", "not just now")
        let flow = makeFlow(world)
        await flow.load()
        #expect(flow.phase == .failed(.refused(code: "api-internal", message: "not just now", status: 500)))

        world.server.refusals = [:]
        await flow.load()

        #expect(flow.phase == .none)
        #expect(flow.lastProblem == nil)
    }

    @Test("A history read again says what the server says now")
    func aHistoryReadAgainSaysWhatTheServerSaysNow() async throws {
        let world = makeWorld()
        world.server.answers["/api/v1/routines/digest/runs?limit=50"] = try history(outcomes: ["done"])
        let flow = makeFlow(world)
        await flow.loadHistory(of: "digest")
        #expect(flow.histories["digest"]?.runs.map(\.outcome) == ["done"])

        world.server.answers["/api/v1/routines/digest/runs?limit=50"] = try history(outcomes: ["failed", "done"])
        await flow.loadHistory(of: "digest")
        #expect(flow.histories["digest"]?.runs.map(\.outcome) == ["failed", "done"])
    }

    @Test("The device's access removed takes the automations and their histories along")
    func theAccessRemovedTakesThemAlong() async throws {
        let world = makeWorld()
        world.server.answers["/api/v1/routines"] = try ContractPackageFiles.data("examples/responses/listRoutines.json")
        world.server.answers["/api/v1/routines/digest/runs?limit=50"] = try history()
        let flow = makeFlow(world)
        await flow.load()
        await flow.loadHistory(of: "digest")

        world.server.refusals["/api/v1/routines"] = (401, "access-removed", "")
        await flow.load()

        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.routines.isEmpty)
        #expect(flow.histories.isEmpty)
        #expect(flow.readings.isEmpty)
    }

    @Test("A reading answered after one asked for later does not stand over it")
    func aReadingSupersededIsDropped() async throws {
        let world = makeWorld()
        let held = ChatGate()
        world.server.holds = ["/api/v1/routines/": held]
        world.server.answers["/api/v1/routines/digest/runs?limit=50"] = try history(outcomes: ["done"])
        let flow = makeFlow(world)

        let older = Task { await flow.loadHistory(of: "digest") }
        try await held.waitUntilArrived(within: .seconds(5))
        #expect(flow.readings["digest"] == .loading)
        world.server.answers["/api/v1/routines/digest/runs?limit=50"] = try history(outcomes: ["failed", "done"])
        await flow.loadHistory(of: "digest")
        #expect(flow.histories["digest"]?.runs.map(\.outcome) == ["failed", "done"])

        await held.release()
        await older.value
        #expect(flow.histories["digest"]?.runs.map(\.outcome) == ["failed", "done"])
        #expect(flow.readings["digest"] == .ready)
    }

    @Test("A list read again while one is on its way stands over it")
    func aListReadAgainWhileOneIsOnItsWay() async throws {
        let world = makeWorld()
        let held = ChatGate()
        world.server.holds = ["/api/v1/routines": held]
        world.server.answers["/api/v1/routines"] = try ContractPackageFiles.data("examples/responses/listRoutines.json")
        let flow = makeFlow(world)

        let older = Task { await flow.load() }
        try await held.waitUntilArrived(within: .seconds(5))
        #expect(flow.phase == .loading)
        world.server.answers["/api/v1/routines"] = try JSONSerialization.data(withJSONObject: ["items": []])
        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.routines.isEmpty)

        await held.release()
        await older.value
        #expect(flow.phase == .ready)
        #expect(flow.routines.isEmpty)
    }

    @Test("A history that is not there any more is not kept standing: nothing to show, and nothing the matter")
    func aHistoryThatIsNotThereAnyMoreIsNotKept() async throws {
        let world = makeWorld()
        world.server.answers["/api/v1/routines/digest/runs?limit=50"] = try history()
        let flow = makeFlow(world)
        await flow.loadHistory(of: "digest")
        #expect(flow.histories["digest"] != nil)

        world.server.answers = [:]
        await flow.loadHistory(of: "digest")
        #expect(flow.readings["digest"] == AutomationsFlow.Reading.none)
        #expect(flow.histories["digest"] == nil)
    }

    @Test("A reading answered after the device's access was removed is not the person's to see")
    func aReadingAnsweredAfterTheAccessWasRemovedIsDropped() async throws {
        let world = makeWorld()
        let held = ChatGate()
        world.server.holds = ["/api/v1/routines/": held]
        world.server.answers["/api/v1/routines/digest/runs?limit=50"] = try history()
        world.server.refusals["/api/v1/routines"] = (401, "access-removed", "")
        let flow = makeFlow(world)

        let older = Task { await flow.loadHistory(of: "digest") }
        try await held.waitUntilArrived(within: .seconds(5))
        await flow.load()
        #expect(flow.phase == .failed(.accessRemoved))

        await held.release()
        await older.value
        #expect(flow.histories.isEmpty)
        #expect(flow.readings.isEmpty)
    }

    @Test("An automation named 'list' has its own history and failures apart from the list")
    func anAutomationNamedListIsKeptApartFromTheList() async throws {
        let world = makeWorld()
        let held = ChatGate()
        world.server.answers["/api/v1/routines"] = try ContractPackageFiles.data("examples/responses/listRoutines.json")
        world.server.answers["/api/v1/routines/list/runs?limit=50"] = try history(outcomes: ["done"])
        let flow = makeFlow(world)
        await flow.load()

        // Reloading the list while "list"'s history is on its way does not supersede it.
        world.server.holds = ["/api/v1/routines/list/": held]
        let reading = Task { await flow.loadHistory(of: "list") }
        try await held.waitUntilArrived(within: .seconds(5))
        await flow.load()
        await held.release()
        await reading.value
        #expect(flow.histories["list"]?.runs.map(\.outcome) == ["done"])
        #expect(flow.readings["list"] == .ready)

        // A 404 or 500 on "list"'s history does not touch the list itself.
        world.server.answers["/api/v1/routines/list/runs?limit=50"] = nil
        await flow.loadHistory(of: "list")
        #expect(flow.readings["list"] == AutomationsFlow.Reading.none)
        #expect(flow.histories["list"] == nil)
        #expect(flow.phase == .ready)
        #expect(flow.routines.map(\.id) == ["digest", "unfilled"])

        world.server.refusals["/api/v1/routines/list/runs?limit=50"] = (500, "api-internal", "not just now")
        await flow.loadHistory(of: "list")
        #expect(flow.readings["list"] == .failed(.refused(code: "api-internal", message: "not just now", status: 500)))
        #expect(flow.phase == .ready)
        #expect(flow.lastProblem == nil)
    }

    @Test("Ending the session clears everything read and drops readings still on their way")
    func endingTheSessionClearsEverythingRead() async throws {
        let world = makeWorld()
        let held = ChatGate()
        world.server.answers["/api/v1/routines"] = try ContractPackageFiles.data("examples/responses/listRoutines.json")
        world.server.answers["/api/v1/routines/digest/runs?limit=50"] = try history(outcomes: ["done"])
        let flow = makeFlow(world)
        await flow.load()
        await flow.loadHistory(of: "digest")

        world.server.holds = ["/api/v1/routines/": held]
        let pending = Task { await flow.loadHistory(of: "digest") }
        try await held.waitUntilArrived(within: .seconds(5))
        flow.invalidate()

        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.routines.isEmpty)
        #expect(flow.histories.isEmpty)
        #expect(flow.readings.isEmpty)

        await held.release()
        await pending.value
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.histories.isEmpty)
        #expect(flow.readings.isEmpty)
    }

    // MARK: - The world

    private func makeWorld() -> World {
        World(server: AutomationServer())
    }

    private func makeFlow(_ world: World) -> AutomationsFlow {
        let server = world.server
        return AutomationsFlow(transportProvider: { server as any APITransport })
    }

    /// A routine's windows as the contract's example lists them, with what stops it now, if anything.
    private func history(
        outcomes: [String]? = nil,
        stall: [String: Any]? = nil,
        hold: [String: Any]? = nil
    ) throws -> Data {
        var page = try #require(JSONSerialization.jsonObject(with: ContractPackageFiles.data("examples/responses/listRoutineRuns.json")) as? [String: Any])
        if let outcomes {
            page["items"] = outcomes.map { ["startedAt": "2026-12-14T01:00:00Z", "outcome": $0, "agentId": "a-1"] }
        }
        if let stall { page["stall"] = stall }
        if let hold { page["hold"] = hold }
        return try JSONSerialization.data(withJSONObject: page)
    }
}

/// What came for one automation, as the event ledger keeps it (`AutomationEventsFlow`,
/// `INV-2996`): its own events out of its agent's ledger, newest first, a page at a time.
@MainActor
struct AutomationEventsFlowTests {
    private static let first = "/api/v1/event-ledger?agentId=a-1&limit=50"
    private static let second = first + "&cursor=c-2"

    private struct World {
        let server: AutomationServer
    }

    @Test("The automation's events are read from the first page, newest first")
    func theFirstPageIsRead() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try page(["ev-1", "ev-2", "ev-3"])
        let flow = makeFlow(world)

        await flow.load()

        #expect(flow.phase == .ready)
        #expect(flow.events.map(\.id) == ["ev-1", "ev-2", "ev-3"])
        #expect(flow.nextCursor == nil)
        #expect(flow.lastProblem == nil)
        #expect(world.server.requests.map(\.path) == [Self.first])
    }

    @Test("Only what came for this automation is kept, whatever kind of source it came through")
    func onlyItsOwnAreKept() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try events([
            ("ev-chat", nil, "channel"),
            ("ev-hook", "digest", "webhook"),
            ("ev-found", "digest", "routine"),
            ("ev-heard", "digest", "listener"),
            ("ev-other", "weekly", "routine"),
        ])
        let flow = makeFlow(world)

        await flow.load()

        #expect(flow.events.map(\.id) == ["ev-hook", "ev-found", "ev-heard"])
    }

    @Test("An id is one query piece whatever it holds")
    func anIdIsOneQueryPiece() async throws {
        let world = makeWorld()
        world.server.answers["/api/v1/event-ledger?agentId=a%2F1&limit=50"] = try page([])
        let server = world.server
        let flow = AutomationEventsFlow(agentId: "a/1", routineId: "digest", transportProvider: { server as any APITransport })

        await flow.load()

        #expect(world.server.requests.map(\.path) == ["/api/v1/event-ledger?agentId=a%2F1&limit=50"])
        #expect(flow.phase == .ready)
    }

    @Test("The automation is named as the list names it — by its slug in its own box, `slug@boxId` in any other — and nothing else is")
    func theAutomationIsNamedAsTheListNamesIt() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try events([
            ("ev-own", "digest", "routine"),
            ("ev-elsewhere", "digest@box-9", "routine"),
            ("ev-another", "digestion", "routine"),
        ])
        let server = world.server
        let flow = AutomationEventsFlow(agentId: "a-1", routineId: "digest@box-1", transportProvider: { server as any APITransport })

        await flow.load()

        #expect(flow.events.map(\.id) == ["ev-own"], "not one of another box, nor of a routine whose name begins the same")

        // And the other way round: a routine whose name begins like the event's is not the one.
        world.server.answers[Self.first] = try events([("ev-begins", "digest", "routine")])
        let flow2 = AutomationEventsFlow(agentId: "a-1", routineId: "digestion@box-1", transportProvider: { server as any APITransport })
        await flow2.load()
        #expect(flow2.events.isEmpty)
    }

    @Test("A cursor is one query piece whatever it holds")
    func aCursorIsOneQueryPiece() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try page(["ev-1"], next: "c/2")
        world.server.answers[Self.first + "&cursor=c%2F2"] = try page(["ev-2"])
        let flow = makeFlow(world)
        await flow.load()

        await flow.loadMore()

        #expect(world.server.requests.map(\.path) == [Self.first, Self.first + "&cursor=c%2F2"])
        #expect(flow.events.map(\.id) == ["ev-1", "ev-2"])
    }

    @Test("An empty cursor names no page")
    func anEmptyCursorNamesNoPage() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try page(["ev-1"], next: "")
        let flow = makeFlow(world)
        await flow.load()

        #expect(flow.nextCursor == nil)
        await flow.loadMore()
        #expect(world.server.requests.count == 1)
    }

    @Test("The events behind the cursor are appended, once each; the last page asks for nothing more")
    func theNextPageIsAppended() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try page(["ev-1", "ev-2", "ev-3"], next: "c-2")
        // An event on both pages — the newest of the older page is the oldest of the newer.
        world.server.answers[Self.second] = try page(["ev-3", "ev-4"], next: nil)
        let flow = makeFlow(world)
        await flow.load()
        #expect(flow.nextCursor == "c-2")

        await flow.loadMore()
        #expect(flow.events.map(\.id) == ["ev-1", "ev-2", "ev-3", "ev-4"])
        #expect(flow.nextCursor == nil)
        #expect(flow.loadingMore == false)
        #expect(world.server.requests.map(\.path) == [Self.first, Self.second])

        await flow.loadMore()
        #expect(world.server.requests.count == 2, "nothing behind the last page")
    }

    @Test("The automation's events may be far apart in its agent's ledger: one ask reads on until some are found")
    func itsEventsMayBeFarApart() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try events([("chat-1", nil, "channel")], next: "c-2")
        world.server.answers[Self.second] = try events([("chat-2", nil, "channel")], next: "c-3")
        world.server.answers[Self.first + "&cursor=c-3"] = try events([("ev-9", "digest", "routine")], next: nil)
        let flow = makeFlow(world)

        await flow.load()

        #expect(flow.events.map(\.id) == ["ev-9"])
        #expect(flow.nextCursor == nil)
        #expect(flow.phase == .ready)
        #expect(world.server.requests.map(\.path) == [Self.first, Self.second, Self.first + "&cursor=c-3"])
    }

    @Test("One ask reads so many pages and no further; the rest is asked for when the person is")
    func oneAskReadsSoFarAndNoFurther() async throws {
        let world = makeWorld()
        for number in 1...5 {
            let path = number == 1 ? Self.first : Self.first + "&cursor=c-\(number)"
            world.server.answers[path] = try events([("other-\(number)", "weekly", "routine")], next: "c-\(number + 1)")
        }
        world.server.answers[Self.first + "&cursor=c-6"] = try events([("ev-9", "digest", "routine")], next: nil)
        let flow = makeFlow(world)

        await flow.load()
        #expect(world.server.requests.count == 5)
        #expect(flow.events.isEmpty)
        #expect(flow.nextCursor == "c-6")
        #expect(flow.phase == .ready)

        await flow.loadMore()
        #expect(world.server.requests.count == 6)
        #expect(flow.events.map(\.id) == ["ev-9"])
        #expect(flow.nextCursor == nil)
    }

    @Test("A cursor named before is not read again: the list stops there, said not to be whole")
    func aCursorNamedTwiceIsNotFollowed() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try page(["ev-1"], next: "c-2")
        world.server.answers[Self.second] = try page(["ev-2"], next: "c-2")
        let flow = makeFlow(world)
        await flow.load()

        await flow.loadMore()

        #expect(flow.events.map(\.id) == ["ev-1", "ev-2"])
        #expect(flow.nextCursor == nil)
        #expect(flow.lastProblem == .unexpected)
        await flow.loadMore()
        #expect(world.server.requests.count == 2, "the same cursor is not asked for again")
    }

    @Test("A cursor read behind in an ask before is not read again either")
    func aCursorReadBeforeAnAskIsNotReadAgain() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try page(["ev-1"], next: "c-2")
        world.server.answers[Self.second] = try page(["ev-2"], next: "c-3")
        world.server.answers[Self.first + "&cursor=c-3"] = try page(["ev-3"], next: "c-2")
        let flow = makeFlow(world)
        await flow.load()
        await flow.loadMore()
        #expect(flow.events.map(\.id) == ["ev-1", "ev-2"])
        #expect(flow.nextCursor == "c-3")

        await flow.loadMore()

        #expect(flow.events.map(\.id) == ["ev-1", "ev-2", "ev-3"])
        #expect(flow.nextCursor == nil)
        #expect(flow.lastProblem == .unexpected)
        await flow.loadMore()
        #expect(world.server.requests.count == 3)
    }

    @Test("One page at a time: a second ask while one is on its way is not made")
    func onePageAtATime() async throws {
        let world = makeWorld()
        let held = ChatGate()
        world.server.answers[Self.first] = try page(["ev-1"], next: "c-2")
        world.server.answers[Self.second] = try page(["ev-2"])
        let flow = makeFlow(world)
        await flow.load()
        world.server.holds = [Self.second: held]

        let older = Task { await flow.loadMore() }
        try await held.waitUntilArrived(within: .seconds(5))
        #expect(flow.loadingMore == true)
        await flow.loadMore()
        #expect(world.server.requests.map(\.path) == [Self.first, Self.second])

        await held.release()
        await older.value
        #expect(flow.events.map(\.id) == ["ev-1", "ev-2"])
        #expect(flow.loadingMore == false)
    }

    @Test("A server without the ledger has none to show, and nothing the matter")
    func aServerWithoutTheLedgerHasNoneToShow() async throws {
        let world = makeWorld()
        let flow = makeFlow(world)

        await flow.load()
        #expect(flow.phase == .none)
        #expect(flow.events.isEmpty)
        #expect(flow.lastProblem == nil)

        world.server.bareStatus = 404
        await flow.load()
        #expect(flow.phase == .none)
        #expect(flow.lastProblem == nil)
    }

    @Test("A 404 behind a cursor leaves nothing to show, and nothing the matter")
    func aNotFoundBehindACursorLeavesNothingToShow() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try page(["ev-1"], next: "c-2")
        let flow = makeFlow(world)
        await flow.load()

        // The server's own 404 on the next page.
        await flow.loadMore()
        #expect(flow.phase == .none)
        #expect(flow.events.isEmpty)
        #expect(flow.nextCursor == nil)
        #expect(flow.lastProblem == nil)
        #expect(flow.loadingMore == false)

        // And a bare 404 from a server from before the envelope.
        await flow.load()
        #expect(flow.phase == .ready)
        world.server.bareStatus = 404
        await flow.loadMore()
        #expect(flow.phase == .none)
        #expect(flow.events.isEmpty)
        #expect(flow.nextCursor == nil)
        #expect(flow.lastProblem == nil)
    }

    @Test("A page that could not be read is said, what was read stays, and it can be asked for again")
    func aPageThatCouldNotBeReadIsSaid() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try page(["ev-1"], next: "c-2")
        world.server.answers[Self.second] = try page(["ev-2"], next: "c-3")
        let flow = makeFlow(world)
        await flow.load()

        world.server.refusals[Self.second] = (500, "api-internal", "not just now")
        await flow.loadMore()
        #expect(flow.events.map(\.id) == ["ev-1"], "the page that did not come is not half-added")
        #expect(flow.nextCursor == "c-2", "and is still behind the cursor")
        #expect(flow.lastProblem == .refused(code: "api-internal", message: "not just now", status: 500))
        #expect(flow.loadingMore == false)

        world.server.refusals = [:]
        world.server.down = true
        await flow.loadMore()
        #expect(flow.lastProblem == .offline)
        #expect(flow.nextCursor == "c-2")

        world.server.down = false
        await flow.loadMore()
        #expect(flow.events.map(\.id) == ["ev-1", "ev-2"])
        #expect(flow.nextCursor == "c-3", "and the ledger goes on")
        #expect(flow.lastProblem == nil)
    }

    @Test("A cursor the ledger no longer keeps is not asked for again: what was read stays, and reading from the start is the way on")
    func aCursorTheLedgerNoLongerKeepsIsNotAskedForAgain() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try page(["ev-1"], next: "c-2")
        world.server.refusals[Self.second] = (400, "api-cursor-invalid", "The event the cursor stopped at is gone")
        let flow = makeFlow(world)
        await flow.load()

        await flow.loadMore()
        #expect(flow.events.map(\.id) == ["ev-1"])
        #expect(flow.nextCursor == nil)
        #expect(flow.lastProblem == .refused(code: "api-cursor-invalid", message: "The event the cursor stopped at is gone", status: 400))
        #expect(flow.loadingMore == false)
        await flow.loadMore()
        #expect(world.server.requests.count == 2, "nothing is asked for behind a cursor that names nothing")

        world.server.refusals = [:]
        world.server.answers[Self.first] = try page(["ev-9", "ev-1"])
        await flow.load()
        #expect(flow.events.map(\.id) == ["ev-9", "ev-1"])
        #expect(flow.lastProblem == nil)
    }

    @Test("A first page that could not be read is said with why, and it can be read again")
    func aFirstPageThatCouldNotBeReadIsSaid() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try page(["ev-1"])
        let flow = makeFlow(world)
        await flow.load()

        world.server.refusals[Self.first] = (500, "api-internal", "not just now")
        await flow.load()
        #expect(flow.phase == .failed(.refused(code: "api-internal", message: "not just now", status: 500)))
        #expect(flow.lastProblem == .refused(code: "api-internal", message: "not just now", status: 500))
        #expect(flow.events.map(\.id) == ["ev-1"], "what was read is still what was")

        world.server.refusals = [:]
        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.lastProblem == nil)
    }

    @Test("The device's access removed takes the events along")
    func theAccessRemovedTakesTheEventsAlong() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try page(["ev-1"])
        let flow = makeFlow(world)
        await flow.load()

        world.server.refusals[Self.first] = (401, "access-removed", "")
        await flow.load()

        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.events.isEmpty)
        #expect(flow.nextCursor == nil)
    }

    @Test("The device's access removed behind the cursor takes the events along")
    func theAccessRemovedBehindTheCursorTakesTheEventsAlong() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try page(["ev-1"], next: "c-2")
        world.server.refusals[Self.second] = (401, "access-removed", "")
        let flow = makeFlow(world)
        await flow.load()

        await flow.loadMore()

        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.events.isEmpty)
        #expect(flow.nextCursor == nil)
        #expect(flow.loadingMore == false)
    }

    @Test("Reading from the start again replaces what was read, and the cursors followed before are followed again")
    func readingAgainStartsOver() async throws {
        let world = makeWorld()
        world.server.answers[Self.first] = try page(["ev-1"], next: "c-2")
        world.server.answers[Self.second] = try page(["ev-2"], next: "c-3")
        world.server.answers[Self.first + "&cursor=c-3"] = try page(["ev-3"])
        let flow = makeFlow(world)
        await flow.load()
        await flow.loadMore()
        await flow.loadMore()
        #expect(flow.events.map(\.id) == ["ev-1", "ev-2", "ev-3"])
        #expect(flow.nextCursor == nil)

        world.server.answers[Self.first] = try page(["ev-9", "ev-1"], next: "c-2")
        await flow.load()
        #expect(flow.events.map(\.id) == ["ev-9", "ev-1"])
        #expect(flow.nextCursor == "c-2")

        // The same cursors, in a reading of their own, are read behind again — and not said to
        // name a page read already.
        await flow.loadMore()
        #expect(flow.events.map(\.id) == ["ev-9", "ev-1", "ev-2"])
        #expect(flow.nextCursor == "c-3")
        #expect(flow.lastProblem == nil)
        await flow.loadMore()
        #expect(flow.events.map(\.id) == ["ev-9", "ev-1", "ev-2", "ev-3"])
    }

    @Test("No page behind the cursor is asked for while a reading from the start is on its way")
    func noPageBehindTheCursorWhileReadingFromTheStart() async throws {
        let world = makeWorld()
        let held = ChatGate()
        world.server.answers[Self.first] = try page(["ev-1"], next: "c-2")
        world.server.answers[Self.second] = try page(["ev-2"])
        let flow = makeFlow(world)
        await flow.load()
        world.server.holds = [Self.first: held]

        let refreshing = Task { await flow.load() }
        try await held.waitUntilArrived(within: .seconds(5))
        #expect(flow.phase == .loading)
        await flow.loadMore()
        #expect(world.server.requests.map(\.path) == [Self.first, Self.first], "the cursor is of the reading before")

        await held.release()
        await refreshing.value
        #expect(flow.events.map(\.id) == ["ev-1"])
    }

    @Test("A reading answered after the device's access was removed is not the person's to see")
    func aReadingAnsweredAfterTheAccessWasRemovedIsDropped() async throws {
        let world = makeWorld()
        let held = ChatGate()
        world.server.holds = [Self.first: held]
        world.server.answers[Self.first] = try page(["ev-old"])
        let flow = makeFlow(world)

        let older = Task { await flow.load() }
        try await held.waitUntilArrived(within: .seconds(5))
        world.server.refusals[Self.first] = (401, "access-removed", "")
        await flow.load()
        #expect(flow.phase == .failed(.accessRemoved))

        await held.release()
        await older.value
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.events.isEmpty)
    }

    @Test("A reading answered after one asked for later does not stand over it")
    func aReadingSupersededIsDropped() async throws {
        let world = makeWorld()
        let held = ChatGate()
        world.server.holds = [Self.first: held]
        world.server.answers[Self.first] = try page(["ev-old"])
        let flow = makeFlow(world)

        let older = Task { await flow.load() }
        try await held.waitUntilArrived(within: .seconds(5))
        #expect(flow.phase == .loading)
        world.server.answers[Self.first] = try page(["ev-new"])
        await flow.load()
        #expect(flow.events.map(\.id) == ["ev-new"])

        await held.release()
        await older.value
        #expect(flow.events.map(\.id) == ["ev-new"])
    }

    @Test("A page on its way when the start is read again is dropped: it is of the reading before")
    func aPageOnItsWayWhenTheStartIsReadAgainIsDropped() async throws {
        let world = makeWorld()
        let held = ChatGate()
        world.server.answers[Self.first] = try page(["ev-1"], next: "c-2")
        world.server.answers[Self.second] = try page(["ev-2"])
        let flow = makeFlow(world)
        await flow.load()
        world.server.holds = [Self.second: held]

        let older = Task { await flow.loadMore() }
        try await held.waitUntilArrived(within: .seconds(5))
        #expect(flow.loadingMore == true)
        world.server.answers[Self.first] = try page(["ev-9"])
        await flow.load()
        #expect(flow.events.map(\.id) == ["ev-9"])

        await held.release()
        await older.value
        #expect(flow.events.map(\.id) == ["ev-9"])
        #expect(flow.loadingMore == false)
    }

    @Test("Ending the session clears the events and drops readings still on their way")
    func endingTheSessionClearsTheEvents() async throws {
        let world = makeWorld()
        let held = ChatGate()
        world.server.answers[Self.first] = try page(["ev-1"], next: "c-2")
        world.server.answers[Self.second] = try page(["ev-2"])
        let flow = makeFlow(world)
        await flow.load()
        world.server.holds = [Self.second: held]

        let pending = Task { await flow.loadMore() }
        try await held.waitUntilArrived(within: .seconds(5))
        flow.invalidate()

        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.events.isEmpty)
        #expect(flow.nextCursor == nil)

        await held.release()
        await pending.value
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.events.isEmpty)
        #expect(flow.nextCursor == nil)
        #expect(flow.loadingMore == false)
    }

    // MARK: - The world

    private func makeWorld() -> World {
        World(server: AutomationServer())
    }

    private func makeFlow(_ world: World) -> AutomationEventsFlow {
        let server = world.server
        return AutomationEventsFlow(agentId: "a-1", routineId: "digest", transportProvider: { server as any APITransport })
    }

    /// A page of the automation's own events, newest first, as the ledger keeps them.
    private func page(_ ids: [String], next: String? = nil) throws -> Data {
        try events(ids.map { ($0, "digest", "routine") }, next: next)
    }

    /// A page of the agent's ledger, newest first: each event by its id, the routine it came for
    /// (nil for a chat's message), and the kind of source it came through.
    private func events(_ events: [(id: String, routine: String?, source: String)], next: String? = nil) throws -> Data {
        let items = events.map { event in
            var record: [String: Any] = [
                "id": event.id, "at": "2026-12-14T01:00:00Z", "agentId": "a-1", "source": ["kind": event.source, "name": "Digest"],
                "urgency": "normal", "replyTo": ["kind": "people"], "disposition": "reported", "open": false, "steps": [], "background": [],
            ]
            if let routine = event.routine { record["routineId"] = routine }
            return record
        }
        var doc: [String: Any] = ["items": items]
        if let next { doc["nextCursor"] = next }
        return try JSONSerialization.data(withJSONObject: doc)
    }
}
