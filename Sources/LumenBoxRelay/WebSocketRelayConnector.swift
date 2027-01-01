import Foundation
import LumenBoxContract
import Network

public enum RelayPath: String, Sendable, Equatable {
    /// Local network / tailnet link straight to the Mac.
    case direct
    /// Untrusted relay (`wss://relay.lumenbox.com`), matched by routing id.
    case relay
}

public enum RelayConnectorError: Error, Sendable, Equatable {
    /// The relay refused the routing handshake (`relay_error`).
    case relayRejected(reason: String)
    /// The relay reported that the Mac is not connected.
    case hostOffline
    /// The socket closed before the handshake finished. From the host, close code 4003 means the
    /// session was refused (unknown or revoked device, bad handshake).
    case handshakeRejected(closeCode: Int, reason: String)
    case timeout
    case invalidEnvelope(String)
    case invalidHandshakePayload
    case invalidEndpoint(String)
    /// The pairing request cannot be sent as asked (`stepUpKeyId` without `stepUpPublicKey`).
    case invalidPairingRequest(String)
    case transport(String)

    /// True when the host closed the socket with its refusal code.
    public var isHostRefusal: Bool {
        guard case .handshakeRejected(let closeCode, _) = self else { return false }
        return closeCode == WebSocketClient.hostRefusalCloseCode
    }
}

public struct PairingResult: Sendable, Equatable {
    public let deviceId: String
    public let connId: String
    public let scopes: [String]
    public let path: RelayPath
    /// The device's first token pair, as the pairing answer carries it (`src/web/phone-relay.ts`,
    /// `reply.tokens`; `docs/110 §3.2.1`): the pairing is the sign-in, and every request in the
    /// sessions that follow carries its access token as a bearer. Nil from a server before
    /// INV-2327, which asked for none.
    public let tokens: DeviceTokens?

    public init(deviceId: String, connId: String, scopes: [String], path: RelayPath, tokens: DeviceTokens? = nil) {
        self.deviceId = deviceId
        self.connId = connId
        self.scopes = scopes
        self.path = path
        self.tokens = tokens
    }
}

/// Everything the phone needs to reach one paired personal Mac (`docs/110 §3.1–§3.2`).
public struct RelayEndpoint: Sendable, Equatable {
    public var hostPublicKey: Data
    public var deviceKeypair: X25519Keypair
    public var relayURL: URL?
    public var routeId: String
    /// Cached direct / tailnet addresses, probed concurrently before falling back to the relay.
    public var directURLs: [URL]

    public init(hostPublicKey: Data, deviceKeypair: X25519Keypair, relayURL: URL?, routeId: String, directURLs: [URL] = []) {
        self.hostPublicKey = hostPublicKey
        self.deviceKeypair = deviceKeypair
        self.relayURL = relayURL
        self.routeId = routeId
        self.directURLs = directURLs
    }

    /// Builds the endpoint from a parsed `lumenbox://pair#…` offer.
    public init(offer: ParsedPairingOffer, deviceKeypair: X25519Keypair) throws {
        guard let relayURL = URL(string: offer.relayURL) else {
            throw RelayConnectorError.invalidEndpoint(offer.relayURL)
        }
        self.init(
            hostPublicKey: offer.hostPublicKey,
            deviceKeypair: deviceKeypair,
            relayURL: relayURL,
            routeId: offer.routeId,
            directURLs: offer.directURLs.compactMap { URL(string: $0) }
        )
    }
}

/// One live `Noise_IK` session with the Mac: the multiplexer plus what the app needs to route it.
public struct RelaySession: Sendable {
    /// How a session ended by itself.
    public enum End: Sendable, Equatable {
        /// The relay said the Mac is gone — it went to sleep or quit — and closed the socket.
        case hostOffline
        /// The socket closed under the session, or it was closed from here.
        case transport
    }

    public let id: UUID
    public let mux: RelayMux
    public let deviceId: String
    public let scopes: [String]
    public let path: RelayPath
    private let socket: WebSocketClient
    private let pump: Task<Void, Never>
    private let ended: SessionEnd

    /// How the session ended, set once by its pump.
    final class SessionEnd: @unchecked Sendable {
        private let lock = NSLock()
        private var value: End?

