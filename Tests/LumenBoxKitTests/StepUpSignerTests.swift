import CryptoKit
import Foundation
import Testing
@testable import LumenBoxContract
@testable import LumenBoxSecurity
@testable import LumenBoxTransport

/// `APITransport` that records requests instead of touching the network.
private final class RecordingTransport: APITransport, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TransportRequest] = []

    var requests: [TransportRequest] {
        lock.withLock { recorded }
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        lock.withLock { recorded.append(request) }
        return TransportResponse(statusCode: 200)
    }
}

/// A P-256 key pair JDK 17 made (`KeyPairGenerator "EC"`, `secp256r1`), so that what this side signs
/// is checked the way the server's `verifyStepUp` checks it: JDK `SHA256withECDSA`.
private enum JdkKey {
    static let privateScalar = Data(hex: "0ecbd6c3f382dc7f12ad1e58fe950a41102ce55cf51cb0a7eaecc79898296a5d")!
    static let publicSpki = Data(base64Encoded: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAECXy8T9RdPRnRunYK9xhkqoLCzyDS7tKDXWaBxj8X4AmLmIqoyoYm7XFGo2CousIRYW/xN8OxiITLvYbc0FYl9w==")!

    static var privateKey: P256.Signing.PrivateKey {
        try! P256.Signing.PrivateKey(rawRepresentation: privateScalar)
    }

    static var publicKey: P256.Signing.PublicKey {
        try! P256.Signing.PublicKey(derRepresentation: publicSpki)
    }
}

/// Signatures JDK 17 `Signature.getInstance("SHA256withECDSA")` made over the server's texts, and the
/// SPKI of the key that made them.
private enum JdkSignature {
    static let spki = Data(base64Encoded: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEO9sdG3BZGgM6aO/JmZjC3BEQgkgXhgJNKwGxt+bXy2zu1jaZ0k1MWrO1H3Agxih2TS1bDs4UNoTlQLABh8OvZg==")!

    /// Over `stepUpText("dev_1", "ap-1", "allow:once")`, the text in `src/web/client-api/inbox.test.ts`.
    static let allowOnce = "MEYCIQDGw_wmoedHc8PKx8912s4E1BzmWLv0gneIwwB9wUdBCgIhAONryH2_0u_xcyPqFkmYoQBRoSMD3uFC9qLHSTqB0Cfp"

    /// Over `stepUpText("dev_1", "secret:GITHUB_TOKEN", "save", sha256(words))`, with `words` = "hello"
    /// (the text of `src/web/client-api/inbox.test.ts`, whose device there is `dev_ann`).
    static let save = "MEUCIQCdkptDdprlV5P4b_GnhP6X4Cbs6gcNJCFgvJ_hDUZW2gIgQerwgIE8M2f_fl_o87fNZ95HZNyWKjjVKIh1Rgl3kSY"
}

private extension Data {
    init?(hex: String) {
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self = Data(bytes)
    }
}

@Suite("Secure Enclave biometric step-up signer")
struct StepUpSignerTests {
    private func challenge(
        deviceId: String = "dev_1",
        itemId: String = "ap-1",
        decision: String = "allow:once",
        detail: String = StepUpChallenge.defaultDetail
    ) throws -> StepUpChallenge {
        try StepUpChallenge(deviceId: deviceId, itemId: itemId, decision: decision, detail: detail)
    }

    @Test("Legitimate signature verifies with the server-equivalent ECDSA P-256 check")
    func legitimateSignatureVerifies() async throws {
        let signer = BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "test-key-1"))
        let challenge = try challenge()
        let spki = try signer.publicKeySpki()

        let proof = try await signer.sign(challenge, localizedReason: "Approve this request")

        #expect(proof.keyId == "test-key-1")
        #expect(StepUpVerifier.verify(proof, against: challenge, publicKeySpki: spki))
        // The signature is DER ECDSA in unpadded base64url.
        #expect(!proof.signature.contains("="))
        #expect(proof.signature.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
        #expect(proof.assuranceLevel == nil, "the bare signer does not say how the key was unlocked")
    }

