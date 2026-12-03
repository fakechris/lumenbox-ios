import CryptoKit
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
        /// Every flow made for this world, to be stopped before it goes.
        let flows = Flows()
        var session: PersonalRelaySession {
            PersonalRelaySession(store: store, keychain: keychain, connector: connector, lockFileURL: root.appendingPathComponent("refresh.lock"))
        }
    }

    private nonisolated static func loopbackSessionConfiguration() -> URLSessionConfiguration {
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

    /// The flows made for a world, so the fixture can stop them all before it goes.
    @MainActor
    private final class Flows {
        private var flows: [PersonalMacFlow] = []

        func add(_ flow: PersonalMacFlow) { flows.append(flow) }

        func stopAll() {
            flows.forEach { $0.stop() }
            flows.removeAll()
        }
    }

    private func tearDown(_ world: World) async {
        // A flow keeps a session open and reads the Mac's notices until it is stopped: dropping it
        // would leave its tasks running into the next test, on storage about to be removed.
        world.flows.stopAll()
        await world.host.stop()
        try? FileManager.default.removeItem(at: world.root)
    }

    /// A flow over a fresh session of this phone's store: what the app makes at launch, or after.
    /// - Parameter reconnectDelay: how long a closed session stays closed before one is opened again.
    private func makeFlow(_ world: World, reconnectDelay: TimeInterval = 0) throws -> PersonalMacFlow {
        let flow = PersonalMacFlow(
            session: world.session,
            store: world.store,
            deviceName: "Loopback iPhone",
            stepUp: try StepUpKeyRegistration(signer: world.signer),
            reconnectDelay: { _ in reconnectDelay }
        )
        world.flows.add(flow)
        return flow
    }

    /// Paired by the Mac's link, with the session open and what waits read: the code is confirmed,
    /// and the session is online before the first read comes back, so both are waited for.
    private func paired(_ world: World, flow: PersonalMacFlow) async throws {
        await flow.scan(world.offerURI)
        await flow.confirmPairing()
        try await online(flow)
    }

    private func online(_ flow: PersonalMacFlow) async throws {
        try await waitUntil { flow.phase == .online(path: .relay) && flow.needsYouCount == 2 }
    }

    private func isConfirming(_ flow: PersonalMacFlow) -> Bool {
        confirming(flow) != nil
    }

    /// The code the flow holds to be confirmed, when it holds one.
    private func confirming(_ flow: PersonalMacFlow) -> PairingConfirmation? {
        if case .confirming(let confirmation) = flow.phase { return confirmation }
        return nil
    }

    /// With when the Mac was last seen, which the flow reads from what the session wrote down.
    private func isReconnecting(_ flow: PersonalMacFlow) -> Bool {
        if case .reconnecting = flow.phase { return true }
        return false
    }

    /// Up to five seconds; a condition that never held is a failure, not a pass.
    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "not within five seconds")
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

        // An organisation's own pairing code is not a Mac's; the sign-in screens take it.
        await flow.scan("lumenbox://pair#server=https%3A%2F%2Fbox.example.net&code=Abc123")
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

    @Test("The Mac's own link waits to be confirmed, names the Mac by its relay and fingerprint, and confirmed pairs the phone")
    func pairingByTheMacsLink() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)
        await flow.start()

        await flow.scan(world.offerURI)
        // Read, and waiting: nothing reached the Mac and nothing was kept.
        let confirmation = try #require(confirming(flow))
        let port = try #require(await world.host.relayURL?.port)
        #expect(confirmation.relay == "127.0.0.1:\(port)")
        #expect(confirmation.fingerprint == Self.fingerprint(world.host.hostKeypair.publicKey))
        #expect(await world.host.pairAttempts == 0, "nothing reached the Mac before the confirmation")
        #expect(world.store.connection(byId: "personal-mac") == nil)

        await flow.confirmPairing()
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

    @Test("A confirmation that is cancelled spends nothing, and the camera's next read waits too")
    func cancellingTheConfirmation() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)
        await flow.start()

        // Confirming with nothing standing changes nothing.
        await flow.confirmPairing()
        #expect(flow.phase == .scanning(problem: nil))

        await flow.scan(world.offerURI)
        #expect(isConfirming(flow))
        await flow.cancelPairing()
        #expect(flow.phase == .scanning(problem: nil))
        #expect(world.store.connection(byId: "personal-mac") == nil)
        #expect(await world.host.registeredDevices().isEmpty)
        #expect(await world.host.pairAttempts == 0)

        // A code read while another stands to be confirmed takes its place.
        let other = world.offerURI.replacingOccurrences(of: "host_loopback", with: "host_other")
        await flow.scan(world.offerURI)
        await flow.scan(other)
        let standing = try #require(confirming(flow))
        #expect(standing.offer.routeId == "host_other")
        await flow.cancelPairing()

        // Read once more and confirmed this time: it pairs, once.
        await flow.scan(world.offerURI)
        await flow.confirmPairing()
        try await online(flow)
        #expect(await world.host.pairAttempts == 1)
        // Cancelling afterwards is nothing: the Mac stands.
        flow.cancelPairing()
        #expect(flow.phase == .online(path: .relay))
    }

    @Test("The fingerprint is the SHA-256 of the Mac's public key in upper-case hex, eight to a group")
    func fingerprintFormat() {
        #expect(
            PairingConfirmation.fingerprint(of: Data((1...32).map { UInt8($0) }))
                == "AE216C2E F5247A37 82C135EF A279A3E4 CDC61094 270F5D2B E58C6204 B7A612C9"
        )
        #expect(PairingConfirmation.relayName("wss://relay.example.net/v1") == "relay.example.net")
        #expect(PairingConfirmation.relayName("wss://relay.example.net:8443/relay/v1") == "relay.example.net:8443")
    }

    /// The same text from the key itself, written out by hand.
    private static func fingerprint(_ publicKey: Data) -> String {
        let hex = SHA256.hash(data: publicKey).map { String(format: "%02X", $0) }.joined()
        return stride(from: 0, to: hex.count, by: 8).map { index in
            let start = hex.index(hex.startIndex, offsetBy: index)
            return String(hex[start..<hex.index(start, offsetBy: 8)])
        }.joined(separator: " ")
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
        #expect(isConfirming(flow))
        await flow.confirmPairing()
        #expect(flow.phase == .scanning(problem: .macRefused))
        #expect(world.store.connection(byId: "personal-mac") == nil)
        #expect(await world.host.registeredDevices().isEmpty)
    }

    @Test("A code that stands to be confirmed past its time is reported as over, and is not spent")
    func aCodeThatExpiresWhileConfirmed() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)

        // The link says its code stopped a minute after a moment in the past. It is read as of that
        // moment, so it reads; it is confirmed by the real clock, which is past its time.
        let read = Date(timeIntervalSince1970: 1_795_856_400)
        await flow.scan(world.offerURI + "&exp=\(Int(read.timeIntervalSince1970) + 60)", now: read)
        #expect(isConfirming(flow))

        await flow.confirmPairing()
        #expect(flow.phase == .scanning(problem: .expiredCode))
        #expect(await world.host.pairAttempts == 0, "nothing reached the Mac")
        #expect(world.store.connection(byId: "personal-mac") == nil)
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

    @Test("\"Reconnect\" reaches for the Mac at once, not when the backoff says, and says so first (`INV-2666`)")
    func reconnectNowReachesAtOnce() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        // A minute between attempts: waiting one out is not what the test has time for.
        let flow = try makeFlow(world, reconnectDelay: 60)
        try await paired(world, flow: flow)

        // The socket closes under the session, and the next attempt is a minute off.
        await world.host.abortAllClients()
        try await waitUntil { self.isReconnecting(flow) }

        await flow.reconnectNow()
        #expect(isReconnecting(flow), "said at once")
        #expect(flow.reachingNow, "and still reaching, so the page holds the button")
        try await online(flow)
        #expect(flow.phase == .online(path: .relay))
        #expect(!flow.reachingNow, "the attempt ended: another may be asked for")
        let response = try await flow.transport().send(TransportRequest(method: "GET", path: "/api/v1/me"))
        #expect(response.statusCode == 200)

        // With the session open, it is asked for again and is back.
        await flow.reconnectNow()
        #expect(flow.reachingNow)
        try await online(flow)
        #expect(flow.phase == .online(path: .relay))
        #expect(!flow.reachingNow)

        // A second ask while the first is still reaching asks for nothing: the first's handshake
        // is held on purpose, and goes on being the one under way.
        let reached = Gate()
        let release = Gate()
        await world.host.holdNextSession(reached: reached, release: release)
        await world.host.abortAllClients()
        try await waitUntil { self.isReconnecting(flow) }
        await flow.reconnectNow()
        await reached.wait()
        await flow.reconnectNow()
        #expect(flow.reachingNow, "still the first ask's")
        try await Task.sleep(for: .milliseconds(300))
        #expect(isReconnecting(flow) && flow.reachingNow, "no second attempt was begun: the first is held, and nothing else reached the Mac")
        release.open()
        try await online(flow)
        #expect(!flow.reachingNow)

        // An attempt that fails ends too: the relay no longer knows the Mac.
        await world.host.setRelayHostRegistered(false)
        await world.host.abortAllClients()
        try await waitUntil { self.isReconnecting(flow) }
        await flow.reconnectNow()
        #expect(flow.reachingNow)
        try await waitUntil { !flow.reachingNow }
        #expect(isReconnecting(flow), "not reached, and still said so")

        // With no Mac paired there is nothing to reach: the waiting screen stays.
        await flow.unpair()
        await flow.reconnectNow()
        #expect(flow.phase == .scanning(problem: nil))

    }

    @Test("An ask that was waiting when the Mac was forgotten ends in the waiting screen: the pairing's last word on its phase stands (`INV-2666`)")
    func reconnectNowForgottenMeanwhile() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world, reconnectDelay: 60)
        try await paired(world, flow: flow)

        // The ask begins, and waits to read the session; the Mac is forgotten before it goes on.
        let asking = Task { await flow.reconnectNow() }
        await flow.unpair()
        await asking.value
        #expect(flow.phase == .scanning(problem: nil), "not left reaching a Mac that is forgotten")
        #expect(!flow.reachingNow)
        #expect(world.store.connection(byId: "personal-mac") == nil)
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
        #expect(relaunched.phase == .online(path: .relay))
        #expect(relaunched.needsYouCount == 2)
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
        await flow.confirmPairing()
        try await waitUntil { flow.phase == .online(path: .relay) }
        #expect(flow.phase == .online(path: .relay))
        // What the new pairing has waiting is read once its session is open.
        try await waitUntil { flow.needsYouCount == 2 }
        #expect(flow.needsYouCount == 2)
    }

    @Test("A relaunch with the Mac last seen awake shows it as being reached, not as not paired")
    func relaunchFindsTheMacAwake() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let first = try makeFlow(world)
        try await paired(world, flow: first)
        first.stop()

        let relaunched = try makeFlow(world, reconnectDelay: 0.2)
        await relaunched.start()
        #expect(isReconnecting(relaunched), "\(relaunched.phase)")
        try await online(relaunched)
    }

    @Test("A second code read while the first is pairing starts nothing")
    func aScanInFlightTakesNoSecond() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)
        let reached = Gate()
        let release = Gate()
        await world.host.holdNextPairing(reached: reached, release: release)

        await flow.scan(world.offerURI)
        let first = Task { await flow.confirmPairing() }
        await reached.wait()
        #expect(flow.phase == .pairing)
        // A code read while the first is pairing changes nothing, and is not kept for later.
        await flow.scan(world.offerURI)
        #expect(flow.phase == .pairing, "the second code changed nothing")
        release.open()
        await first.value
        try await online(flow)
        #expect(await world.host.pairAttempts == 1, "one code was spent")
    }

    @Test("An answer about what waits that is still in flight when the Mac is forgotten writes nothing")
    func aLateAnswerWritesNothing() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)
        try await paired(world, flow: flow)

        // The session closes with the pairing, so the read fails; and were its answer to arrive
        // all the same (`refresh` keeps the pairing it asked about), it is not written.
        let reached = Gate()
        let release = Gate()
        world.frame.holdNextInboxAnswer(reached: reached, release: release)
        let reading = Task { await flow.refresh() }
        await reached.wait()
        await flow.unpair()
        release.open()
        await reading.value

        #expect(flow.needsYouCount == 0)
        #expect(flow.phase == .scanning(problem: nil))
        #expect(world.store.topLevelNeedsYouProjection().isEmpty)
    }

    @Test("A sleep notice counts for the session it came from: a replaced session's says nothing, the standing one's does")
    func sleepNoticesBelongToTheirSession() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)
        try await paired(world, flow: flow)
        // The sessions are opened by hand from here, so the flow's keeper stands back.
        flow.stop()
        let session = flow.session

        // The session that was first opened is replaced.
        let replaced = try #require(await session.connection)
        await session.disconnect()
        _ = try await session.connect()
        let standing = try #require(await session.connection)
        #expect(replaced != standing)
        let notice = HostSleepingNotice(at: "2026-11-27T22:00:00Z", reason: "suspend")
        await session.macWentToSleep(notice, from: replaced)
        #expect(await session.recordedHostStatus()?.sleeping == false, "a replaced session's notice is not the Mac's word now")
        await session.macWentToSleep(notice, from: standing)
        #expect(await session.recordedHostStatus()?.sleeping == true)
    }

    @Test("The Mac saying it is going to sleep while its session is being opened outlasts the opening")
    func aSleepNoticeDuringTheOpeningStands() async throws {
        let world = try await makeWorld()
        defer { Task { await self.tearDown(world) } }
        let flow = try makeFlow(world)
        try await paired(world, flow: flow)
        // The session is opened by hand from here, so the flow's keeper stands back.
        flow.stop()
        let session = flow.session
        await session.disconnect()

        let reached = Gate()
        let release = Gate()
        await world.host.holdNextSession(reached: reached, release: release)
        let opening = Task { try await session.connect() }
        // The Mac's notice is said to come from the session being opened, before it is published.
        await reached.wait()
        let connecting = try #require(await session.connecting)
        await session.macWentToSleep(HostSleepingNotice(at: "2026-11-27T22:30:00Z", reason: "lid-close"), from: connecting)
        release.open()
        _ = try await opening.value
        #expect(await session.recordedHostStatus() == PersonalRelaySession.HostStatus(sleeping: true, lastSeenAt: "2026-11-27T22:30:00Z", reason: "lid-close"))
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
