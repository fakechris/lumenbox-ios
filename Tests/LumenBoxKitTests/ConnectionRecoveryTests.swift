import Foundation
import Security
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxSecurity
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// The Keychain as a phone keeps it before its first unlock after a restart: nothing can be read,
/// and nothing written either, until it is unlocked.
private final class UnreadableKeychain: KeychainStoreProtocol, @unchecked Sendable {
    private let base = InMemoryKeychainStore()
    private let lock = NSLock()
    private var unreadable = false

    var isUnreadable: Bool {
        get { lock.withLock { unreadable } }
        set { lock.withLock { unreadable = newValue } }
    }

    private func check() throws {
        try lock.withLock {
            if unreadable { throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed)) }
        }
    }

    func write(namespace: String, key: String, data: Data) throws {
        try check()
        try base.write(namespace: namespace, key: key, data: data)
    }

    func read(namespace: String, key: String) throws -> Data? {
        try check()
        return try base.read(namespace: namespace, key: key)
    }

    func deleteNamespace(_ namespace: String) throws {
        try check()
        try base.deleteNamespace(namespace)
    }

    func deleteAll() throws {
        try check()
        try base.deleteAll()
    }

    func entries(namespace: String) -> [String: Data] {
        base.entries(namespace: namespace)
    }
}

/// The same installation, as a sign-in made again enters it: everything as it was, under a session
/// of its own.
private func signedInAgain(_ connection: InstallationConnection) -> InstallationConnection {
    InstallationConnection(
        id: connection.id, connId: connection.connId, kind: connection.kind,
        displayName: connection.displayName, serverOriginOrRelayURL: connection.serverOriginOrRelayURL
    )
}

/// One organisation installation, its keychain, its cache directory and the server's `/api/v1`.
private struct SimpleWorld {
    let server: ChatServer
    let store: InstallationStore
    let keychain: UnreadableKeychain
    let root: URL
}

private func makeWorld() throws -> SimpleWorld {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let keychain = UnreadableKeychain()
    let store = try InstallationStore(keychain: keychain, rootDirectory: root)
    try store.addConnection(InstallationConnection(
        id: "org-acme", connId: "conn-acme", kind: .organisation,
        displayName: "Acme", serverOriginOrRelayURL: "https://box.example.net"
    ))
    return SimpleWorld(server: ChatServer(), store: store, keychain: keychain, root: root)
}

/// The app relaunched: a store of its own, which takes the connection's key from the Keychain again
/// — and can not, while the Keychain answers nothing.
private func relaunchedStore(_ world: SimpleWorld) throws -> InstallationStore {
    try InstallationStore(keychain: world.keychain, rootDirectory: world.root)
}

private func remove(_ world: SimpleWorld) {
    try? FileManager.default.removeItem(at: world.root)
}

@MainActor
private func makeFlow(store: InstallationStore, over server: ChatServer) -> ConversationFlow {
    ConversationFlow(
        connectionId: "org-acme", conversationId: "c-1", canWrite: true, store: store,
        transportProvider: { server as any StreamingTransport }, reconnectDelay: { _ in 0 }
    )
}

@MainActor
private func makeFlow(_ world: SimpleWorld) -> ConversationFlow {
    makeFlow(store: world.store, over: world.server)
}

@MainActor
private func makeListFlow(_ world: SimpleWorld) -> ConversationsFlow {
    let server = world.server
    return ConversationsFlow(
        connectionId: "org-acme", store: world.store, transportProvider: { server as any StreamingTransport },
        reconnectDelay: { _ in 0 }, refreshDelay: { 0.02 }
    )
}

@MainActor
private func makeListFlow(store: InstallationStore, over server: ChatServer) -> ConversationsFlow {
    ConversationsFlow(
        connectionId: "org-acme", store: store, transportProvider: { server as any StreamingTransport },
        reconnectDelay: { _ in 0 }, refreshDelay: { 0.02 }
    )
}

private func offline(_ world: SimpleWorld) throws -> ConnectionOfflineStore {
    try world.store.offlineStore(forConnectionId: "org-acme")
}

