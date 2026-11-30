import CryptoKit
import Foundation

public enum NoiseRelayError: Error, Sendable, Equatable {
    case invalidKeyLength
    case nonCanonicalOrLowOrderPublicKey
    case unkeyedCipher
    case nonceExhausted
    case decryptionFailed
    case handshakeOrderViolation
    case malformedMessage
    case invalidRecordKind(UInt8)
    case invalidRecordFlags(UInt8)
    case recordTooLarge(Int)
    case truncatedOrCorruptRecord
    case invalidPairingURI(String)
    /// The pairing link says its code is over (`exp`); the Mac keeps its own clock on it too.
    case expiredPairingOffer
    /// The cipher state was destroyed together with its session (`NoiseTransportSession.destroy()`).
    /// Unlike a state that merely holds no key yet, a destroyed one refuses to pass data through.
    case cipherDestroyed
}

public struct X25519Keypair: Sendable, Equatable {
    public let privateKey: Data
    public let publicKey: Data

    public init(privateKeySeed: Data) throws {
        guard privateKeySeed.count == 32 else { throw NoiseRelayError.invalidKeyLength }
        let clamped = Self.clampScalar(privateKeySeed)
        let priv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: clamped)
        self.privateKey = Data(privateKeySeed)
        self.publicKey = Data(priv.publicKey.rawRepresentation)
    }

    public static func generate() throws -> X25519Keypair {
        var bytes = [UInt8](repeating: 0, count: 32)
        for i in bytes.indices { bytes[i] = UInt8.random(in: .min ... .max) }
        return try X25519Keypair(privateKeySeed: Data(bytes))
    }

    static func clampScalar(_ raw: Data) -> Data {
        var out = [UInt8](raw)
        out[0] &= 248
        out[31] = (out[31] & 127) | 64
        return Data(out)
    }
}

public enum X25519Validation {
    private static let fieldPrimeLE: [UInt8] = [
        0xed, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
        0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f,
    ]

    private static let lowOrderPointsLE: [[UInt8]] = [
        [UInt8](repeating: 0x00, count: 32),
        [0x01] + [UInt8](repeating: 0x00, count: 31),
        [
            0xe0, 0xeb, 0x7a, 0x7c, 0x3b, 0x41, 0xb8, 0xae,
            0x16, 0x56, 0xe3, 0xfa, 0xf1, 0x9f, 0xc4, 0x6a,
            0xda, 0x09, 0x8d, 0xeb, 0x9c, 0x32, 0xb1, 0xfd,
            0x86, 0x62, 0x05, 0x16, 0x5f, 0x49, 0xb8, 0x00,
        ],
        [
            0x5f, 0x9c, 0x95, 0xbc, 0xa3, 0x50, 0x8c, 0x24,
            0xb1, 0xd0, 0xb1, 0x55, 0x9c, 0x83, 0xef, 0x5b,
            0x04, 0x44, 0x5c, 0xc4, 0x58, 0x1c, 0x8e, 0x86,
            0xd8, 0x22, 0x4e, 0xdd, 0xd0, 0x9f, 0x11, 0x57,
        ],
        [
            0xec, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff,
            0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x7f,
        ],
    ]

    public static func isCanonicalPublicKey(_ pub: Data) -> Bool {
        guard pub.count == 32 else { return false }
        let bytes = [UInt8](pub)
        var borrow = 0
        for i in 0..<32 {
            let diff = Int(bytes[i]) - Int(fieldPrimeLE[i]) - borrow
            borrow = diff < 0 ? 1 : 0
        }
        guard borrow == 1 else { return false }
        for point in lowOrderPointsLE {
            var acc: UInt8 = 0
            for i in 0..<32 { acc |= bytes[i] ^ point[i] }
            if acc == 0 { return false }
        }
        return true
    }

    public static func diffieHellman(privateKeySeed: Data, peerPublicKey: Data) throws -> Data {
        guard privateKeySeed.count == 32 else { throw NoiseRelayError.invalidKeyLength }
        guard isCanonicalPublicKey(peerPublicKey) else {
            throw NoiseRelayError.nonCanonicalOrLowOrderPublicKey
        }
        let clamped = X25519Keypair.clampScalar(privateKeySeed)
        let priv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: clamped)
        let pub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKey)
        let shared = try priv.sharedSecretFromKeyAgreement(with: pub)
        let raw = shared.withUnsafeBytes { Data($0) }
        var nonZero: UInt8 = 0
        for b in raw { nonZero |= b }
        if nonZero == 0 { throw NoiseRelayError.nonCanonicalOrLowOrderPublicKey }
        return raw
    }
}