    @Test("The signed text is the server's, line for line")
    func textIsTheServers() throws {
        // `stepUpText("dev_1", "ap-1", "allow:once")` in src/web/client-api/inbox.test.ts.
        let text = String(decoding: try challenge().canonicalPayload, as: UTF8.self)
        #expect(text == "lumenbox-step-up/1\ndev_1\nap-1\nallow:once\n-")
        #expect(StepUpChallenge.canonicalPrefix == "lumenbox-step-up/1")
        #expect(StepUpChallenge.stepUpText(deviceId: "dev_1", itemId: "ap-1", decision: "allow:once") == text)

        // A saved secret binds the SHA-256 of its value: `stepUpText(device, "secret:…", "save", sha256(words))`.
        let secret = try StepUpChallenge.secret(deviceId: "dev_ann", itemId: "secret:GITHUB_TOKEN", value: "hello")
        #expect(
            String(decoding: secret.canonicalPayload, as: UTF8.self) ==
                "lumenbox-step-up/1\ndev_ann\nsecret:GITHUB_TOKEN\nsave\nLPJNul-wow4m6DsqxbninhsWHlwfp0JecwQzYpOLmCQ"
        )

        // An edited draft binds the words sent instead; approving one as it stands binds nothing but the item.
        let edit = try StepUpChallenge.draftEdit(deviceId: "dev_1", itemId: "outbox:dr-1", words: "Deploy v2.3 to production")
        #expect(String(decoding: edit.canonicalPayload, as: UTF8.self) == "lumenbox-step-up/1\ndev_1\noutbox:dr-1\nedit\nC2VLgEE3aUn7D-6lIJ6dUuTVxbVdOB9lRxske-EzJGM")
        let approve = try StepUpChallenge.draftApproval(deviceId: "dev_1", itemId: "outbox:dr-1")
        #expect(String(decoding: approve.canonicalPayload, as: UTF8.self) == "lumenbox-step-up/1\ndev_1\noutbox:dr-1\napprove\n-")