/// The conversation, with something written in it a day after the others.
private func later(_ id: String) -> Conversation {
    Conversation(
        id: id, agentId: "ag-1", agentName: "Ada", kind: .known(.main), title: id,
        updatedAt: "2026-12-02T11:00:00Z", running: false, canWrite: true, unreadSentIds: nil
    )
}

private var messagesPath: String { "/api/v1/conversations/c-1/messages" }

private var modelNotConfigured: InstallationProblem {
    .refused(code: "model-not-configured", message: "refused for the test", status: 409)
}

/// How many times a proof was asked of the person.
private final class ProofAsks: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func note() { lock.withLock { count += 1 } }
    var times: Int { lock.withLock { count } }
}

/// An approval that asks for the person's proof.
private func stepUpApproval(_ id: String) -> InboxItem {
    InboxItem(
        id: "approval:\(id)", kind: .known(.approval), title: "Allow git push", detail: "git push origin main",
        decision: true, actions: [.known(.allow), .known(.deny)], stepUpRequired: true,
        approval: InboxApproval(
            id: id, description: "git push origin main", scopes: [.known(.once), .known(.session)],
            requestedAt: "2026-12-01T11:00:00Z"
        )
    )
}

/// A server whose certificate the phone will not vouch for — an organisation's own root not
/// trusted yet, a portal in the way — for its first `refusals` streams.
private final class UntrustedFirst: StreamingTransport, @unchecked Sendable {
    private let downstream: any StreamingTransport
    private let lock = NSLock()
    private var left: Int
    private var refused = 0

    init(_ downstream: any StreamingTransport, refusals: Int) {
        self.downstream = downstream
        left = refusals
    }

    var refusalsMade: Int { lock.withLock { refused } }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        try await downstream.send(request)
    }

    func openEvents(_ request: TransportRequest) async throws -> any ServerEventStream {
        let refuse = lock.withLock {
            guard left > 0 else { return false }
            left -= 1
            refused += 1
            return true
        }
        if refuse { throw URLError(.serverCertificateUntrusted) }
        return try await downstream.openEvents(request)
    }
}

/// `/api/v1/agents` with one agent, and an empty page for anything else.
private final class OneAgentServer: APITransport, @unchecked Sendable {
    private let agents = (try? JSONEncoder().encode(AgentPage(
        items: [Agent(
            id: "a-1", name: "A-1", title: nil, boxId: "box", boxName: "Box", teams: [],
            status: .known(.idle), isHome: false
        )]
    ))) ?? Data()
    private let nothing = Data("{\"items\":[],\"nextCursor\":null}".utf8)

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        TransportResponse(
            statusCode: 200, headers: ["content-type": "application/json"],
            body: request.path.hasPrefix("/api/v1/agents") ? agents : nothing
        )
    }
}

/// A connection whose session was replaced — the person signed in again, or someone else did —
/// while what was made under the old one still runs (`INV-2994`). The old is given nothing of the
/// new: it writes into neither its queue nor its cache, and sends nothing of its own with it.
@Suite("What was made under a sign-in that was replaced", .timeLimit(.minutes(2)))
@MainActor
struct SessionIsolationTests {
    private func conversationFlow(_ world: World, over server: ChatServer) -> ConversationFlow {
        ConversationFlow(
            connectionId: World.installation.id, conversationId: "c-1", canWrite: true, store: world.store,
            transportProvider: { server as any StreamingTransport }, reconnectDelay: { _ in 0 }
        )
    }

    private func listFlow(_ world: World, over server: ChatServer) -> ConversationsFlow {
        ConversationsFlow(
            connectionId: World.installation.id, store: world.store,
            transportProvider: { server as any StreamingTransport }, reconnectDelay: { _ in 0 }, refreshDelay: { 0.02 }
        )
    }

    private func inboxFlow(_ world: World, over server: ChatServer) -> InboxFlow {
        InboxFlow(
            connectionId: World.installation.id, store: world.store,
            transportProvider: { server as any APITransport }, deviceId: { "dev_1" }, signer: nil
        )
    }