public final class NoiseCipherState {
    private var key: SymmetricKey?
    private var nonceCounter: UInt64 = 0
    private var destroyed = false
    private static let maxNonce: UInt64 = UInt64.max - 1

    public init(keyData: Data? = nil) throws {
        if let keyData {
            guard keyData.count == 32 else { throw NoiseRelayError.invalidKeyLength }
            self.key = SymmetricKey(data: keyData)
        }
    }

    /// Starts the nonce counter at `nonceCounter`, so tests can reach exhaustion without 2^64 calls.
    init(keyData: Data, nonceCounter: UInt64) throws {
        guard keyData.count == 32 else { throw NoiseRelayError.invalidKeyLength }
        key = SymmetricKey(data: keyData)
        self.nonceCounter = nonceCounter
    }

    public var hasKey: Bool { key != nil }

    public var isDestroyed: Bool { destroyed }

    private func makeNonce(_ n: UInt64) throws -> ChaChaPoly.Nonce {
        var bytes = [UInt8](repeating: 0, count: 12)
        var le = n.littleEndian
        withUnsafeBytes(of: &le) { ptr in
            for i in 0..<8 { bytes[4 + i] = ptr[i] }
        }
        return try ChaChaPoly.Nonce(data: bytes)
    }

    public func encryptWithAd(_ ad: Data, plaintext: Data) throws -> Data {
        guard !destroyed else { throw NoiseRelayError.cipherDestroyed }
        // No key yet is the specification's empty-key pass-through, used only before the first MixKey.
        guard let key else { return plaintext }
        guard nonceCounter <= Self.maxNonce else { throw NoiseRelayError.nonceExhausted }
        let nonce = try makeNonce(nonceCounter)
        nonceCounter += 1
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: nonce, authenticating: ad)
        var out = Data(capacity: box.ciphertext.count + box.tag.count)
        out.append(box.ciphertext)
        out.append(box.tag)
        return out
    }

    public func decryptWithAd(_ ad: Data, ciphertext: Data) throws -> Data {
        guard !destroyed else { throw NoiseRelayError.cipherDestroyed }
        guard let key else { return ciphertext }
        guard nonceCounter <= Self.maxNonce else { throw NoiseRelayError.nonceExhausted }
        guard ciphertext.count >= 16 else { throw NoiseRelayError.decryptionFailed }
        let nonce = try makeNonce(nonceCounter)
        let body = ciphertext.prefix(ciphertext.count - 16)
        let tag = ciphertext.suffix(16)
        do {
            let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: body, tag: tag)
            let plain = try ChaChaPoly.open(box, using: key, authenticating: ad)
            nonceCounter += 1
            return plain
        } catch {
            throw NoiseRelayError.decryptionFailed
        }
    }

    /// Releases the key and refuses every later operation with `NoiseRelayError.cipherDestroyed`.
    /// A state that never held a key keeps the specification's pass-through; this one never does.
    public func destroy() {
        destroyed = true
        key = nil
    }
}

final class NoiseSymmetricState {
    private var ck: Data
    private var h: Data
    private var cipher: NoiseCipherState

    init(protocolName: String) throws {
        let nameBytes = Data(protocolName.utf8)
        if nameBytes.count <= 32 {
            var padded = Data(nameBytes)
            if padded.count < 32 {
                padded.append(Data(repeating: 0, count: 32 - padded.count))
            }
            self.h = padded
        } else {
            self.h = Data(SHA256.hash(data: nameBytes))
        }
        self.ck = self.h
        self.cipher = try NoiseCipherState()
    }

    func mixHash(_ data: Data) {
        var combined = Data(capacity: h.count + data.count)
        combined.append(h)
        combined.append(data)
        h = Data(SHA256.hash(data: combined))
    }