        func set(_ end: End) {
            lock.withLock { if value == nil { value = end } }
        }

        var current: End {
            lock.withLock { value ?? .transport }
        }
    }

    init(
        id: UUID = UUID(),
        mux: RelayMux,
        deviceId: String,
        scopes: [String],
        path: RelayPath,
        socket: WebSocketClient,
        pump: Task<Void, Never>,
        ended: SessionEnd
    ) {
        self.id = id
        self.mux = mux
        self.deviceId = deviceId
        self.scopes = scopes
        self.path = path
        self.socket = socket
        self.pump = pump
        self.ended = ended
    }

    /// Closes the socket; every open call and stream then fails with `RelayMuxError.muxClosed`.
    public func close() async {
        socket.cancel()
        pump.cancel()
        await mux.close()
    }

    /// Suspends until the session is over — the socket closed, the relay lost the Mac, or `close()`
    /// was called — and says how.
    public func closed() async -> End {
        await pump.value
        return ended.current
    }
}

/// Phone-side connector for `Noise_NK` QR pairing and `Noise_IK` session reconnection over a real
/// `URLSessionWebSocketTask` (`docs/110 §3.1–§3.2`). It mirrors `connectors.ts` on the host: direct
/// candidates are probed concurrently and preferred; otherwise the client registers with the relay
/// (`client_connect` → `client_connected`). The Noise handshake travels as text envelopes, then the
/// encrypted binary records start to flow.
public struct WebSocketRelayConnector: Sendable {
    public var makeSessionConfiguration: @Sendable () -> URLSessionConfiguration
    public var initialWindowBytes: Int
    public var probeTimeout: TimeInterval
    public var handshakeTimeout: TimeInterval
    public var probeReachable: @Sendable (URL, TimeInterval) async -> Bool
    public var lanDiscovery: (any LanDiscoveryProvider)?
    public var lanDiscoveryTimeout: TimeInterval

    public init(
        makeSessionConfiguration: @escaping @Sendable () -> URLSessionConfiguration = { .default },
        initialWindowBytes: Int = RelayMux.defaultInitialWindowBytes,
        probeTimeout: TimeInterval = 0.45,
        handshakeTimeout: TimeInterval = 10,
        probeReachable: @escaping @Sendable (URL, TimeInterval) async -> Bool = RelayTCPProbe.isReachable,
        lanDiscovery: (any LanDiscoveryProvider)? = nil,
        lanDiscoveryTimeout: TimeInterval = 0.45
    ) {
        self.makeSessionConfiguration = makeSessionConfiguration
        self.initialWindowBytes = initialWindowBytes
        self.probeTimeout = probeTimeout
        self.handshakeTimeout = handshakeTimeout
        self.probeReachable = probeReachable
        self.lanDiscovery = lanDiscovery
        self.lanDiscoveryTimeout = lanDiscoveryTimeout
    }

