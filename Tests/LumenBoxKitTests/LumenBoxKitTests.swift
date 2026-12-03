import Foundation
import Testing
@testable import LumenBoxContract
@testable import LumenBoxPush
@testable import LumenBoxRelay
@testable import LumenBoxStorage
@testable import LumenBoxTransport

private struct RelayVectors: Decodable {
    let prologueUtf8: String
    let hostPrivHex: String
    let hostPubHex: String
    let clientPrivHex: String
    let clientPubHex: String
    let nkClientEphPrivHex: String
    let nkMsg1Hex: String
    let nkMsg2Hex: String
    let ikClientEphPrivHex: String
    let ikMsg1Hex: String
    let ikMsg2Hex: String
    let clientToHostWireRecordHex: String
    let hostToClientWireRecordHex: String
}

private func dataFromHex(_ hex: String) -> Data {
    var data = Data(capacity: hex.count / 2)
    var index = hex.startIndex
    while index < hex.endIndex {
        let next = hex.index(index, offsetBy: 2)
        data.append(UInt8(hex[index..<next], radix: 16)!)
        index = next
    }
    return data
}

private func hexString(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

@Suite("LumenBoxKit Cross-Repository & Architecture Tests")
struct LumenBoxKitTests {
    @Test("Noise_NK, Noise_IK, and AEAD RecordFramer match server test vectors byte-for-byte")
    func matchesNodeServerRelayVectors() throws {
        let url = try #require(Bundle.module.url(forResource: "relay-test-vectors", withExtension: "json"))
        let vectors = try JSONDecoder().decode(RelayVectors.self, from: Data(contentsOf: url))

        let hostPub = dataFromHex(vectors.hostPubHex)
        let clientKp = try X25519Keypair(privateKeySeed: dataFromHex(vectors.clientPrivHex))
        #expect(hexString(clientKp.publicKey) == vectors.clientPubHex)

        // 1. Noise_NK pairing handshake matches server byte-for-byte
        let nkEph = try X25519Keypair(privateKeySeed: dataFromHex(vectors.nkClientEphPrivHex))
        let (nkMsg1, nkState) = try NoiseHandshakes.startNKInitiator(
            responderStaticPublicKey: hostPub,
            prologue: Data(vectors.prologueUtf8.utf8),
            payload: Data("pair-hello".utf8),
            ephemeralKeypair: nkEph
        )
        #expect(hexString(nkMsg1) == vectors.nkMsg1Hex)
        let (nkReply, _) = try nkState.completeMessage2(dataFromHex(vectors.nkMsg2Hex))
        #expect(String(data: nkReply, encoding: .utf8) == "pair-ok")

        // 2. Noise_IK session reconnect handshake matches server byte-for-byte
        let ikEph = try X25519Keypair(privateKeySeed: dataFromHex(vectors.ikClientEphPrivHex))
        let (ikMsg1, ikState) = try NoiseHandshakes.startIKInitiator(
            initiatorStaticKeypair: clientKp,
            responderStaticPublicKey: hostPub,
            prologue: Data(vectors.prologueUtf8.utf8),
            payload: Data("hello-host".utf8),
            ephemeralKeypair: ikEph
        )
        #expect(hexString(ikMsg1) == vectors.ikMsg1Hex)
        // Client's static public key is encrypted on the wire, never cleartext!
        #expect(ikMsg1.range(of: clientKp.publicKey) == nil)

        let (ikReply, session) = try ikState.completeMessage2(dataFromHex(vectors.ikMsg2Hex))
        #expect(String(data: ikReply, encoding: .utf8) == "welcome-phone")

        // 3. Transport record framing matches server wire bytes in both directions
        let clientWire = try RecordFramer.sealRecord(
            cipher: session.send,
            record: .init(kind: RecordFramer.kindText, streamId: 7, payload: Data("ping-over-noise-ik".utf8))
        )
        #expect(hexString(clientWire) == vectors.clientToHostWireRecordHex)

        let fromHost = try RecordFramer.openRecord(
            cipher: session.receive,
            wire: dataFromHex(vectors.hostToClientWireRecordHex)
        )
        #expect(fromHost.kind == RecordFramer.kindText)
        #expect(fromHost.streamId == 7)
        #expect(String(data: fromHost.payload, encoding: .utf8) == "pong-from-host")
    }

    @Test("Rejects low-order X25519 keys, query-string pairing secrets, and 4 GiB forged chunk headers")
    func securityBoundariesHold() throws {
        #expect(!X25519Validation.isCanonicalPublicKey(Data(repeating: 0, count: 32)))
        #expect(!X25519Validation.isCanonicalPublicKey(Data(repeating: 0xff, count: 32)))

        // Pairing URI rejects query string leakage
        #expect(throws: NoiseRelayError.self) {
            _ = try ParsedPairingOffer.parse("lumenbox://pair?pairSecret=abc#hostPub=xyz")
        }

        // Multi-chunk 150 KiB payload (> 65,509 B) round-trips, and forged 4 GiB header fails fast
        let keyData = Data(repeating: 0x42, count: 32)
        let sendCipher = try NoiseCipherState(keyData: keyData)
        let recvCipher = try NoiseCipherState(keyData: keyData)
        let large = Data((0..<150_000).map { UInt8($0 & 0xff) })
        let sealed = try RecordFramer.sealRecord(
            cipher: sendCipher,
            record: .init(kind: RecordFramer.kindBinary, streamId: 99, payload: large)
        )
        let opened = try RecordFramer.openRecord(cipher: recvCipher, wire: sealed)
        #expect(opened.payload == large)

        let attackSend = try NoiseCipherState(keyData: keyData)
        let attackRecv = try NoiseCipherState(keyData: keyData)
        var forgedPlain = Data([RecordFramer.kindBinary, RecordFramer.flagFirst])
        var fourGiB = UInt32.max.bigEndian
        var streamZero = UInt32(1).bigEndian
        withUnsafeBytes(of: &fourGiB) { forgedPlain.append(contentsOf: $0) }
        withUnsafeBytes(of: &streamZero) { forgedPlain.append(contentsOf: $0) }
        forgedPlain.append(Data("tiny".utf8))
        let ct = try attackSend.encryptWithAd(Data(), plaintext: forgedPlain)
        var forgedWire = Data()
        var lenBE = UInt16(ct.count).bigEndian
        withUnsafeBytes(of: &lenBE) { forgedWire.append(contentsOf: $0) }
        forgedWire.append(ct)

        #expect(throws: NoiseRelayError.self) {
            _ = try RecordFramer.openRecord(cipher: attackRecv, wire: forgedWire)
        }
    }

    @Test("Forward-compatible decoders keep unknown enum values and inbox kinds as .other")
    func forwardCompatibleDecoding() throws {
        let json = Data(
            """
            [
              {"id":"approval:inb_1","kind":"approval","title":"Run deploy.sh","detail":"deploy.sh","decision":true,"actions":["allow","deny","quantum"],"stepUpRequired":true,"futureField":123,
               "approval":{"id":"inb_1","description":"Run deploy.sh","tier":"reach","scopes":["once","session"],"requestedAt":"2026-11-28T10:00:00Z"}},
              {"id":"inb_2","kind":"quantum_review_2027","title":"Approve quantum circuit","detail":"Say yes","decision":false,"actions":["added-later"],"stepUpRequired":false,"extra":{"nested":true},
               "draft":{"kind":"added-later","target":"the list","body":"words","why":"why"}}
            ]
            """.utf8
        )
        let items = try JSONDecoder().decode([InboxItem].self, from: json)
        #expect(items.count == 2)
        #expect(items[0].kind == .known(.approval))
        #expect(items[0].allows(.deny))
        // A value this client was not built with is never a failure, and never one of the known ones.
        #expect(items[0].actions.map(\.rawValue) == ["allow", "deny", "quantum"])
        #expect(items[0].allows(.approve) == false)
        #expect(items[0].approval?.tier == .known(.reach))
        #expect(items[1].kind == .other("quantum_review_2027"))
        #expect(items[1].title == "Approve quantum circuit")
        #expect(items[1].actions == [.other("added-later")])
        #expect(items[1].draft?.kind == .other("added-later"))
    }

    @Test("Multi-installation isolation, reinstall Keychain purge, 401 access-removed wipe, and Wake-Only pull")
    func storageTransportAndWakePipeline() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let keychain = InMemoryKeychainStore()
        try keychain.write(namespace: "conn.stale", key: "refreshToken", data: Data("orphan".utf8))
        let suiteName = "test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let (_, didPurge) = try InstallMarker.reconcileColdLaunch(defaults: defaults, keychain: keychain)
        #expect(didPurge)
        #expect(try keychain.read(namespace: "conn.stale", key: "refreshToken") == nil)

        let store = try InstallationStore(keychain: keychain, rootDirectory: tmp)
        try store.addConnection(
            .init(
                id: "mac-home",
                connId: "c_mac",
                kind: .personalMac,
                displayName: "Studio Mac",
                serverOriginOrRelayURL: "wss://relay.lumenbox.com",
                needsYouCount: 2
            )
        )
        // Second personal Mac installation is rejected
        #expect(throws: InstallationStoreError.personalInstallationAlreadyExists) {
            try store.addConnection(
                .init(
                    id: "mac-2",
                    connId: "c_mac2",
                    kind: .personalMac,
                    displayName: "Second Mac",
                    serverOriginOrRelayURL: "wss://relay.lumenbox.com"
                )
            )
        }

        // Multiple organisation connections are allowed and isolated
        let organisation = InstallationConnection(
            id: "org-acme",
            connId: "c_acme",
            kind: .organisation,
            displayName: "Acme Corp",
            serverOriginOrRelayURL: "https://lumenbox.acme.example",
            needsYouCount: 5,
            redactLockScreenNotifications: true
        )
        try store.addConnection(organisation)
        try store.saveRefreshToken("rt_acme_secret", forConnectionId: "org-acme")
        #expect(store.topLevelNeedsYouProjection().count == 2)

        // Wake-Only notification resolver honours org lock-screen redaction
        #expect(LumenPushToken.isValid("LumenPushToken[AbCdEfGhIjKlMnOpQrSt12]"))
        #expect(!LumenPushToken.isValid("LumenPushToken[short]"))

        let resolver = WakeNotificationResolver(store: store, fallbackBody: "An item needs your attention") { conn in
            DirectHTTPSTransport(
                baseURL: URL(string: "https://lumenbox.acme.example")!,
                connectionId: conn.id,
                store: store,
                installation: conn,
                initialAccessToken: "at_123"
            ) { req in
                let payload = try JSONEncoder().encode(
                    NotificationSummary(
                        seq: 42,
                        itemId: "outbox:dr-1",
                        kind: .known(.outbox),
                        title: "Confidential Deal Approval",
                        body: "Approve wire transfer",
                        at: "2026-11-27T12:00:00Z"
                    )
                )
                let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (payload, http)
            }
        }
        let banner = await resolver.resolve(WakePayload(connId: "c_acme", seq: 42))
        #expect(banner.title == "Acme Corp")
        #expect(banner.body == "An item needs your attention", "redacted on the lock screen: the caller's fallback, not the item")
        #expect(!banner.usedFallback)

        // 401 access-removed immediately wipes org-acme without touching personal Mac!
        let revokedTransport = DirectHTTPSTransport(
            baseURL: URL(string: "https://lumenbox.acme.example")!,
            connectionId: "org-acme",
            store: store,
            installation: organisation,
            initialAccessToken: "at_revoked"
        ) { req in
            let body = Data(#"{"code":"access-removed","error":"Directory marked left"}"#.utf8)
            let http = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (body, http)
        }

        await #expect(throws: ApiErrorEnvelope.self) {
            _ = try await revokedTransport.send(TransportRequest(method: "GET", path: "/api/v1/inbox"))
        }
        #expect(store.connection(byId: "org-acme") == nil)
        #expect(try store.readRefreshToken(forConnectionId: "org-acme") == nil)
        #expect(store.connection(byId: "mac-home") != nil)
    }
}