    private func hmacSha256(key: Data, input: Data) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: key))
        return Data(mac)
    }

    private func hkdf2(chainingKey: Data, inputKeyMaterial: Data) -> (Data, Data) {
        let tempKey = hmacSha256(key: chainingKey, input: inputKeyMaterial)
        let out1 = hmacSha256(key: tempKey, input: Data([0x01]))
        var in2 = Data(out1)
        in2.append(0x02)
        let out2 = hmacSha256(key: tempKey, input: in2)
        return (out1, out2)
    }

    func mixKey(_ inputKeyMaterial: Data) throws {
        let (nextCk, tempK) = hkdf2(chainingKey: ck, inputKeyMaterial: inputKeyMaterial)
        ck = nextCk
        cipher = try NoiseCipherState(keyData: tempK)
    }

    func encryptAndHash(_ plaintext: Data) throws -> Data {
        let ct = try cipher.encryptWithAd(h, plaintext: plaintext)
        mixHash(ct)
        return ct
    }

    func decryptAndHash(_ ciphertext: Data) throws -> Data {
        let plain = try cipher.decryptWithAd(h, ciphertext: ciphertext)
        mixHash(ciphertext)
        return plain
    }

    /// Transcript hash so far; after the last handshake message both sides hold the same value.
    var handshakeHash: Data { h }

    func splitInitiator() throws -> NoiseTransportSession {
        let (k1, k2) = hkdf2(chainingKey: ck, inputKeyMaterial: Data())
        return NoiseTransportSession(
            send: try NoiseCipherState(keyData: k1),
            receive: try NoiseCipherState(keyData: k2),
            handshakeHash: h
        )
    }
}

public struct NoiseTransportSession {
    public let send: NoiseCipherState
    public let receive: NoiseCipherState
    /// Noise `h` after the final handshake message. It is public on both sides and equal on both
    /// sides, which is what lets a test (or a channel-binding check) prove the transcripts matched.
    public let handshakeHash: Data

    public init(send: NoiseCipherState, receive: NoiseCipherState, handshakeHash: Data = Data()) {
        self.send = send
        self.receive = receive
        self.handshakeHash = handshakeHash
    }

    /// Releases both transport keys; any later record operation fails with `cipherDestroyed`.
    public func destroy() {
        send.destroy()
        receive.destroy()
    }

    public var isDestroyed: Bool {
        send.isDestroyed && receive.isDestroyed
    }
}

public enum NoiseHandshakes {
    public static let nkProtocolName = "Noise_NK_25519_ChaChaPoly_SHA256"
    public static let ikProtocolName = "Noise_IK_25519_ChaChaPoly_SHA256"
    public static let defaultPrologue = Data("lumenbox-relay/1".utf8)

    public final class InitiatorHandshake {
        private let symmetric: NoiseSymmetricState
        private let ephemeral: X25519Keypair
        private let staticKeypair: X25519Keypair?
        private var completed = false

        fileprivate init(
            symmetric: NoiseSymmetricState,
            ephemeral: X25519Keypair,
            staticKeypair: X25519Keypair?
        ) {
            self.symmetric = symmetric
            self.ephemeral = ephemeral
            self.staticKeypair = staticKeypair
        }

        public func completeMessage2(_ message2: Data) throws -> (payload: Data, session: NoiseTransportSession) {
            guard !completed else { throw NoiseRelayError.handshakeOrderViolation }
            guard message2.count >= 48 else { throw NoiseRelayError.malformedMessage }
            completed = true

            let responderEphPub = Data(message2.prefix(32))
            symmetric.mixHash(responderEphPub)
            // ee
            try symmetric.mixKey(
                X25519Validation.diffieHellman(
                    privateKeySeed: ephemeral.privateKey,
                    peerPublicKey: responderEphPub
                )
            )
            // In Noise_IK message 2 (`<- e, ee, se`), initiator mixes se = DH(s_i, e_r).
            if let staticKeypair {
                try symmetric.mixKey(
                    X25519Validation.diffieHellman(
                        privateKeySeed: staticKeypair.privateKey,
                        peerPublicKey: responderEphPub
                    )
                )
            }
            let payload = try symmetric.decryptAndHash(Data(message2.dropFirst(32)))
            return (payload, try symmetric.splitInitiator())
        }
    }

    public static func startNKInitiator(
        responderStaticPublicKey: Data,
        prologue: Data = defaultPrologue,
        payload: Data = Data(),
        ephemeralKeypair: X25519Keypair? = nil
    ) throws -> (message1: Data, state: InitiatorHandshake) {
        guard X25519Validation.isCanonicalPublicKey(responderStaticPublicKey) else {
            throw NoiseRelayError.nonCanonicalOrLowOrderPublicKey
        }
        let eph = try ephemeralKeypair ?? X25519Keypair.generate()
        let sym = try NoiseSymmetricState(protocolName: nkProtocolName)
        sym.mixHash(prologue)
        // <- s pre-message
        sym.mixHash(responderStaticPublicKey)
        // -> e, es
        sym.mixHash(eph.publicKey)
        try sym.mixKey(
            X25519Validation.diffieHellman(
                privateKeySeed: eph.privateKey,
                peerPublicKey: responderStaticPublicKey
            )
        )
        let encPayload = try sym.encryptAndHash(payload)
        var msg1 = Data(capacity: 32 + encPayload.count)
        msg1.append(eph.publicKey)
        msg1.append(encPayload)
        return (msg1, InitiatorHandshake(symmetric: sym, ephemeral: eph, staticKeypair: nil))
    }

