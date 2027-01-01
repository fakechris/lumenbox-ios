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

/// A stream `PersonalRelaySession.openStream` opened, with the server's answer head already read off
/// it: what `next()` yields is the body.
public protocol RelayAnswerStream: Sendable {
    /// The answer's status.
    var status: Int { get }
    /// The answer's headers, by lowercased name.
    var headers: [String: String] { get }
    /// Next chunk of the body, or nil once the stream ended and its buffered chunks are drained.
    func next() async -> RelayChunk?
    /// How the stream ended, once it did.
    var closeOutcome: StreamCloseOutcome? { get }
    /// Closes the stream.
    func close() async
    /// Suspends until the stream ends and reports how.
    func onClose() async -> StreamCloseOutcome
}

private final class AnsweredRelayStream: RelayAnswerStream, @unchecked Sendable {
    let status: Int
    let headers: [String: String]
    private let stream: RelayStream
    private let lock = NSLock()
    private var buffered: [RelayChunk]

    init(stream: RelayStream, status: Int, headers: [String: String], buffered: [RelayChunk]) {
        self.stream = stream
        self.status = status
        self.headers = headers
        self.buffered = buffered
    }

    func next() async -> RelayChunk? {
        let first: RelayChunk? = lock.withLock { buffered.isEmpty ? nil : buffered.removeFirst() }
        if let first { return first }
        return await stream.next()
    }

    var closeOutcome: StreamCloseOutcome? {
        stream.closeOutcome
    }

    func close() async {
        await stream.close()
    }

    func onClose() async -> StreamCloseOutcome {
        await stream.onClose()
    }
}

