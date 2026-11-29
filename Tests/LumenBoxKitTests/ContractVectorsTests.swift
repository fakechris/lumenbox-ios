import CryptoKit
import Foundation
import Testing
@testable import LumenBoxRelay

// The crypto vectors of the contract package (`Contracts/lumenbox-contract/vectors/`), replayed
// through this client's own handshake, record framer and multiplexer: what the server's produced,
// reproduced byte for byte, and what it refuses, refused here too. The server replays the same
// files against its own implementation, so both sides are held to one transcript.

/// `vectors/noise-cacophony.json` and `vectors/noise-relay.json`.
private struct NoiseVectorFile: Decodable {
    let vectors: [NoiseVector]
}

private struct NoiseVector: Decodable {
    let protocolName: String
    let prologue, initEphemeral, respStatic, respStaticPub, respEphemeral: String
    let initStatic, handshakeHash: String?
    /// `[0]` and `[1]` are the handshake; `[2...]` transport, the phone's turn at even indexes.
    let messages: [Message]

    struct Message: Decodable {
        let payload: String
        let ciphertext: String
    }

    enum CodingKeys: String, CodingKey {
        case protocolName = "protocol", prologue, initEphemeral, respStatic, respStaticPub, respEphemeral, initStatic, handshakeHash, messages
    }
}

/// `vectors/records.json`.
private struct RecordVectorFile: Decodable {
    let key: String
    let maxChunkData: Int
    let vectors: [RecordVector]
    let refused: [RefusedRecord]
}

private struct RecordVector: Decodable {
    let name: String
    let kind: UInt8
    let streamId: UInt32
    let firstNonce: UInt32
    let plaintextLength: Int
    let plaintext, plaintextPattern, wire, wireSha256, wireHead: String?
    let wireLength: Int
    let chunks: [Chunk]

    struct Chunk: Decodable {
        let flags: UInt8
        let dataLength: Int
        let ciphertextLength: Int
    }
}

private struct RefusedRecord: Decodable {
    let name: String
    let wire: String
    let because: String
}

/// `vectors/mux.json`: every wire record of one exchange, in the order sent.
private struct MuxVectorFile: Decodable {
    let windowBytes: Int
    let records: [MuxRecord]
}

private struct MuxRecord: Decodable {
    /// `phone` or `host`.
    let from: String
    let wire: String
    let kind: UInt8
    let streamId: UInt32
    let control: String?
    let data: String?
}

private func hex(_ string: String) -> Data { ContractPackageFiles.hex(string) }
private func hex(_ data: Data) -> String { ContractPackageFiles.hex(data) }

private func decoded<T: Decodable>(_ type: T.Type, _ path: String) throws -> T {
    try JSONDecoder().decode(T.self, from: ContractPackageFiles.data("vectors/\(path).json"))
}

private func bigEndianUInt32(_ bytes: Data, _ at: Int) -> UInt32 {
    UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16 | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3])
}

