import Foundation
import LumenBoxContract
import LumenBoxRelay
import LumenBoxStorage
import LumenBoxTransport

/// The `/api/v1` transport of whichever relay session is open: attached as a session opens and
/// detached as it closes, so one `DeviceSession` keeps this device's credential across reconnects.
private final class SessionTransport: APITransport, @unchecked Sendable {
    private let lock = NSLock()
    private var mux: RelayMux?

    func attach(_ mux: RelayMux) {
        lock.withLock { self.mux = mux }
    }

    func detach(_ mux: RelayMux) {
        lock.withLock { if self.mux === mux { self.mux = nil } }
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        guard let mux = lock.withLock({ self.mux }) else { throw PersonalRelaySession.SessionError.disconnected }
        return try await RelayMuxTransport(mux: mux).send(request)
    }
}

/// One personal installation on this phone (`docs/110 §3.2.1`, INV-2362): the `Noise_NK` pairing,
/// which is also this device's sign-in, the `Noise_IK` sessions after it, and the device credential
/// that every request and stream of those sessions carries.
///
/// The pairing answer holds the device's first token pair; it is kept as an organisation's is
/// (`DeviceSession`: the access token in memory only, the refresh token in the installation's own
/// Keychain namespace, rotated under the App Group lock with a persisted `Idempotency-Key`). The
/// relay is a transport, not a credential: a refresh goes through the session itself, since away
/// from home the Mac is reachable no other way. A Mac from before the pairing was a sign-in answers
/// no token pair, and is talked to without one; one that did answer a pair, and holds a device whose
/// credential is gone, is paired again rather than talked to without a bearer.
///
/// What is left for the screens (`INV-2244`): the pairing and sleeping banners, and the installed
/// list. This is the library under them.
public actor PersonalRelaySession {
    /// The one personal installation this phone may have (`InstallationStore`).
    public static let installationId = "personal-mac"

    public enum SessionError: Error, Sendable, Equatable {
        /// This phone already has a personal Mac; it is forgotten with `unpair()` first.
        case alreadyPaired
        /// A pairing is under way; it finishes or fails before another begins.
        case pairingInProgress
        /// No personal Mac is paired.
        case notPaired
        /// No session is open; `connect()` opens one.
        case disconnected
        /// The pairing's endpoint is not whole in the Keychain, so the Mac cannot be reached.
        case endpointMissing
        /// The Mac signed this device in, and its credential is gone: nothing can be asked of it
        /// until it is paired again.
        case credentialLost
    }

    public enum State: Sendable, Equatable {
        /// No personal Mac on this phone.
        case unpaired
        /// Paired, with no session open.
        case disconnected
        /// A session is open, over the direct path or the relay.
        case online(RelayPath)
    }

    /// What the pairing established.
    public struct Paired: Sendable, Equatable {
        public let deviceId: String
        public let connId: String
        public let path: RelayPath
        /// Whether the Mac signed this device in by the pairing. False from one before INV-2327.
        public let signedIn: Bool
    }

    public let connectionId: String
    public private(set) var state: State
    /// Something of an installation refused to be destroyed when it was forgotten; `retryCleanup()`
    /// tries again.
    public private(set) var hasPendingCleanup = false

    private let store: InstallationStore
    private let keychain: any KeychainStoreProtocol
    private let connector: WebSocketRelayConnector
    private let lockFileURL: URL
    private let now: @Sendable () -> Date
    private let refreshMargin: TimeInterval
    private let sessionTransport = SessionTransport()
    private var relay: RelaySession?
    private var deviceSession: DeviceSession?
    /// How the sign-in ended, once it did: told to whoever asks for its events after the fact.
    private var signEndedBy: DeviceSessionEvent?
    private var watcher: Task<Void, Never>?
    /// A pairing under way: one at a time, so two offers are not both spent for this one installation.
    private var pairing = false
    /// Which pairing stands: changed by every pairing and unpairing, so work begun for one is never
    /// finished on another.
    private var generation = 0

    private enum Keys {
        static let hostPublicKey = "relay.hostPublicKey"
        static let deviceKeySeed = "relay.deviceKeySeed"
        static let routeId = "relay.routeId"
        static let directURLs = "relay.directURLs"
        /// Whether the Mac signed this device in by the pairing: then a missing credential is a loss,
        /// not an older Mac that asks for no bearer.
        static let signedIn = "relay.signedIn"
    }

    /// - Parameters:
    ///   - keychain: the store's own, so a wipe takes the endpoint with the credential.
    ///   - lockFileURL: in the App Group container, shared by the app and its extension.
    public init(
        store: InstallationStore,
        keychain: any KeychainStoreProtocol,
        connector: WebSocketRelayConnector = WebSocketRelayConnector(),
        lockFileURL: URL,
        now: @escaping @Sendable () -> Date = Date.init,
        refreshMargin: TimeInterval = 30
    ) {
        connectionId = Self.installationId
        state = store.connection(byId: Self.installationId) == nil ? .unpaired : .disconnected
        self.store = store
        self.keychain = keychain
        self.connector = connector
        self.lockFileURL = lockFileURL
        self.now = now
        self.refreshMargin = refreshMargin
    }

    deinit {
        // The watcher would otherwise keep waiting on the sign-in's events, and keep the sign-in alive.
        watcher?.cancel()
    }

    /// The device the Mac signed in, when it did: what a step-up proof names (`StepUpChallenge`).
    public var deviceId: String? {
        guard let data = try? keychain.read(namespace: namespace, key: "deviceId") else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// What happens to this device's sign-in, when it has one: `.ended` when the Mac removed it, told
    /// at once to whoever asks after it ended.
    public func deviceEvents() async -> AsyncStream<DeviceSessionEvent>? {
        if let deviceSession {
            return await deviceSession.events()
        }
        guard let signEndedBy else { return nil }
        return AsyncStream { continuation in
            continuation.yield(signEndedBy)
            continuation.finish()
        }
    }

    // MARK: - Pairing

    /// Pairs with the Mac the `lumenbox://pair#…` offer names, which signs this device in
    /// (`Noise_NK`): the answer's token pair becomes its credential. `connect()` opens the first
    /// session; the pairing stands whether or not that succeeds, as the offer is spent.
    /// - Parameters:
    ///   - stepUp: the device's step-up key, registered with the device as the pairing signs it in.
    @discardableResult
    public func pair(offerURI: String, displayName: String, deviceName: String, stepUp: StepUpKeyRegistration?) async throws -> Paired {
        guard !pairing else { throw SessionError.pairingInProgress }
        pairing = true
        defer { pairing = false }
        // The offer is read first: a bad one changes nothing, whatever stands.
        let offer = try ParsedPairingOffer.parse(offerURI)
        if let standing = store.connection(byId: connectionId) {
            // A pairing whose credential is gone is paired over; any other stands until it is unpaired.
            guard try credential(for: standing) == .lost else { throw SessionError.alreadyPaired }
            try await forget(standing)
        }
        let deviceKeypair = try X25519Keypair.generate()
        let pairing = try await connector.pair(
            offer: offer,
            deviceKeypair: deviceKeypair,
            deviceName: deviceName,
            stepUpKeyId: stepUp?.stepUpKeyId,
            stepUpPublicKey: stepUp?.stepUpPublicKey
        )
        // The installation first: a pairing that cannot be written down keeps no credential and no
        // key that nothing would find again, and is not left half-paired for the next offer to
        // trip over.
        let installation = InstallationConnection(
            id: connectionId,
            connId: pairing.connId,
            kind: .personalMac,
            displayName: displayName,
            serverOriginOrRelayURL: offer.relayURL
        )
        let signedIn = pairing.tokens != nil
        do {
            try store.addConnection(installation)
            try keychain.write(namespace: namespace, key: Keys.hostPublicKey, data: offer.hostPublicKey)
            try keychain.write(namespace: namespace, key: Keys.deviceKeySeed, data: deviceKeypair.privateKey)
            try keychain.write(namespace: namespace, key: Keys.routeId, data: Data(offer.routeId.utf8))
            try keychain.write(namespace: namespace, key: Keys.directURLs, data: try JSONEncoder().encode(offer.directURLs))
            try keychain.write(namespace: namespace, key: Keys.signedIn, data: Data((signedIn ? "1" : "0").utf8))
            if let tokens = pairing.tokens {
                try await deviceSessionIfNeeded().adoptPairingTokens(tokens)
            }
        } catch {
            await closeRelay()
            watcher?.cancel()
            watcher = nil
            deviceSession = nil
            hasPendingCleanup = destroyInstallation() != nil
            state = .unpaired
            throw error
        }
        generation += 1
        if case .online = state {} else { state = .disconnected }
        return Paired(deviceId: pairing.deviceId, connId: pairing.connId, path: pairing.path, signedIn: signedIn)
    }

    // MARK: - Sessions

    /// Opens a `Noise_IK` session with the paired Mac; this device's credential travels over it.
    @discardableResult
    public func connect() async throws -> RelaySession {
        guard !pairing else { throw SessionError.pairingInProgress }
        guard let installation = store.connection(byId: connectionId) else { throw SessionError.notPaired }
        if try credential(for: installation) == .lost {
            // It signed this device in, and the credential is gone: nothing can be asked without it,
            // so the pairing is forgotten here, and pairing again is the way back.
            try await forget(installation)
            throw SessionError.credentialLost
        }
        let startedFor = generation
        let endpoint = try endpoint(for: installation)
        let session = try await connector.connect(endpoint)
        do {
            // Unpaired or replaced while the handshake ran: this session is nobody's.
            guard generation == startedFor, store.connection(byId: connectionId) != nil else {
                throw SessionError.notPaired
            }
            // After a relaunch the credential is where it was kept; `restore()` takes it up again. It is
            // done before anything is published: a failure here leaves no session behind.
            if try credential(for: installation) == .bearer {
                _ = try await deviceSessionIfNeeded().restore()
            }
        } catch {
            await session.close()
            throw error
        }
        await closeRelay()
        relay = session
        sessionTransport.attach(session.mux)
        state = .online(session.path)
        return session
    }

    /// Closes the session, if one is open. The pairing and its credential stay.
    public func disconnect() async {
        await closeRelay()
        state = store.connection(byId: connectionId) == nil ? .unpaired : .disconnected
    }

    /// Forgets the Mac on this phone: its session, credential, endpoint and encrypted cache. What
    /// could not be destroyed is thrown, and tried again by the next call or `retryCleanup()`.
    public func unpair() async throws {
        await closeRelay()
        generation += 1
        watcher?.cancel()
        watcher = nil
        deviceSession = nil
        signEndedBy = nil
        let left = destroyInstallation()
        hasPendingCleanup = left != nil
        state = .unpaired
        if let left { throw left }
    }

    /// For what refused to be destroyed when an installation was forgotten. True once nothing is left.
    @discardableResult
    public func retryCleanup() -> Bool {
        guard hasPendingCleanup else { return true }
        let left = destroyInstallation()
        hasPendingCleanup = left != nil
        return left == nil
    }

    // MARK: - What the app uses

    /// The session's `/api/v1` transport: with the device's bearer on every request when the Mac
    /// signed it in — a stopped access token replaced once, and `401 access-removed` ending the
    /// pairing (`DeviceSession.sendAuthorized`) — and the plain session for a Mac that did not. A Mac
    /// that did, and holds a device with no credential left, gets no transport: it is paired again.
    public func transport() throws -> any APITransport {
        guard let relay else { throw SessionError.disconnected }
        guard let installation = store.connection(byId: connectionId) else { throw SessionError.notPaired }
        switch try credential(for: installation) {
        case .none:
            return RelayMuxTransport(mux: relay.mux)
        case .bearer:
            return DeviceAuthenticatedTransport(session: try deviceSessionIfNeeded())
        case .lost:
            throw SessionError.credentialLost
        }
    }

    /// Opens a stream of the session (`events`, a conversation's) with the device's bearer, as every
    /// request of it carries one: the Mac's frame answers a stream as it answers a request. The
    /// read-only desktop stream is opened without one, its ticket being its credential.
    ///
    /// What the stream carries is the server's HTTP/1.1 answer (`src/web/phone-relay.ts`: a stream is
    /// a socket to the server for one request): the status line and the headers, then the body. A
    /// refusal is the answer's status (401, with the error envelope as the body), so the reader
    /// takes the head before the body, and a `401 access-removed` ends this session through the
    /// sign-in's events.
    public func openStream(_ request: VirtualStreamRequest) async throws -> RelayStream {
        guard let relay else { throw SessionError.disconnected }
        guard let installation = store.connection(byId: connectionId) else { throw SessionError.notPaired }
        var request = request
        switch try credential(for: installation) {
        case .none:
            break
        case .bearer:
            request.headers["authorization"] = "Bearer \(try await deviceSessionIfNeeded().accessToken())"
        case .lost:
            throw SessionError.credentialLost
        }
        return try await relay.mux.openStream(request)
    }

    // MARK: - Internals

    private var namespace: String { "conn.\(connectionId)" }

    /// How this Mac is talked to, by what the phone holds for it.
    private enum Credential { case bearer, none, lost }

    private func credential(for installation: InstallationConnection) throws -> Credential {
        if try store.readRefreshToken(forConnectionId: installation.id) != nil { return .bearer }
        let signedIn = try keychain.read(namespace: namespace, key: Keys.signedIn)
            .map { String(decoding: $0, as: UTF8.self) == "1" } ?? false
        // A Mac from before the pairing was a sign-in, which asks for no bearer, is `.none`.
        return signedIn ? .lost : .none
    }

    private func endpoint(for installation: InstallationConnection) throws -> RelayEndpoint {
        guard let hostPublicKey = try keychain.read(namespace: namespace, key: Keys.hostPublicKey),
              let seed = try keychain.read(namespace: namespace, key: Keys.deviceKeySeed), seed.count == 32,
              let route = try keychain.read(namespace: namespace, key: Keys.routeId),
              let relayURL = URL(string: installation.serverOriginOrRelayURL)
        else { throw SessionError.endpointMissing }
        let direct = (try? keychain.read(namespace: namespace, key: Keys.directURLs))
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        return RelayEndpoint(
            hostPublicKey: hostPublicKey,
            deviceKeypair: try X25519Keypair(privateKeySeed: seed),
            relayURL: relayURL,
            routeId: String(decoding: route, as: UTF8.self),
            directURLs: direct.compactMap { URL(string: $0) }
        )
    }

    /// This device's sign-in over the sessions, made once the pairing gives it something to hold.
    private func deviceSessionIfNeeded() throws -> DeviceSession {
        if let deviceSession { return deviceSession }
        guard let installation = store.connection(byId: connectionId) else { throw SessionError.notPaired }
        let session = DeviceSession(
            connectionId: connectionId,
            transport: sessionTransport,
            keychain: keychain,
            store: store,
            lockFileURL: lockFileURL,
            installation: installation,
            now: now,
            refreshMargin: refreshMargin
        )
        deviceSession = session
        signEndedBy = nil
        // When the Mac ends this device the sign-in wipes the installation; the session it was
        // for goes too, and the sign-in itself is over for good.
        watcher = Task { [weak self] in
            for await event in await session.events() {
                if case .ended = event { await self?.signEnded(event, of: session) }
            }
        }
        return session
    }

    private func signEnded(_ event: DeviceSessionEvent, of session: DeviceSession) async {
        if deviceSession === session {
            deviceSession = nil
            watcher?.cancel()
            watcher = nil
        }
        signEndedBy = event
        await closeRelay()
        generation += 1
        state = .unpaired
    }

    /// Ends the session, the sign-in and the installation itself; a pairing that no longer stands.
    private func forget(_ installation: InstallationConnection) async throws {
        await closeRelay()
        generation += 1
        watcher?.cancel()
        watcher = nil
        deviceSession = nil
        signEndedBy = nil
        let left = destroyInstallation()
        hasPendingCleanup = left != nil
        state = .unpaired
        if let left { throw left }
    }

    /// The installation's Keychain namespace and its entry in the store, each attempted whatever the
    /// other did. What refused to be destroyed, or nil for nothing.
    private func destroyInstallation() -> Error? {
        var failure: Error?
        do {
            try keychain.deleteNamespace(namespace)
        } catch {
            failure = error
        }
        do {
            // With no entry left in memory this still writes the list without it, which is what a
            // relaunch reads.
            try store.wipeConnection(id: connectionId)
        } catch {
            failure = failure ?? error
        }
        return failure
    }

    private func closeRelay() async {
        // Taken out of the actor's state first: a session opened while this one closes is not
        // dropped with it.
        guard let closing = relay else { return }
        relay = nil
        sessionTransport.detach(closing.mux)
        await closing.close()
    }
}
