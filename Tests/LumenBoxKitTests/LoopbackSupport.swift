import Foundation
import Network
@testable import LumenBoxRelay

enum LoopbackHostError: Error {
    case handshakeMalformed
    case pairSecretRejected
    case deviceNotAuthorized
}

// MARK: - Noise responder (the app is always the initiator; tests need the other side)

enum LoopbackNoiseResponder {
    struct NKHandshake {
        let message2: Data
        let session: NoiseTransportSession
        let clientPayload: Data
    }

    struct IKHandshake {
        let message2: Data
        let session: NoiseTransportSession
        let clientPayload: Data
        let initiatorStaticPublicKey: Data
    }

    /// Mirrors `respondNk` in `src/mobile-relay/noise.ts` with the default prologue and a fresh ephemeral.
    static func respondNK(
        host: X25519Keypair,
        message1: Data,
        reply: (Data) throws -> Data
    ) throws -> (message2: Data, session: NoiseTransportSession) {
        let result = try respondNK(host: host, message1: message1, prologue: NoiseHandshakes.defaultPrologue, ephemeral: nil, reply: reply)
        return (result.message2, result.session)
    }

    /// `respondNk` with the prologue and the responder ephemeral supplied by the caller, for specification vectors.
    static func respondNK(
        host: X25519Keypair,
        message1: Data,
        prologue: Data,
        ephemeral: X25519Keypair?,
        reply: (Data) throws -> Data
    ) throws -> NKHandshake {
        guard message1.count >= 48 else { throw LoopbackHostError.handshakeMalformed }
        let symmetric = try NoiseSymmetricState(protocolName: NoiseHandshakes.nkProtocolName)
        symmetric.mixHash(prologue)
        symmetric.mixHash(host.publicKey)
        let clientEphemeral = Data(message1.prefix(32))
        symmetric.mixHash(clientEphemeral)
        try symmetric.mixKey(X25519Validation.diffieHellman(privateKeySeed: host.privateKey, peerPublicKey: clientEphemeral))
        let clientPayload = try symmetric.decryptAndHash(Data(message1.dropFirst(32)))
        let (message2, session) = try finish(symmetric, clientEphemeral: clientEphemeral, initiatorStatic: nil, ephemeral: ephemeral, reply: try reply(clientPayload))
        return NKHandshake(message2: message2, session: session, clientPayload: clientPayload)
    }

    /// Mirrors `respondIk` in `src/mobile-relay/noise.ts` with the default prologue and a fresh ephemeral.
    static func respondIK(
        host: X25519Keypair,
        message1: Data,
        admit: (Data) throws -> Data
    ) throws -> (message2: Data, session: NoiseTransportSession) {
        let result = try respondIK(host: host, message1: message1, prologue: NoiseHandshakes.defaultPrologue, ephemeral: nil, admit: admit)
        return (result.message2, result.session)
    }

    /// `respondIk` with the prologue and the responder ephemeral supplied by the caller, for specification vectors.
    static func respondIK(
        host: X25519Keypair,
        message1: Data,
        prologue: Data,
        ephemeral: X25519Keypair?,
        admit: (Data) throws -> Data
    ) throws -> IKHandshake {
        guard message1.count >= 96 else { throw LoopbackHostError.handshakeMalformed }
        let symmetric = try NoiseSymmetricState(protocolName: NoiseHandshakes.ikProtocolName)
        symmetric.mixHash(prologue)
        symmetric.mixHash(host.publicKey)
        let clientEphemeral = Data(message1.prefix(32))
        symmetric.mixHash(clientEphemeral)
        try symmetric.mixKey(X25519Validation.diffieHellman(privateKeySeed: host.privateKey, peerPublicKey: clientEphemeral))
        let initiatorStatic = try symmetric.decryptAndHash(Data(message1[32..<80]))
        guard X25519Validation.isCanonicalPublicKey(initiatorStatic) else { throw LoopbackHostError.handshakeMalformed }
        try symmetric.mixKey(X25519Validation.diffieHellman(privateKeySeed: host.privateKey, peerPublicKey: initiatorStatic))
        let clientPayload = try symmetric.decryptAndHash(Data(message1.dropFirst(80)))
        let (message2, session) = try finish(symmetric, clientEphemeral: clientEphemeral, initiatorStatic: initiatorStatic, ephemeral: ephemeral, reply: try admit(initiatorStatic))
        return IKHandshake(message2: message2, session: session, clientPayload: clientPayload, initiatorStaticPublicKey: initiatorStatic)
    }