    /// Pairs this phone with the Mac named by a `#fragment` QR offer using `Noise_NK`, registering the
    /// phone's static public key. The one-time `pairSecret` travels only inside the encrypted channel.
    ///
    /// - Parameters:
    ///   - stepUpKeyId: with `stepUpPublicKey`, the phone's step-up signing key, registered with the
    ///     device as the pairing signs it in (`deviceOf` in `src/web/phone-relay.ts`).
    ///   - stepUpPublicKey: P-256 `SubjectPublicKeyInfo` DER, base64url without padding.
    public func pair(
        offer: ParsedPairingOffer,
        deviceKeypair: X25519Keypair,
        deviceName: String,
        platform: String = "ios",
        stepUpKeyId: String? = nil,
        stepUpPublicKey: String? = nil
    ) async throws -> PairingResult {
        // The server registers the step-up key from both fields or neither: half a registration is
        // refused here, before a socket is opened and the one-time offer spent.
        if (stepUpKeyId == nil) != (stepUpPublicKey == nil) {
            throw RelayConnectorError.invalidPairingRequest("stepUpKeyId and stepUpPublicKey go together")
        }
        let endpoint = try RelayEndpoint(offer: offer, deviceKeypair: deviceKeypair)
        return try await withHandshakeDeadline {
            try await self.withChannel(endpoint) { socket, path in
                var request: [String: Any] = [
                    "pairSecret": offer.pairSecret.base64URLEncodedString(),
                    "deviceStaticPub": deviceKeypair.publicKey.base64URLEncodedString(),
                    "deviceName": deviceName,
                    "platform": platform,
                ]
                if let stepUpKeyId, let stepUpPublicKey {
                    request["stepUpKeyId"] = stepUpKeyId
                    request["stepUpPublicKey"] = stepUpPublicKey
                }
                let (message1, state) = try NoiseHandshakes.startNKInitiator(
                    responderStaticPublicKey: offer.hostPublicKey,
                    payload: try JSONSerialization.data(withJSONObject: request)
                )
                try await socket.sendText(try Self.envelope("pair_hello", message: message1))
                let (payload, _) = try await authenticatedReply(socket, path: path, expecting: "pair_ready") {
                    try state.completeMessage2($0)
                }
                let reply = try Self.object(from: payload)
                guard let deviceId = reply["deviceId"] as? String, let connId = reply["connId"] as? String else {
                    throw RelayConnectorError.invalidHandshakePayload
                }
                // The pairing answer is where the device's first token pair comes from. A malformed one
                // is a failed pairing, never a device signed in with no tokens to show.
                let tokens = try reply["tokens"].map { value -> DeviceTokens in
                    // `null` or anything but an object is a failed pairing, never an exception the
                    // serializer raises that nothing here could catch.
                    guard let object = value as? [String: Any] else { throw RelayConnectorError.invalidHandshakePayload }
                    return try JSONDecoder().decode(DeviceTokens.self, from: JSONSerialization.data(withJSONObject: object))
                }
                return PairingResult(
                    deviceId: deviceId,
                    connId: connId,
                    scopes: (reply["scopes"] as? [String]) ?? [],
                    path: path,
                    tokens: tokens
                )
            }
        }
    }

    /// Asks the Mac what a code is, without spending it (`docs/110 §3.2.1`): the pairing's own
    /// handshake, with `describe` in the request and never this phone's key. Nil from a Mac made
    /// before codes were described, which refuses the request and leaves the code as it was.
    public func describe(offer: ParsedPairingOffer) async throws -> PairingCodeDescription? {
        // `Noise_NK` has no key of the phone's: the endpoint asks for one, and it is sent nowhere.
        let endpoint = try RelayEndpoint(offer: offer, deviceKeypair: X25519Keypair.generate())
        return try await withHandshakeDeadline {
            try await self.withChannel(endpoint) { (socket, path) -> PairingCodeDescription? in
                let (message1, state) = try NoiseHandshakes.startNKInitiator(
                    responderStaticPublicKey: offer.hostPublicKey,
                    payload: try Self.describeRequest(for: offer)
                )
                try await socket.sendText(try Self.envelope("pair_hello", message: message1))
                let payload: Data
                do {
                    let reply = try await authenticatedReply(
                        socket, path: path, expecting: "pair_ready", hostMayRefuse: true
                    ) { try state.completeMessage2($0) }
                    payload = reply.0
                } catch let error as RelayConnectorError where error.isHostRefusal {
                    // An older Mac. Over the direct path the refusal is not authenticated, and it
                    // does not have to be: all it does is leave the Mac unnamed until it is paired.
                    return nil
                }
                return try JSONDecoder().decode(PairingCodeDescription.self, from: payload)
            }
        }
    }