    public static func startIKInitiator(
        initiatorStaticKeypair: X25519Keypair,
        responderStaticPublicKey: Data,
        prologue: Data = defaultPrologue,
        payload: Data = Data(),
        ephemeralKeypair: X25519Keypair? = nil
    ) throws -> (message1: Data, state: InitiatorHandshake) {
        guard X25519Validation.isCanonicalPublicKey(responderStaticPublicKey) else {
            throw NoiseRelayError.nonCanonicalOrLowOrderPublicKey
        }
        let eph = try ephemeralKeypair ?? X25519Keypair.generate()
        let sym = try NoiseSymmetricState(protocolName: ikProtocolName)
        sym.mixHash(prologue)
        // <- s pre-message
        sym.mixHash(responderStaticPublicKey)
        // -> e, es, s, ss
        sym.mixHash(eph.publicKey)
        try sym.mixKey(
            X25519Validation.diffieHellman(
                privateKeySeed: eph.privateKey,
                peerPublicKey: responderStaticPublicKey
            )
        )
        let encStatic = try sym.encryptAndHash(initiatorStaticKeypair.publicKey)
        try sym.mixKey(
            X25519Validation.diffieHellman(
                privateKeySeed: initiatorStaticKeypair.privateKey,
                peerPublicKey: responderStaticPublicKey
            )
        )
        let encPayload = try sym.encryptAndHash(payload)
        var msg1 = Data(capacity: 32 + encStatic.count + encPayload.count)
        msg1.append(eph.publicKey)
        msg1.append(encStatic)
        msg1.append(encPayload)
        return (
            msg1,
            InitiatorHandshake(symmetric: sym, ephemeral: eph, staticKeypair: initiatorStaticKeypair)
        )
    }
}

/// Authenticated record framing inside ChaCha20-Poly1305 (`docs/110 §3.2`):
/// `kind(1) || flags(1) || totalLength(u32 BE) || streamId(u32 BE) || chunkData (<= 65,509 B)`.
public enum RecordFramer {
    public static let kindText: UInt8 = 0x00
    public static let kindBinary: UInt8 = 0x01
    public static let kindControl: UInt8 = 0x02

    public static let flagFirst: UInt8 = 0x01
    public static let flagFinal: UInt8 = 0x02
    public static let chunkHeaderBytes = 10
    public static let maxChunkDataBytes = 65_535 - 16 - chunkHeaderBytes // 65,509
    public static let defaultMaxRecordBytes = 16 * 1024 * 1024

    public struct DecodedRecord: Sendable, Equatable {
        public let kind: UInt8
        public let streamId: UInt32
        public let payload: Data

        public init(kind: UInt8, streamId: UInt32, payload: Data) {
            self.kind = kind
            self.streamId = streamId
            self.payload = payload
        }
    }

    public static func sealRecord(
        cipher: NoiseCipherState,
        record: DecodedRecord,
        maxRecordBytes: Int = defaultMaxRecordBytes
    ) throws -> Data {
        guard cipher.hasKey else { throw NoiseRelayError.unkeyedCipher }
        guard record.kind <= kindControl else { throw NoiseRelayError.invalidRecordKind(record.kind) }
        let totalLength = record.payload.count
        guard totalLength <= maxRecordBytes else {
            throw NoiseRelayError.recordTooLarge(totalLength)
        }

        let chunkCount = max(1, (totalLength + maxChunkDataBytes - 1) / maxChunkDataBytes)
        var wire = Data()

        for i in 0..<chunkCount {
            let start = i * maxChunkDataBytes
            let end = min(start + maxChunkDataBytes, totalLength)
            let slice = record.payload.subdata(in: start..<end)

            var flags: UInt8 = 0
            if i == 0 { flags |= flagFirst }
            if i == chunkCount - 1 { flags |= flagFinal }

            var plain = Data(capacity: chunkHeaderBytes + slice.count)
            plain.append(record.kind)
            plain.append(flags)
            var totalBE = UInt32(totalLength).bigEndian
            var streamBE = record.streamId.bigEndian
            withUnsafeBytes(of: &totalBE) { plain.append(contentsOf: $0) }
            withUnsafeBytes(of: &streamBE) { plain.append(contentsOf: $0) }
            plain.append(slice)

            let ct = try cipher.encryptWithAd(Data(), plaintext: plain)
            var lenBE = UInt16(ct.count).bigEndian
            withUnsafeBytes(of: &lenBE) { wire.append(contentsOf: $0) }
            wire.append(ct)
        }
        return wire
    }

