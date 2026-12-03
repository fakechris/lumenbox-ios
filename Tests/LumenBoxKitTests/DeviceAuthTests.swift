import CryptoKit
import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// One installation, its keychain, its cache directory and the organisation's server.
struct World {
    static let installation = InstallationConnection(
        id: "org-acme",
        connId: "c-acme",
        kind: .organisation,
        displayName: "Acme",
        serverOriginOrRelayURL: "https://org.example.test"
    )
    static let dingtalk = AuthProvider(id: "dt-acme", type: .known(.dingtalk), displayName: "Acme DingTalk")

    let server = FakeOrganisationServer()
    let keychain: any KeychainStoreProtocol
    /// Everything a keychain namespace holds, for tests that check what was or was not kept.
    private let entriesOf: @Sendable (String) -> [String: Data]
    let root: URL
    let store: InstallationStore
    var lockURL: URL { root.appendingPathComponent("refresh.lock") }

    static func make(
        keychain: (any KeychainStoreProtocol)? = nil,
        entries: (@Sendable (String) -> [String: Data])? = nil
    ) throws -> World {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("lumenbox-auth-\(UUID().uuidString)", isDirectory: true)
        let memory = InMemoryKeychainStore()
        let keychain = keychain ?? memory
        return World(
            keychain: keychain,
            entriesOf: entries ?? { memory.entries(namespace: $0) },
            root: root,
            store: try InstallationStore(keychain: keychain, rootDirectory: root)
        )
    }

    var namespace: String { "conn.\(Self.installation.id)" }

    func entries(of namespace: String) -> [String: Data] { entriesOf(namespace) }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }

    func session(transport: (any APITransport)? = nil) -> DeviceSession {
        DeviceSession(
            connectionId: Self.installation.id,
            transport: transport ?? server,
            keychain: keychain,
            store: store,
            lockFileURL: lockURL,
            installation: Self.installation
        )
    }

    func entry(_ key: String) -> String? {
        entries(of: namespace)[key].flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Signs in the way the app does: start, the sign-in browser, the return with the code.
    func signIn(
        through session: DeviceSession,
        provider: AuthProvider = dingtalk,
        deviceName: String = "Dee's iPhone",
        stepUp: StepUpKeyRegistration? = nil
    ) async throws -> DeviceSignIn {
        let pending = try await session.startOAuth(provider: provider)
        let callback = server.callbackURL(
            for: pending.authorizationURL, redirect: pending.redirect, state: pending.state
        )
        return try await session.finishOAuth(pending, callback: callback, deviceName: deviceName, stepUp: stepUp)
    }

    /// Something in the encrypted cache, as a signed-in launch leaves it.
    func cacheSomething() throws -> URL {
        let offline = try store.offlineStore(forConnectionId: Self.installation.id)
        try offline.putText("top secret", table: "inbox", key: "row-1")
        return offline.databaseURL
    }
}

/// What the installation keeps in the keychain, by entry name.
private enum Keys {
    static let refreshToken = "refreshToken"
    static let deviceId = "deviceId"
    static let refreshTokenExpiresAt = "refreshTokenExpiresAt"
    static let refreshAttempt = "refreshAttempt"
    static let personId = "personId"
    static let dbKey = "dbKey"
}

/// The first thing a new reader is told; a session that already ended says so at once.
func nextEvent(of session: DeviceSession) async -> DeviceSessionEvent? {
    var iterator = await session.events().makeAsyncIterator()
    return await iterator.next()
}

private actor AccessRemovedResponseGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var started = false

    func wait() async {
        await withCheckedContinuation { continuation in
            started = true
            self.continuation = continuation
        }
    }

    func hasStarted() -> Bool { started }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private final class GatedAccessRemovedTransport: APITransport, @unchecked Sendable {
    private let downstream: any APITransport
    private let gate: AccessRemovedResponseGate

    init(downstream: any APITransport, gate: AccessRemovedResponseGate) {
        self.downstream = downstream
        self.gate = gate
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        guard request.path == "/api/v1/me" else { return try await downstream.send(request) }
        await gate.wait()
        return TransportResponse(
            statusCode: 401,
            headers: ["content-type": "application/json"],
            body: Data("{\"code\":\"access-removed\",\"error\":\"Directory marked left\",\"requestId\":\"req_1\"}".utf8)
        )
    }
}

/// A keychain that can be told to refuse deleting a namespace, as the system one does on a phone
/// that has not been unlocked since it restarted.
final class UnwillingKeychain: KeychainStoreProtocol, @unchecked Sendable {
    private let base = InMemoryKeychainStore()
    private let lock = NSLock()
    private var refusing = false

    var refusesDeletion: Bool {
        get { lock.withLock { refusing } }
        set { lock.withLock { refusing = newValue } }
    }

    func write(namespace: String, key: String, data: Data) throws {
        try base.write(namespace: namespace, key: key, data: data)
    }

    func read(namespace: String, key: String) throws -> Data? {
        try base.read(namespace: namespace, key: key)
    }

    func deleteNamespace(_ namespace: String) throws {
        if refusesDeletion { throw NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed)) }
        try base.deleteNamespace(namespace)
    }

    func deleteAll() throws {
        try base.deleteAll()
    }

    func entries(namespace: String) -> [String: Data] {
        base.entries(namespace: namespace)
    }
}

/// A flag a test flips while a request is under way.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false

    var isRaised: Bool {
        get { lock.withLock { raised } }
        set { lock.withLock { raised = newValue } }
    }
}

/// Holds the next refresh answer until the test lets it go.
actor RefreshGate {
    private var isOpen = false
    private var hasArrived = false
    private var arrivals: [CheckedContinuation<Void, Never>] = []
    private var held: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        guard !isOpen else { return }
        hasArrived = true
        arrivals.forEach { $0.resume() }
        arrivals.removeAll()
        await withCheckedContinuation { held.append($0) }
    }

    func waitUntilHeld() async {
        guard !hasArrived else { return }
        await withCheckedContinuation { arrivals.append($0) }
    }

    func open() {
        isOpen = true
        hasArrived = true
        arrivals.forEach { $0.resume() }
        arrivals.removeAll()
        held.forEach { $0.resume() }
        held.removeAll()
    }
}

/// The fake server behind a gate on `/auth/refresh`, or throwing `access-removed` as
/// `DirectHTTPSTransport` does once it wiped the installation itself.
final class GatedTransport: APITransport, @unchecked Sendable {
    let base: FakeOrganisationServer
    let gate: RefreshGate
    let throwing: Flag

    init(_ base: FakeOrganisationServer, gate: RefreshGate = RefreshGate(), throwing: Flag = Flag()) {
        self.base = base
        self.gate = gate
        self.throwing = throwing
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        if throwing.isRaised {
            throw ApiErrorEnvelope(code: "access-removed", error: "Directory marked left", requestId: "req_1")
        }
        if request.path == "/api/v1/auth/refresh" { await gate.hold() }
        return try await base.send(request)
    }
}

@Suite("Organisation sign-in with device credentials", .timeLimit(.minutes(2)))
struct DeviceAuthTests {
    // MARK: - PKCE and the redirect