    static func describeRequest(for offer: ParsedPairingOffer) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "describe": true,
            "pairSecret": offer.pairSecret.base64URLEncodedString(),
        ] as [String: Any])
    }

    /// Reconnects a paired phone with `Noise_IK` (mutual zero-knowledge authentication) and returns the
    /// live multiplexer. A revoked device fails here: the host refuses the handshake.
    /// `startRelay` may validate that the relay still applies before starting its socket.
    public func connect(
        _ endpoint: RelayEndpoint,
        startRelay: (@Sendable (@Sendable () -> Void) async throws -> Void)? = nil,
        onHostSleeping: (@Sendable (HostSleepingNotice) -> Void)? = nil,
        onDirectCandidates: (@Sendable (DirectCandidatesNotice) -> Void)? = nil,
        onRelayConfig: (@Sendable (RelayConfigNotice) -> Void)? = nil
    ) async throws -> RelaySession {
        try await withHandshakeDeadline {
            try await self.withChannel(endpoint, keepsSocket: true, startRelay: startRelay) { socket, path in
                try await self.handshakeIK(
                    socket: socket,
                    path: path,
                    endpoint: endpoint,
                    onHostSleeping: onHostSleeping,
                    onDirectCandidates: onDirectCandidates,
                    onRelayConfig: onRelayConfig
                )
            }
        }
    }

    /// Probes only direct candidates (Bonjour + explicit URLs, never falling back to the relay)
    /// and completes a `Noise_IK` handshake. Used for background make-before-break relay upgrades.
    public func connectDirectOnly(
        _ endpoint: RelayEndpoint,
        extraDirectURLs: [URL] = [],
        onHostSleeping: (@Sendable (HostSleepingNotice) -> Void)? = nil,
        onDirectCandidates: (@Sendable (DirectCandidatesNotice) -> Void)? = nil,
        onRelayConfig: (@Sendable (RelayConfigNotice) -> Void)? = nil
    ) async throws -> RelaySession {
        var merged: [URL] = []
        for url in extraDirectURLs + endpoint.directURLs where !merged.contains(url) {
            merged.append(url)
        }
        let directEndpoint = RelayEndpoint(
            hostPublicKey: endpoint.hostPublicKey,
            deviceKeypair: endpoint.deviceKeypair,
            relayURL: endpoint.relayURL,
            routeId: endpoint.routeId,
            directURLs: merged
        )
        return try await withHandshakeDeadline {
            let directOnly = (await self.candidates(for: directEndpoint)).filter { $0.path == .direct }
            guard !directOnly.isEmpty else {
                throw RelayConnectorError.transport("No reachable direct candidate")
            }
            var lastError: Error?
            for candidate in directOnly {
                let socket = WebSocketClient(url: candidate.url, configuration: self.makeSessionConfiguration())
                let watchdog = Self.watchdog(socket, timeout: self.handshakeTimeout)
                do {
                    let session = try await self.handshakeIK(
                        socket: socket,
                        path: .direct,
                        endpoint: directEndpoint,
                        onHostSleeping: onHostSleeping,
                        onDirectCandidates: onDirectCandidates,
                        onRelayConfig: onRelayConfig
                    )
                    watchdog.cancel()
                    return session
                } catch {
                    watchdog.cancel()
                    socket.cancel()
                    if Self.isTransportFailure(error) {
                        lastError = error
                        continue
                    }
                    throw error
                }
            }
            throw lastError ?? RelayConnectorError.transport("Direct upgrade failed")
        }
    }

    private func handshakeIK(
        socket: WebSocketClient,
        path: RelayPath,
        endpoint: RelayEndpoint,
        onHostSleeping: (@Sendable (HostSleepingNotice) -> Void)?,
        onDirectCandidates: (@Sendable (DirectCandidatesNotice) -> Void)?,
        onRelayConfig: (@Sendable (RelayConfigNotice) -> Void)?
    ) async throws -> RelaySession {
        let (message1, state) = try NoiseHandshakes.startIKInitiator(
            initiatorStaticKeypair: endpoint.deviceKeypair,
            responderStaticPublicKey: endpoint.hostPublicKey
        )
        try await socket.sendText(try Self.envelope("ik_hello", message: message1))
        let (payload, session) = try await authenticatedReply(socket, path: path, expecting: "ik_ready") {
            try state.completeMessage2($0)
        }
        let admission = try Self.object(from: payload)
        guard let deviceId = admission["deviceId"] as? String else {
            throw RelayConnectorError.invalidHandshakePayload
        }
        let mux = RelayMux(
            role: .client,
            session: session,
            sendWire: { wire in socket.sendWire(wire) },
            initialWindowBytes: initialWindowBytes,
            onHostSleeping: onHostSleeping,
            onDirectCandidates: onDirectCandidates,
            onRelayConfig: onRelayConfig
        )
        let ended = RelaySession.SessionEnd()
        let pump = Task { await Self.pump(socket: socket, mux: mux, ended: ended) }
        return RelaySession(
            mux: mux,
            deviceId: deviceId,
            scopes: (admission["scopes"] as? [String]) ?? [],
            path: path,
            socket: socket,
            pump: pump,
            ended: ended
        )
    }

    /// Answers within `handshakeTimeout` even when the networking stack stalls. Cancelling a stuck
    /// `URLSessionWebSocketTask` does not complete its pending callbacks, so the deadline is raced
    /// explicitly: on expiry the caller gets `.timeout` and the stalled attempt is abandoned.
    private func withHandshakeDeadline<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let attempt = Task { try await operation() }
        let seconds = handshakeTimeout
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let once = Once()
            let deadline = Task {
                do {
                    try await Task.sleep(for: .seconds(seconds))
                } catch {
                    return
                }
                if once.claim() {
                    attempt.cancel()
                    continuation.resume(throwing: RelayConnectorError.timeout)
                }
            }
            Task {
                let result = await attempt.result
                if once.claim() {
                    deadline.cancel()
                    continuation.resume(with: result)
                }
            }
        }
    }

    // MARK: - Candidate paths

    /// Ordered candidates: every reachable direct URL (Bonjour first, then cached/advertised), then the relay.
    func candidates(for endpoint: RelayEndpoint) async -> [(url: URL, path: RelayPath)] {
        let discovered: [URL]
        if let lanDiscovery {
            discovered = await lanDiscovery.discoverDirectURLs(routeId: endpoint.routeId, timeout: lanDiscoveryTimeout)
        } else {
            discovered = []
        }
        var probes: [URL] = []
        for url in discovered + endpoint.directURLs where !probes.contains(url) {
            probes.append(url)
        }
        guard !probes.isEmpty else { return endpoint.relayURL.map { [($0, .relay)] } ?? [] }
        let timeout = probeTimeout
        let probe = probeReachable
        let reachable: [Bool] = await withTaskGroup(of: (Int, Bool).self) { group in
            for (index, url) in probes.enumerated() {
                group.addTask { (index, await probe(url, timeout)) }
            }
            var results = [Bool](repeating: false, count: probes.count)
            for await (index, isReachable) in group where index < results.count {
                results[index] = isReachable
            }
            return results
        }
        var ordered: [(url: URL, path: RelayPath)] = zip(probes, reachable)
            .compactMap { $0.1 ? ($0.0, RelayPath.direct) : nil }
        if let relayURL = endpoint.relayURL { ordered.append((relayURL, .relay)) }
        return ordered
    }

    /// Opens the best candidate and runs `body` on it. A direct candidate that fails at the transport
    /// level is skipped so the session falls back to the relay seamlessly; once a handshake has started
    /// over the relay, a failure is final.
    /// - Parameter keepsSocket: `connect` hands the socket to the returned session; `pair` is done
    ///   with it once the reply arrives, so the socket is closed there.
    private func withChannel<T>(
        _ endpoint: RelayEndpoint,
        keepsSocket: Bool = false,
        startRelay: (@Sendable (@Sendable () -> Void) async throws -> Void)? = nil,
        _ body: (WebSocketClient, RelayPath) async throws -> T
    ) async throws -> T {
        let ordered = await candidates(for: endpoint)
        var lastDirectFailure: Error?
        for candidate in ordered {
            try Task.checkCancellation()
            let socket = WebSocketClient(url: candidate.url, configuration: makeSessionConfiguration(), startsImmediately: false)
            let watchdog = Self.watchdog(socket, timeout: handshakeTimeout)
            do {
                if candidate.path == .relay, let startRelay {
                    try await startRelay { socket.start() }
                } else {
                    socket.start()
                }
                if candidate.path == .relay {
                    try await socket.sendText(try Self.json(["type": "client_connect", "routeId": endpoint.routeId]))
                    _ = try await awaitEnvelope(socket, expecting: "client_connected")
                }
                let result = try await body(socket, candidate.path)
                watchdog.cancel()
                if !keepsSocket { socket.cancel() }
                return result
            } catch {
                watchdog.cancel()
                socket.cancel()
                if candidate.path == .direct, Self.isTransportFailure(error) {
                    lastDirectFailure = error
                    continue
                }
                throw error
            }
        }
        throw lastDirectFailure ?? RelayConnectorError.invalidEndpoint("no candidate path")
    }

    /// A direct endpoint cannot speak for the Mac until Noise authenticates its reply.
    /// Decode admission and tokens outside this boundary: those failures must be final.
    /// - Parameter hostMayRefuse: the refusal is an answer to this caller, over either path.
    private func authenticatedReply<T>(
        _ socket: WebSocketClient, path: RelayPath, expecting type: String, hostMayRefuse: Bool = false,
        authenticate: (Data) throws -> T
    ) async throws -> T {
        do {
            let ready = try await awaitEnvelope(socket, expecting: type, direct: path == .direct)
            return try authenticate(Self.message(from: ready, type: type))
        } catch {
            try Task.checkCancellation()
            if hostMayRefuse, (error as? RelayConnectorError)?.isHostRefusal == true { throw error }
            guard path == .direct, !(error is CancellationError), !Self.isTransportFailure(error) else { throw error }
            throw RelayConnectorError.transport("Unauthenticated direct handshake failed")
        }
    }

    /// Reads text envelopes until `expecting` arrives. Relay and host notices are mapped to typed
    /// errors; only the relay can interleave control frames before the handshake reply.
    private func awaitEnvelope(_ socket: WebSocketClient, expecting: String, direct: Bool = false) async throws -> [String: Any] {
        while true {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await socket.receive()
            } catch {
                throw socket.mapFailure(error)
            }
            guard case .string(let text) = message, let envelope = Self.dictionary(from: Data(text.utf8)),
                let type = envelope["type"] as? String else {
                if direct { throw RelayConnectorError.invalidEnvelope(expecting) }
                continue
            }
            if direct && type != expecting { throw RelayConnectorError.invalidEnvelope(expecting) }
            switch type {
            case expecting:
                return envelope
            case "relay_error":
                let reason = (envelope["reason"] as? String) ?? "unknown"
                throw reason == "host_offline" ? RelayConnectorError.hostOffline : .relayRejected(reason: reason)
            case "host_offline":
                throw RelayConnectorError.hostOffline
            default:
                continue
            }
        }
    }

    /// Forwards binary records into the multiplexer until the socket ends.
    static func pump(socket: WebSocketClient, mux: RelayMux, ended: RelaySession.SessionEnd) async {
        receiveLoop: while !Task.isCancelled {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await socket.receive()
            } catch {
                break receiveLoop
            }
            switch message {
            case .data(let wire):
                await mux.receiveWire(wire)
            case .string(let text):
                // The relay reports a vanished host as a text notice before closing the socket.
                if Self.envelopeType(text) == "host_offline" {
                    ended.set(.hostOffline)
                    break receiveLoop
                }
            @unknown default:
                continue receiveLoop
            }
        }
        socket.cancel()
        await mux.transportClosed()
    }

    private static func envelopeType(_ text: String) -> String? {
        Self.dictionary(from: Data(text.utf8))?["type"] as? String
    }

    private static func object(from data: Data) throws -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: data), let dictionary = object as? [String: Any] else {
            throw RelayConnectorError.invalidHandshakePayload
        }
        return dictionary
    }

    private static func watchdog(_ socket: WebSocketClient, timeout: TimeInterval) -> Task<Void, Never> {
        Task {
            do {
                try await Task.sleep(for: .seconds(timeout))
            } catch {
                return
            }
            socket.timedOut()
        }
    }

    private static func isTransportFailure(_ error: Error) -> Bool {
        switch error {
        case RelayConnectorError.timeout, RelayConnectorError.transport:
            return true
        default:
            let nsError = error as NSError
            return nsError.domain == NSURLErrorDomain || nsError.domain == "NWErrorDomain"
        }
    }

    private static func json(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private static func envelope(_ type: String, message: Data) throws -> String {
        try json(["type": type, "message": message.base64URLEncodedString()])
    }

    private static func message(from envelope: [String: Any], type: String) throws -> Data {
        guard let encoded = envelope["message"] as? String,
            let message = Data(base64URLEncoded: encoded),
            !message.isEmpty
        else {
            throw RelayConnectorError.invalidEnvelope(type)
        }
        return message
    }

    private static func dictionary(from data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