    private static func finish(
        _ symmetric: NoiseSymmetricState,
        clientEphemeral: Data,
        initiatorStatic: Data?,
        ephemeral: X25519Keypair?,
        reply: Data
    ) throws -> (message2: Data, session: NoiseTransportSession) {
        let ownEphemeral = try ephemeral ?? X25519Keypair.generate()
        symmetric.mixHash(ownEphemeral.publicKey)
        try symmetric.mixKey(X25519Validation.diffieHellman(privateKeySeed: ownEphemeral.privateKey, peerPublicKey: clientEphemeral))
        if let initiatorStatic {
            try symmetric.mixKey(X25519Validation.diffieHellman(privateKeySeed: ownEphemeral.privateKey, peerPublicKey: initiatorStatic))
        }
        let encryptedReply = try symmetric.encryptAndHash(reply)
        let initiator = try symmetric.splitInitiator()
        var message2 = ownEphemeral.publicKey
        message2.append(encryptedReply)
        // The responder sends with the initiator's receive key and vice versa; the transcript hash is shared.
        return (message2, NoiseTransportSession(send: initiator.receive, receive: initiator.send, handshakeHash: initiator.handshakeHash))
    }
}

/// An established initiator/responder `Noise_IK` session pair for mux-level tests without sockets.
/// Each half is handed out once as a `sending` value, so Swift 6 lets the halves enter two actors.
final class LoopbackSessionPair: @unchecked Sendable {
    private var initiator: NoiseTransportSession?
    private var responder: NoiseTransportSession?

    init() throws {
        let host = try X25519Keypair.generate()
        let phone = try X25519Keypair.generate()
        let (message1, state) = try NoiseHandshakes.startIKInitiator(
            initiatorStaticKeypair: phone,
            responderStaticPublicKey: host.publicKey
        )
        let (message2, responderSession) = try LoopbackNoiseResponder.respondIK(host: host, message1: message1) { _ in Data() }
        let (_, initiatorSession) = try state.completeMessage2(message2)
        initiator = initiatorSession
        responder = responderSession
    }

    func takeInitiator() -> sending NoiseTransportSession {
        defer { initiator = nil }
        return initiator!
    }

    func takeResponder() -> sending NoiseTransportSession {
        defer { responder = nil }
        return responder!
    }
}

// MARK: - Loopback WebSocket server (RFC 6455 upgrade and framing handled by Network.framework)

enum LoopbackMessage: Sendable {
    case text(String)
    case binary(Data)
}

final class LoopbackSocket: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.lumenopen.lumenbox.tests.loopback-socket")
    private let lock = NSLock()
    private var inbox: [LoopbackMessage] = []
    private var waiters: [CheckedContinuation<LoopbackMessage, Error>] = []
    private var closed = false
    private(set) var closeCode: UInt16?

    init(connection: NWConnection) {
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.finish()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveNext()
    }

    var isClosed: Bool {
        lock.withLock { closed }
    }

    /// Next inbound message in arrival order; throws once the socket is closed and drained.
    func receive() async throws -> LoopbackMessage {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<LoopbackMessage, Error>) in
            let resume: Result<LoopbackMessage, Error>? = lock.withLock {
                if !inbox.isEmpty { return .success(inbox.removeFirst()) }
                if closed { return .failure(URLError(.networkConnectionLost)) }
                waiters.append(continuation)
                return nil
            }
            if let resume { continuation.resume(with: resume) }
        }
    }

    /// Queues a frame without waiting for the wire (used as the mux's `sendWire`).
    func send(_ message: LoopbackMessage) {
        let opcode: NWProtocolWebSocket.Opcode
        let payload: Data
        switch message {
        case .text(let text):
            opcode = .text
            payload = Data(text.utf8)
        case .binary(let data):
            opcode = .binary
            payload = data
        }
        let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
        let context = NWConnection.ContentContext(identifier: "frame", metadata: [metadata])
        connection.send(content: payload, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    /// Sends a WebSocket close frame with `code`, then drops the connection.
    func close(code: UInt16, reason: String = "") {
        var body = Data([UInt8(code >> 8), UInt8(code & 0xff)])
        body.append(Data(reason.utf8.prefix(120)))
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        let context = NWConnection.ContentContext(identifier: "close", isFinal: true, metadata: [metadata])
        connection.send(content: body, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.connection.cancel()
        })
    }

    /// Drops the TCP connection without a close frame: an unauthenticated EOF for the peer.
    func abort() {
        connection.cancel()
    }

    private func receiveNext() {
        connection.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            let opcode = (context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata)?.opcode
            switch opcode {
            case .text:
                if let data, let text = String(data: data, encoding: .utf8) { self.deliver(.text(text)) }
            case .binary:
                if let data { self.deliver(.binary(data)) }
            case .close:
                var code: UInt16?
                if let data, data.count >= 2 { code = UInt16(data[0]) << 8 | UInt16(data[1]) }
                self.finish(closeCode: code)
                self.connection.cancel()
                return
            default:
                break
            }
            if error != nil || self.isClosed {
                self.finish()
                return
            }
            self.receiveNext()
        }
    }

    private func deliver(_ message: LoopbackMessage) {
        let waiter: CheckedContinuation<LoopbackMessage, Error>? = lock.withLock {
            guard !closed else { return nil }
            if waiters.isEmpty {
                inbox.append(message)
                return nil
            }
            return waiters.removeFirst()
        }
        waiter?.resume(returning: message)
    }

    private func finish(closeCode: UInt16? = nil) {
        let resumed: [CheckedContinuation<LoopbackMessage, Error>] = lock.withLock {
            if let closeCode { self.closeCode = closeCode }
            let alreadyClosed = closed
            closed = true
            let resumed = waiters
            waiters.removeAll()
            return alreadyClosed ? [] : resumed
        }
        resumed.forEach { $0.resume(throwing: URLError(.networkConnectionLost)) }
    }
}

