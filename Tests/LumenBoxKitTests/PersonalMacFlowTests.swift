import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxRelay
@testable import LumenBoxSecurity
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// The pairing view model's state machine (`INV-2244`), over a real loopback relay and a host whose
/// frame is `src/web/phone-relay.ts`'s: what the camera reads, the sessions kept open, the Mac going
/// to sleep, and what it has waiting.
@Suite("A personal Mac as the screens see it", .timeLimit(.minutes(2)))
@MainActor
struct PersonalMacFlowTests {
    private struct World {
        let store: InstallationStore
        let keychain: InMemoryKeychainStore
        let root: URL
        let host: LoopbackRelayHost
        let frame: LoopbackClientApiFrame
        let connector: WebSocketRelayConnector
        let signer: BiometricStepUpSigner
        /// The link the Mac shows, from its parts.
        let offerURI: String
        var session: PersonalRelaySession {
            PersonalRelaySession(store: store, keychain: keychain, connector: connector, lockFileURL: root.appendingPathComponent("refresh.lock"))
        }
    }

    private static func loopbackSessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.default
        configuration.connectionProxyDictionary = [:]
        return configuration
    }

    /// - Parameter macSecret: what the Mac puts in `pairSecret`; the server's own shape by default.
    private func makeWorld(macSecret: Data = Data("offer_Ab12:".utf8) + Data((1...32).map { UInt8($0) })) async throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let keychain = InMemoryKeychainStore()
        let store = try InstallationStore(keychain: keychain, rootDirectory: root)
        let frame = LoopbackClientApiFrame()
        let host = try LoopbackRelayHost(initialWindowBytes: 16 * 1024, signsInWith: frame, handlers: frame.handlers)
        try await host.rearmPairing(secret: macSecret)
        try await host.start()
        let connector = WebSocketRelayConnector(
            makeSessionConfiguration: Self.loopbackSessionConfiguration,
            initialWindowBytes: 16 * 1024,
            probeTimeout: 1,
            handshakeTimeout: 10
        )
        let relay = try #require(await host.relayURL)
        var fragment = URLComponents()
        fragment.queryItems = [
            .init(name: "hostPub", value: host.hostKeypair.publicKey.base64URLEncodedString()),
            .init(name: "relay", value: relay.absoluteString),
            .init(name: "route", value: "host_loopback"),
            .init(name: "pairSecret", value: macSecret.base64URLEncodedString()),
        ]
        return World(
            store: store,
            keychain: keychain,
            root: root,
            host: host,
            frame: frame,
            connector: connector,
            signer: BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "iphone-15.stepup")),
            offerURI: "lumenbox://pair#" + (fragment.percentEncodedQuery ?? "")
        )
    }

    private func tearDown(_ world: World) async {
        await world.host.stop()
        try? FileManager.default.removeItem(at: world.root)
    }

    /// A flow over a fresh session of this phone's store: what the app makes at launch, or after.
    /// - Parameter reconnectDelay: how long a closed session stays closed before one is opened again.
    private func makeFlow(_ world: World, reconnectDelay: TimeInterval = 0) throws -> PersonalMacFlow {
        PersonalMacFlow(
            session: PersonalRelaySession(
                store: world.store,
                keychain: world.keychain,
                connector: world.connector,
                lockFileURL: world.root.appendingPathComponent("refresh.lock")
            ),
            store: world.store,
            deviceName: "Loopback iPhone",
            stepUp: try StepUpKeyRegistration(signer: world.signer),
            reconnectDelay: { _ in reconnectDelay }
        )
    }

    /// Paired by the Mac's link, with the session open and what waits read: the session is online
    /// before the first read comes back, so both are waited for.
    private func paired(_ world: World, flow: PersonalMacFlow) async throws {
        await flow.scan(world.offerURI)
        try await online(flow)
    }

    private func online(_ flow: PersonalMacFlow) async throws {
        try await waitUntil { flow.phase == .online(path: .relay) && flow.needsYouCount == 2 }
    }

    /// With when the Mac was last seen, which the flow reads from what the session wrote down.
    private func isReconnecting(_ flow: PersonalMacFlow) -> Bool {
        if case .reconnecting = flow.phase { return true }
        return false
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("With no Mac paired, the app waits for its QR code")
    func launchUnpaired() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)
        await flow.start()
        #expect(flow.phase == .scanning(problem: nil))
        #expect(flow.needsYouCount == 0)
        #expect(flow.cachedInbox().isEmpty)
    }

    @Test("What the camera reads is checked before anything is sent: not a link, a leaked secret, a code that is over")
    func badCodesAreRefused() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)

        await flow.scan("https://example.net/welcome")
        #expect(flow.phase == .scanning(problem: .notAPairingCode))

        // The pairing secret in the query string would reach the logs of whatever opens the link.
        let secret = Data("offer_Ab12:".utf8).base64URLEncodedString()
        await flow.scan("lumenbox://pair?pairSecret=\(secret)#hostPub=x&relay=wss%3A%2F%2Fr&route=z&pairSecret=\(secret)")
        #expect(flow.phase == .scanning(problem: .leakedInQuery))

        let now = Date(timeIntervalSince1970: 1_795_856_400)
        await flow.scan(world.offerURI + "&exp=\(Int(now.timeIntervalSince1970 - 60))", now: now)
        #expect(flow.phase == .scanning(problem: .expiredCode))

        flow.retry()
        #expect(flow.phase == .scanning(problem: nil))
        #expect(await world.host.pairAttempts == 0, "nothing reached the Mac")
        #expect(world.store.connection(byId: "personal-mac") == nil)
    }

    @Test("The Mac's own link pairs the phone, the session is opened, and what waits is counted and cached")
    func pairingByTheMacsLink() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)
        await flow.start()

        await flow.scan(world.offerURI)
        // Paired once the code is spent; the session follows.
        #expect(flow.phase == .reconnecting(lastSeenAt: nil))
        try await online(flow)
        #expect(flow.displayName == "Personal Mac")
        #expect(flow.needsYouCount == 2)
        #expect(world.store.topLevelNeedsYouProjection().first?.needsYouCount == 2)
        let cached = flow.cachedInbox()
        #expect(cached.map(\.id) == ["outbox:dr-1", "question:AY1Mu8aGzG"])
        // The Mac registered the phone's step-up key with the pairing.
        #expect(world.frame.pairRequests.first?["stepUpKeyId"] as? String == "iphone-15.stepup")
    }

    @Test("A second Mac is refused while the first stands, and the first is left as it was")
    func secondMacIsRefused() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)
        try await paired(world, flow: flow)
        let attempts = await world.host.pairAttempts

        await flow.scan(world.offerURI)
        #expect(flow.scanProblem == .alreadyPaired)
        #expect(flow.phase == .online(path: .relay), "the Mac's session is not disturbed by a refused code")
        #expect(await world.host.pairAttempts == attempts, "the code was not spent")
        #expect(world.store.connection(byId: "personal-mac")?.displayName == "Personal Mac")
        let response = try await flow.transport().send(TransportRequest(method: "GET", path: "/api/v1/me"))
        #expect(response.statusCode == 200)
    }

    @Test("A code the Mac refuses is reported as that, and nothing is kept")
    func theMacRefusesACode() async throws {
        // The Mac shows one code; the phone reads a link with another, as it would for a code that
        // was spent or is out of its time.
        let shown = Data("offer_shown:".utf8) + Data(repeating: 9, count: 32)
        let world = try await makeWorld(macSecret: shown)
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)
        let other = world.offerURI.replacingOccurrences(
            of: shown.base64URLEncodedString(),
            with: (Data("offer_other:".utf8) + Data(repeating: 9, count: 32)).base64URLEncodedString()
        )
        await flow.scan(other)
        #expect(flow.phase == .scanning(problem: .macRefused))
        #expect(world.store.connection(byId: "personal-mac") == nil)
        #expect(await world.host.registeredDevices().isEmpty)
    }

    @Test("The Mac going to sleep shows at once, with when it was last seen, and the cache is there to browse")
    func theMacGoingToSleep() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)
        try await paired(world, flow: flow)

        await world.host.broadcastHostSleeping(reason: "lid-close", at: "2026-11-27T20:15:30Z")
        try await waitUntil { flow.phase == .sleeping(lastSeenAt: "2026-11-27T20:15:30Z", reason: "lid-close") }
        #expect(flow.phase == .sleeping(lastSeenAt: "2026-11-27T20:15:30Z", reason: "lid-close"))
        #expect(flow.needsYouCount == 2)
        #expect(flow.cachedInbox().map(\.id) == ["outbox:dr-1", "question:AY1Mu8aGzG"])
        // Written down, so the app finds it after a relaunch.
        // Read through a session of the same store: what the app finds after a relaunch.
        let status = await world.session.recordedHostStatus()
        #expect(status == PersonalRelaySession.HostStatus(sleeping: true, lastSeenAt: "2026-11-27T20:15:30Z", reason: "lid-close"))
    }

    @Test("A session that closes is opened again from here on")
    func sessionsAreKeptOpen() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        // Long enough to see the Mac as reconnecting before it is back.
        let flow = try makeFlow(world, reconnectDelay: 0.2)
        try await paired(world, flow: flow)

        // The socket closes under the session.
        await world.host.abortAllClients()
        try await waitUntil { self.isReconnecting(flow) }
        #expect(isReconnecting(flow))
        try await online(flow)
        #expect(flow.phase == .online(path: .relay))
        let response = try await flow.transport().send(TransportRequest(method: "GET", path: "/api/v1/me"))
        #expect(response.statusCode == 200)

        // The relay loses the Mac, and has it back.
        await world.host.tellClientsHostOffline()
        try await waitUntil { self.isReconnecting(flow) }
        #expect(isReconnecting(flow))
        try await online(flow)
        #expect(flow.phase == .online(path: .relay))

        // The reconnects wait longer each time, up to a minute.
        #expect(PersonalMacFlow.backoff(attempt: 1) == 1)
        #expect(PersonalMacFlow.backoff(attempt: 2) == 2)
        #expect(PersonalMacFlow.backoff(attempt: 3) == 4)
        #expect(PersonalMacFlow.backoff(attempt: 7) == 60)
        #expect(PersonalMacFlow.backoff(attempt: 20) == 60)
    }

    @Test("A relaunch finds the Mac as it was last seen, asleep, until a session says otherwise")
    func relaunchFindsTheMacAsleep() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let first = try makeFlow(world)
        try await paired(world, flow: first)
        await world.host.broadcastHostSleeping(reason: "suspend", at: "2026-11-27T21:00:00Z")
        try await waitUntil { first.phase == .sleeping(lastSeenAt: "2026-11-27T21:00:00Z", reason: "suspend") }
        #expect(first.phase == .sleeping(lastSeenAt: "2026-11-27T21:00:00Z", reason: "suspend"))

        // The app's process is gone, and with it the session; the list, the count and the status stay.
        let relaunched = try makeFlow(world)
        await relaunched.start()
        #expect(relaunched.phase == .sleeping(lastSeenAt: "2026-11-27T21:00:00Z", reason: "suspend"))
        #expect(relaunched.needsYouCount == 2)
        #expect(relaunched.cachedInbox().count == 2)
        try await online(relaunched)
    }

    @Test("Unpairing forgets the Mac, and another can be paired after it")
    func unpairForgetsTheMac() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)
        try await paired(world, flow: flow)

        await flow.unpair()
        #expect(flow.phase == .scanning(problem: nil))
        #expect(flow.needsYouCount == 0)
        #expect(world.store.connection(byId: "personal-mac") == nil)
        #expect(world.store.topLevelNeedsYouProjection().isEmpty)
        await #expect(throws: PersonalRelaySession.SessionError.disconnected) { _ = try await flow.transport() }

        // The Mac shows a new code; the same phone pairs again.
        await world.host.rearmPairing(secret: Data("offer_next:".utf8) + Data(repeating: 4, count: 32))
        try await waitUntil { flow.phase == .scanning(problem: nil) }
        let next = world.offerURI.replacingOccurrences(
            of: (Data("offer_Ab12:".utf8) + Data((1...32).map { UInt8($0) })).base64URLEncodedString(),
            with: (Data("offer_next:".utf8) + Data(repeating: 4, count: 32)).base64URLEncodedString()
        )
        await flow.scan(next)
        try await waitUntil { flow.phase == .online(path: .relay) }
        #expect(flow.phase == .online(path: .relay))
        // What the new pairing has waiting is read once its session is open.
        try await waitUntil { flow.needsYouCount == 2 }
    }

    @Test("The Mac removing this phone ends in the waiting screen, with nothing left of the pairing")
    func removedByTheMacEndsWaiting() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)
        try await paired(world, flow: flow)

        world.frame.removeDevice()
        await flow.refresh()
        try await waitUntil { flow.phase == .scanning(problem: nil) }
        #expect(flow.phase == .scanning(problem: nil))
        #expect(flow.needsYouCount == 0)
        #expect(world.store.connection(byId: "personal-mac") == nil)
        #expect(try world.store.readRefreshToken(forConnectionId: "personal-mac") == nil)
    }
}
