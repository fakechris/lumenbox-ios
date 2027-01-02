import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxHealth
@testable import LumenBoxRelay
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// One scan from the code to the home screen (`ScanFlow`): what each kind of code leads to, what the
/// confirmation says and for how long, and every way a code can lead nowhere. The organisation is
/// `FakeOrganisationServer`; the Mac is a loopback relay host speaking the real handshakes.
@Suite("A scan, whatever it reads", .timeLimit(.minutes(2)))
@MainActor
struct ScanFlowTests {
    private static let code = "lumenbox://pair#server=https%3A%2F%2Forg.example.test&code=pair-code-1"
    private static let installation = OrganisationInstallation.identity(of: URL(string: "https://org.example.test")!)

    private func browser() -> ScriptedWebAuth {
        ScriptedWebAuth { _, _ in
            Issue.record("A code must not open the browser")
            throw WebAuthError.failedToStart
        }
    }

    private func scan(_ world: World, transport: (any APITransport)? = nil) -> ScanFlow {
        let browser = browser()
        return ScanFlow(
            makeSignIn: {
                OrganisationSignInFlow(
                    transport: { _ in transport ?? world.server }, webAuth: browser, deviceName: "Dee's iPhone", stepUp: nil,
                    installed: { try world.store.currentConnection(byId: $0) },
                    makeSession: { server in
                        DeviceSession(
                            connectionId: OrganisationInstallation.identity(of: server.origin), transport: world.server,
                            keychain: world.keychain, store: world.store, lockFileURL: world.lockURL,
                            installation: OrganisationInstallation.connection(for: server)
                        )
                    }
                )
            },
            makePairing: {
                PersonalMacFlow(
                    session: PersonalRelaySession(store: world.store, keychain: world.keychain, lockFileURL: world.lockURL),
                    store: world.store, deviceName: "Dee's iPhone", stepUp: nil
                )
            }
        )
    }

    private func confirmation(_ flow: ScanFlow) -> ScanFlow.Confirmation? {
        if case .confirming(let confirmation) = flow.phase { return confirmation }
        return nil
    }