    public static func openRecord(
        cipher: NoiseCipherState,
        wire: Data,
        maxRecordBytes: Int = defaultMaxRecordBytes
    ) throws -> DecodedRecord {
        guard cipher.hasKey else { throw NoiseRelayError.unkeyedCipher }
        guard !wire.isEmpty else { throw NoiseRelayError.truncatedOrCorruptRecord }

        let wireBytes = [UInt8](wire)
        var offset = 0
        var chunkIndex = 0
        var expectedKind: UInt8 = 0
        var expectedStreamId: UInt32 = 0
        var expectedTotalLength = 0
        var sawFinal = false
        var out = Data()

        while offset < wireBytes.count {
            guard !sawFinal, offset + 2 <= wireBytes.count else {
                throw NoiseRelayError.truncatedOrCorruptRecord
            }
            let ctLen = (Int(wireBytes[offset]) << 8) | Int(wireBytes[offset + 1])
            offset += 2
            guard ctLen >= chunkHeaderBytes + 16, offset + ctLen <= wireBytes.count else {
                throw NoiseRelayError.truncatedOrCorruptRecord
            }
            let ct = Data(wireBytes[offset..<(offset + ctLen)])
            offset += ctLen

            let plain = try cipher.decryptWithAd(Data(), ciphertext: ct)
            guard plain.count >= chunkHeaderBytes else {
                throw NoiseRelayError.truncatedOrCorruptRecord
            }
            let pBytes = [UInt8](plain.prefix(chunkHeaderBytes))
            let kind = pBytes[0]
            let flags = pBytes[1]
            guard kind <= kindControl else { throw NoiseRelayError.invalidRecordKind(kind) }
            guard (flags & ~(flagFirst | flagFinal)) == 0 else {
                throw NoiseRelayError.invalidRecordFlags(flags)
            }
            let totalLen = (Int(pBytes[2]) << 24) | (Int(pBytes[3]) << 16) | (Int(pBytes[4]) << 8) | Int(pBytes[5])
            let streamId = (UInt32(pBytes[6]) << 24) | (UInt32(pBytes[7]) << 16) | (UInt32(pBytes[8]) << 8) | UInt32(pBytes[9])
            let chunkData = plain.dropFirst(chunkHeaderBytes)

            if chunkIndex == 0 {
                guard (flags & flagFirst) != 0 else { throw NoiseRelayError.invalidRecordFlags(flags) }
                guard totalLen <= maxRecordBytes else { throw NoiseRelayError.recordTooLarge(totalLen) }
                // Pre-allocation wire-length defense: verify wire carries enough bytes before reserving!
                let remainingWireBytes = wireBytes.count - offset
                let maxPossibleData = chunkData.count + remainingWireBytes
                guard totalLen <= maxPossibleData else {
                    throw NoiseRelayError.truncatedOrCorruptRecord
                }
                expectedKind = kind
                expectedStreamId = streamId
                expectedTotalLength = totalLen
                out.reserveCapacity(totalLen)
            } else {
                guard (flags & flagFirst) == 0,
                      kind == expectedKind,
                      streamId == expectedStreamId,
                      totalLen == expectedTotalLength else {
                    throw NoiseRelayError.truncatedOrCorruptRecord
                }
            }

            out.append(chunkData)
            if out.count > expectedTotalLength {
                throw NoiseRelayError.truncatedOrCorruptRecord
            }
            if (flags & flagFinal) != 0 {
                sawFinal = true
            }
            chunkIndex += 1
        }

        guard sawFinal, out.count == expectedTotalLength else {
            throw NoiseRelayError.truncatedOrCorruptRecord
        }
        return DecodedRecord(kind: expectedKind, streamId: expectedStreamId, payload: out)
    }
}