/// What one side put on the wire, in the order it did.
private final class SentRecords: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [Data] = []

    func append(_ wire: Data) {
        lock.withLock { records.append(wire) }
    }

    var all: [Data] {
        lock.withLock { records }
    }

    /// The other side's work runs on its own; this waits, briefly, for `count` records to be out.
    func waitFor(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<5_000 {
            if lock.withLock({ records.count }) >= count { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("only \(all.count) of \(count) records were sent", sourceLocation: sourceLocation)
    }
}

/// The two sessions of a replayed handshake. Each half is handed out once as a `sending` value, so
/// Swift 6 lets the halves enter two actors (as `LoopbackSessionPair` does).
private final class VectorSessionPair: @unchecked Sendable {
    private var phone: NoiseTransportSession?
    private var host: NoiseTransportSession?

    init(_ vector: NoiseVector, replay: (NoiseVector) throws -> (phone: NoiseTransportSession, host: NoiseTransportSession)) throws {
        let pair = try replay(vector)
        phone = pair.phone
        host = pair.host
    }

    func takePhone() -> sending NoiseTransportSession {
        defer { phone = nil }
        return phone!
    }

    func takeHost() -> sending NoiseTransportSession {
        defer { host = nil }
        return host!
    }
}

/// One value, set once, that any number of waiters can take.
private final class Slot<Value: Sendable>: @unchecked Sendable {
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

private struct NeverHappened: Error, CustomStringConvertible {
    let what: String
    var description: String { "\(what) did not happen in time" }
}

/// `work`'s answer, or a failure once `seconds` pass. Work that is late is not waited for: an
/// exchange that stopped going must fail the test, not hang it.
private func within<T: Sendable>(_ what: String, after seconds: Double = 5, sourceLocation: SourceLocation = #_sourceLocation, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    let slot = Slot<Result<T, Error>>()
    Task {
        do { slot.set(.success(try await work())) } catch { slot.set(.failure(error)) }
    }
    Task {
        try? await Task.sleep(for: .seconds(seconds))
        slot.set(.failure(NeverHappened(what: what)))
    }
    return try await slot.get().get()
}

private final class Seen<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Value] = []

    func append(_ value: Value) {
        lock.withLock { items.append(value) }
    }

    var all: [Value] {
        lock.withLock { items }
    }
}

@Suite("The contract package's vectors, replayed by this client", .timeLimit(.minutes(2)))
struct ContractVectorsTests {
    private func loadNoise() throws -> [NoiseVector] {
        let files = try ["noise-cacophony", "noise-relay"].map { try decoded(NoiseVectorFile.self, $0).vectors }
        return files.flatMap { $0 }
    }