/// One value, set once, that any number of waiters can take.
private final class Once<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value?
    private var waiter: CheckedContinuation<Value, Never>?

    func set(_ value: Value) {
        let resume: CheckedContinuation<Value, Never>? = lock.withLock {
            guard self.value == nil else { return nil }
            self.value = value
            let waiter = self.waiter
            self.waiter = nil
            return waiter
        }
        resume?.resume(returning: value)
    }

    func get() async -> Value {
        let ready: Value? = lock.withLock { value }
        if let ready { return ready }
        return await withCheckedContinuation { continuation in
            let ready: Value? = lock.withLock {
                if let value { return value }
                waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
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
    /// Original installation ID, retained for existing pairings.
    public static let installationId = "personal-mac"

    public enum SessionError: Error, Sendable, Equatable {
        /// This Mac is already paired.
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
        /// The phone was unpaired while the pairing's handshake ran: the offer was spent, and
        /// nothing was written for a pairing nobody asked to keep.
        case pairingSuperseded
        /// Another reach for the Mac began while this one's handshake ran (a "reconnect", which
        /// does not wait for it): the session it opened is nobody's, and is closed, not published.
        case connectSuperseded
        /// The Mac refused the stream (`status`, and the refusal's `code` when it sent one).
        case streamRefused(status: Int, code: String?)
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

    public nonisolated let connectionId: String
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
    private let allowLoopbackCandidates: Bool
    private let upgradeDrainDelay: TimeInterval
    private var installationIdentity: InstallationConnection?
    private let sessionTransport = SessionTransport()
    private var relay: RelaySession?
    private var deviceSession: DeviceSession?
    /// How the sign-in ended, once it did: told to whoever asks for its events after the fact.
    private var signEndedBy: DeviceSessionEvent?
    private var watcher: Task<Void, Never>?
    /// Background task attempting make-before-break relay → direct upgrade.
    private var upgradeTask: Task<Void, Never>?
    /// Highest `direct_candidates` revision handled on the current session.
    private var lastCandidatesRevision: Int?
    /// Highest `relay_config` revision handled on the current session.
    private var lastRelayConfigRevision: Int?
    /// Readers of the Mac's `host_sleeping` notices, each with a stream of their own.
    private var sleepingReaders: [UUID: AsyncStream<HostSleepingNotice>.Continuation] = [:]
    /// Readers of live transport path upgrades (`relay` → `direct`).
    private var pathReaders: [UUID: AsyncStream<RelayPath>.Continuation] = [:]
    /// Which session is being opened, and which is open: a sleep notice is kept only when it
    /// comes from one of them, so a notice of a replaced session says nothing about the Mac now.
    /// Internal for a test to say which session a notice came from.
    ///
    /// Also what says whether a reach is still the one being opened. A reach that waits — for its
    /// handshake, for its credential to be taken up again — looks again before it publishes, and a
    /// newer reach, a disconnect or an unpairing that began meanwhile has changed this or `generation`.
    var connecting: UUID?
    /// For a test to hold the next reach after its credential is taken up again and before it
    /// publishes: the last place a reach waits before it is looked over once more. Taken by the
    /// first reach to come to it.
    var beforePublishing: (@Sendable () async -> Void)?

    /// For a test: the next reach waits for `hold` once its credential is taken up again.
    func holdNextReachBeforePublishing(_ hold: @escaping @Sendable () async -> Void) {
        beforePublishing = hold
    }
    var connection: UUID?
    /// The Mac said it was going to sleep while its session was still being opened.
    private var sleptWhileConnecting: HostSleepingNotice?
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
        connectionId: String = PersonalRelaySession.installationId,
        connector: WebSocketRelayConnector = WebSocketRelayConnector(),
        lockFileURL: URL,
        now: @escaping @Sendable () -> Date = Date.init,
        refreshMargin: TimeInterval = 30,
        allowLoopbackCandidates: Bool = false,
        upgradeDrainDelay: TimeInterval = 5
    ) {
        self.connectionId = connectionId
        state = store.connection(byId: connectionId) == nil ? .unpaired : .disconnected
        self.store = store
        self.keychain = keychain
        self.connector = connector
        self.lockFileURL = lockFileURL
        self.now = now
        self.refreshMargin = refreshMargin
        self.allowLoopbackCandidates = allowLoopbackCandidates
        self.upgradeDrainDelay = upgradeDrainDelay
        installationIdentity = try? store.currentConnection(byId: connectionId)
    }

    deinit {
        // The watcher would otherwise keep waiting on the sign-in's events, and keep the sign-in alive.
        watcher?.cancel()
        upgradeTask?.cancel()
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

    /// How the Mac last was, written down with the pairing so a relaunch finds it (`docs/110 §3.3`):
    /// seen awake at `lastSeenAt`, or asleep since then.
    public struct HostStatus: Codable, Sendable, Equatable {
        public let sleeping: Bool
        public let lastSeenAt: String
        public let reason: String

        public init(sleeping: Bool, lastSeenAt: String, reason: String) {
            self.sleeping = sleeping
            self.lastSeenAt = lastSeenAt
            self.reason = reason
        }
    }

    private static let hostStatusTable = "hostStatus"
    private static let hostStatusKey = "latest"

    /// The Mac's status as it was last written down; nil with nothing written.
    public func recordedHostStatus() -> HostStatus? {
        guard let offline = try? store.offlineStore(forConnectionId: connectionId) else { return nil }
        return try? offline.value(HostStatus.self, table: Self.hostStatusTable, key: Self.hostStatusKey)
    }

    /// Every `host_sleeping` notice from the Mac (`docs/110 §3.3`), as the sessions bring them. Each
    /// call gives a stream of its own, so every reader is told, and one reader stopping ends nothing.
    public func hostSleeping() -> AsyncStream<HostSleepingNotice> {
        AsyncStream { continuation in
            let id = UUID()
            sleepingReaders[id] = continuation
            continuation.onTermination = { _ in
                Task { await self.stopReadingSleep(id) }
            }
        }
    }

    /// Emits when a connection is published, including same-path reconnects and direct upgrades.
    public func pathUpdates() -> AsyncStream<RelayPath> {
        AsyncStream { continuation in
            let id = UUID()
            pathReaders[id] = continuation
            continuation.onTermination = { _ in
                Task { await self.stopReadingPath(id) }
            }
        }
    }

    private func stopReadingPath(_ id: UUID) {
        pathReaders[id] = nil
    }

    /// The currently active session, if any — allows callers to follow make-before-break upgrades.
    public func activeSession() -> RelaySession? {
        relay
    }

    /// Re-probes Bonjour and cached direct candidates while connected over the relay (e.g., after
    /// returning to Wi-Fi or enabling Tailscale), upgrading make-before-break when direct succeeds.
    public func triggerDirectUpgrade() {
        guard let current = relay, current.path == .relay, let connId = connection else { return }
        scheduleDirectUpgrade(extraURLs: [], forConnection: connId, startedFor: generation)
    }

    func receivedDirectCandidates(_ notice: DirectCandidatesNotice, from session: UUID) {
        guard session == connection || session == connecting else { return }
        if let previous = lastCandidatesRevision, notice.revision <= previous { return }
        lastCandidatesRevision = notice.revision

        let validURLs = notice.urls
            .compactMap { URL(string: $0) }
            .filter { LanDirectURL.isAllowedDirectCandidate($0, allowLoopback: allowLoopbackCandidates) }

        if !validURLs.isEmpty {
            let encoded = validURLs.map(\.absoluteString)
            if let data = try? JSONEncoder().encode(encoded) {
                try? keychain.write(namespace: namespace, key: Keys.directURLs, data: data)
            }
        }

        guard let current = relay, current.path == .relay, session == connection, !validURLs.isEmpty else { return }
        scheduleDirectUpgrade(extraURLs: validURLs, forConnection: session, startedFor: generation)
    }

    func receivedRelayConfig(_ notice: RelayConfigNotice, from session: UUID) async {
        guard session == connection || session == connecting else { return }
        if let previous = lastRelayConfigRevision, notice.revision <= previous { return }
        let normalized: String
        if let rawURL = notice.relayURL {
            guard let valid = Self.normalizedRelayURL(rawURL, allowLoopback: allowLoopbackCandidates) else { return }
            normalized = valid
        } else {
            normalized = ""
        }
        guard let existing = store.connection(byId: connectionId), existing.kind == .personalMac,
              let installationIdentity, existing.installationSessionID == installationIdentity.installationSessionID
        else { return }
        if existing.serverOriginOrRelayURL != normalized {
            do {
                try store.updatePersonalRelayURL(for: existing, relayURL: normalized)
            } catch { return }
        }
        lastRelayConfigRevision = notice.revision
        guard existing.serverOriginOrRelayURL != normalized else { return }
        if session == connection, relay?.path == .relay {
            state = .disconnected
            await closeRelay()
        }
    }

    static func normalizedRelayURL(_ raw: String, allowLoopback: Bool) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil
        else { return nil }
        let isLoopback = host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
        guard scheme == "wss" || (allowLoopback && scheme == "ws" && isLoopback) else { return nil }
        var normalized = url.absoluteString
        while normalized.hasSuffix("/") { normalized.removeLast() }
        return normalized
    }

    private func scheduleDirectUpgrade(extraURLs: [URL], forConnection connId: UUID, startedFor: Int) {
        upgradeTask?.cancel()
        upgradeTask = Task { [weak self] in
            await self?.attemptDirectUpgrade(extraURLs: extraURLs, forConnection: connId, startedFor: startedFor)
        }
    }

    private func attemptDirectUpgrade(extraURLs: [URL], forConnection connId: UUID, startedFor: Int) async {
        guard !Task.isCancelled,
              generation == startedFor,
              connection == connId,
              let standing = relay,
              standing.path == .relay,
              let installation = store.connection(byId: connectionId),
              let endpoint = try? endpoint(for: installation)
        else { return }

        let upgradedId = UUID()
        let directSession: RelaySession
        do {
            directSession = try await connector.connectDirectOnly(
                endpoint,
                extraDirectURLs: extraURLs,
                onHostSleeping: { [weak self] notice in
                    Task { await self?.macWentToSleep(notice, from: upgradedId) }
                },
                onDirectCandidates: { [weak self] notice in
                    Task { await self?.receivedDirectCandidates(notice, from: upgradedId) }
                },
                onRelayConfig: { [weak self] notice in
                    Task { await self?.receivedRelayConfig(notice, from: upgradedId) }
                }
            )
        } catch {
            return
        }

        // Verify nothing changed while the direct Noise_IK handshake was running.
        guard !Task.isCancelled,
              generation == startedFor,
              connection == connId,
              let previous = relay,
              previous.id == standing.id,
              previous.path == .relay,
              store.connection(byId: connectionId) != nil
        else {
            await directSession.close()
            return
        }

        relay = directSession
        connection = upgradedId
        lastCandidatesRevision = nil
        lastRelayConfigRevision = nil
        sessionTransport.attach(directSession.mux)
        state = .online(.direct)
        for reader in pathReaders.values {
            reader.yield(.direct)
        }

        let drain = upgradeDrainDelay
        Task {
            if drain > 0 {
                try? await Task.sleep(for: .seconds(drain))
            }
            sessionTransport.detach(previous.mux)
            await previous.close()
        }
    }

    private func stopReadingSleep(_ id: UUID) {
        sleepingReaders[id] = nil
    }

    func macWentToSleep(_ notice: HostSleepingNotice, from session: UUID) {
        for reader in sleepingReaders.values {
            reader.yield(notice)
        }
        if session == connection {
            recordHostStatus(HostStatus(sleeping: true, lastSeenAt: notice.at, reason: notice.reason))
        } else if session == connecting {
            // Written down once the session is published, in place of the awake status.
            sleptWhileConnecting = notice
        }
    }

    private func recordHostStatus(_ status: HostStatus) {
        guard let installationIdentity else { return }
        try? store.withOfflineStore(for: installationIdentity) { offline in
            try offline.put(status, table: Self.hostStatusTable, key: Self.hostStatusKey)
        }
    }

    // MARK: - Pairing

    /// What the code is, as the Mac says it, before the person confirms: nothing is spent and nothing
    /// is written. A Mac already on this phone is told apart first, without asking it.
    public func describe(offerURI: String) async throws -> PairingCodeAnswer {
        let offer = try ParsedPairingOffer.parse(offerURI)
        try refuseKnownMac(offer)
        return try await connector.describe(offer: offer).map(PairingCodeAnswer.init) ?? .notSaid
    }

    /// Throws `.alreadyPaired` for a Mac that another installation on this phone already is.
    private func refuseKnownMac(_ offer: ParsedPairingOffer) throws {
        for other in store.topLevelNeedsYouProjection() where other.installationId != connectionId {
            guard store.connection(byId: other.installationId)?.kind == .personalMac else { continue }
            if try keychain.read(namespace: "conn.\(other.installationId)", key: Keys.hostPublicKey) == offer.hostPublicKey {
                throw SessionError.alreadyPaired
            }
        }
    }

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
        try refuseKnownMac(offer)
        let deviceKeypair = try X25519Keypair.generate()
        let startedFor = generation
        let pairing = try await connector.pair(
            offer: offer,
            deviceKeypair: deviceKeypair,
            deviceName: deviceName,
            stepUpKeyId: stepUp?.stepUpKeyId,
            stepUpPublicKey: stepUp?.stepUpPublicKey
        )
        // Unpaired while the handshake ran: nothing is written for it.
        guard generation == startedFor else { throw SessionError.pairingSuperseded }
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
            installationIdentity = installation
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
            hasPendingCleanup = destroyInstallation(matching: installationIdentity) != nil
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
        guard installationIdentity?.installationSessionID == installation.installationSessionID else {
            throw SessionError.notPaired
        }
        if try credential(for: installation) == .lost {
            // It signed this device in, and the credential is gone: nothing can be asked without it,
            // so the pairing is forgotten here, and pairing again is the way back.
            try await forget(installation)
            throw SessionError.credentialLost
        }
        let startedFor = generation
        let endpoint = try endpoint(for: installation)
        let opening = UUID()
        connecting = opening
        sleptWhileConnecting = nil
        let session: RelaySession
        // The session that stood, to close once the new one is published: closed before, as it
        // used to be, a reach could begin while it closed and be overtaken unseen.
        var previous: RelaySession?
        do {
            session = try await connector.connect(
                endpoint,
                startRelay: { [weak self] start in
                    guard let self else { throw SessionError.connectSuperseded }
                    try await self.startRelayDial(for: installation, opening: opening, start: start)
                },
                onHostSleeping: { [weak self] notice in
                    Task { await self?.macWentToSleep(notice, from: opening) }
                },
                onDirectCandidates: { [weak self] notice in
                    Task { await self?.receivedDirectCandidates(notice, from: opening) }
                },
                onRelayConfig: { [weak self] notice in
                    Task { await self?.receivedRelayConfig(notice, from: opening) }
                }
            )
        } catch {
            // Only its own: a reach begun meanwhile is still the one being opened.
            if connecting == opening { connecting = nil }
            throw error
        }
        do {
            // Unpaired or replaced while the handshake ran: this session is nobody's.
            guard generation == startedFor, store.connection(byId: connectionId) != nil else {
                throw SessionError.notPaired
            }
            // Superseded while the handshake ran, and that one may be the Mac's session already:
            // published in its place it would close the session in use.
            guard connecting == opening else { throw SessionError.connectSuperseded }
            // After a relaunch the credential is where it was kept; `restore()` takes it up again. It is
            // done before anything is published: a failure here leaves no session behind.
            if try credential(for: installation) == .bearer {
                _ = try await deviceSessionIfNeeded().restore()
            }
            if let hold = beforePublishing {
                beforePublishing = nil
                await hold()
            }
            // Waited since the last look: a reach, a disconnect or an unpairing may have begun meanwhile.
            // From here to the publication nothing waits, so this is the last look.
            guard generation == startedFor, store.connection(byId: connectionId) != nil else {
                throw SessionError.notPaired
            }
            guard connecting == opening else { throw SessionError.connectSuperseded }
            if session.path == .relay, !relayConfigurationMatches(installation) {
                throw SessionError.connectSuperseded
            }
            previous = relay
            relay = session
            connecting = nil
            connection = opening
            lastCandidatesRevision = nil
            lastRelayConfigRevision = nil
            upgradeTask?.cancel()
            upgradeTask = nil
        } catch {
            if connecting == opening { connecting = nil }
            await session.close()
            throw error
        }
        sessionTransport.attach(session.mux)
        state = .online(session.path)
        for reader in pathReaders.values {
            reader.yield(session.path)
        }
        // Seen awake now, whatever was written before — unless the Mac said it was going to sleep
        // while the session was being opened: then that stands.
        let seen = ISO8601DateFormatter()
        let status = sleptWhileConnecting.map {
            HostStatus(sleeping: true, lastSeenAt: $0.at, reason: $0.reason)
        } ?? HostStatus(sleeping: false, lastSeenAt: seen.string(from: now()), reason: "online")
        sleptWhileConnecting = nil
        recordHostStatus(status)
        if let previous {
            sessionTransport.detach(previous.mux)
            await previous.close()
        }
        return session
    }

    private func startRelayDial(
        for installation: InstallationConnection, opening: UUID, start: @Sendable () -> Void
    ) throws {
        try Task.checkCancellation()
        guard connecting == opening, relayConfigurationMatches(installation) else {
            throw SessionError.connectSuperseded
        }
        start()
    }

    private func relayConfigurationMatches(_ expected: InstallationConnection) -> Bool {
        guard let current = store.connection(byId: connectionId) else { return false }
        return current.installationSessionID == expected.installationSessionID
            && current.serverOriginOrRelayURL == expected.serverOriginOrRelayURL
    }

    /// Closes the session, if one is open. The pairing and its credential stay.
    public func disconnect() async {
        // A reach begun before is nobody's now, and says so when it comes to publish.
        connecting = nil
        upgradeTask?.cancel()
        upgradeTask = nil
        await closeRelay()
        state = store.connection(byId: connectionId) == nil ? .unpaired : .disconnected
    }

    /// Forgets the Mac on this phone: its session, credential, endpoint and encrypted cache. What
    /// could not be destroyed is thrown, and tried again by the next call or `retryCleanup()`.
    public func unpair() async throws {
        connecting = nil
        upgradeTask?.cancel()
        upgradeTask = nil
        await closeRelay()
        generation += 1
        watcher?.cancel()
        watcher = nil
        deviceSession = nil
        signEndedBy = nil
        let left = destroyInstallation(matching: installationIdentity)
        hasPendingCleanup = left != nil
        state = .unpaired
        if let left { throw left }
    }

    /// For what refused to be destroyed when an installation was forgotten. True once nothing is left.
    @discardableResult
    public func retryCleanup() -> Bool {
        guard hasPendingCleanup else { return true }
        let left = destroyInstallation(matching: installationIdentity)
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

    /// The open session's `RelayMux`, for read-only desktop binary streams whose single-use view
    /// ticket in the path is their credential (`docs/110 §3.2.1`, `INV-2614`).
    public func relayMux() throws -> RelayMux {
        guard let relay else { throw SessionError.disconnected }
        guard store.connection(byId: connectionId) != nil else { throw SessionError.notPaired }
        return relay.mux
    }

    /// A `GET`'s stream as a request goes (`transport().send`): with the device's bearer when the
    /// Mac signed it in, a stopped token replaced once, and `401 access-removed` ending the pairing —
    /// `openStream`'s rules, over the relay's own name for the stream.
    public func openEvents(_ request: TransportRequest) async throws -> any ServerEventStream {
        let stream = try await openStream(
            VirtualStreamRequest(target: Self.streamTarget(for: request.path), path: request.path, headers: request.headers)
        )
        return LineSourceEventStream.overChunks(RelayChunkSource(stream: stream))
    }

    /// The relay's name for a stream: `events` for the installation's, a conversation's for the rest.
    static func streamTarget(for path: String) -> StreamTarget {
        path == "/api/v1/events" || path.hasPrefix("/api/v1/events?") ? .events : .conversationStream
    }

    /// Opens a stream of the session (`events`, a conversation's) with the device's bearer, as every
    /// request of it carries one: the Mac's frame answers a stream as it answers a request.
    ///
    /// A stream is a socket to the server for one request (`src/web/phone-relay.ts`): it carries the
    /// server's HTTP/1.1 answer, whose head is read here before the stream is handed over, so what
    /// `next()` yields is the body. A refusal is answered as a request's is: a bearer that stopped
    /// working is refreshed once and the stream opened again, the device's removal ends the pairing
    /// (through the sign-in, as a request's refusal does), and anything else is `streamRefused`. A
    /// head that does not end (16 KiB) or a refusal that does not end (64 KiB, five seconds) is given
    /// up. The read-only desktop stream is opened without a bearer, its ticket being its credential.
    public func openStream(_ request: VirtualStreamRequest) async throws -> any RelayAnswerStream {
        guard let relay else { throw SessionError.disconnected }
        guard let installation = store.connection(byId: connectionId) else { throw SessionError.notPaired }
        let signIn = try deviceSession(for: installation)
        var refreshed = false
        while true {
            var request = request
            if let signIn {
                request.headers["authorization"] = "Bearer \(try await signIn.accessToken())"
            }
            let stream = try await relay.mux.openStream(request)
            let answer: StreamAnswer
            do {
                answer = try await Self.readAnswerHead(of: stream)
            } catch {
                await stream.close()
                throw error
            }
            if (200..<300).contains(answer.status) {
                return AnsweredRelayStream(stream: stream, status: answer.status, headers: answer.headers, buffered: answer.body)
            }
            // A refusal: the rest of the stream is its body.
            let body: [RelayChunk]
            do {
                body = try await Self.readRefusalBody(of: stream, after: answer.body)
            } catch {
                await stream.close()
                throw error
            }
            await stream.close()
            let data = body.reduce(into: Data()) { $0.append($1.data) }
            let envelope = try? JSONDecoder().decode(ApiErrorEnvelope.self, from: data)
            if let signIn, let envelope, envelope.isAccessRemoved {
                await signIn.handleAccessRemoved()
                throw envelope
            }
            if let signIn, !refreshed, let envelope, Self.deadAccessTokenCodes.contains(envelope.code) {
                _ = try await signIn.forceRefresh()
                refreshed = true
                continue
            }
            throw SessionError.streamRefused(status: answer.status, code: envelope?.code)
        }
    }

    // MARK: - For tests

    /// The sign-in that stands, for a test to end by hand.
    var currentDeviceSession: DeviceSession? { deviceSession }

    /// What the watcher reports when the sign-in ends.
    func reportSignEnded(_ event: DeviceSessionEvent, of session: DeviceSession) async {
        await signEnded(event, of: session)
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
              let route = try keychain.read(namespace: namespace, key: Keys.routeId)
        else { throw SessionError.endpointMissing }
        let direct = (try? keychain.read(namespace: namespace, key: Keys.directURLs))
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        return RelayEndpoint(
            hostPublicKey: hostPublicKey,
            deviceKeypair: try X25519Keypair(privateKeySeed: seed),
            relayURL: installation.serverOriginOrRelayURL.isEmpty ? nil : URL(string: installation.serverOriginOrRelayURL),
            routeId: String(decoding: route, as: UTF8.self),
            directURLs: direct.compactMap { URL(string: $0) }
        )
    }

    /// The sign-in to carry on `installation`'s sessions: nil for a Mac that asks for no bearer, and
    /// `credentialLost` for one that signed this device in and holds no credential for it.
    private func deviceSession(for installation: InstallationConnection) throws -> DeviceSession? {
        switch try credential(for: installation) {
        case .none: return nil
        case .bearer: return try deviceSessionIfNeeded()
        case .lost: throw SessionError.credentialLost
        }
    }

    private static let deadAccessTokenCodes: Set<String> = ["api-credential-expired", "api-credential-invalid", "api-credential-needed"]
    private static let headLimitBytes = 16 * 1024
    private static let refusalBodyLimitBytes = 64 * 1024
    /// How long an answer's head, or a refusal's body, may take to arrive.
    private static let answerWaitSeconds: TimeInterval = 10

    /// The HTTP/1.1 answer a relay stream begins with, and what of the body came with its head.
    private struct StreamAnswer {
        var status: Int
        var headers: [String: String]
        var body: [RelayChunk]
    }

    /// Reads the answer off a relay stream: its status, its headers by lowercased name, and the body
    /// that came after the head. A stream that begins with anything but an answer line carries a bare
    /// body, as from an older host, and is read as a 200. A head that does not end within its bound is
    /// given up, as is one that does not arrive.
    private static func readAnswerHead(of stream: RelayStream) async throws -> StreamAnswer {
        let read: @Sendable () async throws -> StreamAnswer = {
            var received = Data()
            var chunks: [RelayChunk] = []
            while let chunk = await stream.next() {
                chunks.append(chunk)
                received.append(chunk.data)
                let look = String(decoding: received.prefix(9), as: UTF8.self)
                let couldBeAnAnswer = "HTTP/1.1 ".hasPrefix(look) || "HTTP/1.0 ".hasPrefix(look)
                if couldBeAnAnswer && received.count < 9 {
                    // Too little to tell by yet.
                    continue
                }
                guard couldBeAnAnswer else {
                    return StreamAnswer(status: 200, headers: [:], body: chunks)
                }
                guard let headEnd = received.range(of: Data("\r\n\r\n".utf8)) else {
                    if received.count > headLimitBytes {
                        throw SessionError.streamRefused(status: 0, code: "the answer's head exceeds \(headLimitBytes) bytes")
                    }
                    continue
                }
                let headText = String(decoding: received[received.startIndex..<headEnd.lowerBound], as: UTF8.self)
                let afterHead = Data(received[headEnd.upperBound...])
                let body: [RelayChunk] = afterHead.isEmpty ? [] : [RelayChunk(data: afterHead, binary: true)]
                return StreamAnswer(status: statusLine(of: headText), headers: headerLines(of: headText), body: body)
            }
            // The stream ended before saying what it is: what came is the body.
            return StreamAnswer(status: 200, headers: [:], body: chunks)
        }
        return try await within(answerWaitSeconds, read)
    }

    /// The status of an answer's first line, `HTTP/1.1 200 OK`.
    private static func statusLine(of head: String) -> Int {
        guard let first = head.split(separator: "\r\n", omittingEmptySubsequences: false).first else { return 0 }
        let fields = first.split(separator: " ")
        guard fields.count >= 2 else { return 0 }
        let digits = fields[1].prefix(while: \.isNumber)
        return Int(digits) ?? 0
    }

    /// The headers of an answer's head, by lowercased name.
    private static func headerLines(of head: String) -> [String: String] {
        var headers: [String: String] = [:]
        for line in head.split(separator: "\r\n", omittingEmptySubsequences: false).dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].lowercased()
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return headers
    }

    /// The rest of a refusal: bounded, and soon ended, or the stream is given up.
    private static func readRefusalBody(of stream: RelayStream, after buffered: [RelayChunk]) async throws -> [RelayChunk] {
        // What came with the head counts towards the bound too (a record is at most 32 KiB, so it
        // alone never reaches it).
        let bufferedBytes = buffered.reduce(0) { $0 + $1.data.count }
        let read: @Sendable () async throws -> [RelayChunk] = {
            var rest: [RelayChunk] = []
            var count = bufferedBytes
            while let chunk = await stream.next() {
                count += chunk.data.count
                if count > refusalBodyLimitBytes {
                    throw SessionError.streamRefused(status: 0, code: "the refusal's body exceeds \(refusalBodyLimitBytes) bytes")
                }
                rest.append(chunk)
            }
            return rest
        }
        return buffered + (try await within(answerWaitSeconds, read))
    }

    /// `work`'s answer, or a refusal naming the wait once `seconds` pass: work that is late is not
    /// waited for.
    private static func within<T: Sendable>(_ seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let slot = Once<Result<T, Error>>()
        let worker = Task {
            do {
                slot.set(.success(try await work()))
            } catch {
                slot.set(.failure(error))
            }
        }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            slot.set(.failure(SessionError.streamRefused(status: 0, code: "the answer did not arrive within \(Int(seconds)) seconds")))
            worker.cancel()
        }
        return try await slot.get().get()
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
        // Only the sign-in that stands ends anything: a callback of one replaced meanwhile is not
        // its place to say the pairing is over.
        guard deviceSession === session else { return }
        deviceSession = nil
        signEndedBy = event
        watcher?.cancel()
        watcher = nil
        await closeRelay()
        // A pairing may have begun while the session closed; this ending does not undo it.
        if signEndedBy == event {
            generation += 1
            state = .unpaired
        }
    }

    /// Ends the session, the sign-in and the installation itself; a pairing that no longer stands.
    private func forget(_ installation: InstallationConnection) async throws {
        connecting = nil
        await closeRelay()
        generation += 1
        watcher?.cancel()
        watcher = nil
        deviceSession = nil
        signEndedBy = nil
        let left = destroyInstallation(matching: installation)
        hasPendingCleanup = left != nil
        state = .unpaired
        if let left { throw left }
    }

    private func destroyInstallation(matching installation: InstallationConnection?) -> Error? {
        var failure: Error?
        do {
            _ = try store.wipeConnection(id: connectionId, matchingInstallation: installation)
        } catch {
            failure = failure ?? error
        }
        if failure == nil { installationIdentity = nil }
        return failure
    }

    private func closeRelay() async {
        // Taken out of the actor's state first: a session opened while this one closes is not
        // dropped with it. A sleep notice that comes after this is not the Mac's word on the
        // session that stands.
        connection = nil
        guard let closing = relay else { return }
        relay = nil
        sessionTransport.detach(closing.mux)
        await closing.close()
    }
}

/// A personal Mac's `/api/v1`, as the screens use it (`INV-2247`): a request through
/// `transport()`, a stream through `openEvents(_:)`.
public struct PersonalSessionTransport: StreamingTransport {
    public let session: PersonalRelaySession

    public init(session: PersonalRelaySession) {
        self.session = session
    }

    public func send(_ request: TransportRequest) async throws -> TransportResponse {
        try await session.transport().send(request)
    }

    public func openEvents(_ request: TransportRequest) async throws -> any ServerEventStream {
        try await session.openEvents(request)
    }
}

/// A relay stream's body as bytes of a wire.
private struct RelayChunkSource: ByteChunkSource {
    let stream: any RelayAnswerStream

    func nextChunk() async -> Data? {
        await stream.next()?.data
    }

    func close() async {
        await stream.close()
    }
}