    @Test("The challenge is the RFC 7636 appendix B vector")
    func pkceChallengeIsTheRFCVector() throws {
        let code = try #require(PKCECode(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"))
        #expect(code.challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        #expect(PKCECode.method == "S256")
    }

    @Test("Generated codes meet the server's rules and never repeat")
    func generatedCodesMeetTheRules() throws {
        let pattern = "^[A-Za-z0-9._~-]{43,128}$"
        var seen = Set<String>()
        for _ in 0..<32 {
            let code = PKCECode.generate()
            #expect(code.verifier.range(of: pattern, options: .regularExpression) != nil)
            #expect(code.verifier.count == 43)
            #expect(code.challenge.range(of: "^[A-Za-z0-9_-]{43}$", options: .regularExpression) != nil)
            seen.insert(code.verifier)
        }
        #expect(seen.count == 32)
        #expect(PKCECode(verifier: "too-short") == nil)
        #expect(PKCECode(verifier: String(repeating: "a", count: 129)) == nil)
        #expect(PKCECode(verifier: "invalid character in the verifier!!!!!!!!!!!!!!") == nil)
    }

    @Test("The redirect takes the app scheme, loopback for development, and an https app link")
    func acceptedRedirects() throws {
        try SignInRedirect.default.validate()
        #expect(SignInRedirect.default.uri == "lumenbox://oauth/callback")
        #expect(SignInRedirect.default.webAuthCallback == .customScheme("lumenbox"))

        let loopback = SignInRedirect(uri: "http://127.0.0.1:8123/callback")
        try loopback.validate()
        #expect(loopback.webAuthCallback == .customScheme("http"))

        let link = SignInRedirect(uri: "https://login.example.test/mobile/callback")
        try link.validate()
        #expect(link.webAuthCallback == .https(host: "login.example.test", path: "/mobile/callback"))
    }