/// Accepts `URLSessionWebSocketTask` clients on 127.0.0.1 and hands out sockets in arrival order.
final class LoopbackWebSocketServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.lumenopen.lumenbox.tests.loopback-listener")
    private let lock = NSLock()
    private var pending: [LoopbackSocket] = []
    private var acceptWaiters: [CheckedContinuation<LoopbackSocket?, Never>] = []
    private var sockets: [LoopbackSocket] = []
    private var stopped = false

    init() throws {
        let parameters = NWParameters.tcp
        let websocket = NWProtocolWebSocket.Options()
        websocket.autoReplyPing = true
        parameters.defaultProtocolStack.applicationProtocols.insert(websocket, at: 0)
        listener = try NWListener(using: parameters, on: .any)
    }

    /// Starts listening and returns the bound loopback port.
    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            let socket = LoopbackSocket(connection: connection)
            self.lock.withLock {
                self.sockets.append(socket)
                if let waiter = self.acceptWaiters.first {
                    self.acceptWaiters.removeFirst()
                    waiter.resume(returning: socket)
                } else if self.stopped {
                    socket.abort()
                } else {
                    self.pending.append(socket)
                }
            }
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() { continuation.resume() }
                case .failed(let error):
                    if once.claim() { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        guard let port = listener.port?.rawValue, port != 0 else {
            throw URLError(.badServerResponse)
        }
        return port
    }

    /// Waits for the next client connection, or nil once the server stopped.
    func accept() async -> LoopbackSocket? {
        if let socket = nextPending() { return socket }
        return await withCheckedContinuation { (continuation: CheckedContinuation<LoopbackSocket?, Never>) in
            let ready: LoopbackSocket?? = lock.withLock {
                if !pending.isEmpty { return .some(pending.removeFirst()) }
                if stopped { return .some(nil) }
                acceptWaiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    private func nextPending() -> LoopbackSocket? {
        lock.withLock { pending.isEmpty ? nil : pending.removeFirst() }
    }

    /// Drops every open connection without close frames.
    func abortAll() {
        let open = lock.withLock { sockets }
        open.forEach { $0.abort() }
    }

    func stop() {
        let waiters: [CheckedContinuation<LoopbackSocket?, Never>] = lock.withLock {
            stopped = true
            let resumed = acceptWaiters
            acceptWaiters.removeAll()
            return resumed
        }
        waiters.forEach { $0.resume(returning: nil) }
        abortAll()
        listener.cancel()
    }
}

// MARK: - Mock relay + host

struct LoopbackRegisteredDevice: Sendable, Equatable {
    let deviceId: String
    let publicKey: Data
    let deviceName: String
    let platform: String
}

/// In-process stand-in for `relay-server.ts` + `connectors.ts`: a relay listener that performs the
/// `client_connect` routing handshake, a direct listener, and the host side of both Noise
/// handshakes feeding real `RelayMux` host actors.
actor LoopbackRelayHost {
    private enum Channel {
        case relay
        case direct
    }

    let hostKeypair: X25519Keypair
    let routeId: String
    var pairSecret: Data
    var initialWindowBytes: Int
    var handlers: RelayMux.HostHandlers
    /// Set when the host is one from since the pairing is the sign-in (`docs/110 §3.2.1`): the
    /// pairing answer then carries the device's first token pair, as `register` in
    /// `src/web/phone-relay.ts` has it.
    var signsInWith: LoopbackClientApiFrame?

    private var relayServer: LoopbackWebSocketServer?
    private var directServer: LoopbackWebSocketServer?
    private var relayURLValue: URL?
    private var directURLValue: URL?
    private var hostRegisteredOnRelay = true
    private var offerConsumed = false
    private var paired: [Data: String] = [:]
    private var revoked: Set<Data> = []
    private var registered: [LoopbackRegisteredDevice] = []
    private var nextDeviceNumber = 1
    private var muxes: [RelayMux] = []
    private var sockets: [LoopbackSocket] = []
    private(set) var directHellos: [String] = []
    private var directError: String?

    func setDirectError(_ response: String?) {
        directError = response
    }

    private(set) var pairAttempts = 0
    /// How often a phone asked what a code is, and was answered.
    private(set) var describes = 0
    /// How long the host says its code still has. Nil is a Mac from before codes were described: it
    /// refuses to be asked, as it refuses any pairing with no key of the phone's.
    private var codeSeconds: Int?

    func describeCodes(seconds: Int?) {
        codeSeconds = seconds
    }

    private(set) var relayConnections = 0
    private var pairHold: (reached: Gate, release: Gate)?
    private var sessionHold: (reached: Gate, release: Gate)?

    init(
        hostKeypair: X25519Keypair? = nil,
        routeId: String = "host_loopback",
        pairSecret: Data = Data(repeating: 0x5a, count: 32),
        initialWindowBytes: Int = RelayMux.defaultInitialWindowBytes,
        signsInWith: LoopbackClientApiFrame? = nil,
        handlers: RelayMux.HostHandlers
    ) throws {
        self.hostKeypair = try hostKeypair ?? X25519Keypair.generate()
        self.routeId = routeId
        self.pairSecret = pairSecret
        self.initialWindowBytes = initialWindowBytes
        self.signsInWith = signsInWith
        self.handlers = handlers
    }

    var relayURL: URL? { relayURLValue }
    var directURL: URL? { directURLValue }

    func start() async throws {
        let relay = try LoopbackWebSocketServer()
        let relayPort = try await relay.start()
        let direct = try LoopbackWebSocketServer()
        let directPort = try await direct.start()
        relayServer = relay
        directServer = direct
        relayURLValue = URL(string: "ws://127.0.0.1:\(relayPort)/ws")
        directURLValue = URL(string: "ws://127.0.0.1:\(directPort)/direct")
        Task { await self.acceptLoop(relay, channel: .relay) }
        Task { await self.acceptLoop(direct, channel: .direct) }
    }

    func stop() {
        relayServer?.stop()
        directServer?.stop()
    }

    // MARK: Test hooks

    func registeredDevices() -> [LoopbackRegisteredDevice] { registered }

    /// Lets the host pair again, with a new secret: a new QR code.
    func rearmPairing(secret: Data) {
        pairSecret = secret
        offerConsumed = false
    }

    func revoke(deviceId: String) {
        for (publicKey, id) in paired where id == deviceId { revoked.insert(publicKey) }
    }

    func setRelayHostRegistered(_ registered: Bool) { hostRegisteredOnRelay = registered }

    /// Holds the next pairing where it has read the offer and before it answers, so a test can act
    /// while the handshake is in flight.
    func holdNextPairing(reached: Gate, release: Gate) {
        pairHold = (reached, release)
    }

    /// The same for the next session (`ik_hello`), before it is admitted.
    func holdNextSession(reached: Gate, release: Gate) {
        sessionHold = (reached, release)
    }

    func activeSessionCount() -> Int { muxes.count }

    func broadcastHostSleeping(reason: String, at: String = "2026-11-27T12:00:00Z") async {
        for mux in muxes { await mux.notifyHostSleeping(reason: reason, at: at) }
    }

    func broadcastDirectCandidates(_ urls: [String], revision: Int) async {
        for mux in muxes { await mux.notifyDirectCandidates(urls, revision: revision) }
    }

    func broadcastRelayConfig(_ url: String?, revision: Int) async {
        for mux in muxes { await mux.notifyRelayConfig(url, revision: revision) }
    }

    /// Unauthenticated EOF for every client: open streams are truncated.
    func abortAllClients() {
        sockets.forEach { $0.abort() }
    }

    /// The relay loses the Mac: every client is told `host_offline`, then its socket closes.
    func tellClientsHostOffline() {
        sockets.forEach { socket in
            socket.send(.text(#"{"type":"host_offline"}"#))
            socket.close(code: 4004, reason: "Host offline")
        }
    }

    // MARK: Serving

    private func acceptLoop(_ server: LoopbackWebSocketServer, channel: Channel) async {
        while let socket = await server.accept() {
            if channel == .relay { relayConnections += 1 }
            sockets.append(socket)
            Task { await self.serve(socket, channel: channel) }
        }
    }

    private func serve(_ socket: LoopbackSocket, channel: Channel) async {
        do {
            if channel == .relay {
                guard case .text(let routing) = try await socket.receive(),
                    Self.json(routing)?["type"] as? String == "client_connect"
                else { return }
                guard hostRegisteredOnRelay else {
                    socket.send(.text(#"{"type":"relay_error","reason":"host_offline"}"#))
                    socket.close(code: 4004, reason: "Host offline")
                    return
                }
                socket.send(.text(#"{"type":"client_connected","sessionId":"s_loopback"}"#))
            }
            guard case .text(let text) = try await socket.receive(),
                let envelope = Self.json(text),
                let type = envelope["type"] as? String,
                let encoded = envelope["message"] as? String,
                let message = Data(base64URLEncoded: encoded)
            else {
                socket.close(code: 4001, reason: "Invalid routing JSON")
                return
            }
            if channel == .direct {
                directHellos.append(type)
                if let directError {
                    socket.send(.text(directError))
                    return
                }
            }
            switch type {
            case "pair_hello":
                try await pair(socket, message1: message)
            case "ik_hello":
                try await session(socket, message1: message)
            default:
                socket.close(code: 4003, reason: "Unsupported handshake type")
            }
        } catch {
            socket.abort()
        }
    }

    private func pair(_ socket: LoopbackSocket, message1: Data) async throws {
        pairAttempts += 1
        if let hold = pairHold {
            pairHold = nil
            hold.reached.open()
            await hold.release.wait()
        }
        do {
            let (message2, _) = try LoopbackNoiseResponder.respondNK(host: hostKeypair, message1: message1) { payload in
                if let request = Self.json(String(decoding: payload, as: UTF8.self)), request["describe"] as? Bool == true,
                    request["deviceStaticPub"] == nil, let codeSeconds {
                    describes += 1
                    pairAttempts -= 1
                    guard (request["pairSecret"] as? String).flatMap({ Data(base64URLEncoded: $0) }) == pairSecret else {
                        return Data(#"{"status":"unknown"}"#.utf8)
                    }
                    if offerConsumed { return Data(#"{"status":"used"}"#.utf8) }
                    if codeSeconds <= 0 { return Data(#"{"status":"expired"}"#.utf8) }
                    return try JSONSerialization.data(withJSONObject: [
                        "status": "ready", "installation": ["mode": "single-machine", "id": "key_1", "name": "Studio Mac"],
                        "account": ["name": "Dee"], "expiresInSeconds": codeSeconds, "expiresAt": "2027-01-01T00:02:00Z",
                    ] as [String: Any])
                }
                guard let request = Self.json(String(decoding: payload, as: UTF8.self)),
                    let secret = (request["pairSecret"] as? String).flatMap({ Data(base64URLEncoded: $0) }),
                    let publicKey = (request["deviceStaticPub"] as? String).flatMap({ Data(base64URLEncoded: $0) }),
                    secret == pairSecret, !offerConsumed
                else { throw LoopbackHostError.pairSecretRejected }
                offerConsumed = true
                let deviceId = "dev_\(nextDeviceNumber)"
                nextDeviceNumber += 1
                paired[publicKey] = deviceId
                registered.append(
                    LoopbackRegisteredDevice(
                        deviceId: deviceId,
                        publicKey: publicKey,
                        deviceName: (request["deviceName"] as? String) ?? "Phone",
                        platform: (request["platform"] as? String) ?? "other"
                    )
                )
                var reply: [String: Any] = ["deviceId": deviceId, "connId": "conn_\(deviceId)", "scopes": ["agents:read", "work:decide"]]
                if let frame = signsInWith {
                    frame.recordPairing(request)
                    reply["tokens"] = frame.nullTokens ? NSNull() : frame.tokens(deviceId: deviceId)
                }
                return try JSONSerialization.data(withJSONObject: reply)
            }
            socket.send(.text(try Self.envelope("pair_ready", message: message2)))
            socket.close(code: 1000, reason: "Pairing finished")
        } catch {
            socket.close(code: 4003, reason: "Pairing secret expired or already used")
        }
    }

    private struct AdmittedSession: Sendable {
        let message2: Data
        let deviceId: String
        let mux: RelayMux
    }

    private func session(_ socket: LoopbackSocket, message1: Data) async throws {
        if let hold = sessionHold {
            sessionHold = nil
            hold.reached.open()
            await hold.release.wait()
        }
        let admitted: AdmittedSession
        do {
            admitted = try Self.admitIK(
                host: hostKeypair,
                message1: message1,
                paired: paired,
                revoked: revoked,
                handlers: handlers,
                initialWindowBytes: initialWindowBytes,
                sendWire: { wire in socket.send(.binary(wire)) }
            )
        } catch {
            socket.close(code: 4003, reason: "Device is unknown or revoked")
            return
        }
        muxes.append(admitted.mux)
        socket.send(.text(try Self.envelope("ik_ready", message: admitted.message2)))
        while true {
            switch try await socket.receive() {
            case .binary(let wire):
                await admitted.mux.receiveWire(wire)
            case .text:
                continue
            }
        }
    }

    /// Runs the responder handshake and builds the host mux outside actor isolation, so the fresh
    /// Noise session never crosses an isolation boundary.
    nonisolated private static func admitIK(
        host: X25519Keypair,
        message1: Data,
        paired: [Data: String],
        revoked: Set<Data>,
        handlers: RelayMux.HostHandlers,
        initialWindowBytes: Int,
        sendWire: @escaping @Sendable (Data) -> Void
    ) throws -> AdmittedSession {
        var deviceId: String?
        let (message2, session) = try LoopbackNoiseResponder.respondIK(host: host, message1: message1) { initiatorStatic in
            guard let admitted = paired[initiatorStatic], !revoked.contains(initiatorStatic) else {
                throw LoopbackHostError.deviceNotAuthorized
            }
            deviceId = admitted
            return try JSONSerialization.data(withJSONObject: ["deviceId": admitted, "scopes": ["agents:read", "work:decide"]])
        }
        guard let deviceId else { throw LoopbackHostError.deviceNotAuthorized }
        let mux = RelayMux(
            role: .host,
            session: session,
            sendWire: sendWire,
            handlers: handlers,
            deviceId: deviceId,
            initialWindowBytes: initialWindowBytes
        )
        return AdmittedSession(message2: message2, deviceId: deviceId, mux: mux)
    }

    private static func json(_ text: String) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    private static func envelope(_ type: String, message: Data) throws -> String {
        String(
            decoding: try JSONSerialization.data(withJSONObject: ["type": type, "message": message.base64URLEncodedString()]),
            as: UTF8.self
        )
    }
}

// MARK: - The client API's frame behind the phone relay

/// The client API's frame behind a personal installation's phone relay (`src/web/phone-relay.ts`),
/// for tests: a bearer on every request and stream, one rotation per refresh token with the same
/// answer again under the same `Idempotency-Key`, `409 refresh-superseded` for a token spent under
/// another key, and `401 access-removed` once the person removed the phone. Made without
/// `signsIn`, it is the server from before INV-2327, which asked for none of it.
final class LoopbackClientApiFrame: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data?
    }

    private let lock = NSLock()
    private let signsIn: Bool
    private let now: @Sendable () -> Date
    private var pairings: [[String: Any]] = []
    private var requests: [Request] = []
    private var streamOpens: [VirtualStreamRequest] = []
    private var access = "lbxd_1"
    private var refresh = "lbxr_1"
    private var generation = 1
    private var spentRefreshTokens: Set<String> = []
    /// What an attempt was answered, by its `Idempotency-Key` and the refresh token it presented.
    private var answeredAttempts: [String: (token: String, pair: [String: Any])] = [:]
    private var accessExpired = false
    private var deviceRemoved = false
    /// Answers for other operations, by `METHOD path`: what a test scripts for them.
    private var scriptedAnswers: [String: (status: Int, body: Data)] = [:]

    /// What an operation other than the frame's own is answered, once read by `answer(_:)`.
    func script(_ method: String, _ path: String, status: Int, body: Data) {
        lock.withLock { scriptedAnswers["\(method) \(path)"] = (status, body) }
    }

    /// Whether the pairing answer says `"tokens": null`, as a Mac with nothing to show would.
    var nullTokens = false

    /// Holds the next inbox answer where it was admitted and before it is written, so a test can
    /// act while the answer is in flight.
    func holdNextInboxAnswer(reached: Gate, release: Gate) {
        lock.withLock { inboxHold = (reached, release) }
    }

    private var inboxHold: (Gate, Gate)?

    /// How a stream is answered besides the frame's own decision.
    enum StreamScript: Sendable {
        case answer
        /// A head that never ends.
        case endlessHead
        /// A refusal whose body runs on.
        case hugeRefusal
    }

    private let lockForScripts = NSLock()
    private var script: StreamScript = .answer

    var streamScript: StreamScript {
        get { lockForScripts.withLock { script } }
        set { lockForScripts.withLock { script = newValue } }
    }

    /// - Parameter now: the clock the token times are written against, so a test can let them pass.
    init(signsIn: Bool = true, now: @escaping @Sendable () -> Date = Date.init) {
        self.signsIn = signsIn
        self.now = now
    }

    /// What `pair_hello` asked for, in order.
    var pairRequests: [[String: Any]] {
        lock.withLock { pairings }
    }

    /// Every `/api/v1` request of every session, in order.
    var allRequests: [Request] {
        lock.withLock { requests }
    }

    /// Every stream a session opened, in order.
    var streamRequests: [VirtualStreamRequest] {
        lock.withLock { streamOpens }
    }

    /// The Mac expired the access token, as after its fifteen minutes.
    func expireAccessToken() {
        lock.withLock { accessExpired = true }
    }

    private func takeInboxHold() -> (reached: Gate, release: Gate)? {
        lock.withLock {
            let hold = inboxHold
            inboxHold = nil
            return hold
        }
    }

    /// The person removed this phone: every credential of it is refused.
    func removeDevice() {
        lock.withLock { deviceRemoved = true }
    }

    /// The person paired the phone again: its credentials are admitted once more.
    func readmitDevice() {
        lock.withLock { deviceRemoved = false }
    }

    func recordPairing(_ request: [String: Any]) {
        lock.withLock { pairings.append(request) }
    }

    /// `tokensOf(tokens, now)`: the pair the device currently holds.
    func tokens(deviceId: String = "dev_1") -> [String: Any] {
        lock.withLock {
            var pair = tokensLocked()
            pair["deviceId"] = deviceId
            return pair
        }
    }

    /// The host's handlers: every request and stream of a session goes through the frame.
    var handlers: RelayMux.HostHandlers {
        RelayMux.HostHandlers(
            onHttpRequest: { request, _ in
                if request.path == "/api/v1/inbox", let hold = self.takeInboxHold() {
                    hold.reached.open()
                    await hold.release.wait()
                }
                let (status, body) = self.answer(request)
                return HostHttpResponse(status: status, headers: ["content-type": "application/json"], body: .buffered(body))
            },
            onOpenStream: { request, stream, _ in
                switch self.streamScript {
                case .endlessHead:
                    try? await stream.send(Data(("HTTP/1.1 200 OK\r\n" + String(repeating: "x", count: 20 * 1024)).utf8))
                    await stream.close()
                    return
                case .hugeRefusal:
                    try? await stream.send(Data(("HTTP/1.1 401 X\r\ncontent-type: application/json\r\n\r\n" + String(repeating: "x", count: 70 * 1024)).utf8))
                    await stream.close()
                    return
                case .answer:
                    break
                }
                let (status, contentType, body) = self.answer(request)
                // A stream is a socket to the server for one request: the phone reads the HTTP/1.1 answer off it.
                let reason = status == 200 ? "OK" : "Refused"
                let head = "HTTP/1.1 \(status) \(reason)\r\ncontent-type: \(contentType)\r\nconnection: close\r\n\r\n"
                try? await stream.send(Data(head.utf8) + body)
                await stream.close()
            }
        )
    }

    private func tokensLocked() -> [String: Any] {
        let formatter = ISO8601DateFormatter()
        let at = now()
        return [
            "deviceId": "dev_1", "tokenType": "Bearer", "accessToken": access, "expiresInSeconds": 900,
            "accessTokenExpiresAt": formatter.string(from: at.addingTimeInterval(900)),
            "refreshToken": refresh, "refreshTokenExpiresAt": formatter.string(from: at.addingTimeInterval(30 * 24 * 3600)),
            "scopes": ["agents:read", "work:decide"],
        ]
    }

    private func errorBody(_ code: String) -> Data {
        Data(#"{"code":"\#(code)","error":"Refused.","requestId":"00000000-0000-4000-8000-000000000001"}"#.utf8)
    }

    private func admit(_ headers: [String: String]) -> (Int, Data)? {
        func header(_ name: String) -> String? {
            headers.first { $0.key.lowercased() == name }?.value
        }
        guard let bearer = header("authorization") else { return (401, errorBody("api-credential-needed")) }
        if accessExpired || bearer != "Bearer \(access)" { return (401, errorBody("api-credential-expired")) }
        return nil
    }

    private func answer(_ request: VirtualHttpRequest) -> (Int, Data) {
        lock.lock()
        defer { lock.unlock() }
        requests.append(Request(method: request.method, path: request.path, headers: request.headers, body: request.body))
        if request.method == "POST", request.path == "/api/v1/auth/refresh" {
            return refresh(request)
        }
        guard signsIn else { return (200, Data(#"{"ok":true}"#.utf8)) }
        if deviceRemoved { return (401, errorBody("access-removed")) }
        if let refusal = admit(request.headers) { return refusal }
        if let scripted = scriptedAnswers["\(request.method) \(request.path)"] { return scripted }
        // `GET /api/v1/inbox`: the contract's own `listInbox` answer, shortened to two items.
        if request.path == "/api/v1/inbox" { return (200, inboxPage) }
        return (200, Data(#"{"ok":true,"deviceId":"dev_1"}"#.utf8))
    }

    /// Two things waiting on the person (`examples/responses/listInbox.json` of the contract package).
    private let inboxPage = Data(
        #"""
        {"items": [
          {"kind": "outbox", "title": "Writer: message to the newsletter list", "detail": "The December issue is out.", "decision": true, "agentName": "Writer", "id": "outbox:dr-1", "actions": ["approve", "edit", "reject"], "stepUpRequired": true, "agentId": "00000000-0000-4000-8000-00000000002c", "draft": {"kind": "message", "target": "the newsletter list", "body": "The December issue is out.", "why": "The issue is ready"}},
          {"kind": "question", "title": "Target staging or production?", "detail": "The release is ready; say where it goes.", "decision": true, "agentName": "Writer", "id": "question:AY1Mu8aGzG", "actions": ["answer"], "stepUpRequired": false, "deadline": "2026-11-28T11:00:00Z", "question": {"conversation": "main"}}
        ]}
        """#.utf8
    )

    /// `POST /api/v1/auth/refresh`: one rotation per refresh token, answered again as the attempt
    /// that spent it was.
    private func refresh(_ request: VirtualHttpRequest) -> (Int, Data) {
        if deviceRemoved { return (401, errorBody("access-removed")) }
        let body = request.body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any] ?? [:]
        guard let presented = body["refreshToken"] as? String,
              let key = request.headers.first(where: { $0.key.lowercased() == "idempotency-key" })?.value
        else { return (400, errorBody("api-param-invalid")) }
        func ok(_ pair: [String: Any]) -> (Int, Data) {
            (200, (try? JSONSerialization.data(withJSONObject: pair)) ?? Data())
        }
        if presented == refresh {
            if let answered = answeredAttempts[key], answered.token == presented { return ok(answered.pair) }
            spentRefreshTokens.insert(refresh)
            generation += 1
            access = "lbxd_\(generation)"
            refresh = "lbxr_\(generation)"
            accessExpired = false
            let pair = tokensLocked()
            answeredAttempts[key] = (presented, pair)
            return ok(pair)
        }
        // Spent under some other key: answered again only as the attempt, key and token, that spent it was.
        if let answered = answeredAttempts[key], answered.token == presented { return ok(answered.pair) }
        return spentRefreshTokens.contains(presented) ? (409, errorBody("refresh-superseded")) : (401, errorBody("api-credential-invalid"))
    }

    private func answer(_ request: VirtualStreamRequest) -> (Int, String, Data) {
        lock.lock()
        defer { lock.unlock() }
        streamOpens.append(request)
        if !signsIn { return (200, "text/event-stream", sseBody) }
        if deviceRemoved { return (401, "application/json", errorBody("access-removed")) }
        if let refusal = admit(request.headers) { return (refusal.0, "application/json", refusal.1) }
        return (200, "text/event-stream", sseBody)
    }

    private var sseBody: Data {
        Data("id: 7\nevent: change\ndata: {\"seq\":7}\n\n".utf8)
    }
}

// MARK: - Small sync helpers for handler closures

/// A one-shot latch: `wait()` suspends until `open()` is called.
final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isOpen: Bool {
        lock.withLock { opened }
    }

    func open() {
        let resumed: [CheckedContinuation<Void, Never>] = lock.withLock {
            opened = true
            let resumed = waiters
            waiters.removeAll()
            return resumed
        }
        resumed.forEach { $0.resume() }
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if opened { return true }
                waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}

/// Thread-safe counter for asserting how often a handler ran.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    @discardableResult
    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }

    var value: Int {
        lock.withLock { count }
    }
}