        // `wordsDigest` is Node's `createHash("sha256").update(words, "utf8").digest("base64url")`: unpadded.
        #expect(StepUpChallenge.wordsDigest("sk-live-0000") == "HHybaMLisgr9MDSy17kyK67hMqUA2sJVqj8w4oUWMYw")
        #expect(!StepUpChallenge.wordsDigest("x").hasSuffix("="))
        #expect(StepUpChallenge.allowDecision(.session) == "allow:session")
        #expect(StepUpChallenge.defaultDetail == "-")
    }

    @Test("Tampering with the device, the item, the decision, the words, or the signature fails verification")
    func tamperAndReplayRejected() async throws {
        let provider = InMemoryStepUpKeyProvider()
        let signer = BiometricStepUpSigner(provider: provider)
        let signed = try challenge()
        let proof = try await signer.sign(signed, localizedReason: "Approve")
        let spki = try signer.publicKeySpki()

        #expect(!StepUpVerifier.verify(proof, against: try challenge(deviceId: "dev_2"), publicKeySpki: spki), "another device")
        #expect(!StepUpVerifier.verify(proof, against: try challenge(itemId: "ap-2"), publicKeySpki: spki), "another item")
        #expect(!StepUpVerifier.verify(proof, against: try challenge(decision: "allow:session"), publicKeySpki: spki), "allow:once is not allow:session")
        #expect(
            !StepUpVerifier.verify(proof, against: try challenge(decision: "edit", detail: StepUpChallenge.wordsDigest("other words")), publicKeySpki: spki),
            "other words"
        )

        var tampered = [UInt8](Data.decodingBase64URLNoPad(proof.signature)!)
        tampered[tampered.count - 1] ^= 0x21
        let flipped = StepUpProof(keyId: proof.keyId, signature: StepUpChallenge.base64URLNoPad(Data(tampered)))
        #expect(!StepUpVerifier.verify(flipped, against: signed, publicKeySpki: spki))
        #expect(!StepUpVerifier.verify(StepUpProof(keyId: proof.keyId, signature: "%%%not-base64%%%"), against: signed, publicKeySpki: spki))

        // Signature from a different keypair fails against the registered SPKI.
        let rogue = BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "key-1"))
        let rogueProof = try await rogue.sign(signed, localizedReason: "Approve")
        #expect(!StepUpVerifier.verify(rogueProof, against: signed, publicKeySpki: spki))
    }

    @Test("A JDK SHA256withECDSA signature over the server's text verifies here, and what is signed here verifies by the JDK's rule")
    func jdkVector() async throws {
        // JDK 17 signed `stepUpText("dev_1", "ap-1", "allow:once")`; the server's own test text.
        let allowOnce = try challenge()
        let jdkProof = StepUpProof(keyId: "jdk", signature: JdkSignature.allowOnce)
        #expect(StepUpVerifier.verify(jdkProof, against: allowOnce, publicKeySpki: JdkSignature.spki))
        #expect(!StepUpVerifier.verify(jdkProof, against: try challenge(itemId: "ap-2"), publicKeySpki: JdkSignature.spki))

        // JDK 17 signed the saved secret's text (`sha256("hello")` as its detail).
        let save = try StepUpChallenge.secret(deviceId: "dev_1", itemId: "secret:GITHUB_TOKEN", value: "hello")
        #expect(StepUpVerifier.verify(StepUpProof(keyId: "jdk", signature: JdkSignature.save), against: save, publicKeySpki: JdkSignature.spki))
        #expect(!StepUpVerifier.verify(StepUpProof(keyId: "jdk", signature: JdkSignature.save), against: try challenge(), publicKeySpki: JdkSignature.spki))

        // The other way round: a key pair JDK made signs here, and the JDK's public key accepts it —
        // the check JDK `SHA256withECDSA` makes; run outside the test it answers `true` to this
        // signature and `false` to the same proof over another device's text.
        let signer = BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "jdk-1", privateKey: JdkKey.privateKey))
        let session = try StepUpChallenge.approval(deviceId: "dev_1", approvalId: "ap-1", scope: .session)
        let ours = try await signer.sign(session, localizedReason: "Approve")
        let signature = try P256.Signing.ECDSASignature(derRepresentation: Data.decodingBase64URLNoPad(ours.signature)!)
        let jdkPublic = JdkKey.publicKey
        #expect(jdkPublic.isValidSignature(signature, for: session.canonicalPayload))
        let otherDevice = try StepUpChallenge.approval(deviceId: "dev_2", approvalId: "ap-1", scope: .session)
        #expect(!jdkPublic.isValidSignature(signature, for: otherDevice.canonicalPayload))
    }

    @Test("A dismissed biometric prompt returns a clear error and sends no network request")
    func cancelledBiometricSendsNothing() async throws {
        let cancelled = InMemoryStepUpKeyProvider { _ in throw StepUpError.cancelled }
        let transport = RecordingTransport()
        let submitter = StepUpApprovalSubmitter(signer: BiometricStepUpSigner(provider: cancelled))

        await #expect(throws: StepUpError.cancelled) {
            try await submitter.submit(
                deviceId: "dev_1",
                approvalId: "APR-1",
                decision: .allow,
                scope: .once,
                transport: transport,
                localizedReason: "Approve"
            )
        }
        #expect(transport.requests.isEmpty)
    }

    @Test("A successful step-up posts the contract's ApprovalDecision: the verdict, the capped scope, and the proof")
    func successfulStepUpSubmitsProof() async throws {
        let transport = RecordingTransport()
        let submitter = StepUpApprovalSubmitter(signer: BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "key-9")))
        let spki = try submitter.signer.publicKeySpki()

        let response = try await submitter.submit(
            deviceId: "dev_1",
            approvalId: "APR-1",
            decision: .allow,
            scope: .session,
            transport: transport,
            localizedReason: "Approve"
        )

        #expect(response.statusCode == 200)
        let request = try #require(transport.requests.first)
        #expect(request.method == "POST")
        #expect(request.path == "/api/v1/approvals/APR-1")
        #expect(request.headers["content-type"] == "application/json")
        #expect(request.idempotencyKey?.isEmpty == false)

        let rawBody = try #require(request.body)
        let body = try JSONDecoder().decode(ApprovalDecision.self, from: rawBody)
        #expect(body.decision == .allow)
        #expect(body.scope == .session)
        #expect(body.reason == nil)
        let proof = try #require(body.stepUp)
        #expect(proof.keyId == "key-9")
        // What the server checks: this device, this approval, `allow:session`.
        #expect(StepUpVerifier.verify(proof, against: try StepUpChallenge.approval(deviceId: "dev_1", approvalId: "APR-1", scope: .session), publicKeySpki: spki))
        #expect(!StepUpVerifier.verify(proof, against: try StepUpChallenge.approval(deviceId: "dev_1", approvalId: "APR-1", scope: .once), publicKeySpki: spki))

        // `ApprovalDecision` carries these and nothing else: the server refuses what it does not name.
        let object = try #require(JSONSerialization.jsonObject(with: rawBody) as? [String: Any])
        #expect(Set(object.keys) == ["decision", "scope", "stepUp"])
        let proofObject = try #require(object["stepUp"] as? [String: Any])
        #expect(Set(proofObject.keys) == ["keyId", "signature"])

        // An id with a colon is written into the path encoded, as the server's own tests write theirs.
        _ = try await submitter.submit(deviceId: "dev_1", approvalId: "approval:ap:1", decision: .allow, transport: transport, localizedReason: "Approve")
        #expect(transport.requests.last?.path == "/api/v1/approvals/approval%3Aap%3A1")
    }

    @Test("Refusing an approval carries no proof, and no scope")
    func refusingCarriesNoProof() async throws {
        let transport = RecordingTransport()
        let gateNeverRuns = InMemoryStepUpKeyProvider { _ in
            Issue.record("Refusing never unlocks the key")
            throw StepUpError.cancelled
        }
        let submitter = StepUpApprovalSubmitter(signer: BiometricStepUpSigner(provider: gateNeverRuns))

        _ = try await submitter.submit(deviceId: "dev_1", approvalId: "APR-1", decision: .deny, reason: "Not today", transport: transport, localizedReason: "Approve")

        let request = try #require(transport.requests.first)
        #expect(transport.requests.count == 1)
        let rawBody = try #require(request.body)
        let body = try JSONDecoder().decode(ApprovalDecision.self, from: rawBody)
        #expect(body.decision == .deny)
        #expect(body.scope == nil)
        #expect(body.stepUp == nil)
        #expect(body.reason == "Not today")
        let object = try JSONSerialization.jsonObject(with: rawBody) as? [String: Any]
        #expect(object.map { Set($0.keys) } == ["decision", "reason"])
    }

    @Test("The inbox answers that need a proof bind the item, and the words where there are words")
    func inboxAnswerProofs() async throws {
        let signer = BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "key-inbox"))
        let spki = try signer.publicKeySpki()

        let approve = try await InboxStepUp.proof(for: .approve, deviceId: "dev_1", itemId: "outbox:dr-1", signer: signer, localizedReason: "Send?")
        #expect(StepUpVerifier.verify(approve, against: try StepUpChallenge.draftApproval(deviceId: "dev_1", itemId: "outbox:dr-1"), publicKeySpki: spki))

        let words = "2.3.1 is out instead"
        let edit = try await InboxStepUp.proof(for: .edit, deviceId: "dev_1", itemId: "outbox:dr-1", words: words, signer: signer, localizedReason: "Send?")
        #expect(StepUpVerifier.verify(edit, against: try StepUpChallenge.draftEdit(deviceId: "dev_1", itemId: "outbox:dr-1", words: words), publicKeySpki: spki))
        #expect(!StepUpVerifier.verify(edit, against: try StepUpChallenge.draftEdit(deviceId: "dev_1", itemId: "outbox:dr-1", words: "something else"), publicKeySpki: spki))

        let save = try await InboxStepUp.proof(for: .save, deviceId: "dev_1", itemId: "secret:GITHUB_TOKEN", words: "ghp_example", signer: signer, localizedReason: "Save?")
        #expect(StepUpVerifier.verify(save, against: try StepUpChallenge.secret(deviceId: "dev_1", itemId: "secret:GITHUB_TOKEN", value: "ghp_example"), publicKeySpki: spki))

        // Refusing or answering never needs one: asking is refused before anything is unlocked.
        await #expect(throws: StepUpError.invalidChallenge("action")) {
            try await InboxStepUp.proof(for: .reject, deviceId: "dev_1", itemId: "outbox:dr-1", signer: signer, localizedReason: "No")
        }

        // An edit or a save with no words is refused the same way, before the key is unlocked: a
        // proof over the digest of "" would stand for nothing the person meant to send.
        let unlocks = Calls()
        let counted = BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider { _ in unlocks.record("unlocked") })
        await #expect(throws: StepUpError.invalidChallenge("words")) {
            try await InboxStepUp.proof(for: .edit, deviceId: "dev_1", itemId: "outbox:dr-1", signer: counted, localizedReason: "Send?")
        }
        await #expect(throws: StepUpError.invalidChallenge("words")) {
            try await InboxStepUp.proof(for: .save, deviceId: "dev_1", itemId: "secret:GITHUB_TOKEN", signer: counted, localizedReason: "Save?")
        }
        #expect(unlocks.reasons.isEmpty)

        // The bodies are the contract's.
        let withSecret = try JSONSerialization.jsonObject(with: JSONEncoder().encode(InboxAnswer(action: .save, value: "v", stepUp: save))) as? [String: Any]
        #expect(withSecret.map { Set($0.keys) } == ["action", "value", "stepUp"])
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(InboxAnswer(action: .answer, text: "yes"))) as? [String: Any]
        #expect(plain.map { Set($0.keys) } == ["action", "text"])
        #expect(InboxAction.keepOpen.rawValue == "keep-open")
        #expect(InboxAction.putOff.rawValue == "put-off")
    }

    @Test("A changed biometry set invalidates the key until it is rotated and re-registered")
    func biometryChangeRequiresRotation() async throws {
        let provider = InMemoryStepUpKeyProvider(keyId: "old")
        let signer = BiometricStepUpSigner(provider: provider)
        let oldSpki = try signer.publicKeySpki()
        provider.invalidate()

        await #expect(throws: StepUpError.biometryChanged) {
            try await signer.sign(try challenge(), localizedReason: "Approve")
        }

        let newSpki = try signer.rotateKey()
        #expect(newSpki != oldSpki)
        #expect(signer.keyId != "old")
        let proof = try await signer.sign(try challenge(), localizedReason: "Approve")
        #expect(StepUpVerifier.verify(proof, against: try challenge(), publicKeySpki: newSpki))
        #expect(!StepUpVerifier.verify(proof, against: try challenge(), publicKeySpki: oldSpki))
    }

    @Test("The biometric gate runs before every signature")
    func biometricGateRunsBeforeEachSignature() async throws {
        let calls = Calls()
        let provider = InMemoryStepUpKeyProvider { reason in
            calls.record(reason)
        }
        let signer = BiometricStepUpSigner(provider: provider)
        _ = try await signer.sign(try challenge(), localizedReason: "first")
        _ = try await signer.sign(try challenge(), localizedReason: "second")
        #expect(calls.reasons == ["first", "second"])
    }

    @Test("Empty fields and line-breaking values are rejected")
    func invalidChallengesRejected() {
        #expect(throws: StepUpError.invalidChallenge("deviceId")) {
            try StepUpChallenge(deviceId: "", itemId: "ap-1", decision: "allow:once")
        }
        #expect(throws: StepUpError.invalidChallenge("itemId")) {
            try StepUpChallenge(deviceId: "dev_1", itemId: "", decision: "allow:once")
        }
        #expect(throws: StepUpError.invalidChallenge("decision")) {
            try StepUpChallenge(deviceId: "dev_1", itemId: "ap-1", decision: "")
        }
        // A line break would let a value pass for two lines of the server's text.
        #expect(throws: StepUpError.invalidChallenge("itemId")) {
            try StepUpChallenge(deviceId: "dev_1", itemId: "ap-1\nallow:session", decision: "allow:once")
        }
        #expect(throws: StepUpError.invalidChallenge("detail")) {
            try StepUpChallenge(deviceId: "dev_1", itemId: "ap-1", decision: "edit", detail: "-\nx")
        }
    }

    @Test("Public key exports as SPKI DER and JWK")
    func publicKeyExports() throws {
        let signer = BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider())
        let spki = try signer.publicKeySpki()

        #expect(spki.count == 91)
        let expectedHeader: [UInt8] = [
            0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
            0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00,
        ]
        #expect([UInt8](spki.prefix(26)) == expectedHeader)
        #expect(spki[26] == 0x04)
        let jwkData = try StepUpVerifier.publicKeyJWK(for: try StepUpVerifier.publicKey(fromSpki: spki))
        let jwk = try JSONSerialization.jsonObject(with: jwkData) as? [String: String]
        #expect(jwk?["kty"] == "EC")
        #expect(jwk?["crv"] == "P-256")
        #expect(jwk?["x"]?.count == 43)
        #expect(jwk?["y"]?.count == 43)
    }

    @Test("StepUpProof JSON is keyId and signature, whatever else it knows")
    func proofJSONIsTwoFields() async throws {
        let signer = BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "test-key-1"))
        var proof = try await signer.sign(try challenge(), localizedReason: "Approve")
        proof.assuranceLevel = .deviceCredential
        proof.challengeConfirmationCode = "42"
        let json = try JSONEncoder().encode(proof)

        let object = try JSONSerialization.jsonObject(with: json) as? [String: String]
        #expect(object.map { Set($0.keys) } == ["keyId", "signature"])
        #expect(object?["keyId"] == "test-key-1")
        #expect(object?["signature"] == proof.signature)
        let decoded = try JSONDecoder().decode(StepUpProof.self, from: json)
        #expect(decoded.keyId == proof.keyId)
        #expect(decoded.signature == proof.signature)
        #expect(decoded.assuranceLevel == nil, "what stays on the phone does not come back from the wire")
    }
}

private final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var reasons: [String] {
        lock.withLock { recorded }
    }

    func record(_ reason: String) {
        lock.withLock { recorded.append(reason) }
    }
}
