import Foundation
import LumenBoxDesktop
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxRelay
@testable import LumenBoxSecurity
@testable import LumenBoxStorage
@testable import LumenBoxTransport

private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = Date(timeIntervalSince1970: 1_795_800_000)

    var now: Date {
        lock.withLock { instant }
    }

    func advance(_ interval: TimeInterval) {
        lock.withLock { instant = instant.addingTimeInterval(interval) }
    }
}

private struct KeychainFailure: Error {}

/// A stream that should have been given up came back instead.
private struct NotGivenUp: Error {}

/// The Keychain with every write it was asked for, to show what is never written.
private final class RecordingKeychain: KeychainStoreProtocol, @unchecked Sendable {
    private let inner = InMemoryKeychainStore()
    private let lock = NSLock()
    private var writes: [(namespace: String, key: String, data: Data)] = []

    /// A key whose writes fail, as a Keychain that will not take them; nil for none.
    var failWritesOf: String? {
        get { lock.withLock { failingKey } }
        set { lock.withLock { failingKey = newValue } }
    }
    private var failingKey: String?

    /// Unreadable, as a Keychain is before the phone's first unlock after a restart.
    var isUnreadable: Bool {
        get { lock.withLock { unreadable } }
        set { lock.withLock { unreadable = newValue } }
    }
    private var unreadable = false

    var allWrites: [(namespace: String, key: String, data: Data)] {
        lock.withLock { writes }
    }

    func write(namespace: String, key: String, data: Data) throws {
        if lock.withLock({ failingKey == key || unreadable }) { throw KeychainFailure() }
        lock.withLock { writes.append((namespace, key, data)) }
        try inner.write(namespace: namespace, key: key, data: data)
    }

    func read(namespace: String, key: String) throws -> Data? {
        if lock.withLock({ unreadable }) { throw KeychainFailure() }
        return try inner.read(namespace: namespace, key: key)
    }

    func deleteNamespace(_ namespace: String) throws {
        if lock.withLock({ unreadable }) { throw KeychainFailure() }
        try inner.deleteNamespace(namespace)
    }

    func deleteAll() throws {
        try inner.deleteAll()
    }
}

/// Pairing is the sign-in (`docs/110 §3.2.1`, INV-2362), over a real loopback relay and a host whose
/// frame is `src/web/phone-relay.ts`'s: it signs the device in by the pairing, answers nothing in a
/// session without the bearer, rotates the pair, and ends the device on removal.
@Suite("A personal installation's phone session: the pairing is the sign-in", .timeLimit(.minutes(2)))
struct PersonalRelaySessionTests {
    private struct World {
        let store: InstallationStore
        let keychain: RecordingKeychain
        let root: URL
        let clock: ManualClock
        let host: LoopbackRelayHost
        let frame: LoopbackClientApiFrame
        let connector: WebSocketRelayConnector
        let signer: BiometricStepUpSigner
    }

