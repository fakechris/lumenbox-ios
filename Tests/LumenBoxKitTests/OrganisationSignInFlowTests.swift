import CryptoKit
import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxHealth
@testable import LumenBoxContract
@testable import LumenBoxSecurity
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// The sign-in browser as a test answers it: with the address the server would send the app to.
final class ScriptedWebAuth: WebAuthPresenter, @unchecked Sendable {
    private let lock = NSLock()
    private var opened: [(url: URL, callback: WebAuthCallback)] = []
    private let answer: @Sendable (URL, WebAuthCallback) async throws -> URL

    init(_ answer: @escaping @Sendable (URL, WebAuthCallback) async throws -> URL) {
        self.answer = answer
    }

    var openings: [(url: URL, callback: WebAuthCallback)] {
        lock.withLock { opened }
    }

    func openSignIn(_ url: URL, callback: WebAuthCallback) async throws -> URL {
        lock.withLock { opened.append((url, callback)) }
        return try await answer(url, callback)
    }
}

/// The origins the flow reached for.
private final class OriginRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [URL] = []

    var origins: [URL] { lock.withLock { values } }

    func note(_ url: URL) { lock.withLock { values.append(url) } }
}

/// A transport that reaches nothing, as a phone off the network or a server that is down.
private final class UnreachableTransport: APITransport, @unchecked Sendable {
    private let failure: @Sendable () throws -> TransportResponse

    init(_ failure: @escaping @Sendable () throws -> TransportResponse) {
        self.failure = failure
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        try failure()
    }
}

@Suite("The sign-in screens' flow", .timeLimit(.minutes(2)))
@MainActor
struct OrganisationSignInFlowTests {
    private func makeFlow(
        world: World,
        webAuth: ScriptedWebAuth,
        transport: ((URL) -> any APITransport)? = nil,
        resuming: JoinWait? = nil
    ) -> OrganisationSignInFlow {
        OrganisationSignInFlow(
            transport: transport ?? { _ in world.server },
            webAuth: webAuth,
            deviceName: "Dee's iPhone",
            stepUp: nil,
            waits: JoinWaitStore(keychain: world.keychain),
            resuming: resuming,
            installed: { try world.store.currentConnection(byId: $0) },
            makeSession: { server in
                DeviceSession(
                    connectionId: OrganisationInstallation.identity(of: server.origin),
                    transport: world.server,
                    keychain: world.keychain,
                    store: world.store,
                    lockFileURL: world.lockURL,
                    installation: OrganisationInstallation.connection(for: server)
                )
            }
        )
    }

    /// The browser comes back with the code, as the server sends it.
    private func agreeingBrowser(_ world: World) -> ScriptedWebAuth {
        ScriptedWebAuth { url, _ in world.server.callbackURL(for: url, redirect: .default) }
    }

    @Test("An address that is not one is said so, before anything is asked of the network")
    func addressScreen() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let flow = makeFlow(world: world, webAuth: agreeingBrowser(world))