public struct ParsedPairingOffer: Sendable, Equatable {
    public let hostPublicKey: Data
    public let relayURL: String
    public let routeId: String
    public let pairSecret: Data
    public let directURLs: [String]

    /// - Parameter now: read against the link's own expiry, when it carries one (`exp`).
    public static func parse(_ uriString: String, now: Date = Date()) throws -> ParsedPairingOffer {
        guard let components = URLComponents(string: uriString),
              components.scheme == "lumenbox",
              components.host == "pair" else {
            throw NoiseRelayError.invalidPairingURI("Expected lumenbox://pair#...")
        }
        if let queryItems = components.queryItems, !queryItems.isEmpty {
            throw NoiseRelayError.invalidPairingURI("Pairing parameters must be in #fragment, never query string")
        }
        guard let fragment = components.percentEncodedFragment, !fragment.isEmpty else {
            throw NoiseRelayError.invalidPairingURI("Missing #fragment")
        }
        var queryParser = URLComponents()
        // As the Mac wrote it (`URLSearchParams`): a `+` is a space, and nothing is unescaped before the parameters are split.
        queryParser.percentEncodedQuery = fragment.replacingOccurrences(of: "+", with: "%20")
        let items = queryParser.queryItems ?? []
        var map: [String: [String]] = [:]
        for item in items {
            if let v = item.value { map[item.name, default: []].append(v) }
        }
        guard let hostPubB64 = map["hostPub"]?.first,
              let relayURL = map["relay"]?.first,
              let routeId = map["route"]?.first,
              let secretB64 = map["pairSecret"]?.first,
              let hostPub = Data(base64URLEncoded: hostPubB64),
              let secret = Data(base64URLEncoded: secretB64),
              Self.isWellFormed(secret),
              X25519Validation.isCanonicalPublicKey(hostPub) else {
            throw NoiseRelayError.invalidPairingURI("Invalid hostPub, relay, route, or pairSecret")
        }
        if let expiresAt = Self.expiry(in: map), now > expiresAt {
            throw NoiseRelayError.expiredPairingOffer
        }
        return ParsedPairingOffer(
            hostPublicKey: hostPub,
            relayURL: relayURL,
            routeId: routeId,
            pairSecret: secret,
            // The Mac joins them with commas (`parsePairingOfferUri` splits them so); only sockets count.
            directURLs: (map["direct"] ?? []).flatMap { $0.split(separator: ",") }
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { $0.lowercased().hasPrefix("ws://") || $0.lowercased().hasPrefix("wss://") }
        )
    }
}

extension ParsedPairingOffer {
    /// What the Mac puts in `pairSecret` (`src/mobile-relay/pairing.ts`): the offer's id, a colon and
    /// the 32-byte secret, so the Mac can tell offers apart when the code is spent. A bare 32-byte
    /// secret is taken too, from a Mac that named no offer. Whatever it is travels to the Mac as it came.
    static func isWellFormed(_ secret: Data) -> Bool {
        if secret.count == 32 { return true }
        guard let colon = secret.firstIndex(of: 0x3A), colon > secret.startIndex else { return false }
        return secret.distance(from: colon, to: secret.endIndex) == 33
    }

    /// When the link says its code is over: `exp` or `expiresAt`, as seconds, as milliseconds, or
    /// as an instant (`2026-11-27T12:00:00Z`). The server's own links carry none; the Mac's clock
    /// on the offer is what counts there.
    static func expiry(in parameters: [String: [String]]) -> Date? {
        guard let raw = parameters["exp"]?.first ?? parameters["expiresAt"]?.first else { return nil }
        if let number = Int(raw) {
            // Under 10^11 it is seconds, as in 2026; above, milliseconds.
            return number < 100_000_000_000 ? Date(timeIntervalSince1970: TimeInterval(number)) : Date(timeIntervalSince1970: TimeInterval(number) / 1_000)
        }
        // Only the style that asks for a fraction reads one (`APITime`, in `LumenBoxAuth`, says why).
        let styles: [Date.ISO8601FormatStyle] = [Date.ISO8601FormatStyle(), Date.ISO8601FormatStyle(includingFractionalSeconds: true)]
        for style in styles {
            if let date = try? Date(raw, strategy: style) { return date }
        }
        return nil
    }
}

extension Data {
    public init?(base64URLEncoded input: String) {
        var b64 = input
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        self.init(base64Encoded: b64)
    }

    public func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