    /// Session for loopback sockets: proxies are disabled so the tests never wait on the host
    /// machine's system proxy configuration.
    private static func loopbackSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.connectionProxyDictionary = [:]
        return configuration
    }

    private func makeWorld(
        signsIn: Bool = true, probeReachable: @escaping @Sendable (URL, TimeInterval) async -> Bool = RelayTCPProbe.isReachable
    ) async throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let keychain = RecordingKeychain()
        let store = try InstallationStore(keychain: keychain, rootDirectory: root)
        let clock = ManualClock()
        let frame = LoopbackClientApiFrame(signsIn: signsIn, now: { clock.now })
        let host = try LoopbackRelayHost(
            initialWindowBytes: 16 * 1024,
            signsInWith: signsIn ? frame : nil,
            handlers: frame.handlers
        )
        try await host.start()
        let connector = WebSocketRelayConnector(
            makeSessionConfiguration: Self.loopbackSessionConfiguration,
            initialWindowBytes: 16 * 1024,
            probeTimeout: 1,
            handshakeTimeout: 10,
            probeReachable: probeReachable
        )
        return World(
            store: store,
            keychain: keychain,
            root: root,
            clock: clock,
            host: host,
            frame: frame,
            connector: connector,
            signer: BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "iphone-15.stepup"))
        )
    }

    private func tearDown(_ world: World) async {
        await world.host.stop()
        try? FileManager.default.removeItem(at: world.root)
    }

    private func makeSession(_ world: World, id: String = PersonalRelaySession.installationId) -> PersonalRelaySession {
        PersonalRelaySession(
            store: world.store,
            keychain: world.keychain,
            connectionId: id,
            connector: world.connector,
            lockFileURL: world.root.appendingPathComponent("refresh.lock"),
            now: { world.clock.now },
            allowLoopbackCandidates: true
        )
    }

    @Test("Two hosts keep independent credentials, counts and sessions across restart and removal")
    func multipleMacs() async throws {
        let home = try await makeWorld()
        let office = try await makeWorld()
        defer { Task { await self.tearDown(home); await self.tearDown(office) } }
        let (legacy, _) = try await paired(home)
        let second = makeSession(home, id: "office")
        await #expect(throws: PersonalRelaySession.SessionError.alreadyPaired) {
            try await second.pair(offerURI: try await self.offerURI(home), displayName: "Duplicate", deviceName: "Phone", stepUp: nil)
        }
        try await second.pair(offerURI: try await offerURI(office), displayName: "Office", deviceName: "Phone", stepUp: nil)
        _ = try await second.connect()
        try home.store.setNeedsYouCount(7, forConnectionId: second.connectionId)
        #expect(home.store.connection(byId: legacy.connectionId)?.needsYouCount == 0)
        await second.disconnect()
        let restored = makeSession(home, id: "office")
        _ = try await restored.connect()
        try await legacy.unpair()
        #expect(home.store.connection(byId: legacy.connectionId) == nil)
        #expect(home.store.connection(byId: restored.connectionId)?.needsYouCount == 7)
        #expect(try home.store.readRefreshToken(forConnectionId: restored.connectionId) != nil)
        #expect(await restored.activeSession() != nil)
        try await restored.unpair()
    }

    /// The `lumenbox://pair#…` offer the way the Mac app renders its QR code, with no direct path, so
    /// the session goes through the relay.
    private func offerURI(
        _ world: World, secret: Data = Data(repeating: 0x5a, count: 32), relayOverride: String? = nil
    ) async throws -> String {
        let relay = try #require(await world.host.relayURL)
        var fragment = URLComponents()
        fragment.queryItems = [
            .init(name: "hostPub", value: world.host.hostKeypair.publicKey.base64URLEncodedString()),
            .init(name: "relay", value: relayOverride ?? relay.absoluteString),
            .init(name: "route", value: "host_loopback"),
            .init(name: "pairSecret", value: secret.base64URLEncodedString()),
        ]
        return "lumenbox://pair#" + (fragment.percentEncodedQuery ?? "")
    }

    private func paired(_ world: World) async throws -> (session: PersonalRelaySession, paired: PersonalRelaySession.Paired) {
        let session = makeSession(world)
        let paired = try await session.pair(
            offerURI: try await offerURI(world),
            displayName: "Studio MacBook Pro",
            deviceName: "Loopback iPhone",
            stepUp: StepUpKeyRegistration(signer: world.signer)
        )
        try await session.connect()
        return (session, paired)
    }

    private func authorization(_ headers: [String: String]) -> String? {
        headers.first { $0.key.lowercased() == "authorization" }?.value
    }

    private func header(_ name: String, _ headers: [String: String]) -> String? {
        headers.first { $0.key.lowercased() == name }?.value
    }

    /// Waits, briefly, until `condition` holds; the test fails on its own where it does not.
    private func waitUntil(_ condition: @escaping @Sendable () async -> Bool) async throws {
        for _ in 0..<500 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The paths of the requests `frame` saw after `from`, in order.
    private func paths(after from: Int, _ frame: LoopbackClientApiFrame) -> [String] {
        frame.allRequests.dropFirst(from).map(\.path)
    }

    private func json(_ data: Data?) throws -> [String: Any] {
        let data = try #require(data)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test("Changing the relay closes the old path, rejects stale and unsafe notices, and survives relaunch")
    func relayConfigSwitch() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, paired) = try await paired(world)
        let old = try #require(await session.activeSession())
        let original = try #require(await world.host.relayURL)
        let identity = try #require(world.store.connection(byId: PersonalRelaySession.installationId))
        try world.store.setNeedsYouCount(7, forConnectionId: identity.id)
        let changed = "ws://localhost:\(try #require(original.port))/ws"

        await world.host.broadcastRelayConfig("wss://example.com/ws?token=x", revision: 2)
        try await Task.sleep(for: .milliseconds(30))
        #expect(world.store.connection(byId: PersonalRelaySession.installationId)?.serverOriginOrRelayURL == original.absoluteString)
        await world.host.broadcastRelayConfig(changed, revision: 2)
        try await waitUntil {
            world.store.connection(byId: PersonalRelaySession.installationId)?.serverOriginOrRelayURL == changed
        }
        try #require(await session.activeSession() == nil)
        #expect(world.store.isCurrentInstallation(identity))
        #expect(world.store.connection(byId: identity.id)?.needsYouCount == 7)
        #expect(await old.closed() == .transport)
        let new = try await session.connect()
        #expect(new.path == .relay)
        #expect(new.id != old.id)
        await world.host.broadcastRelayConfig(changed, revision: 2)
        await world.host.broadcastRelayConfig(original.absoluteString, revision: 1)
        try await Task.sleep(for: .milliseconds(30))
        #expect(world.store.connection(byId: PersonalRelaySession.installationId)?.serverOriginOrRelayURL == changed)
        let restored = makeSession(world)
        #expect(try await restored.connect().path == .relay)
        #expect(try #require(world.store.connection(byId: PersonalRelaySession.installationId)).connId == paired.connId)
    }

    @Test("Clearing the relay removes its saved URL; reconnect without direct never dials the old relay")
    func relayConfigClear() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, paired) = try await paired(world)
        let old = try #require(await session.activeSession())
        await world.host.broadcastRelayConfig(nil, revision: 3)
        try await waitUntil {
            world.store.connection(byId: PersonalRelaySession.installationId)?.serverOriginOrRelayURL == ""
        }
        try #require(await session.activeSession() == nil)
        #expect(await old.closed() == .transport)
        let restored = makeSession(world)
        do {
            _ = try await restored.connect()
            Issue.record("A cleared relay must not connect through the old address")
        } catch {
            #expect(await restored.state == .disconnected)
        }
        let direct = try #require(await world.host.directURL)
        try world.keychain.write(
            namespace: "conn.\(PersonalRelaySession.installationId)", key: "relay.directURLs",
            data: try JSONEncoder().encode([direct.absoluteString])
        )
        let reconnected = try await restored.connect()
        #expect(reconnected.path == .direct)
        #expect(try #require(world.store.connection(byId: PersonalRelaySession.installationId)).connId == paired.connId)
    }

    @Test("A clear received during direct probes stops an in-flight fallback before opening the old relay")
    func relayClearDuringProbes() async throws {
        let probing = Gate()
        let release = Gate()
        let count = Counter()
        let world = try await makeWorld(signsIn: false, probeReachable: { _, _ in
            if count.increment() != 2 { return true }
            probing.open()
            await release.wait()
            return false
        })
        defer { Task { await self.tearDown(world) } }
        let session = makeSession(world)
        _ = try await session.pair(offerURI: try await offerURI(world), displayName: "Mac", deviceName: "iPhone", stepUp: nil)
        let direct = try #require(await world.host.directURL)
        let id = PersonalRelaySession.installationId
        try world.keychain.write(
            namespace: "conn.\(id)", key: "relay.directURLs",
            data: try JSONEncoder().encode([direct.absoluteString])
        )
        let standing = try await session.connect()
        try #require(standing.path == .direct)
        let before = await world.host.relayConnections
        let reach = Task { try await session.connect() }
        defer { release.open(); reach.cancel() }
        try await waitUntil { probing.isOpen }
        try #require(probing.isOpen)
        await world.host.broadcastRelayConfig(nil, revision: 2)
        try await waitUntil { world.store.connection(byId: id)?.serverOriginOrRelayURL == "" }
        try #require(world.store.connection(byId: id)?.serverOriginOrRelayURL == "")

        release.open()
        await #expect(throws: PersonalRelaySession.SessionError.connectSuperseded) { try await reach.value }
        #expect(await world.host.relayConnections == before)
        #expect(await session.activeSession()?.id == standing.id)
        #expect(try await session.connect().path == .direct)
        #expect(await world.host.relayConnections == before)
    }

    @Test("URL encoding does not supersede a relay whose saved configuration is unchanged")
    func relayURLRoundTrip() async throws {
        let world = try await makeWorld(signsIn: false)
        defer { Task { await self.tearDown(world) } }
        let relay = try #require(await world.host.relayURL)
        let stored = relay.absoluteString + "/é"
        try #require(URL(string: stored)?.absoluteString != stored)
        let session = makeSession(world)
        _ = try await session.pair(
            offerURI: try await offerURI(world, relayOverride: stored), displayName: "Mac", deviceName: "iPhone", stepUp: nil
        )
        let restored = makeSession(world)
        #expect(try await restored.connect().path == .relay)
        #expect(world.store.connection(byId: PersonalRelaySession.installationId)?.serverOriginOrRelayURL == stored)
    }

    @Test("The desktop clipboard goes over the session like any request: with the bearer and a fresh key each way (INV-2668)")
    func desktopClipboardOverTheRelay() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)
        world.frame.script(
            "POST", "/api/v1/desktops/agent-1/clipboard", status: 200,
            body: Data(#"{"text":"from the desktop","pasted":true}"#.utf8)
        )
        world.frame.script("GET", "/api/v1/me", status: 200, body: Data(#"""
            {"id":"p_dee","name":"Dee","role":"driver","credential":{"id":"c_1","kind":"device","label":"Loopback iPhone","scopes":["agents:read","work:decide","desktop:clipboard"],"createdAt":"2026-12-01T00:00:00Z","expiresAt":"2027-12-01T00:00:00Z"}}
            """#.utf8))
        let transport = PersonalSessionTransport(session: session)
        let clipboard = DesktopClipboardClient(transportProvider: { transport })

        let permission = try await clipboard.permission()
        #expect(permission.isAllowed)
        let pasted = try await clipboard.write("hello", paste: true, agentID: "agent-1")
        #expect(pasted == DesktopClipboardResult(text: "from the desktop", pasted: true))
        _ = try await clipboard.read(agentID: "agent-1")

        // What the Mac's frame read off the relay: two posts, each with its own key and the bearer.
        let posts = world.frame.allRequests.filter { $0.path == "/api/v1/desktops/agent-1/clipboard" }
        #expect(posts.count == 2)
        let first = try #require(posts.first)
        #expect(authorization(first.headers) == "Bearer lbxd_1")
        #expect(NSDictionary(dictionary: try json(first.body)) == ["text": "hello", "paste": true])
        #expect(try json(#require(posts.last).body).isEmpty)
        let keys = posts.compactMap { header("idempotency-key", $0.headers) }
        #expect(keys.count == 2 && Set(keys).count == 2)
    }

    @Test("The pairing is the sign-in: the answer's token pair is kept, the step-up key registered, and requests carry the bearer")
    func pairingIsTheSignIn() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, paired) = try await paired(world)

        // What the Mac signed in is what the phone keeps: the refresh token in the installation's own
        // namespace, the access token in memory and nowhere else.
        #expect(paired == PersonalRelaySession.Paired(deviceId: "dev_1", connId: "conn_dev_1", path: .relay, signedIn: true))
        let pairRequest = try #require(world.frame.pairRequests.first)
        #expect(pairRequest["stepUpKeyId"] as? String == "iphone-15.stepup")
        let spki = try world.signer.publicKeySpki()
        #expect(pairRequest["stepUpPublicKey"] as? String == PKCECode.base64URL(spki))
        #expect(try world.store.readRefreshToken(forConnectionId: "personal-mac") == "lbxr_1")
        #expect(world.keychain.allWrites.allSatisfy { !$0.data.contains(Data("lbxd_1".utf8)) }, "the access token is never written to the Keychain")
        let deviceId = await session.deviceId
        #expect(deviceId == "dev_1")
        let state = await session.state
        #expect(state == .online(.relay))

        // Every request of the session carries it, and the Mac's frame answers.
        let transport = try await session.transport()
        let response = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/me"))
        #expect(response.statusCode == 200)
        let seen = try #require(world.frame.allRequests.last)
        #expect(seen.path == "/api/v1/me")
        #expect(authorization(seen.headers) == "Bearer lbxd_1")

        // A second Mac is not paired while this one stands.
        await #expect(throws: PersonalRelaySession.SessionError.alreadyPaired) {
            try await session.pair(offerURI: try await self.offerURI(world), displayName: "Second Mac", deviceName: "Loopback iPhone", stepUp: nil)
        }
    }

    @Test("A stopped access token is refreshed through the session itself, and the request retried once")
    func stoppedTokenRefreshedThroughTheSession() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)
        let transport = try await session.transport()

        world.frame.expireAccessToken()
        let before = world.frame.allRequests.count
        let response = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/changes"))
        #expect(response.statusCode == 200)

        let after = Array(world.frame.allRequests.dropFirst(before))
        // The request once with the stopped bearer, the refresh, and the request once more with the
        // new one: nothing else.
        #expect(after.map { "\($0.method) \($0.path) \(authorization($0.headers) ?? "-")" } == [
            "GET /api/v1/changes Bearer lbxd_1", "POST /api/v1/auth/refresh -", "GET /api/v1/changes Bearer lbxd_2",
        ])
        // The refresh is the credential: it carries no bearer, and a persisted `Idempotency-Key`.
        let refresh = try #require(after.first { $0.path == "/api/v1/auth/refresh" })
        #expect(try json(refresh.body)["refreshToken"] as? String == "lbxr_1")
        #expect(header("idempotency-key", refresh.headers)?.isEmpty == false)
        // And the pair turned over where it is kept.
        #expect(try world.store.readRefreshToken(forConnectionId: "personal-mac") == "lbxr_2")
    }

    @Test("The clock passing the access token's life refreshes before the first request, not after a refusal")
    func clockRefreshesFirst() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)

        world.clock.advance(16 * 60)
        let before = world.frame.allRequests.count
        let transport = try await session.transport()
        _ = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/conversations"))
        #expect(paths(after: before, world.frame) == ["/api/v1/auth/refresh", "/api/v1/conversations"])
        #expect(authorization(try #require(world.frame.allRequests.last).headers) == "Bearer lbxd_2")
    }

    @Test("A relaunch finds the credential where it was kept, and refreshes over the session it opens")
    func relaunchRestoresTheCredential() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (first, _) = try await paired(world)
        await first.disconnect()

        // The app's process is gone, and with it the access token; the refresh token is in the Keychain.
        let relaunched = makeSession(world)
        let before = await relaunched.state
        #expect(before == .disconnected)
        try await relaunched.connect()
        let count = world.frame.allRequests.count
        let transport = try await relaunched.transport()
        let response = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/inbox"))
        #expect(response.statusCode == 200)
        #expect(paths(after: count, world.frame) == ["/api/v1/auth/refresh", "/api/v1/inbox"])
        #expect(authorization(try #require(world.frame.allRequests.last).headers) == "Bearer lbxd_2")
        await relaunched.disconnect()
    }

    @Test("Launched while the Keychain answers nothing, a pairing is neither used nor forgotten: the Mac stays, and is reached once it answers (`INV-2994`)")
    func unreadableKeychainKeepsThePairing() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (first, _) = try await paired(world)
        await first.disconnect()
        let listed = world.store.connection(byId: PersonalRelaySession.installationId)

        // The phone restarted and has not been unlocked since: the Keychain answers nothing.
        let relaunched = makeSession(world)
        world.keychain.isUnreadable = true
        var said: (any Error)?
        do {
            try await relaunched.connect()
        } catch {
            said = error
        }
        #expect(said != nil, "nothing is asked of the Mac without the credential")
        #expect(await relaunched.state == .disconnected)
        #expect(world.store.connection(byId: PersonalRelaySession.installationId) == listed, "the pairing is not forgotten for it")

        world.keychain.isUnreadable = false
        try await relaunched.connect()
        let transport = try await relaunched.transport()
        let response = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/inbox"))
        #expect(response.statusCode == 200, "and the Mac is reached once it answers")
        await relaunched.disconnect()
    }

    @Test("A same-path reconnect wakes the open conversation during a long retry delay")
    @MainActor
    func reconnectWakesConversation() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)
        let messages = "/api/v1/conversations/c-1/messages?limit=50"
        world.frame.script("GET", messages, status: 200, body: Data(#"{"items":[]}"#.utf8))
        let (pauses, signal) = AsyncStream<Int>.makeStream()
        let flow = ConversationFlow(
            connectionId: PersonalRelaySession.installationId, conversationId: "c-1", canWrite: true,
            store: world.store, transportProvider: { PersonalSessionTransport(session: session) },
            reconnectDelay: { attempt in signal.yield(attempt); return 60 }
        )
        await flow.start()
        defer { flow.stop() }
        // The loopback frame ends its first stream immediately.
        var iterator = pauses.makeAsyncIterator()
        _ = await iterator.next()
        #expect(world.frame.streamRequests.count == 1)
        await session.disconnect()
        let next = try await session.connect()
        #expect(next.path == .relay)
        try await waitUntil { world.frame.allRequests.filter { $0.path == messages }.count >= 2 }
        #expect(world.frame.streamRequests.count == 2)
        #expect(world.frame.allRequests.filter { $0.path == messages }.count == 2)
        await session.disconnect()
    }

    @Test("The events and conversation streams open with the bearer, as the requests do")
    func streamsCarryTheBearer() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)

        let stream = try await session.openStream(
            VirtualStreamRequest(target: .events, path: "/api/v1/events", headers: ["accept": "text/event-stream", "last-event-id": "6"])
        )
        // The host acknowledges the stream before its handler records it.
        try await waitUntil { !world.frame.streamRequests.isEmpty }
        let opened = try #require(world.frame.streamRequests.first)
        #expect(opened.target == .events)
        #expect(authorization(opened.headers) == "Bearer lbxd_1")
        #expect(header("last-event-id", opened.headers) == "6")

        // A stream is a socket to the server for one request: its HTTP/1.1 answer's head is read off
        // it before the stream is handed over, and what comes next is the body.
        #expect(stream.status == 200)
        #expect(stream.headers["content-type"] == "text/event-stream")
        let answer = await stream.next()
        let chunk = try #require(answer)
        #expect(chunk.data == Data("id: 7\nevent: change\ndata: {\"seq\":7}\n\n".utf8))
        try await waitUntil { stream.closeOutcome != nil }
        #expect(stream.closeOutcome == .peerEnd)
        let nothingLeft = await stream.next()
        #expect(nothingLeft == nil)
    }

    @Test("access-removed ends the pairing: the installation is wiped, and the session with it")
    func accessRemovedEndsThePairing() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)
        let transport = try await session.transport()

        world.frame.removeDevice()
        await #expect(throws: ApiErrorEnvelope.self) {
            _ = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/me"))
        }
        #expect(world.store.connection(byId: "personal-mac") == nil)
        #expect(try world.store.readRefreshToken(forConnectionId: "personal-mac") == nil)
        #expect(try world.keychain.read(namespace: "conn.personal-mac", key: "relay.hostPublicKey") == nil)
        try await waitUntil { await session.state == .unpaired }
        let state = await session.state
        #expect(state == .unpaired)
        await #expect(throws: PersonalRelaySession.SessionError.disconnected) {
            _ = try await session.transport()
        }

        // The screens are told, the same way an organisation's are.
        let events = await session.deviceEvents()
        var iterator = try #require(events).makeAsyncIterator()
        let event = await iterator.next()
        #expect(event == .ended(reason: .accessRemoved, wipeComplete: true))
    }

    @Test("A Mac from before the pairing was a sign-in, which answers no token pair, is talked to without a bearer")
    func olderMacIsTalkedToWithoutABearer() async throws {
        let world = try await makeWorld(signsIn: false)
        defer { Task { await self.tearDown(world) } }
        let (session, paired) = try await paired(world)

        #expect(paired.signedIn == false)
        #expect(try world.store.readRefreshToken(forConnectionId: "personal-mac") == nil)
        let transport = try await session.transport()
        let response = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/me"))
        #expect(response.statusCode == 200)
        #expect(authorization(try #require(world.frame.allRequests.last).headers) == nil)
    }

    @Test("The step-up key goes with its id or not at all: half a registration is refused before anything is sent")
    func halfAStepUpRegistrationIsRefused() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let offer = try ParsedPairingOffer.parse(try await offerURI(world))
        await #expect(throws: RelayConnectorError.invalidPairingRequest("stepUpKeyId and stepUpPublicKey go together")) {
            _ = try await world.connector.pair(offer: offer, deviceKeypair: X25519Keypair.generate(), deviceName: "Loopback iPhone", stepUpKeyId: "iphone-15.stepup")
        }
        #expect(await world.host.pairAttempts == 0)
    }

    @Test("A pairing that cannot be written down is not left half-paired, and the next offer pairs")
    func failedPairingIsRolledBack() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let session = makeSession(world)

        world.keychain.failWritesOf = "refreshToken"
        await #expect(throws: KeychainFailure.self) {
            try await session.pair(offerURI: try await self.offerURI(world), displayName: "Studio MacBook Pro", deviceName: "Loopback iPhone", stepUp: nil)
        }
        #expect(world.store.connection(byId: "personal-mac") == nil)
        #expect(try world.keychain.read(namespace: "conn.personal-mac", key: "relay.hostPublicKey") == nil)
        let state = await session.state
        #expect(state == .unpaired)

        // The next QR code (a fresh secret) pairs, with the Keychain taking writes again.
        let fresh = Data(repeating: 0x6b, count: 32)
        await world.host.rearmPairing(secret: fresh)
        world.keychain.failWritesOf = nil
        let paired = try await session.pair(
            offerURI: try await offerURI(world, secret: fresh),
            displayName: "Studio MacBook Pro",
            deviceName: "Loopback iPhone",
            stepUp: nil
        )
        #expect(paired.deviceId == "dev_2")
        #expect(try world.store.readRefreshToken(forConnectionId: "personal-mac") == "lbxr_1")
        let deviceId = await session.deviceId
        #expect(deviceId == "dev_2", "the credential is the one the Mac issued for the device that paired")
    }

    @Test("A pairing whose credential is gone is paired over, not refused as already paired")
    func lostCredentialIsPairedOver() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)

        // The sign-in's credential is gone, as after a superseded refresh nothing newer was kept for.
        try world.keychain.remove(namespace: "conn.personal-mac", key: "refreshToken")
        let fresh = Data(repeating: 0x6b, count: 32)
        await world.host.rearmPairing(secret: fresh)
        let paired = try await session.pair(
            offerURI: try await offerURI(world, secret: fresh),
            displayName: "Studio MacBook Pro",
            deviceName: "Loopback iPhone",
            stepUp: StepUpKeyRegistration(signer: world.signer)
        )
        #expect(paired.signedIn)
        #expect(paired.deviceId == "dev_2")
        #expect(try world.store.readRefreshToken(forConnectionId: "personal-mac") == "lbxr_1")
        let deviceId = await session.deviceId
        #expect(deviceId == "dev_2")
    }

    @Test("A Mac that signed this device in, and holds one with no credential left, is paired again rather than talked to without a bearer")
    func lostCredentialIsNotTalkedToWithoutABearer() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)

        // The sign-in's credential is gone while the session is open.
        try world.keychain.remove(namespace: "conn.personal-mac", key: "refreshToken")
        await #expect(throws: PersonalRelaySession.SessionError.credentialLost) { _ = try await session.transport() }
        await #expect(throws: PersonalRelaySession.SessionError.credentialLost) {
            _ = try await session.openStream(VirtualStreamRequest(target: .events, path: "/api/v1/events", headers: [:]))
        }

        // And a session cannot be opened for it until it is paired again: the pairing is forgotten.
        await session.disconnect()
        await #expect(throws: PersonalRelaySession.SessionError.credentialLost) { try await session.connect() }
        let state = await session.state
        #expect(state == .unpaired)
        #expect(world.store.connection(byId: "personal-mac") == nil)
    }

    @Test("After the Mac removed this device, pairing again gets a sign-in of its own")
    func pairingAfterRemovalWorks() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)
        let transport = try await session.transport()

        world.frame.removeDevice()
        await #expect(throws: ApiErrorEnvelope.self) { _ = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/me")) }
        for _ in 0..<500 where await session.state != .unpaired {
            try await Task.sleep(for: .milliseconds(10))
        }

        // The old sign-in is over for good, and says so; the new pairing is not adopted into it.
        let events = await session.deviceEvents()
        var iterator = try #require(events).makeAsyncIterator()
        let event = await iterator.next()
        #expect(event == .ended(reason: .accessRemoved, wipeComplete: true))

        world.frame.readmitDevice()
        let fresh = Data(repeating: 0x7c, count: 32)
        await world.host.rearmPairing(secret: fresh)
        let paired = try await session.pair(
            offerURI: try await offerURI(world, secret: fresh),
            displayName: "Studio MacBook Pro",
            deviceName: "Loopback iPhone",
            stepUp: nil
        )
        #expect(paired.deviceId == "dev_2")
        try await session.connect()
        let deviceId = await session.deviceId
        #expect(deviceId == "dev_2")
        let again = try await session.transport()
        let response = try await again.send(TransportRequest(method: "GET", path: "/api/v1/me"))
        #expect(response.statusCode == 200)
        #expect(authorization(try #require(world.frame.allRequests.last).headers) == "Bearer lbxd_1")
    }

    @Test("Two pairings begun at once do not both spend their offer for this one installation")
    func concurrentPairingsAreSerialized() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let session = makeSession(world)
        let uri = try await offerURI(world)
        let first = Task { try await session.pair(offerURI: uri, displayName: "Studio MacBook Pro", deviceName: "Loopback iPhone", stepUp: nil) }
        let second = Task { try await session.pair(offerURI: uri, displayName: "Studio MacBook Pro", deviceName: "Loopback iPhone", stepUp: nil) }
        var outcomes: [Result<PersonalRelaySession.Paired, Error>] = []
        for task in [first, second] { outcomes.append(await task.result) }
        let successes = outcomes.filter { if case .success = $0 { return true } else { return false } }
        #expect(successes.count == 1, "one pairing stands")
        let refused = outcomes.compactMap { result -> PersonalRelaySession.SessionError? in
            if case .failure(let error) = result { return error as? PersonalRelaySession.SessionError } else { return nil }
        }
        #expect(refused == [.pairingInProgress] || refused == [.alreadyPaired])
        #expect(world.frame.pairRequests.count == 1, "one offer spent")
    }

    @Test("A pairing answer whose tokens are null fails the pairing, and crashes nothing")
    func nullTokensFailThePairing() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        world.frame.nullTokens = true
        let session = makeSession(world)
        await #expect(throws: RelayConnectorError.invalidHandshakePayload) {
            try await session.pair(offerURI: try await self.offerURI(world), displayName: "Studio MacBook Pro", deviceName: "Loopback iPhone", stepUp: nil)
        }
        #expect(world.store.connection(byId: "personal-mac") == nil)
        let state = await session.state
        #expect(state == .unpaired)
    }

    @Test("A stream refused for a stopped bearer is opened once more with a refreshed one, from the same event")
    func streamRefusedForAStoppedBearerIsReopened() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)
        world.frame.expireAccessToken()

        let stream = try await session.openStream(
            VirtualStreamRequest(target: .events, path: "/api/v1/events", headers: ["last-event-id": "6"])
        )
        #expect(stream.status == 200)
        let opens = world.frame.streamRequests
        #expect(opens.map { authorization($0.headers) } == ["Bearer lbxd_1", "Bearer lbxd_2"])
        #expect(opens.map { header("last-event-id", $0.headers) } == ["6", "6"])
    }

    @Test("A stream refused with access-removed ends the pairing, as a request's refusal does")
    func streamRefusedWithAccessRemovedEndsThePairing() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)
        world.frame.removeDevice()

        await #expect(throws: ApiErrorEnvelope.self) {
            _ = try await session.openStream(VirtualStreamRequest(target: .events, path: "/api/v1/events", headers: [:]))
        }
        try await waitUntil { await session.state == .unpaired }
        #expect(world.store.connection(byId: "personal-mac") == nil)
        #expect(try world.store.readRefreshToken(forConnectionId: "personal-mac") == nil)
        await #expect(throws: PersonalRelaySession.SessionError.disconnected) { _ = try await session.transport() }
    }

    @Test("A stream whose answer head never ends, or whose refusal body runs on, is given up rather than waited on")
    func endlessStreamAnswersAreGivenUp() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)

        func refusal(_ script: LoopbackClientApiFrame.StreamScript) async throws -> PersonalRelaySession.SessionError {
            world.frame.streamScript = script
            do {
                _ = try await session.openStream(VirtualStreamRequest(target: .events, path: "/api/v1/events", headers: [:]))
            } catch let error as PersonalRelaySession.SessionError {
                return error
            }
            throw NotGivenUp()
        }
        let endless = try await refusal(.endlessHead)
        guard case .streamRefused(_, let headCode) = endless, headCode?.contains("head exceeds") == true else {
            Issue.record("the endless head was not named: \(endless)")
            return
        }
        let huge = try await refusal(.hugeRefusal)
        guard case .streamRefused(_, let bodyCode) = huge, bodyCode?.contains("body exceeds") == true else {
            Issue.record("the running refusal body was not named: \(huge)")
            return
        }
        // Neither was a refusal by the Mac's frame: the pairing stands.
        let state = await session.state
        #expect(state == .online(.relay))
    }

    @Test("Unpairing while the pairing's handshake is in flight leaves nothing written for it")
    func unpairDuringTheHandshakeWritesNothing() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let session = makeSession(world)
        let reached = Gate()
        let release = Gate()
        await world.host.holdNextPairing(reached: reached, release: release)

        let pairing = Task { try await session.pair(offerURI: try await self.offerURI(world), displayName: "Studio MacBook Pro", deviceName: "Loopback iPhone", stepUp: nil) }
        await reached.wait()
        try await session.unpair()
        release.open()
        let outcome = await pairing.result
        guard case .failure(let error) = outcome else {
            Issue.record("The pairing should not have stood")
            return
        }
        #expect(error as? PersonalRelaySession.SessionError == .pairingSuperseded)
        #expect(world.store.connection(byId: "personal-mac") == nil)
        #expect(try world.store.readRefreshToken(forConnectionId: "personal-mac") == nil)
        let state = await session.state
        #expect(state == .unpaired)
    }

    @Test("A reach for the Mac superseded while its handshake ran closes its own session, and the one in use stays (`INV-2666`)")
    func supersededReachTakesNoPlace() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)
        let reached = Gate()
        let release = Gate()
        await world.host.holdNextSession(reached: reached, release: release)

        // The first reach's handshake is held; a second — a "reconnect" — does not wait for it.
        let older = Task { try await session.connect() }
        await reached.wait()
        _ = try await session.connect()

        // The held one finishes after it: its session is nobody's, and takes no one's place.
        release.open()
        let outcome = await older.result
        guard case .failure(let error) = outcome else {
            Issue.record("The superseded reach should not have published a session")
            return
        }
        #expect(error as? PersonalRelaySession.SessionError == .connectSuperseded)

        // A request goes over the one in use, and is answered: it was not closed in the other's place.
        let response = try await session.transport().send(TransportRequest(method: "GET", path: "/api/v1/me"))
        #expect(response.statusCode == 200)
    }

    @Test("A reach superseded once its handshake is over, while its credential is taken up again, closes its own session too (`INV-2666`)")
    func supersededAfterTheHandshake() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)
        let reached = Gate()
        let release = Gate()
        await session.holdNextReachBeforePublishing {
            reached.open()
            await release.wait()
        }

        // Past its handshake and its first look, the older reach waits; a newer one publishes.
        let older = Task { try await session.connect() }
        await reached.wait()
        _ = try await session.connect()

        // Let on: its last look finds itself superseded, and it takes no one's place.
        release.open()
        let outcome = await older.result
        guard case .failure(let error) = outcome else {
            Issue.record("The superseded reach should not have published a session")
            return
        }
        #expect(error as? PersonalRelaySession.SessionError == .connectSuperseded)
        let response = try await session.transport().send(TransportRequest(method: "GET", path: "/api/v1/me"))
        #expect(response.statusCode == 200, "over the one in use")
    }

    @Test("A disconnect while a reach is under way ends the reach: nothing is published after it (`INV-2666`)")
    func disconnectSupersedesAReach() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)
        let reached = Gate()
        let release = Gate()
        await world.host.holdNextSession(reached: reached, release: release)

        let reaching = Task { try await session.connect() }
        await reached.wait()
        await session.disconnect()
        #expect(await session.state == .disconnected)

        // The handshake finishes after the disconnect: its session is nobody's.
        release.open()
        let outcome = await reaching.result
        guard case .failure(let error) = outcome else {
            Issue.record("The reach should not have published a session after the disconnect")
            return
        }
        #expect(error as? PersonalRelaySession.SessionError == .connectSuperseded)
        #expect(await session.state == .disconnected)
        await #expect(throws: PersonalRelaySession.SessionError.disconnected) {
            _ = try await session.relayMux()
        }
    }

    @Test("An ending reported by a sign-in that was replaced ends nothing of the one that stands")
    func anEndingOfAReplacedSignInEndsNothing() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)
        let replaced = try #require(await session.currentDeviceSession)

        // Paired over a lost credential: a sign-in of its own.
        try world.keychain.remove(namespace: "conn.personal-mac", key: "refreshToken")
        let fresh = Data(repeating: 0x7d, count: 32)
        await world.host.rearmPairing(secret: fresh)
        _ = try await session.pair(
            offerURI: try await offerURI(world, secret: fresh),
            displayName: "Studio MacBook Pro",
            deviceName: "Loopback iPhone",
            stepUp: nil
        )
        try await session.connect()
        let standing = await session.currentDeviceSession
        #expect(standing !== replaced)

        // The replaced sign-in's ending arrives late.
        await session.reportSignEnded(.ended(reason: .signedOut, wipeComplete: true), of: replaced)
        let state = await session.state
        #expect(state == .online(.relay))
        #expect(await session.currentDeviceSession === standing)
        let response = try await session.transport().send(TransportRequest(method: "GET", path: "/api/v1/me"))
        #expect(response.statusCode == 200)
    }

    @Test("Unpairing forgets the Mac on this phone: session, credential, endpoint and entry in the list")
    func unpairForgetsEverything() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let (session, _) = try await paired(world)

        try await session.unpair()
        let state = await session.state
        #expect(state == .unpaired)
        #expect(world.store.connection(byId: "personal-mac") == nil)
        #expect(world.store.topLevelNeedsYouProjection().isEmpty)
        #expect(try world.keychain.read(namespace: "conn.personal-mac", key: "relay.deviceKeySeed") == nil)
        #expect(try world.store.readRefreshToken(forConnectionId: "personal-mac") == nil)
        #expect(FileManager.default.fileExists(atPath: world.root.appendingPathComponent("personal-mac").path) == false)
    }

    @Test("relayMux() follows the open session lifecycle for read-only desktop streams")
    func relayMuxFollowsSessionLifecycle() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let session = makeSession(world)
        await #expect(throws: PersonalRelaySession.SessionError.disconnected) {
            _ = try await session.relayMux()
        }

        _ = try await session.pair(
            offerURI: try await offerURI(world),
            displayName: "Studio MacBook Pro",
            deviceName: "Loopback iPhone",
            stepUp: StepUpKeyRegistration(signer: world.signer)
        )
        await #expect(throws: PersonalRelaySession.SessionError.disconnected) {
            _ = try await session.relayMux()
        }

        try await session.connect()
        let firstMux = try await session.relayMux()
        await session.disconnect()
        await #expect(throws: PersonalRelaySession.SessionError.disconnected) {
            _ = try await session.relayMux()
        }

        try await session.connect()
        let secondMux = try await session.relayMux()
        #expect(firstMux !== secondMux)

        try await session.unpair()
        await #expect(throws: PersonalRelaySession.SessionError.disconnected) {
            _ = try await session.relayMux()
        }
    }
}