    private func boardFlow(_ world: World, over server: ChatServer) -> BoardFlow {
        BoardFlow(connectionId: World.installation.id, store: world.store, transportProvider: { server as any APITransport })
    }

    private func rosterFlow(_ world: World, over server: OneAgentServer) -> RosterFlow {
        RosterFlow(connectionId: World.installation.id, store: world.store, transportProvider: { server })
    }

    /// The installation's session replaced: by the same person signing in again (the cache and its
    /// key kept), or by another person (the cache destroyed, another key, another session).
    private func replaceSession(of world: World, asAnotherPerson: Bool) throws {
        let replacement = signedInAgain(World.installation)
        if asAnotherPerson {
            #expect(try world.store.wipeConnection(id: World.installation.id, matchingInstallation: World.installation))
            try world.store.addConnection(replacement)
        } else {
            #expect(try world.store.replaceConnectionSession(
                replacement, matchingSessionID: World.installation.installationSessionID
            ))
        }
    }

    @Test("A connection's store is given under the session it is asked for, and under none other once the session is replaced")
    func aStoreIsGivenUnderItsOwnSessionOnly() throws {
        let world = try makeWorld()
        defer { remove(world) }
        let listed = try #require(world.store.connection(byId: "org-acme"))
        let offline = try #require(try world.store.offlineStore(forConnectionId: "org-acme", underSession: listed.installationSessionID))
        #expect(try offline.pendingOutboundActions().isEmpty)

        let replacement = signedInAgain(listed)
        #expect(try world.store.replaceConnectionSession(replacement, matchingSessionID: listed.installationSessionID))
        #expect(try world.store.offlineStore(forConnectionId: "org-acme", underSession: listed.installationSessionID) == nil, "the session that was is given nothing")
        #expect(try world.store.offlineStore(forConnectionId: "org-acme", underSession: replacement.installationSessionID) != nil, "the one that stands is")
    }

    @Test("A connection no longer listed is given no store, though its key is still kept: a legacy one, with no session of its own, too")
    func aConnectionNoLongerListedIsGivenNoStore() throws {
        let world = try makeWorld()
        defer { remove(world) }
        try world.store.addConnection(InstallationConnection(
            id: "old-org", connId: "c-old", kind: .organisation, displayName: "Old",
            serverOriginOrRelayURL: "https://old.example.net", installationSessionID: nil
        ))
        #expect(try world.store.offlineStore(forConnectionId: "old-org") != nil, "its key is kept")
        #expect(!OfflineStoreOfSession(store: world.store, connectionId: "old-org").isReplaced, "listed as it is, it stands")

        // The list is started over, as when it cannot be read at a launch; the Keychain keeps the key.
        let listless = try InstallationStore(
            keychain: world.keychain, rootDirectory: world.root.appendingPathComponent("elsewhere", isDirectory: true)
        )
        #expect(try listless.offlineStore(forConnectionId: "old-org", underSession: nil) == nil, "nothing is opened for what is no longer an installation")
        #expect(OfflineStoreOfSession(store: listless, connectionId: "old-org").isReplaced, "and what was made under it says so")
    }

    @Test("An answer whose proof is asked under a sign-in that is replaced meanwhile is queued nowhere")
    func anAnswerIsQueuedNowhereOnceItsSignInIsReplaced() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        _ = try await world.signIn(through: world.session())
        let chat = ChatServer()
        chat.inbox = [stepUpApproval("i-1")]
        // The proof waits, as the system's prompt does while the person answers it.
        let held = ChatGate()
        let signer = BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "iphone-15.stepup", biometricGate: { _ in await held.wait() }))
        let old = InboxFlow(
            connectionId: World.installation.id, store: world.store,
            transportProvider: { chat as any APITransport }, deviceId: { "dev_1" }, signer: signer
        )
        await old.load()
        let item = try #require(old.items.first)

        let answering = Task { await old.allow(item, scope: .once, prompt: "Allow") }
        try await held.waitUntilArrived(within: .seconds(5))
        try replaceSession(of: world, asAnotherPerson: false)
        await held.release()

        #expect(await answering.value == .notAllowedHere)
        let offline = try world.store.offlineStore(forConnectionId: World.installation.id)
        #expect(try offline.pendingOutboundActions().isEmpty, "the proof was for a sign-in that was replaced: nothing is queued for the one that stands")
    }

    @Test("An inbox under a sign-in that was replaced asks the person for no proof")
    func aStaleInboxAsksForNoProof() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        _ = try await world.signIn(through: world.session())
        let chat = ChatServer()
        chat.inbox = [stepUpApproval("i-1")]
        let asks = ProofAsks()
        let signer = BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "iphone-15.stepup", biometricGate: { _ in asks.note() }))
        let old = InboxFlow(
            connectionId: World.installation.id, store: world.store,
            transportProvider: { chat as any APITransport }, deviceId: { "dev_1" }, signer: signer
        )
        await old.load()
        let item = try #require(old.items.first)
        try replaceSession(of: world, asAnotherPerson: false)

        #expect(await old.allow(item, scope: .once, prompt: "Allow") == .notAllowedHere)
        #expect(asks.times == 0, "nothing is asked of the person for a sign-in that was replaced")
    }

    @Test("A conversation opened under a sign-in that was replaced queues nothing into the replacement, and says why")
    func aStaleConversationFlowQueuesNothing() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        _ = try await world.signIn(through: world.session())
        let chat = ChatServer()
        // Its way to the server is the sign-in's own, which went with the sign-in.
        let old = ConversationFlow(
            connectionId: World.installation.id, conversationId: "c-1", canWrite: true, store: world.store,
            transportProvider: { throw DeviceSessionError.signInRequired }
        )
        try replaceSession(of: world, asAnotherPerson: false)

        #expect(await old.send("One") == .notSignedIn, "said, as a sign-in asked for again is")
        let offline = try world.store.offlineStore(forConnectionId: World.installation.id)
        #expect(try offline.pendingOutboundActions().isEmpty, "nothing of it waits in the replacement's queue")
        #expect(KeptMessages.all(in: offline).isEmpty, "and nothing is kept for it")
        #expect(old.pending.isEmpty, "nothing is shown as sent from a conversation no longer this sign-in's")

        // The conversation as the replacement opens it sends as ever.
        let current = conversationFlow(world, over: chat)
        await current.load()
        #expect(await current.send("Two") == nil)
        #expect(chat.answers("POST", messagesPath).count == 1)
    }

    @Test("A conversation opened under a sign-in that was replaced sends nothing of what waits for the replacement")
    func aStaleConversationFlowSendsNothing() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        _ = try await world.signIn(through: world.session())
        let chat = ChatServer()
        let old = conversationFlow(world, over: chat)
        await old.load()
        chat.down = true
        await old.send("One")
        chat.down = false
        let asked = chat.answers("POST", messagesPath).count
        try replaceSession(of: world, asAnotherPerson: false)

        await old.flush()
        #expect(chat.answers("POST", messagesPath).count == asked, "asked nothing of the replacement's")

        // The replacement's own conversation finds it, and sends it once.
        let current = conversationFlow(world, over: chat)
        await current.load()
        #expect(chat.answers("POST", messagesPath).count == asked + 1)
        #expect(current.pending.isEmpty)
    }

    @Test("A conversation the replaced list opens later is given nothing of what waits for the replacement")
    func aConversationOfAStaleListSendsNothing() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        _ = try await world.signIn(through: world.session())
        let chat = ChatServer()
        let offline = try world.store.offlineStore(forConnectionId: World.installation.id)
        _ = try offline.enqueueOutboundAction(OutboundActionDraft(
            idempotencyKey: "msg_1", clientMessageId: "msg_1", kind: "message",
            path: messagesPath, payloadJSON: "{\"clientMessageId\":\"msg_1\",\"text\":\"One\"}",
            enqueuedAtEpochMillis: 1
        ))
        let old = listFlow(world, over: chat)
        try replaceSession(of: world, asAnotherPerson: false)

        // The list loads, and sends what waited through its conversations — this one opened now.
        await old.load()
        #expect(chat.answers("POST", messagesPath).isEmpty, "asked nothing of the replacement's")
        #expect(old.conversation("c-1").pending.isEmpty, "and the conversation it opened is shown nothing of it")
    }

    @Test("A list read under a sign-in that was replaced is written into neither replacement's cache: not the same person's, nor another person's")
    func aStaleListRemembersNothing() async throws {
        try await nothingRemembered(asAnotherPerson: false)
        try await nothingRemembered(asAnotherPerson: true)
    }

    @MainActor
    private func nothingRemembered(asAnotherPerson: Bool) async throws {
        let world = try World.make()
        defer { world.cleanup() }
        _ = try await world.signIn(through: world.session())
        let chat = ChatServer()
        chat.conversations = [conversation(id: "c-1", title: "From before the sign-in was replaced")]
        let old = listFlow(world, over: chat)
        try replaceSession(of: world, asAnotherPerson: asAnotherPerson)

        await old.load()
        #expect(old.conversations.map(\.id) == ["c-1"], "it read the list — and wrote none of it down")
        #expect(listFlow(world, over: chat).cachedConversations().isEmpty, "nothing of it is in the replacement's cache")
    }

    @Test("An inbox read under a sign-in that was replaced is written into none of the replacement's cache")
    func aStaleInboxCachesNothing() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        _ = try await world.signIn(through: world.session())
        let chat = ChatServer()
        chat.inbox = [inboxItem("i-1", title: "From before the sign-in was replaced")]
        let old = inboxFlow(world, over: chat)
        try replaceSession(of: world, asAnotherPerson: true)

        await old.load()
        #expect(old.items.map(\.id) == ["approval:i-1"], "it read the inbox — and wrote none of it down")
        #expect(inboxFlow(world, over: chat).cachedItems().isEmpty)
    }

    @Test("A board read under a sign-in that was replaced is written into none of the replacement's cache")
    func aStaleBoardCachesNothing() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        _ = try await world.signIn(through: world.session())
        let chat = ChatServer()
        let running = work("w-1", title: "From before the sign-in was replaced")
        chat.board = Board(columns: [BoardColumn(id: .known(.doing), title: "In progress", total: 1, cards: [running])])
        chat.work = [running]
        let old = boardFlow(world, over: chat)
        try replaceSession(of: world, asAnotherPerson: true)

        await old.load()
        #expect(old.work.map(\.id) == ["w-1"], "it read the board — and wrote none of it down")
        let current = boardFlow(world, over: chat)
        #expect(current.cachedBoard() == nil)
        #expect(current.cachedWork().isEmpty)
    }

    @Test("A roster read under a sign-in that was replaced is written into none of the replacement's cache")
    func aStaleRosterCachesNothing() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        _ = try await world.signIn(through: world.session())
        let server = OneAgentServer()
        let old = rosterFlow(world, over: server)
        try replaceSession(of: world, asAnotherPerson: true)

        await old.load()
        #expect(old.agents.map(\.id) == ["a-1"], "it read the agents — and wrote none of it down")
        #expect(rosterFlow(world, over: server).cachedAgents().isEmpty)
    }
}