    @Test("A redirect with a fragment, a query, credentials, or another scheme is refused")
    func refusedRedirects() {
        let refused = [
            "lumenbox://oauth/callback#frag", "lumenbox://oauth/callback?fixed=1",
            "lumenbox://user@oauth/callback", "https://user:secret@login.example.test/cb",
            "http://box.example.test/callback", "http://127.0.0.1/callback", "myapp://callback", "callback",
        ]
        for uri in refused {
            #expect(throws: SignInRedirectError.notAccepted(uri)) {
                try SignInRedirect(uri: uri).validate()
            }
        }
    }

    @Test("The code on the way back is read only from this sign-in's address and state")
    func callbackParsing() throws {
        let redirect = SignInRedirect.default
        #expect(try SignInCallbackParser.parse(URL(string: "lumenbox://oauth/callback?code=abc&state=s1")!, to: redirect, expectedState: "s1") == .code("abc"))
        #expect(try SignInCallbackParser.parse(
            URL(string: "https://login.example.test/mobile/callback?state=s2&code=xyz")!,
            to: SignInRedirect(uri: "https://login.example.test/mobile/callback"), expectedState: "s2"
        ) == .code("xyz"))
        #expect(try SignInCallbackParser.parse(
            URL(string: "lumenbox://oauth/callback?error=access_denied&error_description=Dee+declined&state=s1")!,
            to: redirect, expectedState: "s1"
        ) == .refused(code: "access_denied", description: "Dee declined"))

        // Another address, or a replay of somebody's callback.
        #expect(throws: SignInCallbackError.notMyCallback) {
            try SignInCallbackParser.parse(URL(string: "lumenbox://other/callback?code=abc&state=s1")!, to: redirect, expectedState: "s1")
        }
        #expect(throws: SignInCallbackError.notMyCallback) {
            try SignInCallbackParser.parse(URL(string: "https://evil.example/oauth/callback?code=abc&state=s1")!, to: redirect, expectedState: "s1")
        }
        #expect(throws: SignInCallbackError.unexpectedState) {
            try SignInCallbackParser.parse(URL(string: "lumenbox://oauth/callback?code=abc&state=s9")!, to: redirect, expectedState: "s1")
        }
        #expect(throws: SignInCallbackError.missingCode) {
            try SignInCallbackParser.parse(URL(string: "lumenbox://oauth/callback?state=s1")!, to: redirect, expectedState: "s1")
        }
    }

    @Test("The sign-in's address opened with no sign-in under way is a stale one, to be said and not ignored; another address is no callback (`INV-2666`)")
    func callbackArrival() {
        let callback = URL(string: "lumenbox://oauth/callback?code=abc&state=s1")!
        #expect(SignInCallbackParser.arrival(of: callback, signingIn: true) == .expected, "the sign-in's own to take")
        #expect(SignInCallbackParser.arrival(of: callback, signingIn: false) == .stale)

        // What is left of one: the vendor's refusal, or nothing but the address.
        #expect(SignInCallbackParser.arrival(of: URL(string: "lumenbox://oauth/callback?error=access_denied")!, signingIn: false) == .stale)
        #expect(SignInCallbackParser.arrival(of: URL(string: "lumenbox://oauth/callback")!, signingIn: false) == .stale)

        // The links the app routes on its own are not callbacks, with a sign-in under way or without.
        for link in [
            "lumenbox://org#server=box.example.net", "lumenbox://pair#hostPub=abc&pairSecret=def",
            "lumenbox://oauth/other?code=abc", "https://box.example.net/oauth/callback?code=abc",
        ] {
            #expect(SignInCallbackParser.arrival(of: URL(string: link)!, signingIn: false) == .other, "\(link)")
            #expect(SignInCallbackParser.arrival(of: URL(string: link)!, signingIn: true) == .other, "\(link)")
        }
    }

    // MARK: - Before the sign-in

    @Test("The pairing QR code gives the organisation's server and the one-time code")
    func pairingOffer() throws {
        let offer = try OrganisationPairingOffer.parse("lumenbox://pair#server=https%3A%2F%2Forg.example.test&code=abc-123")
        #expect(offer.serverOrigin == URL(string: "https://org.example.test"))
        #expect(offer.code == "abc-123")

        let withPath = try OrganisationPairingOffer.parse("lumenbox://pair#code=abc&server=https%3A%2F%2Forg.example.test%2F")
        #expect(withPath.serverOrigin == URL(string: "https://org.example.test"))
        // The fragment is split into fields before anything is decoded: an encoded `&` is part of
        // the code, an encoded `%` is a percent sign, neither a separator nor an error.
        #expect(try OrganisationPairingOffer.parse("lumenbox://pair#server=https%3A%2F%2Forg.example.test&code=ab%26cd").code == "ab&cd")
        #expect(try OrganisationPairingOffer.parse("lumenbox://pair#server=https%3A%2F%2Forg.example.test&code=100%25").code == "100%")

        #expect(throws: OrganisationPairingOfferError.malformed) {
            try OrganisationPairingOffer.parse("lumenbox://pair#server=https%3A%2F%2Forg.example.test")
        }
        #expect(throws: OrganisationPairingOfferError.malformed) {
            try OrganisationPairingOffer.parse("lumenbox://pair?code=abc#server=https%3A%2F%2Forg.example.test")
        }
        #expect(throws: OrganisationPairingOfferError.notHTTPS) {
            try OrganisationPairingOffer.parse("lumenbox://pair#server=http%3A%2F%2Forg.example.test&code=abc")
        }
        // What a personal Mac shows for Noise pairing is another kind of code.
        #expect(throws: OrganisationPairingOfferError.personalMacPairingCode) {
            try OrganisationPairingOffer.parse("lumenbox://pair#hostPub=abc&pairSecret=xyz")
        }
    }

    @Test("A pairing link is exactly a server and a code in a link that carries nothing else, like a discovery link (INV-2662)")
    func pairingLinkRefusesEverythingElse() {
        let server = "https%3A%2F%2Forg.example.test"
        let invalid = [
            "extra field": "lumenbox://pair#server=\(server)&code=abc&exp=4102444800",
            "identity field": "lumenbox://pair#server=\(server)&code=abc&identity=member-1",
            "duplicate code": "lumenbox://pair#server=\(server)&code=abc&code=def",
            "duplicate server": "lumenbox://pair#server=\(server)&server=https%3A%2F%2Fother.example&code=abc",
            "empty code": "lumenbox://pair#server=\(server)&code=",
            "empty field": "lumenbox://pair#server=\(server)&code=abc&",
            "empty name": "lumenbox://pair#server=\(server)&code=abc&=value",
            "no separator": "lumenbox://pair#servercode",
            "empty fragment": "lumenbox://pair#",
            "outer path": "lumenbox://pair/pair#server=\(server)&code=abc",
            "outer userinfo": "lumenbox://member@pair#server=\(server)&code=abc",
            "outer port": "lumenbox://pair:443#server=\(server)&code=abc",
        ]

        for (reason, uri) in invalid {
            #expect(throws: OrganisationPairingOfferError.self, "\(reason)") {
                _ = try OrganisationPairingOffer.parse(uri)
            }
            // Refused as a pairing link, it is no other route either: nothing opens for it.
            #expect(InstallationLinkRoute.parse(uri, hasPersonalMac: false) == nil, "\(reason)")
        }
    }

    @Test("What a person typed becomes the organisation's origin")
    func serverOriginFromTypedAddress() {
        func origin(_ address: String) -> String? {
            OrganisationSignIn.serverOrigin(from: address)?.absoluteString
        }
        #expect(origin("box.example.test") == "https://box.example.test")
        #expect(origin("  https://Box.Example.test/mobile  ") == "https://box.example.test")
        #expect(origin("http://127.0.0.1:3000/") == "http://127.0.0.1:3000")
        #expect(origin("localhost:3000") == "https://localhost:3000")
        for refused in ["", "  ", "two words", "http://box.example.test", "javascript:alert(1)", "https://dee:pw@box.example.test", "ftp://box.example.test"] {
            #expect(origin(refused) == nil, "\(refused)")
        }
    }

    @Test("Discovery reads the server's meta and its sign-in channels, with no credential")
    func discovery() async throws {
        let world = try World.make()
        defer { world.cleanup() }

        let server = try await OrganisationSignIn.discover(serverOrigin: URL(string: FakeOrganisationServer.origin)!, transport: world.server)
        #expect(server.meta.api == "1.3")
        #expect(server.meta.installation.mode == .known(.organisation))
        #expect(server.providers.map(\.id) == ["dt-acme", "fs-acme"])
        #expect(server.providers.map(\.type) == [.known(.dingtalk), .known(.feishu)])
        #expect(world.server.calls.allSatisfy { $0.headers["Authorization"] == nil })

        // A personal Mac is not something a phone signs in to.
        world.server.installationMode = "single-machine"
        await #expect(throws: OrganisationDiscoveryError.notAnOrganisation(mode: "single-machine")) {
            try await OrganisationSignIn.discover(serverOrigin: server.origin, transport: world.server)
        }
    }

    // MARK: - Signing in

    @Test("A sign-in exchanges the code with its verifier and keeps only the refresh token")
    func oauthSignIn() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()

        let pending = try await session.startOAuth(provider: AuthProvider(id: "fs-acme", type: .known(.feishu), displayName: "Acme Feishu"))
        #expect(pending.redirect == .default)
        #expect(pending.webAuthCallback == .customScheme("lumenbox"))
        #expect(pending.authorizationURL.absoluteString.hasPrefix("https://org.example.test/auth/feishu?device="))
        #expect(pending.expiresAt != nil)
        let start = try #require(world.server.calls("POST", "/api/v1/auth/oauth/start").first)
        #expect(start.body?["provider"] as? String == "fs-acme")
        let challenge = try #require(start.body?["codeChallenge"] as? String)
        #expect(challenge.count == 43)
        #expect(challenge == Data(SHA256.hash(data: Data(pending.pkce.verifier.utf8)))
            .base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: ""))
        #expect(start.body?["codeChallengeMethod"] as? String == "S256")
        #expect(start.body?["redirectUri"] as? String == "lumenbox://oauth/callback")
        #expect(start.body?["state"] as? String == pending.state)
        #expect(Set((start.body ?? [:]).keys) == ["provider", "codeChallenge", "codeChallengeMethod", "redirectUri", "state"])
        #expect(world.entries(of: world.namespace).isEmpty)

        let callback = world.server.callbackURL(for: pending.authorizationURL, redirect: pending.redirect, state: pending.state)
        let signIn = try await session.finishOAuth(pending, callback: callback, deviceName: "Dee's iPhone", stepUp: nil)
        let tokens = try #require(signIn.authenticated?.tokens)
        #expect(tokens.accessToken.hasPrefix("lbxd_"))
        #expect(tokens.refreshToken.hasPrefix("lbxr_"))
        #expect(signIn.me?.name == "Dee")
        #expect(signIn.me?.role == .known(.driver))

        let exchange = try #require(world.server.calls("POST", "/api/v1/auth/oauth/exchange").first)
        #expect(exchange.body?["code"] as? String == "code_2")
        #expect(exchange.body?["codeVerifier"] as? String == pending.pkce.verifier)
        #expect(exchange.body?["redirectUri"] as? String == start.body?["redirectUri"] as? String)
        #expect(exchange.body?["provider"] as? String == "fs-acme")
        #expect(exchange.body?["platform"] as? String == "ios")
        #expect(exchange.body?["deviceName"] as? String == "Dee's iPhone")
        #expect(Set((exchange.body ?? [:]).keys) == ["code", "codeVerifier", "provider", "redirectUri", "platform", "deviceName"])

        // The refresh token is in the installation's keychain namespace; the access token and the
        // verifier are nowhere on disk.
        let kept = world.entries(of: world.namespace)
        #expect(kept[Keys.refreshToken] == Data(tokens.refreshToken.utf8))
        #expect(kept[Keys.deviceId] == Data("dev_1".utf8))
        #expect(!kept.values.contains(Data(tokens.accessToken.utf8)))
        #expect(!kept.values.contains(Data(pending.pkce.verifier.utf8)))
        #expect(world.store.connection(byId: "org-acme") == World.installation)
        #expect(await session.state == .signedIn(deviceId: "dev_1", me: signIn.me))
        let held = try await session.accessToken()
        #expect(held == tokens.accessToken)
    }

    @Test("A long device name is cut to what the server takes, and the step-up key is registered")
    func stepUpKeyAndDeviceName() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let stepUp = StepUpKeyRegistration(stepUpKeyId: "iphone-15.stepup", stepUpPublicKey: "BIr0FApacPCld66LolzHhxmqUF_EfHLhWM3FzK-WlQvIv")
        let longName = String(repeating: "Dee's iPhone ", count: 10)

        _ = try await world.signIn(through: session, deviceName: longName, stepUp: stepUp)

        let exchange = try #require(world.server.calls("POST", "/api/v1/auth/oauth/exchange").first)
        #expect(exchange.body?["deviceName"] as? String == String(longName.prefix(60)))
        #expect(exchange.body?["stepUpKeyId"] as? String == "iphone-15.stepup")
        #expect(exchange.body?["stepUpPublicKey"] as? String == stepUp.stepUpPublicKey)
        #expect(world.server.registeredStepUpKey?.id == "iphone-15.stepup")
        #expect(world.server.registeredStepUpKey?.publicKey == stepUp.stepUpPublicKey)
    }

    @Test("A person not let in yet is told so, and nothing is kept")
    func askedToJoin() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        world.server.signInStatus = "asked_to_join"

        let signIn = try await world.signIn(through: session)

        #expect(signIn.askedToJoin == "Your request is with the Admins.")
        #expect(signIn.authenticated == nil)
        #expect(await session.state == .askedToJoin(message: "Your request is with the Admins."))
        #expect(world.entries(of: world.namespace).isEmpty)
        #expect(world.store.connection(byId: "org-acme") == nil)
        await #expect(throws: DeviceSessionError.signInRequired) { try await session.accessToken() }
    }

    @Test("A callback from another sign-in, or at another address, is never exchanged")
    func foreignCallback() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let pending = try await session.startOAuth(provider: World.dingtalk)
        let stolen = URL(string: "lumenbox://oauth/callback?code=stolen&state=not-mine")!

        #expect(throws: SignInCallbackError.unexpectedState) {
            try SignInCallbackParser.parse(stolen, to: pending.redirect, expectedState: pending.state)
        }
        await #expect(throws: SignInCallbackError.unexpectedState) {
            try await session.finishOAuth(pending, callback: URL(string: "lumenbox://oauth/callback?code=stolen&state=not-mine")!, deviceName: "iPhone", stepUp: nil)
        }
        await #expect(throws: SignInCallbackError.notMyCallback) {
            try await session.finishOAuth(pending, callback: URL(string: "lumenbox://other?code=stolen&state=\(pending.state)")!, deviceName: "iPhone", stepUp: nil)
        }
        // The sign-in is still waiting for its own callback.
        #expect(world.server.calls("POST", "/api/v1/auth/oauth/exchange").isEmpty)
        #expect(await session.state == .signedOut)
        let signIn = try await session.finishOAuth(
            pending,
            callback: world.server.callbackURL(for: pending.authorizationURL, redirect: pending.redirect, state: pending.state),
            deviceName: "iPhone", stepUp: nil
        )
        #expect(signIn.authenticated != nil)
    }

    @Test("The vendor's refusal on the way back is reported, not exchanged")
    func vendorRefusal() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let pending = try await session.startOAuth(provider: World.dingtalk)
        let refused = URL(string: "lumenbox://oauth/callback?error=access_denied&error_description=Dee+declined&state=\(pending.state)")!

        await #expect(throws: DeviceSessionError.refused(code: "access_denied", message: "Dee declined")) {
            try await session.finishOAuth(pending, callback: refused, deviceName: "iPhone", stepUp: nil)
        }
        #expect(world.server.calls("POST", "/api/v1/auth/oauth/exchange").isEmpty)
        #expect(await session.state == .signedOut)
    }

    @Test("An https app link is prepared, but the server still refuses it today")
    func httpsRedirect() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let link = SignInRedirect(uri: "https://login.example.test/mobile/callback")

        // `docs/110 §4.4` requires this form before general availability. When the server takes it,
        // this fails: move `SignInRedirect.default` to the app link and add the Associated Domains
        // entitlement (`docs/110 §4.4`), nothing else changes.
        await #expect(throws: DeviceSessionError.refused(code: "api-param-invalid", message: "api-param-invalid: the request was refused.")) {
            try await session.startOAuth(provider: World.dingtalk, redirect: link)
        }
    }

    @Test("Launch finds whether a sign-in is held")
    func restore() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        #expect(await world.session().restore() == false)

        let first = world.session()
        let signedIn = try await world.signIn(through: first)
        let tokens = try #require(signedIn.authenticated?.tokens)

        // A relaunch: nothing in memory, the refresh token in the keychain.
        let relaunched = world.session()
        #expect(await relaunched.restore())
        #expect(await relaunched.state == .signedIn(deviceId: "dev_1", me: nil))
        // Nothing was kept in memory, so the first call spends the stored token.
        let held = try await relaunched.accessToken()
        #expect(held != tokens.accessToken)
        #expect(world.server.calls("POST", "/api/v1/auth/refresh").map { $0.body?["refreshToken"] as? String } == [tokens.refreshToken])

        // Once the tokens are gone there is no sign-in to find.
        try await first.signOut()
        #expect(await world.session().restore() == false)
    }

    @Test("A pairing code signs the device in once")
    func pairingCode() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let offer = try OrganisationPairingOffer.parse("lumenbox://pair#server=https%3A%2F%2Forg.example.test&code=pair-code-1")

        let signIn = try await session.completePairing(offer, deviceName: "Dee's iPad", stepUp: nil)

        let paired = try #require(signIn.authenticated)
        #expect(paired.tokens.deviceId == "dev_1")
        #expect(await session.state == .signedIn(deviceId: "dev_1", me: signIn.me))
        let pair = try #require(world.server.calls("POST", "/api/v1/auth/pair").first)
        #expect(pair.body?["code"] as? String == "pair-code-1")
        #expect(pair.body?["deviceName"] as? String == "Dee's iPad")
        #expect(pair.body?["platform"] as? String == "ios")
        #expect(Set((pair.body ?? [:]).keys) == ["code", "deviceName", "platform"])

        let again = world.session()
        await #expect(throws: DeviceSessionError.refused(code: "pairing-code-invalid", message: "pairing-code-invalid: the request was refused.")) {
            try await again.completePairing(offer, deviceName: "Dee's iPad", stepUp: nil)
        }
        #expect(await again.state == .signedOut)
    }

    // MARK: - The refresh token

    @Test("A refresh spends the old token under an idempotency key and keeps the new one")
    func refreshRotates() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let signedIn = try await world.signIn(through: session)
        let first = try #require(signedIn.authenticated?.tokens)
        let me = signedIn.me

        let access = try await session.forceRefresh()

        let refresh = try #require(world.server.calls("POST", "/api/v1/auth/refresh").first)
        #expect(refresh.body?["refreshToken"] as? String == first.refreshToken)
        #expect(refresh.body?.count == 1)
        let key = try #require(refresh.headers["Idempotency-Key"])
        #expect(key.range(of: "^[A-Za-z0-9_.:-]{8,128}$", options: .regularExpression) != nil)
        #expect(refresh.headers["Authorization"] == nil)
        #expect(access != first.accessToken)
        #expect(access.hasPrefix("lbxd_"))
        #expect(world.entry(Keys.refreshToken) != first.refreshToken)
        #expect(world.entry(Keys.refreshAttempt) == nil)
        #expect(await session.state == .signedIn(deviceId: "dev_1", me: me))

        // The next refresh is another attempt, under another key.
        _ = try await session.forceRefresh()
        let keys = world.server.calls("POST", "/api/v1/auth/refresh").map { $0.headers["Idempotency-Key"] }
        #expect(keys.count == 2)
        #expect(keys[0] != keys[1])
    }

    @Test("A refresh answer the phone never hears is asked again with the same key")
    func lostRefreshAnswer() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let signedIn = try await world.signIn(through: session)
        let first = try #require(signedIn.authenticated?.tokens)
        let me = signedIn.me
        world.server.lostRefreshResponses = 1

        await #expect(throws: URLError.self) { try await session.forceRefresh() }
        // The attempt was written before its request left, so the retry is the same attempt.
        let saved = try #require(world.entries(of: world.namespace)[Keys.refreshAttempt])
        let attempt = try JSONDecoder().decode(RefreshAttempt.self, from: saved)
        #expect(attempt.refreshToken == first.refreshToken)
        #expect(await session.state == .signedIn(deviceId: "dev_1", me: me))

        let access = try await session.forceRefresh()
        let refreshes = world.server.calls("POST", "/api/v1/auth/refresh")
        #expect(refreshes.map(\.headers["Idempotency-Key"]) == [attempt.idempotencyKey, attempt.idempotencyKey])
        #expect(refreshes.map { $0.body?["refreshToken"] as? String } == [first.refreshToken, first.refreshToken])
        #expect(world.entry(Keys.refreshAttempt) == nil)
        #expect(world.entry(Keys.refreshToken) != first.refreshToken)
        // The pair is the one the first request got; the token works without a third request.
        let answer = try await DeviceAuthenticatedTransport(session: session).send(
            TransportRequest(method: "GET", path: "/api/v1/me", headers: ["accept": "application/json"])
        )
        #expect(answer.statusCode == 200)
        #expect(access.hasPrefix("lbxd_"))
        #expect(world.server.calls("POST", "/api/v1/auth/refresh").count == 2)
    }

    @Test("Told it was superseded, the device continues with the newer token it keeps")
    func supersededRefreshFindsTheNewerToken() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let signedIn = try await world.signIn(through: session)
        let first = try #require(signedIn.authenticated?.tokens)
        // Another process spends the token under its own key and keeps the pair it was given.
        let server = world.server
        let keychain = world.keychain
        let namespace = world.namespace
        server.willAnswerRefresh = {
            server.willAnswerRefresh = nil
            server.spendCurrentTokenUnderAnotherKey()
            if let newer = server.foreignRefreshToken {
                try? keychain.write(namespace: namespace, key: Keys.refreshToken, data: Data(newer.utf8))
            }
        }

        let access = try await session.forceRefresh()

        let refreshes = world.server.calls("POST", "/api/v1/auth/refresh")
        #expect(refreshes.count == 2)
        #expect(refreshes[0].body?["refreshToken"] as? String == first.refreshToken)
        #expect(refreshes[1].body?["refreshToken"] as? String == server.foreignRefreshToken)
        #expect(refreshes[0].headers["Idempotency-Key"] != refreshes[1].headers["Idempotency-Key"])
        #expect(world.entry(Keys.refreshToken) != first.refreshToken)
        #expect(world.entry(Keys.refreshToken) != server.foreignRefreshToken)
        let me = try await DeviceAuthenticatedTransport(session: session).send(
            TransportRequest(method: "GET", path: "/api/v1/me", headers: ["accept": "application/json"])
        )
        #expect(me.statusCode == 200)
        #expect(access.hasPrefix("lbxd_"))
    }

    @Test("Told it was superseded with no newer token to continue with, the device signs in again")
    func supersededRefreshWithoutANewerToken() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        _ = try await world.signIn(through: session)
        let databaseURL = try world.cacheSomething()
        let server = world.server
        server.willAnswerRefresh = {
            server.willAnswerRefresh = nil
            server.spendCurrentTokenUnderAnotherKey()
        }

        await #expect(throws: DeviceSessionError.signInRequired) { try await session.forceRefresh() }
        #expect(world.entry(Keys.refreshToken) == nil)
        #expect(world.entry(Keys.refreshAttempt) == nil)
        #expect(world.entries(of: world.namespace).keys.sorted() == [Keys.dbKey, Keys.personId])
        #expect(await session.state == .signedOut)
        // Nothing ended: the person keeps their access and their cache.
        #expect(FileManager.default.fileExists(atPath: databaseURL.path))
        #expect(world.store.connection(byId: "org-acme") == World.installation)
    }

    @Test("`401 access-removed` wipes the tokens, the cache key, the encrypted cache and the installation")
    func accessRemovedWipes() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        _ = try await world.signIn(through: session)
        let databaseURL = try world.cacheSomething()
        #expect(FileManager.default.fileExists(atPath: databaseURL.path))
        world.server.accessRemoved = true

        await #expect(throws: DeviceSessionError.accessRemoved) { try await session.forceRefresh() }
        #expect(world.entries(of: world.namespace).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: databaseURL.path))
        #expect(world.store.connection(byId: "org-acme") == nil)
        #expect(await session.state == .signedOut)
        #expect(await nextEvent(of: session) == .ended(reason: .accessRemoved, wipeComplete: true))
    }

    @Test("A stale access-removed response cannot wipe a replacement sign-in")
    func staleAccessRemovedCannotWipeReplacement() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let gate = AccessRemovedResponseGate()
        let oldSession = world.session(transport: GatedAccessRemovedTransport(downstream: world.server, gate: gate))
        _ = try await world.signIn(through: oldSession)
        let oldCache = try world.cacheSomething()
        let pendingRequest = Task {
            try await DeviceAuthenticatedTransport(session: oldSession).send(
                TransportRequest(method: "GET", path: "/api/v1/me")
            )
        }
        for _ in 0..<100 {
            if await gate.hasStarted() { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await gate.hasStarted())

        let replacement = InstallationConnection(
            id: World.installation.id,
            connId: World.installation.connId,
            kind: World.installation.kind,
            displayName: World.installation.displayName,
            serverOriginOrRelayURL: World.installation.serverOriginOrRelayURL
        )
        let replacementSession = DeviceSession(
            connectionId: replacement.id,
            transport: world.server,
            keychain: world.keychain,
            store: world.store,
            lockFileURL: world.lockURL,
            installation: replacement
        )
        _ = try await world.signIn(through: replacementSession)
        await gate.release()
        do {
            _ = try await pendingRequest.value
            Issue.record("The stale request was expected to be refused")
        } catch let envelope as ApiErrorEnvelope {
            #expect(envelope.code == "access-removed")
        }

        #expect(world.store.connection(byId: replacement.id)?.installationSessionID == replacement.installationSessionID)
        #expect(world.entry(Keys.refreshToken) != nil)
        #expect(world.entries(of: world.namespace)[Keys.dbKey] != nil)
        #expect(FileManager.default.fileExists(atPath: oldCache.path))
        #expect(await nextEvent(of: oldSession) == .ended(reason: .accessRemoved, wipeComplete: true))
    }

    @Test("A stale direct transport refusal cannot wipe a replacement installation")
    func staleDirectTransportAccessRemovedCannotWipeReplacement() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        try world.store.addConnection(World.installation)
        let replacement = InstallationConnection(
            id: World.installation.id,
            connId: World.installation.connId,
            kind: World.installation.kind,
            displayName: World.installation.displayName,
            serverOriginOrRelayURL: World.installation.serverOriginOrRelayURL
        )
        #expect(try world.store.replaceConnectionSession(
            replacement,
            matchingSessionID: World.installation.installationSessionID
        ))

        let body = Data("{\"code\":\"access-removed\",\"error\":\"Directory marked left\"}".utf8)
        let baseURL = URL(string: "https://org.example.test")!
        let transport = DirectHTTPSTransport(
            baseURL: baseURL,
            connectionId: World.installation.id,
            store: world.store,
            installation: World.installation,
            roundTrip: { _ in
                let response = HTTPURLResponse(
                    url: baseURL,
                    statusCode: 401,
                    httpVersion: nil,
                    headerFields: nil
                )!
                return (body, response)
            }
        )
        await #expect(throws: ApiErrorEnvelope.self) {
            _ = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/me"))
        }

        #expect(try world.store.currentConnection(byId: replacement.id)?.installationSessionID == replacement.installationSessionID)
        #expect(world.entries(of: world.namespace)[Keys.dbKey] != nil)
    }

    @Test("A new sign-in generation does not restore the previous generation's credentials")
    func newSignInGenerationDoesNotRestorePreviousCredentials() async throws {
        let world = try World.make()
        defer { world.cleanup() }

        let original = world.session()
        _ = try await world.signIn(through: original)
        let previousToken = try #require(world.entry(Keys.refreshToken))
        let replacement = InstallationConnection(
            id: World.installation.id,
            connId: World.installation.connId,
            kind: World.installation.kind,
            displayName: World.installation.displayName,
            serverOriginOrRelayURL: World.installation.serverOriginOrRelayURL
        )
        let replacementSession = DeviceSession(
            connectionId: replacement.id,
            transport: world.server,
            keychain: world.keychain,
            store: world.store,
            lockFileURL: world.lockURL,
            installation: replacement
        )

        #expect(!(await replacementSession.restore()))
        #expect(await replacementSession.state == .signedOut)
        #expect(world.entry(Keys.refreshToken) == previousToken)
        _ = try await world.signIn(through: replacementSession)

        #expect(try world.store.currentConnection(byId: replacement.id)?.installationSessionID == replacement.installationSessionID)
        #expect(await replacementSession.state != .signedOut)
    }

    @Test("A temporary installation-index read error does not end a current session")
    func transientInstallationIndexReadErrorPreservesSession() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let signIn = try await world.signIn(through: session)
        let tokens = try #require(signIn.authenticated?.tokens)
        let signedInState = DeviceSessionState.signedIn(deviceId: tokens.deviceId, me: signIn.me)
        let indexURL = world.root.appendingPathComponent("installations.json")
        let index = try Data(contentsOf: indexURL)

        try FileManager.default.removeItem(at: indexURL)
        try FileManager.default.createDirectory(at: indexURL, withIntermediateDirectories: true)
        var readFailed = false
        do {
            _ = try await session.forceRefresh()
        } catch {
            readFailed = true
        }
        #expect(readFailed)
        #expect(await session.state == signedInState)
        #expect(world.entry(Keys.refreshToken) != nil)
        #expect(world.store.connection(byId: World.installation.id) == World.installation)

        try FileManager.default.removeItem(at: indexURL)
        try index.write(to: indexURL)
        _ = try await session.forceRefresh()
        #expect(await session.state == signedInState)
    }

    @Test("A refresh token that ran out asks for a sign-in and keeps the cache")
    func deadRefreshToken() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        _ = try await world.signIn(through: session)
        let databaseURL = try world.cacheSomething()
        world.server.refreshTokenExpired = true

        await #expect(throws: DeviceSessionError.signInRequired) { try await session.forceRefresh() }
        #expect(world.entries(of: world.namespace).keys.sorted() == [Keys.dbKey, Keys.personId])
        #expect(FileManager.default.fileExists(atPath: databaseURL.path))
        #expect(world.store.connection(byId: "org-acme") == World.installation)
        #expect(await session.state == .signedOut)

        // Signing in again finds the cache, and does not add the installation twice.
        world.server.refreshTokenExpired = false
        _ = try await world.signIn(through: session)
        let offline = try world.store.offlineStore(forConnectionId: "org-acme")
        let cached = try offline.text(table: "inbox", key: "row-1")
        #expect(cached == "top secret")
    }

    @Test("Two sessions of the same device refresh at once without ever spending a token twice")
    func concurrentRefreshes() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let mainApp = world.session()
        _ = try await world.signIn(through: mainApp)
        let extensionSession = world.session()
        #expect(await extensionSession.restore())

        let tokens = try await withThrowingTaskGroup(of: String.self) { group in
            for round in 0..<16 {
                let target = round.isMultiple(of: 2) ? mainApp : extensionSession
                group.addTask { try await target.forceRefresh() }
            }
            var access: [String] = []
            for try await token in group { access.append(token) }
            return access
        }
        #expect(Set(tokens).count == 16)
        #expect(world.server.calls("POST", "/api/v1/auth/refresh").count == 16)
        // The token kept is the last one issued, and it still works.
        _ = try await mainApp.forceRefresh()
        #expect(world.server.calls("POST", "/api/v1/auth/refresh").count == 17)
    }

    // MARK: - Calls with the credential

    @Test("Calls carry the access token as a Bearer, and a stopped token is replaced once")
    func authenticatedTransport() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let signedIn = try await world.signIn(through: session)
        let tokens = try #require(signedIn.authenticated?.tokens)
        let signedInAs = signedIn.me
        let transport = DeviceAuthenticatedTransport(session: session)
        let request = TransportRequest(method: "GET", path: "/api/v1/me", headers: ["accept": "application/json"])

        let first = try await transport.send(request)
        #expect(first.statusCode == 200)
        let me = try JSONDecoder().decode(Me.self, from: first.body)
        #expect(me.id == "p_dee")
        #expect(world.server.calls("GET", "/api/v1/me").last?.headers["Authorization"] == "Bearer \(tokens.accessToken)")

        // The server stops the token before this device thought it would.
        world.server.expireCurrentAccessToken()
        let second = try await transport.send(request)
        #expect(second.statusCode == 200)
        let calls = world.server.calls("GET", "/api/v1/me")
        #expect(calls.count == 3)
        #expect(calls[1].headers["Authorization"] == "Bearer \(tokens.accessToken)")
        #expect(calls[2].headers["Authorization"] != calls[1].headers["Authorization"])
        #expect(world.server.calls("POST", "/api/v1/auth/refresh").count == 1)
        #expect(await session.state == .signedIn(deviceId: "dev_1", me: signedInAs))
    }

    @Test("A call answered `access-removed` wipes the installation before it reports")
    func authenticatedTransportWipes() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        _ = try await world.signIn(through: session)
        _ = try world.cacheSomething()
        world.server.accessRemoved = true
        let transport = DeviceAuthenticatedTransport(session: session)

        do {
            _ = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/me"))
            Issue.record("The call was expected to be refused")
        } catch let envelope as ApiErrorEnvelope {
            #expect(envelope.code == "access-removed")
        }
        #expect(world.entries(of: world.namespace).isEmpty)
        #expect(world.store.connection(byId: "org-acme") == nil)
        #expect(await nextEvent(of: session) == .ended(reason: .accessRemoved, wipeComplete: true))
    }

    @Test("The device list follows every page; removing this device ends its own session")
    func devices() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let signedInAs = try await world.signIn(through: session).me
        world.server.seedOtherDevices()

        let devices = try await session.devices()
        #expect(devices.map(\.id) == ["dev_1", "dev_2", "dev_3", "dev_4", "dev_5"])
        #expect(devices.map(\.current) == [true, false, false, false, false])
        #expect(devices.allSatisfy { $0.signInMethod == .known(.oauth) })
        let pages = world.server.calls("GET", "/api/v1/devices")
        #expect(pages.map(\.path) == ["/api/v1/devices", "/api/v1/devices?cursor=2", "/api/v1/devices?cursor=4"])
        #expect(pages.allSatisfy { $0.headers["Authorization"]?.hasPrefix("Bearer lbxd_") == true })

        try await session.revokeDevice("dev_3")
        #expect(world.server.calls("DELETE", "/api/v1/devices/dev_3").count == 1)
        #expect(await session.state == .signedIn(deviceId: "dev_1", me: signedInAs))

        try await session.revokeDevice("dev_1")
        #expect(world.entries(of: world.namespace).isEmpty)
        #expect(world.store.connection(byId: "org-acme") == nil)
        #expect(await session.state == .signedOut)
        #expect(await nextEvent(of: session) == .ended(reason: .deviceRevoked, wipeComplete: true))
        // The device is gone at the server too: nothing of it answers any more.
        await #expect(throws: DeviceSessionError.signInRequired) { try await session.accessToken() }
    }

    @Test("Signing out ends the device at the server and forgets everything here")
    func signOut() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let signedIn = try await world.signIn(through: session)
        let tokens = try #require(signedIn.authenticated?.tokens)
        _ = try world.cacheSomething()

        try await session.signOut()

        let logout = try #require(world.server.calls("POST", "/api/v1/auth/logout").first)
        #expect(logout.headers["Authorization"] == "Bearer \(tokens.accessToken)")
        #expect(world.entries(of: world.namespace).isEmpty)
        #expect(world.store.connection(byId: "org-acme") == nil)
        #expect(await session.state == .signedOut)
        #expect(await nextEvent(of: session) == .ended(reason: .signedOut, wipeComplete: true))
        // Signing out again is nothing.
        try await session.signOut()
        #expect(world.server.calls("POST", "/api/v1/auth/logout").count == 1)
    }

    // MARK: - What can go wrong around a session

    @Test("Every reader is told when the session ends, and a reader stopping ends nothing")
    func everyReaderIsTold() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        _ = try await world.signIn(through: session)

        var second = await session.events().makeAsyncIterator()
        // A reader that goes away before anything happened.
        let leavingStream = await session.events()
        let leaving = Task { () async -> DeviceSessionEvent? in
            var iterator = leavingStream.makeAsyncIterator()
            return await iterator.next()
        }
        leaving.cancel()
        _ = await leaving.result

        try await session.revokeDevice("dev_1")

        #expect(await second.next() == .ended(reason: .deviceRevoked, wipeComplete: true))
        #expect(await second.next() == nil)
        // Someone who comes late is told the same thing.
        var late = await session.events().makeAsyncIterator()
        #expect(await late.next() == .ended(reason: .deviceRevoked, wipeComplete: true))
        #expect(await late.next() == nil)
    }

    @Test("A refresh that comes back after the session ended keeps nothing")
    func refreshAnsweredAfterTheEnd() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let gate = RefreshGate()
        let session = world.session(transport: GatedTransport(world.server, gate: gate))
        _ = try await world.signIn(through: session)

        let refreshing = Task { try await session.forceRefresh() }
        await gate.waitUntilHeld()
        try await session.signOut()
        await gate.open()

        await #expect(throws: DeviceSessionError.signInRequired) { try await refreshing.value }
        #expect(await session.state == .signedOut)
        #expect(world.entries(of: world.namespace).isEmpty)
        #expect(world.store.connection(byId: "org-acme") == nil)
    }

    @Test("Forgetting a legacy Mac while refresh is in flight does not restore its credentials")
    func forgottenLegacyInstallationCannotKeepRefreshResponse() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let original = InstallationConnection(
            id: "personal-mac",
            connId: "c_legacy_mac",
            kind: .personalMac,
            displayName: "Mac",
            serverOriginOrRelayURL: "wss://mac.example.test"
        )
        try world.store.addConnection(original)
        let originalSession = DeviceSession(
            connectionId: original.id,
            transport: world.server,
            keychain: world.keychain,
            store: world.store,
            lockFileURL: world.lockURL,
            installation: original
        )
        _ = try await world.signIn(through: originalSession)

        let legacy = InstallationConnection(
            id: original.id,
            connId: original.connId,
            kind: original.kind,
            displayName: original.displayName,
            serverOriginOrRelayURL: original.serverOriginOrRelayURL,
            installationSessionID: nil
        )
        #expect(try world.store.replaceConnectionSession(legacy, matchingSessionID: original.installationSessionID))
        let gate = RefreshGate()
        let session = DeviceSession(
            connectionId: legacy.id,
            transport: GatedTransport(world.server, gate: gate),
            keychain: world.keychain,
            store: world.store,
            lockFileURL: world.lockURL,
            installation: legacy
        )
        #expect(await session.restore())

        let refreshing = Task { try await session.forceRefresh() }
        await gate.waitUntilHeld()
        try world.store.wipeConnection(id: legacy.id)
        await gate.open()

        var refreshFailed = false
        do {
            _ = try await refreshing.value
        } catch {
            refreshFailed = true
        }
        #expect(refreshFailed)
        #expect(await session.state == .signedOut)
        #expect(world.store.connection(byId: legacy.id) == nil)
        #expect(world.entries(of: "conn.\(legacy.id)").isEmpty)

        var currentMutationRan = false
        let currentMutation = try world.store.withCurrentInstallation(legacy) {
            currentMutationRan = true
            return true
        }
        #expect(currentMutation == nil)
        #expect(!currentMutationRan)

        var offlineMutationRan = false
        var offlineResult: Bool?
        var offlineReadFailed = false
        do {
            offlineResult = try world.store.withOfflineStore(for: legacy) { _ in
                offlineMutationRan = true
                return true
            }
        } catch {
            offlineReadFailed = true
        }
        #expect(!offlineReadFailed)
        #expect(offlineResult == nil)
        #expect(!offlineMutationRan)
    }

    @Test("A transport that wipes the installation itself and throws `access-removed` ends the session too")
    func thrownAccessRemoved() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let throwing = Flag()
        let session = world.session(transport: GatedTransport(world.server, throwing: throwing))
        _ = try await world.signIn(through: session)
        _ = try world.cacheSomething()
        throwing.isRaised = true

        await #expect(throws: DeviceSessionError.accessRemoved) { try await session.forceRefresh() }
        #expect(await session.state == .signedOut)
        #expect(world.entries(of: world.namespace).isEmpty)
        #expect(world.store.connection(byId: "org-acme") == nil)
        #expect(await nextEvent(of: session) == .ended(reason: .accessRemoved, wipeComplete: true))
        // Ended is ended: nothing more is asked of it.
        await #expect(throws: DeviceSessionError.signInRequired) { try await session.devices() }
        await #expect(throws: DeviceSessionError.signInRequired) { try await session.revokeDevice("dev_2") }
        // Nothing more reached the server: only the sign-in's two calls ever did.
        #expect(world.server.calls.map(\.path) == ["/api/v1/auth/oauth/start", "/api/v1/auth/oauth/exchange"])
    }

    @Test("Signing out replaces a stopped access token once, so the device ends at the server too")
    func signOutReplacesAStoppedToken() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        _ = try await world.signIn(through: session)
        world.server.expireCurrentAccessToken()

        try await session.signOut()

        let logouts = world.server.calls("POST", "/api/v1/auth/logout")
        #expect(logouts.count == 2)
        #expect(logouts[0].headers["Authorization"] != logouts[1].headers["Authorization"])
        #expect(world.server.calls("POST", "/api/v1/auth/refresh").count == 1)
        #expect(world.entries(of: world.namespace).isEmpty)
        #expect(await nextEvent(of: session) == .ended(reason: .signedOut, wipeComplete: true))
    }

    @Test("A stopped access token is replaced once on the way to the devices, and the refresh token stays")
    func devicesReplaceAStoppedToken() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let signedIn = try await world.signIn(through: session)
        world.server.seedOtherDevices()
        world.server.expireCurrentAccessToken()

        let devices = try await session.devices()

        #expect(devices.count == 5)
        #expect(world.server.calls("POST", "/api/v1/auth/refresh").count == 1)
        let pages = world.server.calls("GET", "/api/v1/devices").map(\.path)
        #expect(Array(pages.prefix(2)) == ["/api/v1/devices", "/api/v1/devices"])
        #expect(pages.count == 4)
        #expect(world.entry(Keys.refreshToken) != nil)
        #expect(await session.state == .signedIn(deviceId: "dev_1", me: signedIn.me))
    }

    @Test("A pairing code for another organisation's server is not sent anywhere")
    func pairingCodeForAnotherServer() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        let elsewhere = try OrganisationPairingOffer.parse("lumenbox://pair#server=https%3A%2F%2Fother.example.test&code=pair-code-1")

        await #expect(throws: DeviceSessionError.pairingOfferForAnotherServer) {
            try await session.completePairing(elsewhere, deviceName: "Dee's iPhone", stepUp: nil)
        }
        #expect(world.server.calls("POST", "/api/v1/auth/pair").isEmpty)
        #expect(await session.state == .signedOut)

        // The same server, written another way, is the same server.
        let same = try OrganisationPairingOffer.parse("lumenbox://pair#server=https%3A%2F%2FORG.example.test%2F&code=pair-code-1")
        let signIn = try await session.completePairing(same, deviceName: "Dee's iPhone", stepUp: nil)
        #expect(signIn.authenticated != nil)
    }

    @Test("Another person signing in on this phone gets none of the previous person's cache")
    func cacheBelongsToThePerson() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let session = world.session()
        _ = try await world.signIn(through: session)
        _ = try world.cacheSomething()
        #expect(world.entry(Keys.personId) == "p_dee")
        world.server.refreshTokenExpired = true
        await #expect(throws: DeviceSessionError.signInRequired) { try await session.forceRefresh() }

        world.server.refreshTokenExpired = false
        world.server.personId = "p_ross"
        let signedIn = try await world.signIn(through: session)

        let offline = try world.store.offlineStore(forConnectionId: "org-acme")
        let previous = try offline.text(table: "inbox", key: "row-1")
        #expect(previous == nil)
        #expect(world.entry(Keys.personId) == "p_ross")
        #expect(await session.state == .signedIn(deviceId: "dev_1", me: signedIn.me))
        #expect(signedIn.me?.id == "p_ross")
    }

    @Test("A wipe something refuses is not reported complete, and is finished later")
    func wipeThatIsRefused() async throws {
        let keychain = UnwillingKeychain()
        let world = try World.make(keychain: keychain, entries: { keychain.entries(namespace: $0) })
        defer { world.cleanup() }
        let session = world.session()
        _ = try await world.signIn(through: session)
        keychain.refusesDeletion = true
        world.server.accessRemoved = true

        await #expect(throws: DeviceSessionError.accessRemoved) { try await session.forceRefresh() }
        #expect(await nextEvent(of: session) == .ended(reason: .accessRemoved, wipeComplete: false))
        #expect(await session.hasPendingWipe)
        // The app leaves the installation's screens either way.
        #expect(await session.state == .signedOut)
        #expect(world.store.connection(byId: "org-acme") == nil)
        // What refused to go is still there, and still to go.
        #expect(world.entry(Keys.refreshToken) != nil)

        keychain.refusesDeletion = false
        #expect(await session.retryWipe())
        #expect(world.entries(of: world.namespace).isEmpty)
        let pending = await session.hasPendingWipe
        #expect(!pending)
    }

    @Test("The installations on this phone are found again at the next launch")
    func installationsSurviveALaunch() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let keychain = InMemoryKeychainStore()
        let personal = InstallationConnection(
            id: "mac-home", connId: "c_home", kind: .personalMac, displayName: "Home",
            serverOriginOrRelayURL: "wss://relay.example.test/mac-home"
        )
        let first = try InstallationStore(keychain: keychain, rootDirectory: root)
        try first.addConnection(World.installation)
        try first.addConnection(personal)

        let relaunched = try InstallationStore(keychain: keychain, rootDirectory: root)
        #expect(relaunched.connection(byId: "org-acme") == World.installation)
        #expect(relaunched.connection(byConnId: "c_home") == personal)
        let before = try first.offlineStore(forConnectionId: "org-acme")
        let after = try relaunched.offlineStore(forConnectionId: "org-acme")
        try before.putText("kept", table: "inbox", key: "row-1")
        #expect(try after.text(table: "inbox", key: "row-1") == "kept")

        try relaunched.wipeConnection(id: "org-acme")
        let again = try InstallationStore(keychain: keychain, rootDirectory: root)
        #expect(again.connection(byId: "org-acme") == nil)
        #expect(again.connection(byId: "mac-home") == personal)
    }
}
