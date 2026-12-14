import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxStorage
@testable import LumenBoxTransport

// MARK: - A scripted `/api/v1` with members

/// The `/api/v1` of one installation as a shared conversation needs it, scripted by the test: who is
/// signed in, the boxes held, the agents, the list of conversations with what each member has not
/// looked at, and the look a phone writes. A member's credential reaches it on a line of its own
/// (`line`), so what one member's phone reads is never another's.
private final class MembersServer: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []

    var me: Me?
    /// What `GET /me` is refused with; nil: it is answered.
    var meRefusal: (status: Int, code: String)?
    /// nil: a server from before `GET /boxes`.
    var boxes: [Box]?
    var agents: [Agent] = []
    /// What `GET /boxes` is refused with; nil: it is answered.
    var boxesRefusal: (status: Int, code: String)?
    var conversations: [Conversation] = []
    /// The page behind the first, when the first ends with `conversationCursor`.
    var conversationCursor: String?
    var conversationsBehind: [Conversation] = []
    /// What each member has not looked at yet, by conversation id, and when each last looked: the
    /// server's own record. Kept under the lock, and read through it too: a test waits on it from
    /// the main actor while the server writes it on the line of its own (`answer`), and a
    /// dictionary read while it is being written is torn.
    private var keptUnread: [String: [String: Int64]] = [:]
    private var keptViewed: [String: [String: String]] = [:]
    var unread: [String: [String: Int64]] {
        get { lock.withLock { keptUnread } }
        set { lock.withLock { keptUnread = newValue } }
    }
    var viewed: [String: [String: String]] {
        get { lock.withLock { keptViewed } }
        set { lock.withLock { keptViewed = newValue } }
    }
    /// false: a server from before unread was the server's to keep — its list says nothing of it.
    var keepsUnread = true
    /// What `POST …/read` is refused with; nil: it is answered.
    var readRefusal: (status: Int, code: String)?
    var down = false
    /// What `GET /boxes` throws, as a session throws the device's access removed; nil: it answers.
    var boxesThrow: (any Error)?
    /// A look whose answer the test holds: taken as it stands when it arrives, answered when let go.
    var holdNextRead: ChatGate?
    /// An answer of `GET /me` the test holds: as it stood when it was asked, given when let go.
    var holdNextMe: ChatGate?

    /// One member's credential's way to the installation.
    final class Line: StreamingTransport, @unchecked Sendable {
        let server: MembersServer
        let member: String

        init(_ server: MembersServer, as member: String) {
            self.server = server
            self.member = member
        }

        func send(_ request: TransportRequest) async throws -> TransportResponse {
            try await server.answer(request, as: member)
        }

        /// Never asked for here: these tests do not open a stream.
        func openEvents(_ request: TransportRequest) async throws -> any ServerEventStream {
            throw URLError(.badServerResponse)
        }
    }

    func line(_ member: String) -> Line { Line(self, as: member) }

    /// What a member's phone asked of the installation, in order.
    func asked(_ member: String, method: String = "POST", prefix: String) -> [String] {
        let head = "\(member) \(method) "
        return lock.withLock { log.filter { $0.hasPrefix(head + prefix) }.map { String($0.dropFirst(head.count)) } }
    }

    private func answer(_ request: TransportRequest, as member: String) async throws -> TransportResponse {
        // Nothing out of reach is asked: the look that did not leave the phone is not on the server's record.
        if down { throw URLError(.notConnectedToInternet) }
        lock.withLock { log.append("\(member) \(request.method) \(request.path)") }
        let path = request.path
        if request.method == "GET", path == "/api/v1/me" {
            if let refusal = meRefusal { return refused(refusal.status, refusal.code) }
            guard let me else { return refused(404, "api-not-found") }
            let answer = try json(me)
            if let gate = lock.withLock({ let held = holdNextMe; holdNextMe = nil; return held }) {
                await gate.wait()
            }
            return answer
        }
        if request.method == "GET", path.hasPrefix("/api/v1/boxes") {
            if let thrown = boxesThrow { throw thrown }
            if let refusal = boxesRefusal { return refused(refusal.status, refusal.code) }
            guard let boxes else { return refused(404, "api-not-found") }
            return try json(BoxList(items: boxes))
        }
        if request.method == "GET", path.hasPrefix("/api/v1/agents") {
            return try json(AgentPage(items: agents, nextCursor: nil))
        }
        if request.method == "GET", path.hasPrefix("/api/v1/work?") {
            return try json(WorkPage(items: [], nextCursor: nil))
        }
        if request.method == "GET", path.hasPrefix("/api/v1/conversations?") {
            return try listing(for: member, of: path)
        }
        if request.method == "POST", path.hasPrefix("/api/v1/conversations/"), path.hasSuffix("/read") {
            let id = String(path.dropFirst("/api/v1/conversations/".count).dropLast("/read".count))
            if let refusal = readRefusal { return refused(refusal.status, refusal.code) }
            // The member looked: their own unread is gone, and nobody else's.
            lock.withLock {
                keptUnread[member, default: [:]][id] = 0
                keptViewed[member, default: [:]][id] = "2026-12-05T10:00:00Z"
            }
            let answer = try listing(for: member, only: id)
            if let gate = lock.withLock({ let held = holdNextRead; holdNextRead = nil; return held }) {
                await gate.wait()
            }
            return answer
        }
        if request.method == "GET", path.hasPrefix("/api/v1/changes?") {
            return try json(Changes(items: [], durableSeq: 0, hasMore: false, reset: false))
        }
        return refused(404, "api-not-found")
    }

    /// The list as `member` sees it: each conversation with what they have not looked at — or, from a
    /// server that keeps no unread, nothing of it.
    private func listing(for member: String, of path: String? = nil, only id: String? = nil) throws -> TransportResponse {
        let encoder = JSONEncoder()
        let behind = path.flatMap { URLComponents(string: "https://box.example" + $0)?.queryItems?.first { $0.name == "cursor" }?.value }
        let listed = behind == nil ? conversations : conversationsBehind
        var items: [[String: Any]] = []
        for conversation in listed where id == nil || conversation.id == id {
            var object = try #require(JSONSerialization.jsonObject(with: encoder.encode(conversation)) as? [String: Any])
            if keepsUnread {
                let (count, viewed) = lock.withLock {
                    (self.keptUnread[member]?[conversation.id] ?? 0, self.keptViewed[member]?[conversation.id])
                }
                object["hasUnread"] = count > 0
                object["unreadCount"] = count
                if let viewed { object["lastViewedAt"] = viewed }
            }
            items.append(object)
        }
        var page: [String: Any] = ["items": items]
        if behind == nil, let conversationCursor, id == nil { page["nextCursor"] = conversationCursor }
        return TransportResponse(statusCode: 200, body: try JSONSerialization.data(withJSONObject: page))
    }

    private func json<T: Encodable>(_ value: T) throws -> TransportResponse {
        TransportResponse(statusCode: 200, body: try JSONEncoder().encode(value))
    }

    /// A refusal in the server's envelope; `http-404` is one with no envelope at all — a server
    /// from before the operation, as `InstallationProblem.check` reads it.
    private func refused(_ status: Int, _ code: String) -> TransportResponse {
        if code == "http-404" { return TransportResponse(statusCode: status, body: Data("not found".utf8)) }
        let body = ["code": code, "error": "refused for the test", "requestId": "r-1"] as [String: Any]
        return TransportResponse(statusCode: status, body: (try? JSONSerialization.data(withJSONObject: body)) ?? Data())
    }
}