/// A Keychain that answers nothing just now — a phone that has not been unlocked since it
/// restarted — is a pause, not an ending (`INV-2994`): no pairing and no sign-in is cleared for it,
/// and the queue and the stream go on once it answers.
@Suite("A keychain that cannot be read just now", .timeLimit(.minutes(2)))
@MainActor
struct UnreadableKeychainTests {
    @Test("Launched while the Keychain answers nothing, a sign-in is neither found nor ended: nothing is cleared, and the next call finds it")
    func restoreOnAnUnreadableKeychain() async throws {
        let keychain = UnreadableKeychain()
        let world = try World.make(keychain: keychain, entries: { keychain.entries(namespace: $0) })
        defer { world.cleanup() }
        _ = try await world.signIn(through: world.session())
        let cache = try world.cacheSomething()
        let entries = world.entries(of: world.namespace)
        #expect(entries["refreshToken"] != nil)

        // The phone restarted and has not been unlocked: as the app is relaunched.
        keychain.isUnreadable = true
        let relaunchedStore = try InstallationStore(keychain: keychain, rootDirectory: world.root)
        let relaunched = DeviceSession(
            connectionId: World.installation.id, transport: world.server, keychain: keychain,
            store: relaunchedStore, lockFileURL: world.lockURL, installation: World.installation
        )
        #expect(await relaunched.restore() == false)
        #expect(await relaunched.state == .signedOut, "not known to be signed in — and not ended either")
        #expect(keychain.entries(namespace: world.namespace) == entries, "nothing was cleared")
        #expect(relaunchedStore.connection(byId: World.installation.id) == World.installation)
        #expect(FileManager.default.fileExists(atPath: cache.path), "nor the cache")

        // Unlocked: the first call finds the sign-in where it was kept.
        keychain.isUnreadable = false
        _ = try await relaunched.accessToken()
        #expect(await relaunched.state == .signedIn(deviceId: "dev_1", me: nil))
    }

