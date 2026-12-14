import Foundation
import LumenBoxAuth
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Testing

/// The background runs a conversation or a piece of work sent out (`ForksFlow`, `INV-2996`): where
/// they are listed from, what one read on its own carries, how one is stopped — once the page
/// confirmed it, with what the server said of it — and what is shown of a server without them.
@MainActor
struct ForksFlowTests {
    private static let acme = InstallationConnection(
        id: "org-acme", connId: "conn-acme", kind: .organisation,
        displayName: "Acme", serverOriginOrRelayURL: "https://box.example.net"
    )

    // MARK: - Listing

    @Test("The runs a conversation sent out are listed from it, oldest first, with how many are done and how many still go")
    func runsAreListedFromTheConversation() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.lists["/api/v1/conversations/c-1/forks"] = try page([sent("f-1", status: "done"), sent("f-2")], done: 1, active: 1)
        let flow = makeFlow(world)

        await flow.load(.conversation("c-1"))

        #expect(flow.phase == .ready)
        #expect(flow.runs.map(\.id) == ["f-1", "f-2"])
        #expect(flow.done == 1)
        #expect(flow.active == 1)
        #expect(flow.lastProblem == nil)
        #expect(world.server.requests.map(\.path) == ["/api/v1/conversations/c-1/forks"])
    }

    @Test("The runs sent out for a piece of work are listed from the work; an id is one path piece whatever it holds")
    func runsAreListedFromTheWork() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.lists["/api/v1/work/w-1/forks"] = try page([sent("f-1")], active: 1)
        world.server.lists["/api/v1/conversations/a%2Fb/forks"] = try page([])
        let flow = makeFlow(world)

        await flow.load(.work("w-1"))
        #expect(flow.phase == .ready)
        #expect(flow.runs.map(\.id) == ["f-1"])
        #expect(flow.active == 1)

        await flow.load(.conversation("a/b"))
        #expect(world.server.requests.map(\.path) == ["/api/v1/work/w-1/forks", "/api/v1/conversations/a%2Fb/forks"])
        #expect(flow.runs.isEmpty, "the list is of what was asked for last, not of both")
    }

    @Test("A run read on its own carries its steps, and names its own conversation and the one that sent it")
    func aRunReadOnItsOwnCarriesItsSteps() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.runs["/api/v1/forks/f-1"] = try sent("f-1", status: "waiting", steps: [
            ["event": "spawned", "at": "2026-12-14T01:00:00Z"],
            ["event": "waiting", "at": "2026-12-14T01:30:00Z", "detail": "for a file"],
        ])
        let flow = makeFlow(world)

        await flow.load(.run("f-1"))

        #expect(flow.phase == .ready)
        let run = try #require(flow.runs.first)
        #expect(run.id == "f-1")
        #expect(run.steps?.map(\.event) == ["spawned", "waiting"])
        #expect(run.steps?.last?.detail == "for a file")
        #expect(run.conversationId == "c-child", "its own conversation, where what it did is")
        #expect(run.parentConversationId == "c-1", "the conversation that sent it")
        #expect(flow.done == 0)
        #expect(flow.active == 0, "one run on its own says no count")
    }

    // MARK: - Stopping

    @Test("A run is stopped as the page confirmed it: asked once, under its own key, and the runs are read again")
    func aStopIsAskedOfTheServer() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.lists["/api/v1/conversations/c-1/forks"] = try page([sent("f-1")], active: 1)
        let flow = makeFlow(world)
        await flow.load(.conversation("c-1"))
        let run = try #require(flow.runs.first)

        #expect(await flow.stop(run))

        let stops = world.server.requests.filter { $0.method == "POST" }
        #expect(stops.map(\.path) == ["/api/v1/forks/f-1/cancel"])
        let stop = try #require(stops.first)
        #expect(stop.idempotencyKey?.isEmpty == false, "a key of its own, so that a repeat answers the first answer")
        #expect(try JSONDecoder().decode(ForkCancel.self, from: #require(stop.body)).reason == nil)
        #expect(flow.lastStop == .stopped)
        #expect(flow.lastStopProblem == nil)
        #expect(flow.cancelling == nil)
        #expect(world.server.reads.count == 2, "read again: what was held said it still went")
        #expect(flow.phase == .ready)
    }

    @Test("A run stopped already is said so: the server stopped nothing, and nothing is asked again")
    func aRunStoppedAlreadyIsSaidSo() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.lists["/api/v1/conversations/c-1/forks"] = try page([sent("f-1", status: "waiting")], active: 1)
        world.server.stopped = false
        let flow = makeFlow(world)
        await flow.load(.conversation("c-1"))
        let run = try #require(flow.runs.first)

        #expect(await flow.stop(run))

        #expect(flow.lastStop == .alreadyStopped)
        #expect(flow.lastStopProblem == nil)
        #expect(world.server.requests.filter { $0.method == "POST" }.count == 1)
    }

    @Test("A run that finished is not asked to stop; one that waits or is stuck still is")
    func aFinishedRunIsNotAskedToStop() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.lists["/api/v1/conversations/c-1/forks"] = try page([])
        let flow = makeFlow(world)
        await flow.load(.conversation("c-1"))

        for status in ["done", "cancelled", "dropped"] {
            #expect(await flow.stop(try read(sent("f-\(status)", status: status))) == false, Comment(rawValue: status))
            #expect(flow.lastStopProblem == .notAllowedHere, Comment(rawValue: status))
        }
        #expect(world.server.requests.filter { $0.method == "POST" }.isEmpty, "nothing is asked of the server")

        for status in ["running", "waiting", "stuck", "fenced", "something-added-later"] {
            #expect(ForksFlow.canStop(try read(sent("f-\(status)", status: status))), Comment(rawValue: status))
        }
    }

    @Test("What the server refused of a stop is said as it said it: a read-only role, a missing scope, a stop that could not be confirmed")
    func aRefusedStopIsSaidAsTheServerSaidIt() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.lists["/api/v1/conversations/c-1/forks"] = try page([sent("f-1")], active: 1)
        let flow = makeFlow(world)
        await flow.load(.conversation("c-1"))
        let run = try #require(flow.runs.first)

        let refusals: [(Int, String)] = [
            (403, "api-role-needed"), (403, "api-scope-needed"), (409, "fork-cancel-failed"), (404, "api-not-found"),
        ]
        for (index, refusal) in refusals.enumerated() {
            world.server.stopRefusal = (refusal.0, refusal.1, "the server's own sentence \(index)")
            #expect(await flow.stop(run) == false, Comment(rawValue: refusal.1))
            #expect(flow.lastStopProblem == .refused(code: refusal.1, message: "the server's own sentence \(index)", status: refusal.0))
            #expect(flow.lastStop == nil, Comment(rawValue: refusal.1))
            #expect(flow.cancelling == nil, "the stop under way is let go, whatever came back")
        }
        #expect(world.server.reads.count == 1 + refusals.count, "each refusal is followed by a reading: what was held says a state before")
    }

    @Test("One stop at a time: a second asked while the first is on its way is not made")
    func oneStopAtATime() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.lists["/api/v1/conversations/c-1/forks"] = try page([sent("f-1"), sent("f-2")], active: 2)
        let flow = makeFlow(world)
        await flow.load(.conversation("c-1"))
        let held = ChatGate()
        world.server.holdNextStop = held
        let first = try #require(flow.runs.first)

        let stopping = Task { await flow.stop(first) }
        try await held.waitUntilArrived(within: .seconds(5))
        #expect(flow.cancelling == "f-1")
        #expect(await flow.stop(try #require(flow.runs.last)) == false)
        #expect(flow.lastStopProblem == .busy)
        #expect(world.server.requests.filter { $0.method == "POST" }.count == 1)

        await held.release()
        #expect(await stopping.value)
        #expect(flow.lastStop == .stopped)
        #expect(flow.lastStopProblem == nil)
        #expect(flow.cancelling == nil)
    }

    @Test("Nothing is stopped under a sign-in that was replaced: the screen is of the one that was")
    func nothingIsStoppedUnderAReplacedSignIn() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.lists["/api/v1/conversations/c-1/forks"] = try page([sent("f-1")], active: 1)
        let flow = makeFlow(world)
        await flow.load(.conversation("c-1"))
        let run = try #require(flow.runs.first)
        let replacement = InstallationConnection(
            id: Self.acme.id, connId: Self.acme.connId, kind: Self.acme.kind,
            displayName: Self.acme.displayName, serverOriginOrRelayURL: Self.acme.serverOriginOrRelayURL
        )
        #expect(try world.store.replaceConnectionSession(replacement, matchingSessionID: Self.acme.installationSessionID))

        #expect(await flow.stop(run) == false)

        #expect(flow.lastStopProblem == .notAllowedHere)
        #expect(world.server.requests.filter { $0.method == "POST" }.isEmpty)
    }

    @Test("A run's own conversation is read-only from its page, whatever its record says of the credential; the one that sent it out is as ever")
    func aRunsOwnConversationIsReadOnly() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let server = ChatServer()
        let list = ConversationsFlow(
            connectionId: "org-acme", store: world.store, transportProvider: { server as any StreamingTransport }
        )

        // Not in the list yet: writable by default, unless opened as a run's own.
        let own = list.conversation("c-child", readOnly: true)
        #expect(!own.canWrite)
        // The list's word of it — a driver's credential, which the record says may write — does not open it.
        own.follow(conversation(id: "c-child", canWrite: true))
        #expect(!own.canWrite)
        #expect(list.conversation("c-child") === own, "the same flow, and still read-only")
        #expect(!own.canWrite)

        // Opened first without that word, then from the run's page: read-only from then on.
        let late = list.conversation("c-late")
        #expect(late.canWrite)
        #expect(list.conversation("c-late", readOnly: true) === late)
        #expect(!late.canWrite)
        late.follow(conversation(id: "c-late", canWrite: true))
        #expect(!late.canWrite)

        // The conversation that sent the run out is as ever.
        #expect(list.conversation("c-1").canWrite)
    }

    // MARK: - What cannot be read

    @Test("A server without background runs has none to show, and nothing the matter; so has one this sign-in may not read them of")
    func aServerWithoutRunsHasNoneToShow() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)

        // The server's own 404: the operation is not there, or the conversation is not this sign-in's to read.
        await flow.load(.conversation("c-1"))
        #expect(flow.phase == .none)
        #expect(flow.runs.isEmpty)
        #expect(flow.lastProblem == nil)

        // A server from before the envelope: a bare 404.
        world.server.bareStatus = 404
        await flow.load(.work("w-1"))
        #expect(flow.phase == .none)
        #expect(flow.lastProblem == nil)

        // What was listed before is not kept standing over it.
        world.server.bareStatus = nil
        world.server.lists["/api/v1/work/w-1/forks"] = try page([sent("f-1")], active: 1)
        await flow.load(.work("w-1"))
        #expect(flow.phase == .ready)
        world.server.bareStatus = 404
        await flow.load(.work("w-1"))
        #expect(flow.phase == .none)
        #expect(flow.runs.isEmpty)
    }

    @Test("Another refusal is said with why, and the runs can be read again; what was listed stays while it is")
    func anotherRefusalIsSaidAndCanBeReadAgain() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.lists["/api/v1/conversations/c-1/forks"] = try page([sent("f-1")], active: 1)
        let flow = makeFlow(world)
        await flow.load(.conversation("c-1"))

        world.server.readRefusal = (500, "api-internal", "not just now")
        await flow.load(.conversation("c-1"))
        #expect(flow.phase == .failed(.refused(code: "api-internal", message: "not just now", status: 500)))
        #expect(flow.lastProblem == .refused(code: "api-internal", message: "not just now", status: 500))
        #expect(flow.runs.map(\.id) == ["f-1"], "what was listed is still what was")

        world.server.readRefusal = nil
        world.server.down = true
        await flow.load(.conversation("c-1"))
        #expect(flow.phase == .failed(.offline))

        world.server.down = false
        await flow.load(.conversation("c-1"))
        #expect(flow.phase == .ready)
        #expect(flow.lastProblem == nil)
    }

    @Test("The device's access removed takes the runs along: nothing of them is the person's to see")
    func theAccessRemovedTakesTheRunsAlong() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.lists["/api/v1/conversations/c-1/forks"] = try page([sent("f-1")], active: 1)
        let flow = makeFlow(world)
        await flow.load(.conversation("c-1"))

        world.server.readRefusal = (401, "access-removed", "")
        await flow.load(.conversation("c-1"))

        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.runs.isEmpty)
        #expect(flow.active == 0)
    }

    @Test("A reading answered after one asked for later does not stand over it")
    func aReadingSupersededIsDropped() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let path = "/api/v1/conversations/c-1/forks"
        let held = ChatGate()
        world.server.holdNextListRead = held
        world.server.lists[path] = try page([sent("f-old")], active: 1)
        let flow = makeFlow(world)

        let older = Task { await flow.load(.conversation("c-1")) }
        try await held.waitUntilArrived(within: .seconds(5))
        world.server.lists[path] = try page([sent("f-new"), sent("f-newer")], active: 2)
        await flow.load(.conversation("c-1"))
        #expect(flow.runs.map(\.id) == ["f-new", "f-newer"])

        await held.release()
        _ = await older.value
        #expect(flow.runs.map(\.id) == ["f-new", "f-newer"])
        #expect(flow.active == 2)
        #expect(flow.phase == .ready)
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
        try store.addConnection(Self.acme)
        return World(server: Server(), store: store, root: root)
    }

    private func makeFlow(_ world: World) -> ForksFlow {
        let server = world.server
        return ForksFlow(
            connectionId: "org-acme",
            store: world.store,
            transportProvider: { server as any APITransport }
        )
    }

    /// A run as the server sends it.
    private func sent(
        _ id: String,
        status: String = "running",
        conversation: String = "c-child",
        parent: String = "c-1",
        steps: [[String: Any]]? = nil
    ) throws -> Data {
        var run: [String: Any] = [
            "id": id, "conversationId": conversation, "parentConversationId": parent, "agentId": "a-1",
            "title": "Look into \(id)", "brief": "why \(id) was sent", "status": status,
            "startedAt": "2026-12-14T01:00:00Z", "updatedAt": "2026-12-14T01:30:00Z",
        ]
        if let steps { run["steps"] = steps }
        return try JSONSerialization.data(withJSONObject: run)
    }

    private func page(_ runs: [Data], done: Int = 0, active: Int = 0) throws -> Data {
        let items = try runs.map { try JSONSerialization.jsonObject(with: $0) }
        return try JSONSerialization.data(withJSONObject: ["items": items, "total": runs.count, "done": done, "active": active])
    }

    private func read(_ data: Data) throws -> Fork {
        try JSONDecoder().decode(Fork.self, from: data)
    }

    private typealias Refusal = (status: Int, code: String, message: String)

    /// The `/api/v1` of a server with background runs, scripted by the test. Everything is read and
    /// written under the lock: the flow asks on the main actor while a held request answers on its own.
    private final class Server: APITransport, @unchecked Sendable {
        private let lock = NSLock()
        private var keptRequests: [TransportRequest] = []
        /// What each list answers, by the path asked; and what a run read on its own does.
        private var keptLists: [String: Data] = [:]
        private var keptRuns: [String: Data] = [:]
        private var keptReadRefusal: Refusal?
        private var keptStopRefusal: Refusal?
        /// What a stop answers of `stopped`.
        private var keptStopped = true
        /// A read answered with this status and no body at all — a server from before the envelope.
        private var keptBareStatus: Int?
        private var keptDown = false
        private var heldListRead: ChatGate?
        private var heldStop: ChatGate?

        var requests: [TransportRequest] { lock.withLock { keptRequests } }
        var reads: [TransportRequest] { requests.filter { $0.method == "GET" } }
        var lists: [String: Data] {
            get { lock.withLock { keptLists } }
            set { lock.withLock { keptLists = newValue } }
        }
        var runs: [String: Data] {
            get { lock.withLock { keptRuns } }
            set { lock.withLock { keptRuns = newValue } }
        }
        var readRefusal: Refusal? {
            get { lock.withLock { keptReadRefusal } }
            set { lock.withLock { keptReadRefusal = newValue } }
        }
        var stopRefusal: Refusal? {
            get { lock.withLock { keptStopRefusal } }
            set { lock.withLock { keptStopRefusal = newValue } }
        }
        var stopped: Bool {
            get { lock.withLock { keptStopped } }
            set { lock.withLock { keptStopped = newValue } }
        }
        var bareStatus: Int? {
            get { lock.withLock { keptBareStatus } }
            set { lock.withLock { keptBareStatus = newValue } }
        }
        var down: Bool {
            get { lock.withLock { keptDown } }
            set { lock.withLock { keptDown = newValue } }
        }
        /// Holds the next list read, and the next stop, until let go.
        var holdNextListRead: ChatGate? {
            get { lock.withLock { heldListRead } }
            set { lock.withLock { heldListRead = newValue } }
        }
        var holdNextStop: ChatGate? {
            get { lock.withLock { heldStop } }
            set { lock.withLock { heldStop = newValue } }
        }

        func send(_ request: TransportRequest) async throws -> TransportResponse {
            lock.withLock { keptRequests.append(request) }
            if down { throw URLError(.notConnectedToInternet) }
            // The answer is made as the request arrives. A gate holds it on the way back, so that
            // what the server says since does not reach the request held.
            let answer = request.method == "GET" ? read(request) : stop(request)
            if request.method == "GET", let gate = takeListGate() { await gate.wait() }
            if request.method == "POST", let gate = takeStopGate() { await gate.wait() }
            return answer
        }

        private func read(_ request: TransportRequest) -> TransportResponse {
            if let status = bareStatus { return TransportResponse(statusCode: status) }
            if let refusal = readRefusal { return Self.refused(refusal) }
            if let page = lists[request.path] { return TransportResponse(statusCode: 200, body: page) }
            if let run = runs[request.path] { return TransportResponse(statusCode: 200, body: run) }
            return Self.refused((404, "api-not-found", "No such resource, or none the credential may read"))
        }

        private func stop(_ request: TransportRequest) -> TransportResponse {
            if let refusal = stopRefusal { return Self.refused(refusal) }
            guard request.path.hasPrefix("/api/v1/forks/"), request.path.hasSuffix("/cancel") else {
                return Self.refused((404, "api-not-found", ""))
            }
            let id = String(request.path.dropFirst("/api/v1/forks/".count).dropLast("/cancel".count))
            let body = (try? JSONSerialization.data(withJSONObject: [
                "id": id, "status": "cancelled", "stopped": stopped, "at": "2026-12-14T02:00:00Z",
            ])) ?? Data()
            return TransportResponse(statusCode: 200, body: body)
        }

        /// The gate holding the next list read, taken as the request arrives — not as it is answered.
        private func takeListGate() -> ChatGate? {
            lock.withLock {
                let gate = heldListRead
                heldListRead = nil
                return gate
            }
        }

        /// The gate holding the next stop, taken as the request arrives.
        private func takeStopGate() -> ChatGate? {
            lock.withLock {
                let gate = heldStop
                heldStop = nil
                return gate
            }
        }

        private static func refused(_ refusal: Refusal) -> TransportResponse {
            let body = (try? JSONSerialization.data(withJSONObject: ["code": refusal.code, "error": refusal.message, "requestId": "r-1"])) ?? Data()
            return TransportResponse(statusCode: refusal.status, body: body)
        }
    }
}