    /// The vector's handshake with the vector's keys: message 1 from the phone, message 2 from the
    /// host, and message 2 back on the phone. Both sessions' transport ciphers are then at nonce 0.
    private func handshake(_ vector: NoiseVector) throws -> (phone: NoiseTransportSession, host: NoiseTransportSession) {
        #expect(vector.messages.count == 6)
        let first = vector.messages[0]
        let second = vector.messages[1]
        let prologue = hex(vector.prologue)
        let host = try X25519Keypair(privateKeySeed: hex(vector.respStatic))
        #expect(hex(host.publicKey) == vector.respStaticPub)
        let phoneEphemeral = try X25519Keypair(privateKeySeed: hex(vector.initEphemeral))
        let hostEphemeral = try X25519Keypair(privateKeySeed: hex(vector.respEphemeral))

        let message1: Data
        let initiator: NoiseHandshakes.InitiatorHandshake
        if vector.protocolName == NoiseHandshakes.ikProtocolName {
            // `initStatic` is the phone's private key; only its public half may appear on the wire.
            let phone = try X25519Keypair(privateKeySeed: hex(try #require(vector.initStatic)))
            (message1, initiator) = try NoiseHandshakes.startIKInitiator(
                initiatorStaticKeypair: phone,
                responderStaticPublicKey: hex(vector.respStaticPub),
                prologue: prologue,
                payload: hex(first.payload),
                ephemeralKeypair: phoneEphemeral
            )
            // -> message 1
            #expect(hex(message1) == first.ciphertext, "\(vector.protocolName) message 1")
            #expect(message1.range(of: phone.publicKey) == nil, "the phone's static key travels encrypted")
            let reply = try LoopbackNoiseResponder.respondIK(
                host: host,
                message1: message1,
                prologue: prologue,
                ephemeral: hostEphemeral
            ) { _ in hex(second.payload) }
            #expect(hex(reply.initiatorStaticPublicKey) == hex(phone.publicKey))
            #expect(hex(reply.clientPayload) == first.payload)
            let (payload, session) = try initiator.completeMessage2(reply.message2)
            // <- message 2
            #expect(hex(reply.message2) == second.ciphertext, "\(vector.protocolName) message 2")
            #expect(hex(payload) == second.payload)
            #expect(session.handshakeHash == reply.session.handshakeHash)
            return (session, reply.session)
        }
        try #require(vector.protocolName == NoiseHandshakes.nkProtocolName)
        #expect(vector.initStatic == nil)
        (message1, initiator) = try NoiseHandshakes.startNKInitiator(
            responderStaticPublicKey: hex(vector.respStaticPub),
            prologue: prologue,
            payload: hex(first.payload),
            ephemeralKeypair: phoneEphemeral
        )
        #expect(hex(message1) == first.ciphertext, "\(vector.protocolName) message 1")
        let reply = try LoopbackNoiseResponder.respondNK(
            host: host,
            message1: message1,
            prologue: prologue,
            ephemeral: hostEphemeral
        ) { _ in hex(second.payload) }
        #expect(hex(reply.clientPayload) == first.payload)
        let (payload, session) = try initiator.completeMessage2(reply.message2)
        #expect(hex(reply.message2) == second.ciphertext, "\(vector.protocolName) message 2")
        #expect(hex(payload) == second.payload)
        #expect(session.handshakeHash == reply.session.handshakeHash)
        return (session, reply.session)
    }

    /// The transport messages `[2...]` of the vector, each encrypted by one side and opened by the other.
    private func transport(_ vector: NoiseVector, phone: NoiseTransportSession, host: NoiseTransportSession) throws {
        for index in 2..<vector.messages.count {
            let message = vector.messages[index]
            let (sends, opens) = index % 2 == 0 ? (phone.send, host.receive) : (host.send, phone.receive)
            let ciphertext = try sends.encryptWithAd(Data(), plaintext: hex(message.payload))
            #expect(hex(ciphertext) == message.ciphertext, "\(vector.protocolName) transport message \(index)")
            #expect(hex(try opens.decryptWithAd(Data(), ciphertext: ciphertext)) == message.payload, "\(vector.protocolName) transport message \(index)")
        }
    }

    @Test("Noise_NK and Noise_IK match the specification's own vectors, as the package carries them")
    func specificationVectors() throws {
        let official = try loadNoise().filter { $0.handshakeHash == nil }
        #expect(official.map(\.protocolName) == [NoiseHandshakes.nkProtocolName, NoiseHandshakes.ikProtocolName])
        for vector in official {
            #expect(hex(vector.prologue) == Data("John Galt".utf8))
            let (phone, host) = try handshake(vector)
            try transport(vector, phone: phone, host: host)
        }
    }

    @Test("This relay's handshakes, from its fixed keys and prologue, are the server's byte for byte")
    func relayVectors() throws {
        let relay = try loadNoise().filter { $0.handshakeHash != nil }
        #expect(relay.map(\.protocolName) == [NoiseHandshakes.nkProtocolName, NoiseHandshakes.ikProtocolName])
        for vector in relay {
            #expect(hex(vector.prologue) == NoiseHandshakes.defaultPrologue)
            let (phone, host) = try handshake(vector)
            #expect(hex(phone.handshakeHash) == vector.handshakeHash)
            #expect(hex(host.handshakeHash) == vector.handshakeHash)
            try transport(vector, phone: phone, host: host)
        }
    }

    @Test("Records are framed in the server's chunks, to the byte, at the 65,509-byte boundary")
    func recordVectors() throws {
        let file = try decoded(RecordVectorFile.self, "records")
        #expect(file.maxChunkData == RecordFramer.maxChunkDataBytes)
        let key = hex(file.key)
        #expect(file.vectors.map(\.name) == [
            "empty text record", "short text record", "control record on stream 0",
            "one full chunk: 65,509 bytes", "one byte over: 65,510 bytes in two chunks",
        ])
        for vector in file.vectors {
            #expect(vector.firstNonce == 0, "\(vector.name)")
            // The plaintext: as given, or the pattern the file names (byte i is i mod 251).
            let plaintext: Data
            if let given = vector.plaintext {
                plaintext = hex(given)
            } else {
                try #require(vector.plaintextPattern == "i mod 251")
                plaintext = Data((0..<vector.plaintextLength).map { UInt8($0 % 251) })
            }
            #expect(plaintext.count == vector.plaintextLength, "\(vector.name)")

            let wire = try RecordFramer.sealRecord(
                cipher: try NoiseCipherState(keyData: key, nonceCounter: UInt64(vector.firstNonce)),
                record: .init(kind: vector.kind, streamId: vector.streamId, payload: plaintext)
            )
            if let expected = vector.wire {
                #expect(hex(wire) == expected, "\(vector.name)")
            } else {
                // Too long to carry whole: its digest, and how it begins.
                #expect(ContractPackageFiles.sha256Hex(wire) == vector.wireSha256, "\(vector.name)")
                let head = hex(try #require(vector.wireHead))
                #expect(wire.prefix(head.count) == head, "\(vector.name)")
            }
            #expect(wire.count == vector.wireLength, "\(vector.name)")

            // Chunk for chunk: the length prefix, the header the server writes, and the data.
            let opener = try NoiseCipherState(keyData: key, nonceCounter: UInt64(vector.firstNonce))
            var offset = 0
            for (index, chunk) in vector.chunks.enumerated() {
                let length = Int(wire[offset]) << 8 | Int(wire[offset + 1])
                offset += 2
                #expect(length == chunk.ciphertextLength, "\(vector.name), chunk \(index)")
                let plain = try opener.decryptWithAd(Data(), ciphertext: wire.subdata(in: offset..<(offset + length)))
                offset += length
                #expect(plain.count == RecordFramer.chunkHeaderBytes + chunk.dataLength, "\(vector.name), chunk \(index)")
                #expect(plain[0] == vector.kind && plain[1] == chunk.flags, "\(vector.name), chunk \(index)")
                #expect(bigEndianUInt32(plain, 2) == UInt32(vector.plaintextLength), "\(vector.name), chunk \(index)")
                #expect(bigEndianUInt32(plain, 6) == vector.streamId, "\(vector.name), chunk \(index)")
            }
            #expect(offset == wire.count, "\(vector.name)")
            let chunksExpected = plaintext.isEmpty ? 1 : (plaintext.count + RecordFramer.maxChunkDataBytes - 1) / RecordFramer.maxChunkDataBytes
            #expect(vector.chunks.count == chunksExpected, "\(vector.name)")

            // And the whole of it opens back, to the record it was.
            let opened = try RecordFramer.openRecord(
                cipher: try NoiseCipherState(keyData: key, nonceCounter: UInt64(vector.firstNonce)),
                wire: wire
            )
            #expect(opened == RecordFramer.DecodedRecord(kind: vector.kind, streamId: vector.streamId, payload: plaintext), "\(vector.name)")
        }

        // What the server refuses, and why, is refused here the same way.
        #expect(file.refused.map(\.because) == ["decrypt_failed", "truncated"])
        for refused in file.refused {
            let cipher = try NoiseCipherState(keyData: key)
            switch refused.because {
            case "decrypt_failed":
                #expect(throws: NoiseRelayError.decryptionFailed) {
                    try RecordFramer.openRecord(cipher: cipher, wire: hex(refused.wire))
                }
            case "truncated":
                #expect(throws: NoiseRelayError.truncatedOrCorruptRecord) {
                    try RecordFramer.openRecord(cipher: cipher, wire: hex(refused.wire))
                }
            default:
                Issue.record("\(refused.name): the package gives a reason this client does not know, \(refused.because)")
            }
        }
    }

    @Test("A phone's and a host's multiplexer, over the relay's IK session, say what vectors/mux.json says, byte for byte")
    func muxTranscript() async throws {
        let vector = try decoded(MuxVectorFile.self, "mux")
        let transcript = vector.records
        #expect(vector.windowBytes == 16)
        #expect(transcript.count == 15)
        let relay = try #require(try loadNoise().first { $0.protocolName == NoiseHandshakes.ikProtocolName && $0.handshakeHash != nil })
        let sessions = try VectorSessionPair(relay, replay: handshake)

        let phoneSent = SentRecords()
        let hostSent = SentRecords()
        let sleeping = Seen<HostSleepingNotice>()
        let httpRequests = Seen<VirtualHttpRequest>()
        let streamRequests = Seen<VirtualStreamRequest>()
        let window = vector.windowBytes
        let phone = RelayMux(
            role: .client,
            session: sessions.takePhone(),
            sendWire: { phoneSent.append($0) },
            initialWindowBytes: window,
            onHostSleeping: { sleeping.append($0) }
        )
        // The host the transcript was recorded against: `{"ok":true}` for `/api/v1/meta`, and on
        // the events stream 40 bytes in three sends, then the end of the stream.
        let host = RelayMux(
            role: .host,
            session: sessions.takeHost(),
            sendWire: { hostSent.append($0) },
            handlers: RelayMux.HostHandlers(
                onHttpRequest: { request, _ in
                    httpRequests.append(request)
                    return HostHttpResponse(status: 200, headers: ["content-type": "application/json"], body: .buffered(Data(#"{"ok":true}"#.utf8)))
                },
                onOpenStream: { request, stream, _ in
                    streamRequests.append(request)
                    try await stream.send(Data((UInt8(0)...UInt8(15))))
                    try await stream.send(Data((UInt8(16)...UInt8(31))))
                    try await stream.send(Data((UInt8(32)...UInt8(39))))
                    await stream.close()
                }
            ),
            deviceId: "dev_test",
            initialWindowBytes: window
        )

        // The transcript is the oracle: each record is checked as its side puts it out, and what
        // one side sent is what the other is given.
        var cursor = 0
        func expect(_ from: String, _ wire: Data, _ what: String, sourceLocation: SourceLocation = #_sourceLocation) {
            guard cursor < transcript.count else {
                Issue.record("the transcript has \(transcript.count) records; this is one more: \(what)", sourceLocation: sourceLocation)
                return
            }
            let record = transcript[cursor]
            #expect(record.from == from, "record \(cursor) is \(what): the \(from) sends it", sourceLocation: sourceLocation)
            #expect(hex(wire) == record.wire, "record \(cursor), \(what): \(record.control ?? "data \(record.data ?? "")")", sourceLocation: sourceLocation)
            cursor += 1
        }

        // Whatever goes wrong, both sides are closed before the test ends, so nothing is left waiting.
        do {
            // 1. The phone asks for /api/v1/meta.
            let meta = Task {
                try await phone.request(VirtualHttpRequest(method: "GET", path: "/api/v1/meta", headers: ["accept": "application/json"]))
            }
            try await phoneSent.waitFor(1)
            let ask = phoneSent.all[0]
            expect("phone", ask, "the request for /api/v1/meta")
            await host.receiveWire(ask)

            // 2–4. The host answers: the response, the body, and the end of the stream.
            try await hostSent.waitFor(3)
            for wire in hostSent.all { expect("host", wire, "the answer to /api/v1/meta") }
            #expect(httpRequests.all == [VirtualHttpRequest(method: "GET", path: "/api/v1/meta", headers: ["accept": "application/json"])])

            // 5. The phone credits the body as it buffers it, before the end of the answer arrives.
            await phone.receiveWire(hostSent.all[0])
            await phone.receiveWire(hostSent.all[1])
            try await phoneSent.waitFor(2)
            expect("phone", phoneSent.all[1], "credit for the body")
            await phone.receiveWire(hostSent.all[2])
            let response = try await within("the answer to /api/v1/meta reached the phone") { try await meta.value }
            #expect(response == VirtualHttpResponse(status: 200, headers: ["content-type": "application/json"], body: Data(#"{"ok":true}"#.utf8)))

            // 6. The phone opens the events stream.
            let opening = Task { try await phone.openStream(VirtualStreamRequest(target: .events, path: "/api/v1/events")) }
            try await phoneSent.waitFor(3)
            let open = phoneSent.all[2]
            expect("phone", open, "the events stream opened")

            // 7–8. The host lets it in and pushes 16 bytes: its whole window.
            await host.receiveWire(phoneSent.all[1])
            await host.receiveWire(open)
            try await hostSent.waitFor(5)
            expect("host", hostSent.all[3], "the stream let in")
            expect("host", hostSent.all[4], "16 bytes pushed")
            #expect(streamRequests.all == [VirtualStreamRequest(target: .events, path: "/api/v1/events")])
            await phone.receiveWire(hostSent.all[3])
            let stream = try await within("the events stream was let in") { try await opening.value }
            #expect(stream.streamId == 3)

            // 9. The consumer's taking a chunk is what returns credit for it.
            await phone.receiveWire(hostSent.all[4])
            let firstTaken = try await within("the first 16 bytes were pushed") { await stream.next() }
            let first = try #require(firstTaken)
            #expect(first == RelayChunk(data: Data((UInt8(0)...UInt8(15))), binary: true))
            try await phoneSent.waitFor(4)
            expect("phone", phoneSent.all[3], "credit for the first 16 bytes")

            // 10–11. Which lets the host send the next 16, and be credited for them.
            await host.receiveWire(phoneSent.all[3])
            try await hostSent.waitFor(6)
            expect("host", hostSent.all[5], "the next 16 bytes")
            await phone.receiveWire(hostSent.all[5])
            let secondTaken = try await within("the next 16 bytes were pushed") { await stream.next() }
            let second = try #require(secondTaken)
            #expect(second.data == Data((UInt8(16)...UInt8(31))))
            try await phoneSent.waitFor(5)
            expect("phone", phoneSent.all[4], "credit for the next 16 bytes")

            // 12–13. The host sends the last 8 bytes with the credit it has, and ends the stream.
            await host.receiveWire(phoneSent.all[4])
            try await hostSent.waitFor(8)
            expect("host", hostSent.all[6], "the last 8 bytes")
            expect("host", hostSent.all[7], "the end of the stream")

            // 14. The consumer takes the last chunk before the end of the stream reaches the phone.
            await phone.receiveWire(hostSent.all[6])
            let thirdTaken = try await within("the last 8 bytes were pushed") { await stream.next() }
            let third = try #require(thirdTaken)
            #expect(third.data == Data((UInt8(32)...UInt8(39))))
            try await phoneSent.waitFor(6)
            expect("phone", phoneSent.all[5], "credit for the last 8 bytes")

            // The end of the stream: nothing is left to take, and it ended cleanly.
            await phone.receiveWire(hostSent.all[7])
            let nothingLeft = try await within("the stream ended") { await stream.next() }
            #expect(nothingLeft == nil)
            let outcome = try await within("the stream's end was reported") { await stream.onClose() }
            #expect(outcome == .peerEnd)

            // 15. The Mac is going to sleep.
            await host.notifyHostSleeping(reason: "suspend", at: "2026-11-28T10:00:00.000Z")
            try await hostSent.waitFor(9)
            expect("host", hostSent.all[8], "the Mac going to sleep")
            await phone.receiveWire(hostSent.all[8])
            #expect(sleeping.all == [HostSleepingNotice(at: "2026-11-28T10:00:00.000Z", reason: "suspend")])

            // Everything the transcript has was said, by the side it names, and nothing else.
            #expect(cursor == transcript.count)
            #expect(phoneSent.all.map(hex) == transcript.filter { $0.from == "phone" }.map(\.wire))
            #expect(hostSent.all.map(hex) == transcript.filter { $0.from == "host" }.map(\.wire))
        } catch {
            await phone.close()
            await host.close()
            throw error
        }
        await phone.close()
        await host.close()
    }
}
