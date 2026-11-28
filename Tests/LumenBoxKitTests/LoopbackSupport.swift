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
    let pairSecret: Data
    var initialWindowBytes: Int
    var handlers: RelayMux.HostHandlers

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
    private(set) var pairAttempts = 0

    init(
        hostKeypair: X25519Keypair? = nil,
        routeId: String = "host_loopback",
        pairSecret: Data = Data(repeating: 0x5a, count: 32),
        initialWindowBytes: Int = RelayMux.defaultInitialWindowBytes,
        handlers: RelayMux.HostHandlers
    ) throws {
        self.hostKeypair = try hostKeypair ?? X25519Keypair.generate()
        self.routeId = routeId
        self.pairSecret = pairSecret
        self.initialWindowBytes = initialWindowBytes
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

    func revoke(deviceId: String) {
        for (publicKey, id) in paired where id == deviceId { revoked.insert(publicKey) }
    }

    func setRelayHostRegistered(_ registered: Bool) { hostRegisteredOnRelay = registered }

    func activeSessionCount() -> Int { muxes.count }

    func broadcastHostSleeping(reason: String, at: String = "2026-11-27T12:00:00Z") async {
        for mux in muxes { await mux.notifyHostSleeping(reason: reason, at: at) }
    }

    /// Unauthenticated EOF for every client: open streams are truncated.
    func abortAllClients() {
        sockets.forEach { $0.abort() }
    }

    // MARK: Serving

    private func acceptLoop(_ server: LoopbackWebSocketServer, channel: Channel) async {
        while let socket = await server.accept() {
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
        do {
            let (message2, _) = try LoopbackNoiseResponder.respondNK(host: hostKeypair, message1: message1) { payload in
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
                return try JSONSerialization.data(
                    withJSONObject: ["deviceId": deviceId, "connId": "conn_\(deviceId)", "scopes": ["agents:read", "work:decide"]]
                )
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
