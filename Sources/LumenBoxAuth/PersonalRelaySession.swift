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
/// no token pair, and is talked to without one.
///
/// What is left for the screens (`INV-2244`): the pairing and sleeping banners, and the installed
/// list. This is the library under them.
public actor PersonalRelaySession {
    /// The one personal installation this phone may have (`InstallationStore`).
    public static let installationId = "personal-mac"

    public enum SessionError: Error, Sendable, Equatable {
        /// This phone already has a personal Mac; it is forgotten with `unpair()` first.
        case alreadyPaired
        /// No personal Mac is paired.
        case notPaired
        /// No session is open; `connect()` opens one.
        case disconnected
        /// The pairing's endpoint is not whole in the Keychain, so the Mac cannot be reached.
        case endpointMissing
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

    private let store: InstallationStore
    private let keychain: any KeychainStoreProtocol
    private let connector: WebSocketRelayConnector
    private let lockFileURL: URL
    private let now: @Sendable () -> Date
    private let refreshMargin: TimeInterval
    private let sessionTransport = SessionTransport()
    private var relay: RelaySession?
    private var deviceSession: DeviceSession?
    private var watcher: Task<Void, Never>?

    private enum Keys {
        static let hostPublicKey = "relay.hostPublicKey"
        static let deviceKeySeed = "relay.deviceKeySeed"
        static let routeId = "relay.routeId"
        static let directURLs = "relay.directURLs"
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

    /// The device the Mac signed in, when it did: what a step-up proof names (`StepUpChallenge`).
    public var deviceId: String? {
        guard let data = try? keychain.read(namespace: namespace, key: "deviceId") else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// What happens to this device's sign-in, when it has one: `.ended` when the Mac removed it.
    public func deviceEvents() async -> AsyncStream<DeviceSessionEvent>? {
        await deviceSession?.events()
    }

    // MARK: - Pairing

    /// Pairs with the Mac the `lumenbox://pair#…` offer names, which signs this device in
    /// (`Noise_NK`): the answer's token pair becomes its credential. `connect()` opens the first
    /// session; the pairing stands whether or not that succeeds, as the offer is spent.
    /// - Parameters:
    ///   - stepUp: the device's step-up key, registered with the device as the pairing signs it in.
    @discardableResult
    public func pair(offerURI: String, displayName: String, deviceName: String, stepUp: StepUpKeyRegistration?) async throws -> Paired {
        if let standing = store.connection(byId: connectionId) {
            // A pairing whose credential is gone (the Mac replaced its pair and nothing newer was
            // kept) is paired over; any other stands until it is unpaired.
            guard try store.readRefreshToken(forConnectionId: connectionId) == nil else { throw SessionError.alreadyPaired }
            try await forget(standing)
        }
        let offer = try ParsedPairingOffer.parse(offerURI)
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
        do {
            try store.addConnection(installation)
            try keychain.write(namespace: namespace, key: Keys.hostPublicKey, data: offer.hostPublicKey)
            try keychain.write(namespace: namespace, key: Keys.deviceKeySeed, data: deviceKeypair.privateKey)
            try keychain.write(namespace: namespace, key: Keys.routeId, data: Data(offer.routeId.utf8))
            try keychain.write(namespace: namespace, key: Keys.directURLs, data: try JSONEncoder().encode(offer.directURLs))
            if let tokens = pairing.tokens {
                try await deviceSessionIfNeeded().adoptPairingTokens(tokens)
            }
        } catch {
            await closeRelay()
            watcher?.cancel()
            watcher = nil
            deviceSession = nil
            try? keychain.deleteNamespace(namespace)
            try? store.wipeConnection(id: connectionId)
            state = .unpaired
            throw error
        }
        state = .disconnected
        return Paired(deviceId: pairing.deviceId, connId: pairing.connId, path: pairing.path, signedIn: pairing.tokens != nil)
    }

    // MARK: - Sessions

    /// Opens a `Noise_IK` session with the paired Mac; this device's credential travels over it.
    @discardableResult
    public func connect() async throws -> RelaySession {
        guard let installation = store.connection(byId: connectionId) else { throw SessionError.notPaired }
        let session = try await connector.connect(endpoint(for: installation))
        await closeRelay()
        relay = session
        sessionTransport.attach(session.mux)
        // After a relaunch the credential is where it was kept; `restore()` takes it up again.
        if try store.readRefreshToken(forConnectionId: connectionId) != nil {
            _ = try await deviceSessionIfNeeded().restore()
        }
        state = .online(session.path)
        return session
    }

    /// Closes the session, if one is open. The pairing and its credential stay.
    public func disconnect() async {
        await closeRelay()
        state = store.connection(byId: connectionId) == nil ? .unpaired : .disconnected
    }

    /// Forgets the Mac on this phone: its session, credential, endpoint and encrypted cache.
    public func unpair() async throws {
        guard let installation = store.connection(byId: connectionId) else {
            state = .unpaired
            return
        }
        try await forget(installation)
    }

    // MARK: - What the app uses

    /// The session's `/api/v1` transport: with the device's bearer on every request when the Mac
    /// signed it in — a stopped access token replaced once, and `401 access-removed` ending the
    /// pairing (`DeviceSession.sendAuthorized`) — and the plain session for a Mac that did not.
    public func transport() throws -> any APITransport {
        guard let relay else { throw SessionError.disconnected }
        if let deviceSession {
            return DeviceAuthenticatedTransport(session: deviceSession)
        }
        return RelayMuxTransport(mux: relay.mux)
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
        var request = request
        if let deviceSession {
            request.headers["authorization"] = "Bearer \(try await deviceSession.accessToken())"
        }
        return try await relay.mux.openStream(request)
    }

    // MARK: - Internals

    private var namespace: String { "conn.\(connectionId)" }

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
        // When the Mac ends this device the sign-in wipes the installation; the session it was
        // for goes too.
        watcher = Task { [weak self] in
            for await event in await session.events() {
                if case .ended = event { await self?.deviceEnded() }
            }
        }
        return session
    }

    private func deviceEnded() async {
        await closeRelay()
        state = .unpaired
    }

    /// Ends the session, the sign-in and the installation itself.
    private func forget(_ installation: InstallationConnection) async throws {
        await closeRelay()
        watcher?.cancel()
        watcher = nil
        deviceSession = nil
        try keychain.deleteNamespace(namespace)
        try store.wipeConnection(id: installation.id)
        state = .unpaired
    }

    private func closeRelay() async {
        if let relay {
            sessionTransport.detach(relay.mux)
            await relay.close()
        }
        relay = nil
    }
}