        #expect(flow.phase == .address(problem: nil))
        #expect(!flow.isBusy)
        flow.address = "   "
        await flow.submitAddress()
        #expect(flow.phase == .address(problem: .notAnAddress))
        flow.address = "http://box.example.test"
        await flow.submitAddress()
        guard case .address(problem: let problem) = flow.phase else {
            Issue.record("Expected the address screen, got \(flow.phase)")
            return
        }
        #expect(problem != nil)
        #expect(world.server.calls.isEmpty)
    }

    @Test("The address leads to the organisation and its sign-in channels")
    func discoversChannels() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let origins = OriginRecorder()
        let flow = makeFlow(world: world, webAuth: agreeingBrowser(world), transport: { origin in
            origins.note(origin)
            return world.server
        })

        flow.address = "  org.example.test/mobile  "
        await flow.submitAddress()

        #expect(flow.phase == .chooseProvider)
        #expect(flow.providers.map(\.id) == ["dt-acme", "fs-acme"])
        #expect(flow.server?.meta.api == "1.3")
        #expect(origins.origins.map(\.absoluteString) == ["https://org.example.test"])
        #expect(world.server.calls.map(\.path) == ["/api/v1/meta", "/api/v1/auth/providers"])
        // Nothing is kept before a sign-in succeeds.
        #expect(world.entries(of: "conn.\(OrganisationInstallation.identity(of: URL(string: "https://org.example.test")!))").isEmpty)
    }

    @Test("A personal Mac's server is not an organisation, and the person is told so")
    func personalInstallation() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        world.server.installationMode = "single-machine"
        let flow = makeFlow(world: world, webAuth: agreeingBrowser(world))

        flow.address = "mac.example.test"
        await flow.submitAddress()

        #expect(flow.phase == .failed(.notAnOrganisation(mode: "single-machine")))
        flow.retry()
        #expect(flow.phase == .address(problem: nil))
        flow.address = "box.example.test"
        await flow.submitAddress()
        #expect(flow.phase == .failed(.notAnOrganisation(mode: "single-machine")))
    }

    @Test("A channel opens the sign-in browser, and the code signs the device in")
    func signInThroughAChannel() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let browser = agreeingBrowser(world)
        let flow = makeFlow(world: world, webAuth: browser)

        flow.address = "org.example.test"
        await flow.submitAddress()
        let dingtalk = try #require(flow.providers.first { $0.type == .known(.dingtalk) })
        await flow.signIn(through: dingtalk)

        let connectionId = OrganisationInstallation.identity(of: URL(string: "https://org.example.test")!)
        #expect(flow.phase == .signedIn(connectionId: connectionId, me: Me(id: "p_dee", name: "Dee", role: .known(.driver), homeAgentId: "a7", credential: FakeOrganisationServer.deeCredential)))
        let opening = try #require(browser.openings.first)
        #expect(opening.url.absoluteString.hasPrefix("https://org.example.test/auth/dingtalk?device="))
        #expect(opening.callback == .customScheme("lumenbox"))
        #expect(flow.server?.origin == URL(string: "https://org.example.test"))
        // The installation is in the list, under a name of its own.
        let installation = try #require(world.store.connection(byId: connectionId))
        #expect(installation.kind == .organisation)
        #expect(installation.displayName == "org.example.test")
        #expect(installation.serverOriginOrRelayURL == "https://org.example.test")
        #expect(installation.connId == connectionId)
    }

    /// Signed in through DingTalk, and asked to join: the phone waits.
    private func waiting(in world: World) async -> OrganisationSignInFlow {
        world.server.signInStatus = "asked_to_join"
        world.server.offersWait = true
        world.server.installationName = "Acme"
        let flow = makeFlow(world: world, webAuth: agreeingBrowser(world))
        flow.address = "org.example.test"
        await flow.submitAddress()
        await flow.signIn(through: World.dingtalk)
        return flow
    }

    private static let waitPath = "/api/v1/auth/join/check"

    @Test("The waiting page signs in by itself once an Admin lets the person in")
    func waitsForAdmins() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let fixture = JourneyFixture(world.root)
        let flow = await waiting(in: world)
        flow.journeys = fixture.store
        #expect(flow.wait?.name == "Acme")
        #expect(flow.phase == .askedToJoin(message: "Your request is with the Admins."))

        await flow.checkWithAdmins()
        #expect(flow.phase == .askedToJoin(message: "Your request is with the Admins."), "still with them")
        let page = Task { await flow.waitForAdmins() }
        world.server.signInStatus = "authenticated"
        await page.value
        #expect(flow.signedInTo == OrganisationInstallation.identity(of: URL(string: FakeOrganisationServer.origin)!))
        #expect(world.store.topLevelNeedsYouProjection().count == 1)
        #expect(flow.wait == nil)
        #expect(JoinWaitStore(keychain: world.keychain).load() == nil, "nothing is asked with again")
        #expect(fixture.next?.result == .success)
        let asked = world.server.calls("POST", Self.waitPath)
        #expect(asked.count >= 2)
        #expect(Set(asked.map { $0.headers["Idempotency-Key"] }).count == asked.count, "each question under its own key")
        #expect(asked.allSatisfy { $0.headers["Authorization"] == nil })
    }

    @Test("A wait outlives the app, and goes on where it was")
    func waitsOverALaunch() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        _ = await waiting(in: world)

        let kept = try #require(JoinWaitStore(keychain: world.keychain).load())
        #expect(kept.name == "Acme")
        #expect(kept.installationId == OrganisationInstallation.identity(of: URL(string: FakeOrganisationServer.origin)!))
        let later = makeFlow(world: world, webAuth: agreeingBrowser(world), resuming: kept)
        #expect(later.phase == .askedToJoin(message: "Your request is with the Admins."))
        world.server.signInStatus = "authenticated"
        await later.checkWithAdmins()
        #expect(later.signedInTo == kept.installationId)
        #expect(JoinWaitStore(keychain: world.keychain).load() == nil)
    }

    @Test("A late approval never takes the place of a sign-in made since")
    func lateApproval() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let flow = await waiting(in: world)
        let account = try #require(flow.wait?.installationId)
        world.server.signInStatus = "authenticated"
        let gate = ChatGate()
        world.server.joinAnswers = gate
        let question = Task { await flow.checkWithAdmins() }
        try await gate.waitUntilArrived(within: .seconds(10))

        let later = makeFlow(world: world, webAuth: agreeingBrowser(world))
        later.address = "org.example.test"
        await later.submitAddress()
        await later.signIn(through: World.dingtalk)
        #expect(later.signedInTo == account)
        let kept = try #require(try world.store.readRefreshToken(forConnectionId: account))

        await gate.release()
        await question.value
        #expect(try world.store.readRefreshToken(forConnectionId: account) == kept)
        #expect(flow.signedInTo == nil)
        #expect(JoinWaitStore(keychain: world.keychain).load() == nil)
    }

    /// Reaches the server only once the gate is open.
    private struct HeldTransport: APITransport {
        let server: FakeOrganisationServer
        let gate: ChatGate

        func send(_ request: TransportRequest) async throws -> TransportResponse {
            await gate.wait()
            return try await server.send(request)
        }
    }

    @Test("Nor when the sign-in was made while a wait kept from before still looked its server up")
    func lateApprovalAfterALaunch() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        _ = await waiting(in: world)
        let wait = try #require(JoinWaitStore(keychain: world.keychain).load())
        world.server.signInStatus = "authenticated"
        let gate = ChatGate()
        let held = HeldTransport(server: world.server, gate: gate)
        let resumed = makeFlow(world: world, webAuth: agreeingBrowser(world), transport: { _ in held }, resuming: wait)
        let question = Task { await resumed.checkWithAdmins() }
        try await gate.waitUntilArrived(within: .seconds(10))

        let later = makeFlow(world: world, webAuth: agreeingBrowser(world))
        later.address = "org.example.test"
        await later.submitAddress()
        await later.signIn(through: World.dingtalk)
        #expect(later.signedInTo == wait.installationId)
        let kept = try #require(try world.store.readRefreshToken(forConnectionId: wait.installationId))

        await gate.release()
        await question.value
        #expect(world.server.calls("POST", Self.waitPath).count == 1, "the old request was approved")
        #expect(try world.store.readRefreshToken(forConnectionId: wait.installationId) == kept)
        #expect(resumed.signedInTo == nil)
    }

    @Test("Given up while an approval waits to be kept: nobody is signed in")
    func approvalHeldAtTheLock() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let flow = await waiting(in: world)
        world.server.signInStatus = "authenticated"
        let lock = try await CrossProcessFileLock.lock(at: world.lockURL)
        let question = Task { await flow.checkWithAdmins() }
        while world.server.calls("POST", Self.waitPath).isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        // Long enough to have read the answer and to stand at the lock.
        try await Task.sleep(for: .milliseconds(200))

        flow.stopWaiting()
        lock.unlock()
        await question.value
        #expect(flow.signedInTo == nil)
        #expect(world.store.topLevelNeedsYouProjection().isEmpty)
    }

    @Test("Given up while an approval is on its way: nobody is signed in")
    func approvalAfterStopping() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let flow = await waiting(in: world)
        world.server.signInStatus = "authenticated"
        let gate = ChatGate()
        world.server.joinAnswers = gate
        let question = Task { await flow.checkWithAdmins() }
        try await gate.waitUntilArrived(within: .seconds(10))

        flow.stopWaiting()
        await gate.release()
        await question.value
        #expect(flow.phase == .address(problem: nil))
        #expect(flow.signedInTo == nil)
        #expect(world.store.topLevelNeedsYouProjection().isEmpty)
    }

    @Test("A server in trouble as the app opens again ends no wait")
    func waitsOutTroubleAfterALaunch() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        _ = await waiting(in: world)
        let kept = try #require(JoinWaitStore(keychain: world.keychain).load())
        let later = makeFlow(world: world, webAuth: agreeingBrowser(world), resuming: kept)
        world.server.signInStatus = "authenticated"
        for status in [503, 429] {
            world.server.metaStatus = status
            await later.checkWithAdmins()
            #expect(later.wait == kept)
            #expect(later.waitsUnreached)
        }
        world.server.metaStatus = nil
        await later.checkWithAdmins()
        #expect(later.signedInTo == kept.installationId)
    }

    @Test("Turned down, or given up: the wait is over, and the person may sign in again")
    func waitOver() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let flow = await waiting(in: world)
        world.server.requestDismissed = true
        await flow.waitForAdmins()
        #expect(flow.phase == .failed(.joinDeclined))
        #expect(flow.wait == nil)
        #expect(JoinWaitStore(keychain: world.keychain).load() == nil)
        flow.retry()
        #expect(flow.phase == .chooseProvider)

        world.server.requestDismissed = false
        await flow.signIn(through: World.dingtalk)
        #expect(flow.wait != nil, "asked again")
        flow.stopWaiting()
        #expect(flow.phase == .address(problem: nil))
        #expect(JoinWaitStore(keychain: world.keychain).load() == nil)
        let asked = world.server.calls("POST", Self.waitPath).count
        await flow.checkWithAdmins()
        #expect(world.server.calls("POST", Self.waitPath).count == asked, "nothing is asked any more")
    }

    @Test("A wait that ended otherwise, or that a server before 1.38 ended, is over and not declined")
    func waitOverButNotDeclined() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let flow = await waiting(in: world)
        world.server.dismissedCode = "join-wait-over"
        world.server.requestDismissed = true
        await flow.waitForAdmins()
        #expect(flow.phase == .failed(.joinWaitOver))
        #expect(flow.wait == nil)
    }

    @Test("No answer ends no wait: the question goes again under the same key, and the person is told it is being tried")
    func waitsOffTheNetwork() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let flow = await waiting(in: world)
        world.server.lostJoinChecks = 1
        await flow.checkWithAdmins()
        #expect(flow.waitsUnreached)
        // A page of someone else's in between is no word of the server's.
        world.server.joinCheckStatus = 404
        await flow.checkWithAdmins()
        world.server.joinCheckStatus = 503
        await flow.checkWithAdmins()
        #expect(flow.phase == .askedToJoin(message: "Your request is with the Admins."))
        #expect(flow.waitsUnreached)
        world.server.joinCheckStatus = nil
        await flow.checkWithAdmins()
        #expect(!flow.waitsUnreached)
        let keys = world.server.calls("POST", Self.waitPath).map { $0.headers["Idempotency-Key"] }
        #expect(keys.count == 4 && Set(keys).count == 1, "one question, asked until it was answered")
        #expect(flow.wait != nil)
    }

    @Test("A person not let in yet gets the waiting page, and nothing is kept")
    func askedToJoinPage() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let fixture = JourneyFixture(world.root)
        world.server.signInStatus = "asked_to_join"
        let browser = agreeingBrowser(world)
        let flow = makeFlow(world: world, webAuth: browser)

        flow.journeys = fixture.store
        flow.address = "org.example.test"
        await flow.submitAddress()
        await flow.signIn(through: World.dingtalk)

        #expect(flow.phase == .askedToJoin(message: "Your request is with the Admins."))
        #expect(browser.openings.count == 1)
        #expect(world.store.topLevelNeedsYouProjection().isEmpty)
        #expect(flow.wait == nil, "a server from before the wait gives nothing to ask with")
        await flow.waitForAdmins()
        #expect(world.server.calls("POST", Self.waitPath).isEmpty)
        let waiting = try #require(fixture.next)
        #expect(waiting.event == .login)
        #expect(waiting.result == .auth)
        fixture.store.acknowledge(waiting, accepted: false)
        // Waiting over, the person tries the channels again.
        world.server.signInStatus = "authenticated"
        flow.tryAgain()
        #expect(flow.phase == .chooseProvider)
        await flow.signIn(through: World.dingtalk)
        guard case .signedIn = flow.phase else {
            Issue.record("Expected to be signed in, got \(flow.phase)")
            return
        }
        #expect(fixture.next?.result == .success)
        #expect(fixture.next?.id != waiting.id)
        #expect(world.store.topLevelNeedsYouProjection().count == 1)
    }

    @Test("Closing the sign-in browser brings the person back to the channels")
    func closedBrowser() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let browser = ScriptedWebAuth { _, _ in throw WebAuthError.cancelled }
        let flow = makeFlow(world: world, webAuth: browser)

        flow.address = "org.example.test"
        await flow.submitAddress()
        await flow.signIn(through: World.dingtalk)

        #expect(flow.phase == .chooseProvider)
        #expect(world.server.calls("POST", "/api/v1/auth/oauth/exchange").isEmpty)
        #expect(world.store.topLevelNeedsYouProjection().isEmpty)
        flow.backToAddress()
        #expect(flow.phase == .address(problem: nil))
        #expect(flow.providers.isEmpty)
    }

    @Test("A refusal is shown with its reason, and the person can choose a channel again")
    func refusedSignIn() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let browser = ScriptedWebAuth { url, _ in
            world.server.refusalURL(for: url, redirect: .default, code: "access_denied", description: "Dee declined")
        }
        let flow = makeFlow(world: world, webAuth: browser)

        flow.address = "org.example.test"
        await flow.submitAddress()
        await flow.signIn(through: World.dingtalk)

        #expect(flow.phase == .failed(.refused(code: "access_denied", message: "Dee declined")))
        flow.retry()
        #expect(flow.phase == .chooseProvider)
    }

    @Test("A server that cannot be reached is said so, with no failure left when the screen closes")
    func unreachable() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let down = UnreachableTransport { throw URLError(.notConnectedToInternet) }
        let flow = OrganisationSignInFlow(
            transport: { _ in down }, webAuth: agreeingBrowser(world), deviceName: "Dee's iPhone", stepUp: nil,
            installed: { _ in nil }, makeSession: { _ in world.session() }
        )

        flow.address = "box.example.test"
        await flow.submitAddress()
        #expect(flow.phase == .failed(.couldNotReach))

        let cancelled = OrganisationSignInFlow(
            transport: { _ in UnreachableTransport { throw URLError(.cancelled) } }, webAuth: agreeingBrowser(world),
            deviceName: "Dee's iPhone", stepUp: nil, installed: { _ in nil }, makeSession: { _ in world.session() }
        )
        cancelled.address = "box.example.test"
        await cancelled.submitAddress()
        #expect(cancelled.phase == .address(problem: nil))
    }

    @Test("A pairing code signs the device in without the browser")
    func pairingCode() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let browser = ScriptedWebAuth { _, _ in
            Issue.record("A pairing code must not open the browser")
            throw WebAuthError.failedToStart
        }
        let flow = makeFlow(world: world, webAuth: browser)
        let offer = try OrganisationPairingOffer.parse("lumenbox://pair#server=https%3A%2F%2Forg.example.test&code=pair-code-1")

        await flow.signIn(with: offer)

        #expect(flow.phase == .signedIn(connectionId: OrganisationInstallation.identity(of: URL(string: "https://org.example.test")!), me: Me(id: "p_dee", name: "Dee", role: .known(.driver), homeAgentId: "a7", credential: FakeOrganisationServer.deeCredential)))
        #expect(browser.openings.isEmpty)
        #expect(world.server.calls("POST", "/api/v1/auth/pair").count == 1)

        // A code that no longer works is a refusal with its reason.
        let again = makeFlow(world: world, webAuth: browser)
        await again.signIn(with: offer)
        #expect(again.phase == .failed(.refused(code: "pairing-code-invalid", message: "pairing-code-invalid: the request was refused.")))
    }

    @Test("The same server is always the same installation")
    func installationIdentity() {
        func identity(_ origin: String) -> String {
            OrganisationInstallation.identity(of: URL(string: origin)!)
        }
        #expect(identity("https://org.example.test") == identity("https://org.example.test/"))
        #expect(identity("https://org.example.test") != identity("https://other.example.test"))
        #expect(identity("https://org.example.test") != identity("https://org.example.test:8443"))
        #expect(identity("https://Org.Example.Test") == identity("https://org.example.test"))
        // A directory name, nothing else.
        #expect(identity("https://org.example.test").range(of: "^org-[0-9a-f]{24}$", options: .regularExpression) != nil)

        let meta = ServerMeta(api: "1.3", server: "0.4.13", installation: ServerInstallationDescriptor(mode: .known(.organisation), name: "Acme"))
        let named = OrganisationInstallation.connection(for: OrganisationServer(origin: URL(string: "https://org.example.test")!, meta: meta, providers: []))
        #expect(named.displayName == "Acme")
        #expect(named.kind == .organisation)
        #expect(named.id == named.connId)
    }

    @Test("The step-up key a device registers is the one its signer holds")
    func stepUpRegistration() async throws {
        let signer = BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "se-abc_DEF-123"))
        let registration = try StepUpKeyRegistration(signer: signer)

        #expect(registration.stepUpKeyId == "se-abc_DEF-123")
        #expect(registration.stepUpKeyId.range(of: "^[A-Za-z0-9._:-]{1,100}$", options: .regularExpression) != nil)
        #expect(registration.stepUpPublicKey.range(of: "^[A-Za-z0-9_-]{1,400}$", options: .regularExpression) != nil)
        var base64 = registration.stepUpPublicKey.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64.append("=") }
        let restored = try StepUpVerifier.publicKey(fromSpki: Data(base64Encoded: base64)!)
        let held = try StepUpVerifier.publicKey(fromSpki: signer.publicKeySpki())
        #expect(restored.rawRepresentation == held.rawRepresentation)

        // Registered at the exchange, and taken by the server's rules.
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let pending = try await session.startOAuth(provider: World.dingtalk)
        let signIn = try await session.finishOAuth(
            pending, callback: world.server.callbackURL(for: pending.authorizationURL, redirect: pending.redirect), deviceName: "Dee's iPhone", stepUp: registration
        )
        #expect(signIn.authenticated != nil)
        #expect(world.server.registeredStepUpKey?.id == "se-abc_DEF-123")
    }

    @Test("When the transport underneath wipes the installation itself and throws, the session still ends")
    func wipeReportedByThrowing() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let throwing = Flag()
        let session = world.session(transport: GatedTransport(world.server, throwing: throwing))
        let signedIn = try await world.signIn(through: session)
        let tokens = try #require(signedIn.authenticated?.tokens)
        _ = try world.cacheSomething()
        throwing.isRaised = true
        let transport = DeviceAuthenticatedTransport(session: session)

        await #expect(throws: DeviceSessionError.accessRemoved) {
            _ = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/me"))
        }
        #expect(await session.state == .signedOut)
        #expect(world.entries(of: world.namespace).isEmpty)
        #expect(world.store.connection(byId: "org-acme") == nil)
        #expect(await nextEvent(of: session) == .ended(reason: .accessRemoved, wipeComplete: true))
        #expect(tokens.accessToken.hasPrefix("lbxd_"))
    }

    @Test("A query stays a query on the wire, under whatever path the server is reached by")
    func directTransportKeepsTheQuery() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let urls = OriginRecorder()
        func answering() -> DirectHTTPSTransport.RoundTripper {
            { request in
                urls.note(request.url!)
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
        let plain = DirectHTTPSTransport(baseURL: URL(string: "https://org.example.test")!, connectionId: "org-acme", store: world.store, roundTrip: answering())
        let slash = DirectHTTPSTransport(baseURL: URL(string: "https://org.example.test/")!, connectionId: "org-acme", store: world.store, roundTrip: answering())
        let behindProxy = DirectHTTPSTransport(baseURL: URL(string: "https://proxy.example.test/box/")!, connectionId: "org-acme", store: world.store, roundTrip: answering())
        let escaped = DirectHTTPSTransport(baseURL: URL(string: "https://proxy.example.test/team%20box")!, connectionId: "org-acme", store: world.store, roundTrip: answering())

        _ = try await plain.send(TransportRequest(method: "GET", path: "/api/v1/devices?cursor=2&limit=50"))
        _ = try await slash.send(TransportRequest(method: "GET", path: "/api/v1/me"))
        _ = try await behindProxy.send(TransportRequest(method: "GET", path: "/api/v1/me"))
        _ = try await escaped.send(TransportRequest(method: "GET", path: "/api/v1/me"))

        #expect(urls.origins.map(\.absoluteString) == [
            "https://org.example.test/api/v1/devices?cursor=2&limit=50",
            "https://org.example.test/api/v1/me",
            "https://proxy.example.test/box/api/v1/me",
            "https://proxy.example.test/team%20box/api/v1/me",
        ])
    }

    @Test("Only a sign-in in its browser waits for the callback; at any other phase a callback is stale (`INV-2666`)")
    func waitingForTheCallback() {
        let oauth = AuthProvider(id: "dt-acme", type: .known(.dingtalk), displayName: "Acme DingTalk")
        #expect(OrganisationSignInFlow.Phase.signingIn(.oauth(oauth)).waitsForCallback)
        #expect(!OrganisationSignInFlow.Phase.signingIn(.pairingCode).waitsForCallback, "the QR code is read on the page, and nothing comes back to this phone")
        for elsewhere: OrganisationSignInFlow.Phase in [
            .address(problem: nil), .discovering(address: "box.example.net"), .chooseProvider,
            .askedToJoin(message: "later"), .signedIn(connectionId: "org-acme", me: nil), .failed(.couldNotReach),
        ] {
            #expect(!elsewhere.waitsForCallback, "\(elsewhere)")
        }
    }
}