/// A conversation other people can read and write (`INV-2995`): who is signed in to an
/// installation, who may read what the person sends, who said what in the record, and whether a
/// conversation is news — by the server's own word, read on the page or on another phone as here.
@Suite("A shared conversation", .timeLimit(.minutes(2)))
@MainActor
struct SharedConversationTests {
    private static let acme = InstallationConnection(
        id: "org-acme", connId: "conn-acme", kind: .organisation,
        displayName: "Acme", serverOriginOrRelayURL: "https://box.example"
    )

    private struct World {
        let server: MembersServer
        let store: InstallationStore
        let root: URL
    }

    /// One phone. Two members are two phones: each with its own store, the same installation
    /// (`server`) beyond them.
    private func makeWorld(
        twoInstallations: Bool = false,
        kind: InstallationConnection.Kind = .organisation,
        server: MembersServer? = nil
    ) throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        try store.addConnection(kind == .organisation ? Self.acme : InstallationConnection(
            id: "org-acme", connId: "conn-acme", kind: .personalMac,
            displayName: "Dee's Mac", serverOriginOrRelayURL: "https://relay.example"
        ))
        if twoInstallations {
            try store.addConnection(InstallationConnection(
                id: "org-globex", connId: "conn-globex", kind: .organisation,
                displayName: "Globex", serverOriginOrRelayURL: "https://globex.example"
            ))
        }
        return World(server: server ?? MembersServer(), store: store, root: root)
    }

    private func remove(_ world: World) {
        try? FileManager.default.removeItem(at: world.root)
    }

    private func makeIdentity(_ world: World, connection: String = "org-acme", member: String = "dee") -> IdentityFlow {
        let line = world.server.line(member)
        return IdentityFlow(connectionId: connection, store: world.store, transportProvider: { line })
    }

    private func makeList(_ world: World, connection: String = "org-acme", member: String = "dee") -> ConversationsFlow {
        let line = world.server.line(member)
        return ConversationsFlow(
            connectionId: connection, store: world.store, transportProvider: { line },
            reconnectDelay: { _ in 0 }, refreshDelay: { 0.02 }
        )
    }

    private func makeRoster(_ world: World, connection: String = "org-acme", member: String = "dee") -> RosterFlow {
        let line = world.server.line(member)
        return RosterFlow(connectionId: connection, store: world.store, transportProvider: { line })
    }

    /// The sign-in that stands after this one: the same installation, signed in again.
    private func signedInAgain(_ connection: InstallationConnection, connId: String) -> InstallationConnection {
        InstallationConnection(
            id: connection.id, connId: connId, kind: connection.kind,
            displayName: connection.displayName, serverOriginOrRelayURL: connection.serverOriginOrRelayURL
        )
    }

    // MARK: Builders

    private var dee: Me {
        Me(id: "dee", name: "Dee", role: .known(.driver), credential: Credential(
            id: "cred-dee", kind: .known(.device), label: "Dee's phone", scopes: ["chat:read", "chat:write"],
            createdAt: "2026-12-01T10:00:00Z", expiresAt: "2027-01-01T10:00:00Z"
        ))
    }

    private var roy: Me {
        Me(id: "roy", name: "Roy", role: .known(.admin), credential: Credential(
            id: "cred-roy", kind: .known(.device), label: "Roy's phone", scopes: ["chat:read", "chat:write"],
            createdAt: "2026-12-01T10:00:00Z", expiresAt: "2027-01-01T10:00:00Z"
        ))
    }

    private func box(_ id: String, _ name: String) throws -> Box {
        try JSONDecoder().decode(Box.self, from: Data(#"{"id":"\#(id)","name":"\#(name)","state":"ready"}"#.utf8))
    }

    private func agent(_ id: String, box: String = "box-shared", boxName: String = "Shared") -> Agent {
        Agent(id: id, name: id.uppercased(), boxId: box, boxName: boxName, teams: [], status: .known(.idle), isHome: false)
    }

    private func conversation(
        _ id: String,
        agent: String = "a-1",
        kind: Conversation.Kind = .main,
        updatedAt: String? = "2026-12-01T10:00:00Z"
    ) -> Conversation {
        Conversation(
            id: id, agentId: agent, agentName: agent.uppercased(), kind: .known(kind), title: id,
            updatedAt: updatedAt, running: false, canWrite: true
        )
    }

    private func said(_ id: String, _ kind: Message.Kind, text: String? = nil, from: String? = nil, sentIds: [String]? = nil) -> Message {
        Message(id: id, conversationId: "c-1", kind: .known(kind), at: "2026-12-01T11:00:00Z", text: text, from: from, sentIds: sentIds)
    }

    private var readPath: String { "/api/v1/conversations/c-1/read" }

    // MARK: - Who is signed in

    @Test("Who is signed in is asked for once a launch and kept; with nothing to reach, what was kept shows and nothing is made up")
    func whoIsSignedIn() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.me = dee
        let flow = makeIdentity(world)
        #expect(flow.me == nil)
        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.me == dee)
        #expect(world.server.asked("dee", method: "GET", prefix: "/api/v1/me") == ["/api/v1/me"], "asked for once")

        // The next launch, with nothing to reach: who was signed in still shows.
        world.server.down = true
        let relaunched = makeIdentity(world)
        await relaunched.load()
        #expect(relaunched.phase == .ready)
        #expect(relaunched.me == dee)

        // Reached again: asked for again, and the newer word stands.
        world.server.down = false
        world.server.me = roy
        await relaunched.load()
        #expect(relaunched.me == roy)
    }

    @Test("With nothing reached and nothing kept, nobody is said to be signed in")
    func nobodyInvented() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.down = true
        let flow = makeIdentity(world)
        await flow.load()
        #expect(flow.phase == .failed(.offline))
        #expect(flow.me == nil)
    }

    @Test("Each installation has its own signed-in member: one's reading is not the other's, and one out of reach leaves the other standing")
    func oneIdentityToAnInstallation() async throws {
        let world = try makeWorld(twoInstallations: true)
        defer { remove(world) }
        let globex = MembersServer()
        world.server.me = dee
        globex.me = roy
        let acme = makeIdentity(world)
        let other = IdentityFlow(connectionId: "org-globex", store: world.store, transportProvider: { globex.line("roy") })
        await acme.load()
        await other.load()
        #expect(acme.me == dee)
        #expect(other.me == roy)
        #expect(world.server.asked("dee", method: "GET", prefix: "/api/v1/me").count == 1)
        #expect(globex.asked("roy", method: "GET", prefix: "/api/v1/me").count == 1)

        // Switching between them changes nothing of either.
        world.server.down = true
        globex.down = true
        let acmeAgain = makeIdentity(world)
        let globexAgain = IdentityFlow(connectionId: "org-globex", store: world.store, transportProvider: { globex.line("roy") })
        await acmeAgain.load()
        await globexAgain.load()
        #expect(acmeAgain.me == dee, "each shows its own")
        #expect(globexAgain.me == roy)
    }

    @Test("A sign-in that was replaced is told nothing of the sign-in before: who was signed in is not kept for another person")
    func aReplacedSignInKeepsNoIdentity() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.me = dee
        await makeIdentity(world).load()

        let listed = try #require(world.store.connection(byId: "org-acme"))
        #expect(try world.store.wipeConnection(id: "org-acme", matchingInstallation: listed))
        try world.store.addConnection(signedInAgain(listed, connId: "conn-acme-2"))
        world.server.down = true
        let anotherPersons = makeIdentity(world)
        await anotherPersons.load()
        #expect(anotherPersons.me == nil, "the sign-in before's identity is not theirs")
    }

    @Test("A flow asked after its sign-in was replaced keeps nothing for the sign-in that stands: who was signed in since is not kept")
    func aStaleFlowKeepsNothing() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.me = dee
        let stale = makeIdentity(world)
        await stale.load()

        // The same person signs in again: the store is kept, and with it who was signed in.
        let listed = try #require(world.store.connection(byId: "org-acme"))
        #expect(try world.store.replaceConnectionSession(
            signedInAgain(listed, connId: "conn-acme-2"), matchingSessionID: listed.installationSessionID
        ))
        world.server.me = roy
        await stale.load()
        #expect(stale.me == dee, "the flow that was replaced is told nothing")
        world.server.down = true
        let standing = makeIdentity(world)
        await standing.load()
        #expect(standing.me == dee, "what was kept before the sign-in was replaced, and nothing from since")
    }

    @Test("A reading asked for before another does not stand over it; while one is under way, who is signed in is what was kept")
    func anOlderReadingDoesNotStand() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.me = dee
        let gate = ChatGate()
        world.server.holdNextMe = gate
        let flow = makeIdentity(world)
        async let first: Void = flow.load()
        try await waitUntil { world.server.asked("dee", method: "GET", prefix: "/api/v1/me").count == 1 }
        #expect(flow.phase == .loading, "nothing kept, and nothing said yet")
        #expect(flow.me == nil)

        // Asked for again while the first is on its way, and the newer word lands first.
        world.server.me = roy
        await flow.load()
        #expect(flow.me == roy)
        await gate.release()
        _ = await first
        #expect(flow.me == roy, "the older reading says nothing over the newer")

        // With something kept, it shows while the asking is under way.
        let again = ChatGate()
        world.server.holdNextMe = again
        let relaunched = makeIdentity(world)
        async let asking: Void = relaunched.load()
        try await waitUntil { world.server.asked("dee", method: "GET", prefix: "/api/v1/me").count == 3 }
        #expect(relaunched.phase == .ready)
        #expect(relaunched.me == roy, "what was kept, at once")
        await again.release()
        _ = await asking
    }

    @Test("The device losing access takes who is signed in along, and keeps none of it")
    func accessRemovedIdentity() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.me = dee
        let flow = makeIdentity(world)
        await flow.load()
        #expect(flow.me == dee)
        world.server.meRefusal = (401, "access-removed")
        await flow.load()
        #expect(flow.me == nil)
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.cachedMe() == nil, "and none of it is kept")
    }

    // MARK: - Who may read it

    @Test("An organisation's agent's own conversation is read by every member with access to the agent; the person's own sandbox is named; a personal installation is the Owner's alone")
    func audience() throws {
        let own = agent("a-1", box: "box-dee", boxName: "Dee's sandbox")
        let shared = agent("a-2")
        #expect(ConversationAudience.of(installation: .organisation, conversation: conversation("c-1", agent: "a-1"), agent: own, heldBoxIds: ["box-dee"])
            == .membersWithAccess(agentName: "A-1", inOwnBox: true))
        #expect(ConversationAudience.of(installation: .organisation, conversation: conversation("c-2", agent: "a-2"), agent: shared, heldBoxIds: ["box-dee"])
            == .membersWithAccess(agentName: "A-2", inOwnBox: false))
        // The boxes are not known — not read, or a server from before them: nothing is said of a sandbox.
        #expect(ConversationAudience.of(installation: .organisation, conversation: conversation("c-2", agent: "a-2"), agent: shared, heldBoxIds: nil)
            == .membersWithAccess(agentName: "A-2", inOwnBox: false))
        // Another thread, or an outside chat's conversation: as the thread is.
        #expect(ConversationAudience.of(installation: .organisation, conversation: conversation("c-3", kind: .chat), agent: shared, heldBoxIds: nil) == .asTheThreadIs)
        #expect(ConversationAudience.of(installation: .organisation, conversation: conversation("c-4", kind: .other), agent: shared, heldBoxIds: nil) == .asTheThreadIs)
        // A personal installation has one Owner.
        #expect(ConversationAudience.of(installation: .personalMac, conversation: conversation("c-1"), agent: own, heldBoxIds: nil) == .owner)
    }

    @Test("The roster reads the boxes the person holds with the agents; a server from before them, or one out of reach, leaves what is known standing")
    func heldBoxes() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.agents = [agent("a-1", box: "box-dee", boxName: "Dee's sandbox"), agent("a-2")]
        world.server.boxes = [try box("box-dee", "Dee's sandbox")]
        let roster = makeRoster(world)
        await roster.load()
        #expect(roster.phase == .ready)
        #expect(roster.heldBoxes?.map(\.id) == ["box-dee"])
        #expect(roster.heldBoxIds == ["box-dee"])
        #expect(world.server.asked("dee", method: "GET", prefix: "/api/v1/boxes").count == 1)

        // The next launch, out of reach: what was read stands.
        world.server.down = true
        let relaunched = makeRoster(world)
        await relaunched.load()
        #expect(relaunched.heldBoxIds == ["box-dee"])

        // A server from before `GET /boxes`: nothing is said of a sandbox, and the agents still show.
        // A server from before `GET /boxes`: nothing is said of a sandbox, and the agents still show.
        let before = try makeWorld()
        defer { remove(before) }
        before.server.agents = world.server.agents
        let older = makeRoster(before)
        await older.load()
        #expect(older.phase == .ready)
        #expect(older.heldBoxIds == nil)
        #expect(older.agents.map(\.id) == ["a-1", "a-2"])
        #expect(before.server.asked("dee", method: "GET", prefix: "/api/v1/boxes").count == 1)
    }

    // MARK: - News, by the server's word

    @Test("What the server says the member has not looked at is news, though this phone listed the conversation for the first time")
    func theServersUnreadIsNews() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation("c-1"), conversation("c-2", agent: "a-2")]
        world.server.unread = ["dee": ["c-1": 2]]
        let flow = makeList(world)
        await flow.load()
        #expect(flow.unread(flow.conversations[0]) == 2)
        #expect(flow.hasNews(flow.conversations[0]))
        #expect(!flow.hasNews(flow.conversations[1]), "nothing unread there")
        #expect(flow.unread(flow.conversations[1]) == 0)

        // Read again: still the server's word — a first listing writes no record of this phone's against it.
        await flow.load()
        #expect(flow.hasNews(flow.conversations[0]))

        // Opened here, a conversation the server counts nothing of: there is no look to tell.
        flow.markOpened(flow.conversations[1])
        try await Task.sleep(for: .milliseconds(80))
        #expect(world.server.asked("dee", prefix: "/api/v1/conversations/c-2/read").isEmpty)
    }

    @Test("Opened here, the server is told, for this member alone: the look reaches the page and the member's other phones")
    func openedHereIsTold() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation("c-1")]
        world.server.unread = ["dee": ["c-1": 2], "roy": ["c-1": 2]]
        let flow = makeList(world)
        await flow.load()
        #expect(flow.hasNews(flow.conversations[0]))
        flow.markOpened(flow.conversations[0])
        #expect(!flow.hasNews(flow.conversations[0]), "read here at once")
        #expect(flow.unread(flow.conversations[0]) == 0)
        try await waitUntil { world.server.unread["dee"]?["c-1"] == 0 }
        #expect(world.server.asked("dee", prefix: readPath) == [readPath], "told once")
        #expect(world.server.unread["roy"]?["c-1"] == 2, "another member's unread is untouched")

        // Roy's phone reads the same conversation: his look, not Dee's.
        let roysPhone = try makeWorld(server: world.server)
        defer { remove(roysPhone) }
        let roys = makeList(roysPhone, member: "roy")
        await roys.load()
        #expect(roys.hasNews(roys.conversations[0]), "Roy has not looked")
        roys.markOpened(roys.conversations[0])
        try await waitUntil { world.server.asked("roy", prefix: self.readPath).count == 1 }
        #expect(world.server.asked("dee", prefix: readPath).count == 1, "Dee's phone is not asked of Roy's look")

        // Dee's phone reads the list again: still read, for her.
        await flow.load()
        #expect(!flow.hasNews(flow.conversations[0]))
    }

    @Test("Looked at on the page or on another phone, it is not news here either: the server's word stands over this phone's own record")
    func readElsewhere() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation("c-1")]
        world.server.unread = ["dee": ["c-1": 1]]
        let flow = makeList(world)
        await flow.load()
        flow.markOpened(flow.conversations[0])
        // The server's record of the look, not its log of it: the two are written one after the
        // other, and the server's word is armed again below.
        try await waitUntil { world.server.unread["dee"]?["c-1"] == 0 }

        // Written in since: news.
        world.server.conversations = [conversation("c-1", updatedAt: "2026-12-01T10:20:00Z")]
        world.server.unread = ["dee": ["c-1": 1]]
        await flow.load()
        #expect(flow.hasNews(flow.conversations[0]))

        // The member looks at it on the page: the server counts nothing unread, and this phone follows.
        world.server.unread = ["dee": ["c-1": 0]]
        world.server.viewed = ["dee": ["c-1": "2026-12-01T10:30:00Z"]]
        await flow.load()
        #expect(!flow.hasNews(flow.conversations[0]), "read there, so read here")
        #expect(flow.openedAt["c-1"] == "2026-12-01T10:20:00Z", "and this phone's own record says so too")

        // It stands the next launch.
        world.server.down = true
        let relaunched = makeList(world)
        await relaunched.load()
        #expect(!relaunched.hasNews(relaunched.conversations[0]))
    }

    @Test("A server from before unread was the server's to keep: this phone's own record decides, and the look is not told to it")
    func anOldServerKeepsThePhonesRecord() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation("c-1", updatedAt: "2026-12-01T10:00:00Z")]
        world.server.unread = ["dee": ["c-1": 1]]
        let flow = makeList(world)
        await flow.load()
        #expect(flow.unread(flow.conversations[0]) == 1)

        // A server that stops keeping unread: its word goes, and this phone's own record decides.
        world.server.keepsUnread = false
        world.server.readRefusal = (404, "api-not-found")
        await flow.load()
        #expect(flow.unread(flow.conversations[0]) == nil, "the server says nothing of it")
        #expect(!flow.hasNews(flow.conversations[0]), "listed for the first time: nothing is new yet")

        world.server.conversations = [conversation("c-1", updatedAt: "2026-12-01T10:05:00Z")]
        await flow.load()
        #expect(flow.hasNews(flow.conversations[0]))
        flow.markOpened(flow.conversations[0])
        #expect(!flow.hasNews(flow.conversations[0]))
        // Not asked: a server that says nothing of unread has no look to be told of.
        try await Task.sleep(for: .milliseconds(80))
        #expect(world.server.asked("dee", prefix: readPath).isEmpty)
    }

    @Test("A server that counts unread but has no look to be told: asked once, then never again, and this phone's own record decides")
    func aLookRefusedOnce() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.readRefusal = (404, "http-404")
        world.server.conversations = [conversation("c-1"), conversation("c-2", agent: "a-2")]
        world.server.unread = ["dee": ["c-1": 1, "c-2": 1]]
        let flow = makeList(world)
        await flow.load()
        #expect(flow.hasNews(flow.conversations[0]) && flow.hasNews(flow.conversations[1]))
        flow.markOpened(flow.conversations[0])
        try await waitUntil { world.server.asked("dee", prefix: readPath).count == 1 }
        // The list still counts it — the look went nowhere — but it was read here.
        await flow.load()
        #expect(!flow.hasNews(flow.conversations[0]))
        flow.markOpened(flow.conversations[1])
        try await Task.sleep(for: .milliseconds(80))
        #expect(world.server.asked("dee", prefix: readPath).count == 1, "not asked again")
        #expect(!flow.hasNews(flow.conversations[1]))
    }

    @Test("A look that did not reach the server is told again when the server next says the conversation unread")
    func toldAgain() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation("c-1")]
        world.server.unread = ["dee": ["c-1": 1]]
        let flow = makeList(world)
        await flow.load()
        world.server.down = true
        flow.markOpened(flow.conversations[0])
        #expect(!flow.hasNews(flow.conversations[0]), "read here, whatever the server was told")
        try await Task.sleep(for: .milliseconds(80))
        #expect(world.server.unread["dee"]?["c-1"] == 1, "the look went nowhere")

        world.server.down = false
        await flow.load()
        #expect(!flow.hasNews(flow.conversations[0]), "still read here")
        try await waitUntil { world.server.unread["dee"]?["c-1"] == 0 }
        #expect(world.server.asked("dee", prefix: readPath).count == 1)
    }

    @Test("What is read in one installation is told to that installation alone; another's unread is not touched")
    func readingStaysInItsInstallation() async throws {
        let world = try makeWorld(twoInstallations: true)
        defer { remove(world) }
        let globex = MembersServer()
        world.server.conversations = [conversation("c-1")]
        world.server.unread = ["dee": ["c-1": 1]]
        globex.conversations = [conversation("g-1")]
        globex.unread = ["dee": ["g-1": 3]]
        let acme = makeList(world)
        let other = ConversationsFlow(
            connectionId: "org-globex", store: world.store, transportProvider: { globex.line("dee") },
            reconnectDelay: { _ in 0 }, refreshDelay: { 0.02 }
        )
        await acme.load()
        await other.load()
        acme.markOpened(acme.conversations[0])
        try await waitUntil { world.server.asked("dee", prefix: readPath).count == 1 }
        #expect(globex.asked("dee", prefix: "/api/v1/conversations/g-1/read").isEmpty)
        #expect(!acme.hasNews(acme.conversations[0]))
        #expect(other.hasNews(other.conversations[0]), "the other installation's conversation is still unread")
        #expect(other.unread(other.conversations[0]) == 3)
    }

    @Test("The device losing access takes the server's word along, as it takes the list")
    func accessRemoved() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation("c-1")]
        world.server.unread = ["dee": ["c-1": 1]]
        world.server.readRefusal = (401, "access-removed")
        let flow = makeList(world)
        await flow.load()
        #expect(flow.unreadSaid == ["c-1": 1])
        flow.markOpened(flow.conversations[0])
        try await waitUntil { flow.phase == .failed(.accessRemoved) }
        #expect(flow.unreadSaid.isEmpty)
    }

    @Test("A conversation gone stops its own look only: the others are still told")
    func aConversationGoneStopsItsOwnLook() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.readRefusal = (404, "api-not-found")
        world.server.conversations = [conversation("c-1"), conversation("c-2", agent: "a-2")]
        world.server.unread = ["dee": ["c-1": 1, "c-2": 1]]
        let flow = makeList(world)
        await flow.load()
        flow.markOpened(flow.conversations[0])
        try await waitUntil { world.server.asked("dee", prefix: readPath).count == 1 }
        try await waitUntil { flow.unread(flow.conversations[0]) == nil }
        #expect(!flow.hasNews(flow.conversations[0]), "looked at here, whatever became of it there")

        // Another conversation: its look is told all the same.
        world.server.readRefusal = nil
        flow.markOpened(flow.conversations[1])
        try await waitUntil { world.server.unread["dee"]?["c-2"] == 0 }
    }

    @Test("What a listing wrote down before is no look: the server's count stands over it, and nothing is told")
    func aListingIsNoLook() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        // The record as the app kept it from before unread was the server's to keep: when each
        // conversation was first listed, opened or not.
        let listed = try #require(world.store.connection(byId: "org-acme"))
        let offline = try #require(try world.store.offlineStore(forConnectionId: "org-acme", underSession: listed.installationSessionID))
        try offline.put(["c-1": "2026-12-01T10:00:00Z"], table: "conversations", key: "opened")
        world.server.conversations = [conversation("c-1")]
        world.server.unread = ["dee": ["c-1": 3]]
        let flow = makeList(world)
        await flow.load()
        #expect(flow.unread(flow.conversations[0]) == 3, "the server's count stands")
        #expect(flow.hasNews(flow.conversations[0]))
        try await Task.sleep(for: .milliseconds(80))
        #expect(world.server.asked("dee", prefix: readPath).isEmpty, "nobody looked, so nothing is told")

        // Looked at now: read here, and told.
        flow.markOpened(flow.conversations[0])
        #expect(!flow.hasNews(flow.conversations[0]))
        try await waitUntil { world.server.unread["dee"]?["c-1"] == 0 }
    }

    @Test("A look is kept across launches: one the server was not told is told when it next counts the conversation unread")
    func aLookIsKept() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation("c-1")]
        world.server.unread = ["dee": ["c-1": 1]]
        let flow = makeList(world)
        await flow.load()
        world.server.down = true
        flow.markOpened(flow.conversations[0])
        try await Task.sleep(for: .milliseconds(80))
        world.server.down = false

        // The next launch: still read here, and the server is told at last.
        let relaunched = makeList(world)
        await relaunched.load()
        #expect(!relaunched.hasNews(relaunched.conversations[0]))
        try await waitUntil { world.server.unread["dee"]?["c-1"] == 0 }
    }

    @Test("What the server said is kept: a launch with nothing to reach still knows what is news and what was looked at")
    func whatWasSaidIsKept() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation("c-1"), conversation("c-2", agent: "a-2")]
        world.server.unread = ["dee": ["c-1": 1, "c-2": 0]]
        let flow = makeList(world)
        await flow.load()
        flow.markOpened(flow.conversations[0])
        try await waitUntil { world.server.unread["dee"]?["c-1"] == 0 }

        // Written in since, in a conversation never opened here.
        world.server.conversations[1] = conversation("c-2", agent: "a-2", updatedAt: "2026-12-01T10:20:00Z")
        world.server.unread = ["dee": ["c-1": 0, "c-2": 1]]
        await flow.load()
        #expect(flow.hasNews(flow.conversations[1]))

        // The next launch, with nothing to reach.
        world.server.down = true
        let relaunched = makeList(world)
        await relaunched.load()
        #expect(relaunched.hasNews(relaunched.conversations[1]), "still news")
        #expect(relaunched.unread(relaunched.conversations[1]) == 1)
        #expect(!relaunched.hasNews(relaunched.conversations[0]), "and what was looked at is still read")
    }

    @Test("One look under way at a time to a conversation: one asked for meanwhile goes after it")
    func oneLookAtATime() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation("c-1")]
        world.server.unread = ["dee": ["c-1": 1]]
        let gate = ChatGate()
        world.server.holdNextRead = gate
        let flow = makeList(world)
        await flow.load()
        flow.markOpened(flow.conversations[0])
        // The server took the look; its answer is held.
        try await waitUntil { world.server.unread["dee"]?["c-1"] == 0 }

        // Written in since, and looked at again, while that answer is still on its way.
        world.server.conversations = [conversation("c-1", updatedAt: "2026-12-01T10:20:00Z")]
        world.server.unread = ["dee": ["c-1": 1]]
        await flow.load()
        #expect(flow.hasNews(flow.conversations[0]))
        flow.markOpened(flow.conversations[0])
        try await Task.sleep(for: .milliseconds(80))
        #expect(world.server.asked("dee", prefix: readPath).count == 1, "the second waits for the first")

        await gate.release()
        try await waitUntil { world.server.asked("dee", prefix: readPath).count == 2 }
        try await waitUntil { world.server.unread["dee"]?["c-1"] == 0 }
        #expect(!flow.hasNews(flow.conversations[0]))
    }

    @Test("Boxes read under a sign-in that was replaced are written into none of the replacement's cache")
    func aStaleRosterKeepsNoBoxes() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.agents = [agent("a-1", box: "box-dee", boxName: "Dee's sandbox")]
        world.server.boxes = [try box("box-dee", "Dee's sandbox")]
        let stale = makeRoster(world)
        await stale.load()
        let listed = try #require(world.store.connection(byId: "org-acme"))
        #expect(try world.store.replaceConnectionSession(
            signedInAgain(listed, connId: "conn-acme-2"), matchingSessionID: listed.installationSessionID
        ))
        world.server.boxes = [try box("box-other", "Somebody else's")]
        await stale.load()
        #expect(stale.heldBoxes?.map(\.id) == ["box-dee"], "it is told nothing since its sign-in was replaced")
        world.server.down = true
        let standing = makeRoster(world)
        await standing.load()
        #expect(standing.heldBoxIds == ["box-dee"], "what was kept before the sign-in was replaced")
    }

    @Test("A list read under a sign-in that was replaced tells no look to the server")
    func aStaleListTellsNoLook() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation("c-1")]
        world.server.unread = ["dee": ["c-1": 1]]
        let stale = makeList(world)
        await stale.load()
        let listed = try #require(world.store.connection(byId: "org-acme"))
        #expect(try world.store.replaceConnectionSession(
            signedInAgain(listed, connId: "conn-acme-2"), matchingSessionID: listed.installationSessionID
        ))
        stale.markOpened(stale.conversations[0])
        try await Task.sleep(for: .milliseconds(80))
        #expect(world.server.asked("dee", prefix: readPath).isEmpty)
    }

    @Test("The device's access removed, as the session throws it at the boxes, takes them along")
    func accessRemovedThrownAtTheBoxes() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.agents = [agent("a-1", box: "box-dee", boxName: "Dee's sandbox")]
        world.server.boxes = [try box("box-dee", "Dee's sandbox")]
        let roster = makeRoster(world)
        await roster.load()
        #expect(roster.heldBoxIds == ["box-dee"])
        world.server.boxesThrow = DeviceSessionError.accessRemoved
        await roster.load()
        #expect(roster.phase == .failed(.accessRemoved))
        #expect(roster.lastProblem == .accessRemoved, "and nothing asked after it says otherwise")
        #expect(roster.heldBoxIds == nil)
        #expect(roster.cachedBoxes() == nil, "and nothing of it is kept")
        #expect(world.server.asked("dee", method: "GET", prefix: "/api/v1/work").count == 1, "the reading ends there")
    }

    @Test("A conversation on a page behind the first is known by the server's word too")
    func aPageBehind() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation("c-1")]
        world.server.conversationCursor = "page-2"
        world.server.conversationsBehind = [conversation("c-2", agent: "a-2")]
        world.server.unread = ["dee": ["c-1": 0, "c-2": 3]]
        let flow = makeList(world)
        await flow.load()
        #expect(flow.unread(flow.conversations[0]) == 0)
        #expect(flow.nextCursor == "page-2")
        await flow.loadMore()
        #expect(flow.conversations.map(\.id) == ["c-1", "c-2"])
        #expect(flow.unread(flow.conversations[1]) == 3)
        #expect(flow.hasNews(flow.conversations[1]))
    }

    @Test("A conversation gone takes the server's word along, as it takes the record")
    func aDeletedConversationTakesTheWord() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation("c-1")]
        world.server.unread = ["dee": ["c-1": 1]]
        let flow = makeList(world)
        await flow.load()
        #expect(flow.unreadSaid == ["c-1": 1])
        flow.apply(ChangeRecord(
            seq: 2, at: "2026-12-01T11:00:00Z", type: .known(.conversation), id: "c-1", op: .known(.delete)
        ))
        #expect(flow.unreadSaid.isEmpty)
    }

    @Test("The device losing access takes the boxes held along, as it takes the agents")
    func accessRemovedBoxes() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.agents = [agent("a-1", box: "box-dee", boxName: "Dee's sandbox")]
        world.server.boxes = [try box("box-dee", "Dee's sandbox")]
        let roster = makeRoster(world)
        await roster.load()
        #expect(roster.heldBoxIds == ["box-dee"])
        world.server.boxesRefusal = (401, "access-removed")
        await roster.load()
        #expect(roster.phase == .failed(.accessRemoved))
        #expect(roster.lastProblem == .accessRemoved)
        #expect(roster.heldBoxIds == nil)
        #expect(roster.cachedBoxes() == nil, "and nothing of it is kept")
        #expect(world.server.asked("dee", method: "GET", prefix: "/api/v1/work").count == 1, "the reading ends there")
    }

    // MARK: - Who said it

    @Test("What was sent from this phone is known here by its ids — after a relaunch too")
    func sentFromHere() async throws {
        let world = try makeChatWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeConversation(world)
        await flow.load()
        let sent = await flow.send("Ship it?")
        #expect(sent == nil)
        let record = Message(id: "m-1", conversationId: "c-1", kind: .known(.person), text: "Ship it?", sentIds: ["m-1"])
        #expect(flow.wasSentFromHere(flow.echoes[0]), "before the record has it")
        #expect(flow.wasSentFromHere(record))

        // By the id the client sent under, as the record may carry it.
        let post = try #require(world.server.answers("POST", "/api/v1/conversations/c-1/messages").first)
        let body = try JSONDecoder().decode(SendMessage.self, from: try #require(post.body))
        let byClientID = Message(id: "m-2", conversationId: "c-1", kind: .known(.person), text: "Ship it?", sentIds: [body.clientMessageId])
        #expect(flow.wasSentFromHere(byClientID))

        // The next launch knows it still.
        let relaunched = makeConversation(world)
        await relaunched.load()
        #expect(relaunched.wasSentFromHere(record))
        #expect(relaunched.wasSentFromHere(byClientID))
    }

    @Test("Another member's words are not this phone's; whose they are is not said")
    func anotherMembersWords() async throws {
        let world = try makeChatWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeConversation(world)
        await flow.load()
        let theirs = said("m-7", .person, text: "Is it shipped?", sentIds: ["m-7"])
        #expect(!flow.wasSentFromHere(theirs))

        #expect(MessageSpeaker.of(theirs, on: .organisation, sentFromHere: false) == .member)
        #expect(MessageSpeaker.of(theirs, on: .organisation, sentFromHere: true) == .me, "known to be from here by its ids")
        #expect(MessageSpeaker.of(theirs, on: .personalMac, sentFromHere: false) == .me, "a personal installation has one Owner")
    }

    @Test("Words from an outside chat say which chat, in either kind of installation")
    func wordsFromAChat() {
        let fromChat = said("m-8", .person, text: "Any news?", from: "dingtalk")
        #expect(MessageSpeaker.of(fromChat, on: .organisation, sentFromHere: false) == .personIn("dingtalk"))
        #expect(MessageSpeaker.of(fromChat, on: .personalMac, sentFromHere: false) == .personIn("dingtalk"))
        #expect(MessageSpeaker.of(fromChat, on: .organisation, sentFromHere: true) == .personIn("dingtalk"), "what `from` names stands")
    }

    @Test("Each kind has its speaker: the agent, another agent by name, and nobody for what was not said")
    func speakers() {
        #expect(MessageSpeaker.of(said("m-1", .agent, text: "Done."), on: .organisation, sentFromHere: false) == .agent)
        #expect(MessageSpeaker.of(said("m-2", .teammate, text: "On it.", from: "Iris"), on: .organisation, sentFromHere: false) == .teammate("Iris"))
        #expect(MessageSpeaker.of(said("m-3", .teammate, text: "On it."), on: .organisation, sentFromHere: false) == .teammate(""))
        for kind in [Message.Kind.notice, .status, .steps] {
            #expect(MessageSpeaker.of(said("m-4", kind, text: "A turn started"), on: .organisation, sentFromHere: false) == .unsaid)
        }
        #expect(MessageSpeaker.of(Message(id: "m-5", conversationId: "c-1", kind: .other("unknown"), text: "Something new"), on: .organisation, sentFromHere: false) == .unsaid)
    }

    @Test("One installation's sends are not another's: the same ids in another installation are not this phone's there")
    func sendsStayInTheirInstallation() async throws {
        let world = try makeChatWorld(twoInstallations: true)
        defer { try? FileManager.default.removeItem(at: world.root) }
        let acme = ConversationFlow(
            connectionId: "org-acme", conversationId: "c-1", canWrite: true, store: world.store,
            transportProvider: { world.server as any StreamingTransport }, reconnectDelay: { _ in 0 }
        )
        await acme.load()
        let sent = await acme.send("Ship it?")
        #expect(sent == nil)

        // Another installation's record holds a message with the same ids: not this phone's there.
        world.server.messages["g-1"] = [Message(id: "m-1", conversationId: "g-1", kind: .known(.person), text: "Ship it?", sentIds: ["m-1"])]
        let globex = ConversationFlow(
            connectionId: "org-globex", conversationId: "g-1", canWrite: true, store: world.store,
            transportProvider: { world.server as any StreamingTransport }, reconnectDelay: { _ in 0 }
        )
        await globex.load()
        #expect(globex.wasSentFromHere(try #require(globex.messages.first)) == false)
    }

    @Test("What was sent in one conversation is not known as sent in another")
    func sendsStayInTheirConversation() async throws {
        let world = try makeChatWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let first = makeConversation(world)
        await first.load()
        let sent = await first.send("Ship it?")
        #expect(sent == nil)
        world.server.messages["c-2"] = [Message(
            id: "m-9", conversationId: "c-2", kind: .known(.person), text: "Ship it?", sentIds: ["m-1"]
        )]
        let other = ConversationFlow(
            connectionId: "org-acme", conversationId: "c-2", canWrite: true, store: world.store,
            transportProvider: { world.server as any StreamingTransport }, reconnectDelay: { _ in 0 }
        )
        await other.load()
        #expect(!other.wasSentFromHere(try #require(other.messages.first)))
    }

    // MARK: - The conversation's own flow

    private struct ChatWorld {
        let server: ChatServer
        let store: InstallationStore
        let root: URL
    }

    private func makeChatWorld(twoInstallations: Bool = false) throws -> ChatWorld {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        try store.addConnection(Self.acme)
        if twoInstallations {
            try store.addConnection(InstallationConnection(
                id: "org-globex", connId: "conn-globex", kind: .organisation,
                displayName: "Globex", serverOriginOrRelayURL: "https://globex.example"
            ))
        }
        return ChatWorld(server: ChatServer(), store: store, root: root)
    }

    private func makeConversation(_ world: ChatWorld) -> ConversationFlow {
        ConversationFlow(
            connectionId: "org-acme", conversationId: "c-1", canWrite: true, store: world.store,
            transportProvider: { world.server as any StreamingTransport }, reconnectDelay: { _ in 0 },
            now: { Date(timeIntervalSince1970: 1_795_856_400) }
        )
    }
}