    private func waitUntil(_ condition: @escaping @MainActor () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "not within five seconds")
    }

    // MARK: - An organisation's code

    @Test("An organisation's code is confirmed once, by the organisation and the account its server names, and signs in")
    func organisationCode() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        world.server.describesCodes = true
        world.server.installationName = "Acme"
        let flow = scan(world)

        await flow.read(Self.code)
        #expect(confirmation(flow) == ScanFlow.Confirmation(target: .organisation(server: "org.example.test"), name: "Acme", account: "Dee"))
        // Nothing was spent and nothing kept by asking.
        #expect(world.server.calls("POST", "/api/v1/auth/pair").isEmpty)
        #expect(world.store.connection(byId: Self.installation) == nil)

        await flow.confirm()
        #expect(flow.phase == .arrived(.organisation(installationId: Self.installation)))
        #expect(world.store.connection(byId: Self.installation)?.displayName == "Acme")
        #expect(world.server.calls("POST", "/api/v1/auth/pair").count == 1)
        // Confirmed twice, by a second tap, is once.
        await flow.confirm()
        #expect(world.server.calls("POST", "/api/v1/auth/pair").count == 1)
    }

    @Test("Cancelled, the code is not spent, and the scanner looks again")
    func cancelled() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        world.server.describesCodes = true
        let flow = scan(world)
        await flow.read(Self.code)
        #expect(confirmation(flow) != nil)
        flow.scanAgain()
        #expect(flow.phase == .scanning)
        await flow.confirm()
        #expect(flow.phase == .scanning)
        #expect(world.server.calls("POST", "/api/v1/auth/pair").isEmpty)
    }

    @Test("When the code's time is over the names go at once, and it cannot be confirmed any more")
    func namesGoWithTheCode() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        world.server.describesCodes = true
        world.server.installationName = "Acme"
        let flow = scan(world)

        await flow.read(Self.code)
        flow.ahead = .seconds(100)
        flow.checkTime()
        #expect(confirmation(flow)?.account == "Dee", "ten seconds are left")
        flow.ahead = .seconds(110)
        flow.checkTime()
        #expect(flow.phase == .problem(.expired))
        // Nothing the flow still holds names the organisation or the account.
        let left = String(describing: flow.phase)
        #expect(!left.contains("Acme") && !left.contains("Dee") && !left.contains("org.example.test"))
        await flow.confirm()
        #expect(world.server.calls("POST", "/api/v1/auth/pair").isEmpty)
    }

    @Test("The time runs out by itself, with no one touching the phone")
    func timer() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        world.server.describesCodes = true
        world.server.pairingCodeSeconds = 1
        let flow = scan(world)
        await flow.read(Self.code)
        try await waitUntil { flow.phase == .problem(.expired) }
    }

    @Test("A code with no time left is over before it is shown")
    func noTimeLeft() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        world.server.describesCodes = true
        world.server.pairingCodeSeconds = 0
        let flow = scan(world)
        await flow.read(Self.code)
        #expect(flow.phase == .problem(.expired))
    }

    @Test("Expired, used and not known are told apart as the server tells them, and another scan goes on from each")
    func codesThatAreOver() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        world.server.describesCodes = true
        world.server.expirePairingCodes()
        let flow = scan(world)
        await flow.read(Self.code)
        #expect(flow.phase == .problem(.expired))

        let other = try World.make()
        defer { other.cleanup() }
        other.server.describesCodes = true
        other.server.spendPairingCodes()
        let second = scan(other)
        await second.read(Self.code)
        #expect(second.phase == .problem(.used))

        await second.read(Self.code.replacingOccurrences(of: "pair-code-1", with: "made-up"))
        #expect(second.phase == .problem(.unknown))
        other.server.tooManyTries = true
        await second.read(Self.code.replacingOccurrences(of: "pair-code-1", with: "made-up-2"))
        #expect(second.phase == .problem(.organisation(.refused(code: "sign-in-limited", message: "sign-in-limited: the request was refused."))))
        second.scanAgain()
        #expect(second.phase == .scanning)
        #expect(other.server.calls("POST", "/api/v1/auth/pair").isEmpty)
    }

    @Test("A code spent by another phone while it stood here is said to be used")
    func spentMeanwhile() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        world.server.describesCodes = true
        let flow = scan(world)
        await flow.read(Self.code)
        world.server.spendPairingCodes()
        await flow.confirm()
        #expect(flow.phase == .problem(.used))
        #expect(world.store.connection(byId: Self.installation) == nil)
    }

    @Test("A server from before codes were described is not asked: the code is confirmed without an account, and signs in")
    func olderServer() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let flow = scan(world)
        await flow.read(Self.code)
        #expect(confirmation(flow) == ScanFlow.Confirmation(target: .organisation(server: "org.example.test"), name: nil, account: nil))
        #expect(world.server.calls("POST", "/api/v1/auth/pair/describe").isEmpty)
        await flow.confirm()
        #expect(flow.phase == .arrived(.organisation(installationId: Self.installation)))

        // A code it refuses is a refusal in its own words: it cannot say which.
        await refusedByAnOlderServer(world)
    }

    private func refusedByAnOlderServer(_ world: World) async {
        let flow = scan(world)
        await flow.read(Self.code)
        await flow.confirm()
        #expect(flow.phase == .problem(.organisation(.refused(code: "pairing-code-invalid", message: "pairing-code-invalid: the request was refused."))))
    }

    @Test("What an older server's code names is shown no longer than a code has ever lasted")
    func unsaidTime() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        world.server.installationName = "Acme"
        let flow = scan(world)
        await flow.read(Self.code)
        #expect(confirmation(flow)?.name == "Acme")
        flow.ahead = .seconds(120)
        // Confirmed late is not confirmed: the time is looked at first.
        await flow.confirm()
        #expect(flow.phase == .problem(.expired))
        #expect(world.server.calls("POST", "/api/v1/auth/pair").isEmpty)
    }

    @Test("A server that cannot be reached, or is no organisation's, is said so")
    func noOrganisation() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let offline = scan(world, transport: Offline())
        await offline.read(Self.code)
        #expect(offline.phase == .problem(.organisation(.couldNotReach)))

        world.server.installationMode = "single-machine"
        let flow = scan(world)
        await flow.read(Self.code)
        #expect(flow.phase == .problem(.organisation(.notAnOrganisation(mode: "single-machine"))))
    }

    private struct Offline: APITransport {
        func send(_ request: TransportRequest) async throws -> TransportResponse { throw URLError(.notConnectedToInternet) }
    }

    @Test("A person who has to be let in first is told what the server says")
    func askedToJoin() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        world.server.signInStatus = "asked_to_join"
        let flow = scan(world)
        await flow.read(Self.code)
        await flow.confirm()
        #expect(flow.phase == .problem(.waitingForAdmins(message: "Your request is with the Admins.")))
    }

    @Test("An answer to a code that was let go changes nothing")
    func lateAnswer() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        world.server.describesCodes = true
        let held = Held(world.server)
        let flow = scan(world, transport: held)
        flow.open(Self.code)
        #expect(flow.phase == .checking, "the page changes at once")
        try await waitUntil { held.isWaiting }
        flow.scanAgain()
        held.release()
        try await Task.sleep(for: .milliseconds(100))
        #expect(flow.phase == .scanning)
    }

    /// Holds every request until it is released.
    private final class Held: APITransport, @unchecked Sendable {
        private let inner: any APITransport
        private let lock = NSLock()
        private var waiting = false
        private var released = false

        init(_ inner: any APITransport) { self.inner = inner }

        var isWaiting: Bool { lock.withLock { waiting } }
        func release() { lock.withLock { released = true } }

        func send(_ request: TransportRequest) async throws -> TransportResponse {
            lock.withLock { waiting = true }
            while !lock.withLock({ released }) { try await Task.sleep(for: .milliseconds(5)) }
            return try await inner.send(request)
        }
    }

    // MARK: - An address, and what is no code

    @Test("An organisation's address, scanned or typed, leads to its sign-in channels")
    func address() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let flow = scan(world)
        await flow.read("lumenbox://org#server=https%3A%2F%2Forg.example.test")
        #expect(flow.phase == .signingIn)
        #expect(flow.signIn?.phase == .chooseProvider)
        flow.signedIn(installationId: "org-1")
        #expect(flow.phase == .arrived(.organisation(installationId: "org-1")))

        let typed = scan(world)
        await typed.enter(" org.example.test ")
        #expect(typed.phase == .signingIn)
        #expect(typed.signIn?.server?.origin.absoluteString == "https://org.example.test")
        typed.scanAgain()
        #expect(typed.phase == .scanning && typed.signIn == nil)
        // A link typed or pasted is what it is a link to.
        await typed.enter(Self.code)
        #expect(confirmation(typed) != nil)
    }

    @Test("Anything that is not one of LumenBox's codes is said so, and nothing is asked of anyone")
    func notACode() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let flow = scan(world)
        for text in ["https://example.net/welcome", "WIFI:S:guest;;", "lumenbox://pair#server=http%3A%2F%2Forg.example&code=c", ""] {
            await flow.read(text)
            #expect(flow.phase == .problem(.notOurs), "\(text)")
        }
        await flow.enter("not an address")
        #expect(flow.phase == .problem(.notOurs))
        flow.scanAgain()
        flow.pictureHadNoCode()
        #expect(flow.phase == .problem(.nothingInPicture))
        #expect(world.server.calls.isEmpty)
    }

    @Test("After “Keep scanning” the camera's next frames of the same code are passed over for a moment, and another code is not")
    func sameCodeStillInView() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let flow = scan(world)
        flow.seen("https://example.net/welcome")
        try await waitUntil { flow.phase == .problem(.notOurs) }
        // The camera is not listened to off its own page.
        flow.seen(Self.code)
        #expect(flow.phase == .problem(.notOurs))
        flow.scanAgain()
        flow.seen("https://example.net/welcome")
        #expect(flow.phase == .scanning)
        flow.seen(Self.code)
        #expect(flow.phase == .checking)
    }

    // MARK: - A personal Mac's code

    private struct MacWorld {
        let world: World
        let host: LoopbackRelayHost
        let frame: LoopbackClientApiFrame
        let flow: PersonalMacFlow
        let link: String
        let secret: Data
    }

    /// - Parameter direct: the phone reaches the Mac itself, as on one Wi-Fi, and no relay.
    private func macWorld(direct: Bool = false) async throws -> MacWorld {
        let world = try World.make()
        let frame = LoopbackClientApiFrame()
        let secret = Data("offer_Ab12:".utf8) + Data((1...32).map { UInt8($0) })
        let host = try LoopbackRelayHost(initialWindowBytes: 16 * 1024, signsInWith: frame, handlers: frame.handlers)
        await host.rearmPairing(secret: secret)
        try await host.start()
        let relay = try #require(await host.relayURL)
        let straight = try #require(await host.directURL)
        var fragment = URLComponents()
        fragment.queryItems = [
            .init(name: "hostPub", value: host.hostKeypair.publicKey.base64URLEncodedString()),
            // Port 9 is where nothing listens.
            .init(name: "relay", value: direct ? "ws://127.0.0.1:9/ws" : relay.absoluteString),
            .init(name: "route", value: "host_loopback"),
            .init(name: "pairSecret", value: secret.base64URLEncodedString()),
        ] + (direct ? [.init(name: "direct", value: straight.absoluteString)] : [])
        let connector = WebSocketRelayConnector(
            makeSessionConfiguration: {
                let configuration = URLSessionConfiguration.default
                configuration.connectionProxyDictionary = [:]
                return configuration
            },
            initialWindowBytes: 16 * 1024, probeTimeout: 1, handshakeTimeout: 10
        )
        let flow = PersonalMacFlow(
            session: PersonalRelaySession(
                store: world.store, keychain: world.keychain, connector: connector, lockFileURL: world.lockURL,
                allowLoopbackCandidates: true
            ),
            store: world.store, deviceName: "Dee's iPhone", stepUp: nil, reconnectDelay: { _ in 0 }
        )
        return MacWorld(
            world: world, host: host, frame: frame, flow: flow,
            link: "lumenbox://pair#" + (fragment.percentEncodedQuery ?? ""), secret: secret
        )
    }

    private func scan(_ mac: MacWorld) -> ScanFlow {
        ScanFlow(makeSignIn: { fatalError("A Mac's code is no organisation's") }, makePairing: { mac.flow })
    }

    private func tearDown(_ mac: MacWorld) async {
        mac.flow.stop()
        await mac.host.stop()
        mac.world.cleanup()
    }

    @Test("A Mac's code is confirmed by the Mac's own name, asked for without spending it, and pairs", arguments: [false, true])
    func macCode(direct: Bool) async throws {
        let mac = try await macWorld(direct: direct)
        defer { Task { await self.tearDown(mac) } }
        await mac.host.describeCodes(seconds: 90)
        let flow = scan(mac)

        await flow.read(mac.link)
        let shown = try #require(confirmation(flow))
        #expect(shown.name == "Studio Mac")
        #expect(shown.account == nil, "a Mac has one person, and the page does not name them")
        guard case .personalMac(_, let fingerprint) = shown.target else {
            Issue.record("Expected a Mac, got \(shown.target)")
            return
        }
        #expect(fingerprint == PairingConfirmation.fingerprint(of: mac.host.hostKeypair.publicKey))
        #expect(await mac.host.describes == 1)
        #expect(await mac.host.pairAttempts == 0, "asking spends nothing")
        #expect(await mac.host.registeredDevices().isEmpty)

        await flow.confirm(macName: "Studio Mac")
        #expect(flow.phase == .arrived(.personalMac))
        #expect(mac.world.store.connection(byId: "personal-mac")?.displayName == "Studio Mac")
        #expect(await mac.host.pairAttempts == 1)
    }

    @Test("A Mac from before it could say what its code is still pairs, over either path: it is confirmed without a name", arguments: [false, true])
    func olderMac(direct: Bool) async throws {
        let mac = try await macWorld(direct: direct)
        defer { Task { await self.tearDown(mac) } }
        let flow = scan(mac)
        await flow.read(mac.link)
        let shown = try #require(confirmation(flow))
        #expect(shown.name == nil)
        #expect(await mac.host.registeredDevices().isEmpty)
        await flow.confirm(macName: "My Mac")
        #expect(flow.phase == .arrived(.personalMac))
        #expect(await mac.host.registeredDevices().count == 1)
    }

    @Test("A Mac's code that is over says which way, before and after the yes")
    func macCodeOver() async throws {
        let mac = try await macWorld()
        defer { Task { await self.tearDown(mac) } }
        let flow = scan(mac)
        await mac.host.describeCodes(seconds: 0)
        await flow.read(mac.link)
        #expect(flow.phase == .problem(.expired))

        // The Mac shows another code; this one it does not know.
        await mac.host.describeCodes(seconds: 90)
        await mac.host.rearmPairing(secret: Data("offer_next:".utf8) + Data(repeating: 9, count: 32))
        await flow.read(mac.link)
        #expect(flow.phase == .problem(.unknown))

        // It worked when it was asked about, and not when it was confirmed.
        await mac.host.rearmPairing(secret: mac.secret)
        await flow.read(mac.link)
        #expect(confirmation(flow) != nil)
        await mac.host.describeCodes(seconds: 0)
        await mac.host.rearmPairing(secret: Data("offer_last:".utf8) + Data(repeating: 9, count: 32))
        await flow.confirm()
        #expect(flow.phase == .problem(.unknown))
        #expect(mac.world.store.connection(byId: "personal-mac") == nil)
    }

    /// `asked` is how far the first code got before the second is read: not begun, or with the Mac
    /// being asked about it, whose answer then comes after the second was read.
    @Test("A second Mac's code read on the heels of the first is the one that stands", arguments: [false, true])
    func twoCodesAtOnce(asked: Bool) async throws {
        let mac = try await macWorld()
        defer { Task { await self.tearDown(mac) } }
        await mac.host.describeCodes(seconds: 90)
        let other = mac.link.replacingOccurrences(
            of: mac.secret.base64URLEncodedString(),
            with: (Data("offer_other:".utf8) + Data(repeating: 9, count: 32)).base64URLEncodedString()
        )
        let flow = scan(mac), reached = Gate(), release = Gate()
        defer { release.open() }
        if asked { await mac.host.holdNextPairing(reached: reached, release: release) }
        flow.open(other)
        if asked { try await waitUntil { reached.isOpen } }
        flow.open(mac.link)
        release.open()
        try await waitUntil { self.confirmation(flow) != nil }
        await flow.confirm()
        #expect(flow.phase == .arrived(.personalMac))
        #expect(await mac.host.registeredDevices().count == 1)
    }

    @Test("A closed scanner takes nothing more: a photo read late cannot take the place of the next scanner's code")
    func closedScanner() async throws {
        let mac = try await macWorld()
        defer { Task { await self.tearDown(mac) } }
        await mac.host.describeCodes(seconds: 90)
        let closed = scan(mac)
        closed.close()
        let next = scan(mac)
        await next.read(mac.link)
        #expect(confirmation(next) != nil)
        await closed.read(mac.link.replacingOccurrences(of: "host_loopback", with: "host_other"))
        #expect(closed.phase == .scanning)
        await next.confirm()
        #expect(next.phase == .arrived(.personalMac))
    }

    @Test("The Mac's name goes with its code's time, and nothing is paired after")
    func macNameGoes() async throws {
        let mac = try await macWorld()
        defer { Task { await self.tearDown(mac) } }
        await mac.host.describeCodes(seconds: 90)
        let flow = scan(mac)
        await flow.read(mac.link)
        #expect(confirmation(flow)?.name == "Studio Mac")
        flow.ahead = .seconds(90)
        flow.checkTime()
        #expect(flow.phase == .problem(.expired))
        #expect(mac.flow.phase == .scanning(problem: nil), "the code is let go below as well")
        await flow.confirm()
        #expect(await mac.host.pairAttempts == 0)
    }

    @Test("A Mac that is away is said to be away before anything is confirmed")
    func macAway() async throws {
        let mac = try await macWorld()
        defer { Task { await self.tearDown(mac) } }
        await mac.host.setRelayHostRegistered(false)
        let flow = scan(mac)
        await flow.read(mac.link)
        #expect(flow.phase == .problem(.personalMac(.couldNotReach)))
    }

    @Test("A Mac's link that says its own time is over is an expired code, not a foreign one")
    func expiredLink() async throws {
        let mac = try await macWorld()
        defer { Task { await self.tearDown(mac) } }
        let flow = scan(mac)
        await flow.read(mac.link + "&exp=1700000000")
        #expect(flow.phase == .problem(.expired))
        #expect(await mac.host.describes == 0)
    }

    @Test("A Mac is listed by the name typed, else its own, and told apart from another of that name")
    func macNames() {
        func name(_ typed: String, _ told: String?, taken: [String] = []) -> String {
            ScanFlow.macName(typed: typed, told: told, fallback: "Personal Mac", fingerprint: "AE216C2E F5247A37", taken: taken)
        }
        #expect(name("", "Studio Mac") == "Studio Mac")
        #expect(name("  Home ", "Studio Mac") == "Home")
        #expect(name("", "Studio Mac", taken: ["Studio Mac"]) == "Studio Mac · AE216C2E")
        #expect(name("", nil) == "Personal Mac · AE216C2E")
        #expect(name("", String(repeating: "a", count: 60)).count == 40)
    }

    // MARK: - The contract

    private struct Vectors: Decodable {
        struct Vector: Decodable {
            struct Message: Decodable { let payload, ciphertext: String }
            let prologue, initEphemeral, respStaticPub: String
            let messages: [Message]
        }
        let vectors: [Vector]
    }

    @Test("The server's own vectors: the question is sent as the Mac reads it, and each answer is read as the Mac wrote it")
    func vectors() throws {
        // `clients/contract/vectors/pairing-code.json` of fakechris/lumenbox at contract 1.36.31,
        // ahead of the vendored package (`VendoredContract`): kept here until that moves.
        let url = try #require(Bundle.module.url(forResource: "pairing-code-vectors", withExtension: "json"))
        let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url)).vectors
        var answers: [PairingCodeAnswer] = []
        for vector in vectors {
            let question = ContractPackageFiles.hex(vector.messages[0].payload)
            let (message1, state) = try NoiseHandshakes.startNKInitiator(
                responderStaticPublicKey: ContractPackageFiles.hex(vector.respStaticPub),
                prologue: ContractPackageFiles.hex(vector.prologue), payload: question,
                ephemeralKeypair: try X25519Keypair(privateKeySeed: ContractPackageFiles.hex(vector.initEphemeral))
            )
            #expect(ContractPackageFiles.hex(message1) == vector.messages[0].ciphertext)
            let (payload, _) = try state.completeMessage2(ContractPackageFiles.hex(vector.messages[1].ciphertext))
            #expect(ContractPackageFiles.hex(payload) == vector.messages[1].payload)
            answers.append(PairingCodeAnswer(try JSONDecoder().decode(PairingCodeDescription.self, from: payload)))

            // This phone's own question has the same fields, whatever their order, and never its key.
            let secret = try #require((try JSONSerialization.jsonObject(with: question) as? [String: Any])?["pairSecret"] as? String)
            let offer = ParsedPairingOffer(
                hostPublicKey: ContractPackageFiles.hex(vector.respStaticPub), relayURL: "wss://relay.example.net", routeId: "r",
                pairSecret: try #require(Data(base64URLEncoded: secret)), directURLs: []
            )
            let mine = try JSONSerialization.jsonObject(with: WebSocketRelayConnector.describeRequest(for: offer)) as? NSDictionary
            #expect(mine == (try JSONSerialization.jsonObject(with: question) as? NSDictionary))
        }
        #expect(answers == [.works(installation: "Ana's Mac", account: "Ana", seconds: 97), .expired, .used, .unknown])
        // A status from a later server is a code that does not work here.
        let later = try JSONDecoder().decode(PairingCodeDescription.self, from: Data(#"{"status":"paused"}"#.utf8))
        #expect(PairingCodeAnswer(later) == .unknown)
    }
}