    @Test("A pairing link opened again while its sign-in stands changes nothing: the code is the server's to refuse, and the sign-in, its cache and its list entry stay")
    func aPairingLinkOpenedAgain() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let offer = try OrganisationPairingOffer.parse("lumenbox://pair#server=https%3A%2F%2Forg.example.test&code=pair-code-1")
        let first = world.session()
        _ = try await first.completePairing(offer, deviceName: "Dee's iPad", stepUp: nil)
        let cache = try world.cacheSomething()
        let entries = world.entries(of: world.namespace)
        let listed = world.store.connection(byId: World.installation.id)

        // The same link, opened once more.
        let again = world.session()
        var refused = false
        do {
            _ = try await again.completePairing(offer, deviceName: "Dee's iPad", stepUp: nil)
        } catch {
            refused = true
        }
        #expect(refused)
        #expect(await again.state == .signedOut)
        #expect(world.entries(of: world.namespace) == entries, "the sign-in's credential is as it was")
        #expect(world.store.connection(byId: World.installation.id) == listed)
        #expect(FileManager.default.fileExists(atPath: cache.path))
        let token = try await first.accessToken()
        #expect(!token.isEmpty, "and the sign-in still works")
    }

    @Test("Relaunched while the Keychain answers nothing, a queue that cannot be opened is not asked of, and goes on once it can be")
    func theQueueGoesOn() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        let first = makeFlow(world)
        await first.load()
        world.server.down = true
        await first.send("One")
        world.server.down = false
        let asked = world.server.answers("POST", messagesPath).count

        world.keychain.isUnreadable = true
        let relaunched = makeFlow(store: try relaunchedStore(world), over: world.server)
        await relaunched.load()
        #expect(world.server.answers("POST", messagesPath).count == asked, "nothing is asked of a queue that cannot be opened")

        world.keychain.isUnreadable = false
        await relaunched.flush()
        #expect(world.server.answers("POST", messagesPath).count == asked + 1, "and it goes on from where it was")
    }

    @Test("Opened while the Keychain answers nothing, a conversation finds what waited in it once it can be read, shows it, and sends it once")
    func whatWaitedIsFoundAgain() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        let first = makeFlow(world)
        await first.load()
        world.server.down = true
        await first.send("One")
        world.server.down = false

        // A relaunch while the Keychain answers nothing: nothing can be read — and nothing is let go of.
        world.keychain.isUnreadable = true
        let relaunched = makeFlow(store: try relaunchedStore(world), over: world.server)
        #expect(relaunched.pending.isEmpty)
        world.keychain.isUnreadable = false

        // Still no line: what waited is shown as waiting.
        world.server.down = true
        await relaunched.load()
        #expect(relaunched.pending.map(\.text) == ["One"], "found once the queue can be read")
        #expect(relaunched.pending.map(\.state) == [.queued])
        #expect(relaunched.queued == 1, "counted as waiting")
        let askedWithoutALine = world.server.answers("POST", messagesPath).count

        world.server.down = false
        await relaunched.flush()
        #expect(world.server.answers("POST", messagesPath).count == askedWithoutALine + 1, "sent once")
        #expect(relaunched.pending.isEmpty)
    }

    @Test("The first send after the store can be read again is shown once, with what waited before it")
    func theFirstSendAfterwardsIsShownOnce() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        let first = makeFlow(world)
        await first.load()
        world.server.down = true
        await first.send("One")
        world.server.down = false

        world.keychain.isUnreadable = true
        let relaunched = makeFlow(store: try relaunchedStore(world), over: world.server)
        world.keychain.isUnreadable = false

        // Both refused for good: both stay to be seen, the older first, each once.
        world.server.refusalForAnswers = (409, "model-not-configured")
        #expect(await relaunched.send("Two") == modelNotConfigured)
        #expect(relaunched.pending.map(\.text) == ["One", "Two"])
        #expect(relaunched.pending.map(\.state) == [.failed(modelNotConfigured), .failed(modelNotConfigured)])
    }

    @Test("A refusal that comes once the queue can be read again is shown with its words, to be taken back or let go of")
    func aRefusalAfterwardsIsShownWithItsWords() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        let first = makeFlow(world)
        await first.load()
        world.server.down = true
        await first.send("Ship it?")
        world.server.down = false

        world.keychain.isUnreadable = true
        let relaunched = makeFlow(store: try relaunchedStore(world), over: world.server)
        world.keychain.isUnreadable = false
        world.server.refusalForAnswers = (409, "model-not-configured")
        await relaunched.load()

        #expect(relaunched.pending.map(\.text) == ["Ship it?"], "the words are the person's to take back")
        #expect(relaunched.pending.map(\.state) == [.failed(modelNotConfigured)])
        let failed = try #require(relaunched.pending.first)
        #expect(relaunched.letGo(of: failed.id))
        #expect(makeFlow(store: try relaunchedStore(world), over: world.server).pending.isEmpty, "nor found again")
    }

    @Test("Read while what was kept could not be read, a conversation is not said changed again once it can be")
    func readBeforeRestoredStaysRead() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        let first = makeListFlow(world)
        await first.load()
        first.apply(change(1, .conversation, id: "c-1"))
        #expect(first.changed == ["c-1"])

        // Relaunched while the Keychain answers nothing. Over a line that asks no credential, the
        // list is read and the conversation opened: that cannot be written down just now.
        world.keychain.isUnreadable = true
        let relaunched = makeListFlow(store: try relaunchedStore(world), over: world.server)
        await relaunched.load()
        relaunched.markRead("c-1")

        world.keychain.isUnreadable = false
        await relaunched.load()
        #expect(relaunched.changed.isEmpty, "read is read, whatever was kept says")
        let keptChanged = try offline(world).value([String].self, table: "conversations", key: "changed") ?? []
        #expect(keptChanged.isEmpty, "and what is kept says so too")
    }

    @Test("Cleared while what was kept could not be read, where a conversation was opened does not come back with it")
    func clearedBeforeRestoredStaysCleared() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        let first = makeListFlow(world)
        world.server.conversations = [conversation(id: "c-1")]
        await first.load()
        let opened = try #require(first.conversations.first)
        first.markOpened(opened)

        // Relaunched while the Keychain answers nothing; the conversation is deleted meanwhile.
        world.keychain.isUnreadable = true
        let relaunched = makeListFlow(store: try relaunchedStore(world), over: world.server)
        await relaunched.load()
        relaunched.apply(ChangeRecord(
            seq: 2, at: "2026-12-01T11:00:00Z", type: .known(.conversation), id: "c-1", op: .known(.delete)
        ))
        #expect(relaunched.openedAt["c-1"] == nil)

        // Back with more in it; the Keychain answers again.
        world.server.conversations = [later("c-1")]
        world.keychain.isUnreadable = false
        await relaunched.load()
        let back = try #require(relaunched.conversations.first)
        #expect(!relaunched.hasNews(back), "a conversation this phone has no record of counts from where it stands now")
    }

    @Test("Read late, where each conversation was opened does not unmark what was opened since: a conversation opened meanwhile, away when it is read, is news when it is back with more")
    func whereOpenedIsReadWithoutUnmarking() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        let first = makeListFlow(world)
        world.server.conversations = [conversation(id: "c-1")]
        await first.load()
        let earlier = first.openedAt["c-1"]
        #expect(earlier != nil)

        // Relaunched while the Keychain answers nothing. Over a line that asks no credential, the
        // list is read and a conversation opened: that is kept in memory, as it cannot be written.
        world.keychain.isUnreadable = true
        world.server.conversations = [conversation(id: "c-1"), conversation(id: "c-2")]
        let relaunched = makeListFlow(store: try relaunchedStore(world), over: world.server)
        await relaunched.load()
        let opened = try #require(relaunched.conversations.first { $0.id == "c-2" })
        relaunched.markOpened(opened)
        #expect(relaunched.openedAt["c-2"] != nil, "opened now")

        // It leaves the list; the Keychain answers again, and what was kept is read.
        world.server.conversations = [conversation(id: "c-1")]
        world.keychain.isUnreadable = false
        await relaunched.load()
        #expect(relaunched.openedAt["c-2"] != nil, "not unmarked by what was read late")
        #expect(relaunched.openedAt["c-1"] == earlier, "and the earlier launch's word stands")

        // Back, with something written since it was opened: that is news.
        world.server.conversations = [conversation(id: "c-1"), later("c-2")]
        await relaunched.load()
        let back = try #require(relaunched.conversations.first { $0.id == "c-2" })
        #expect(relaunched.hasNews(back))
    }

    @Test("Relaunched while the Keychain answers nothing, the stream is opened from where the ledger was left once it answers, not from the beginning")
    func theStreamIsResumedFromWhereTheLedgerWasLeft() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation(id: "c-1")]
        let first = makeListFlow(world)
        await first.load()
        await first.watch()
        try await waitUntil { world.server.opened.count == 1 }
        let stream = try #require(world.server.opened.last)
        await stream.push(ServerEvent(name: "ready", data: "{}", id: "12"))
        await stream.push(changeEvent(change(13, .message, id: "m-1", conversation: "c-1")))
        try await waitUntil { (try? offline(world).durableSeq()) == 13 }
        first.unwatch()

        // A relaunch while the Keychain answers nothing. The sign-in's way to the server is closed
        // with it: there is no credential to open a stream with.
        world.keychain.isUnreadable = true
        let keychain = world.keychain
        let server = world.server
        let relaunched = ConversationsFlow(
            connectionId: "org-acme", store: try relaunchedStore(world),
            transportProvider: {
                if keychain.isUnreadable { throw DeviceSessionError.signInRequired }
                return server as any StreamingTransport
            },
            reconnectDelay: { _ in 0.01 }, refreshDelay: { 0.02 }
        )
        await relaunched.watch()
        defer { relaunched.unwatch() }
        try await Task.sleep(for: .milliseconds(50))
        #expect(world.server.opened.count == 1, "nothing is opened without a credential")

        world.keychain.isUnreadable = false
        try await waitUntil { world.server.opened.count == 2 }
        let again = try #require(world.server.requests.last { $0.path == "/api/v1/events" })
        #expect(again.headers["last-event-id"] == "13", "from where the ledger was left, read once it can be")
        #expect(relaunched.watching)
    }

    @Test("An events stream whose certificate the phone will not vouch for is asked again, not left for good")
    func anUntrustedStreamIsAskedAgain() async throws {
        let world = try makeWorld()
        defer { remove(world) }
        world.server.conversations = [conversation(id: "c-1")]
        let untrusted = UntrustedFirst(world.server, refusals: 1)
        let flow = ConversationsFlow(
            connectionId: "org-acme", store: world.store, transportProvider: { untrusted },
            reconnectDelay: { _ in 0 }, refreshDelay: { 0.02 }
        )
        await flow.watch()
        defer { flow.unwatch() }
        try await waitUntil { world.server.opened.count == 1 }
        #expect(untrusted.refusalsMade == 1)
        #expect(flow.watching, "trusted meanwhile or not: the list is watched")
    }
}
