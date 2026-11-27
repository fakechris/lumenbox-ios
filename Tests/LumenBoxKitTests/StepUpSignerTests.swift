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

@Suite("Secure Enclave biometric step-up signer")
struct StepUpSignerTests {
    private func challenge(
        approvalId: String = "APR-123",
        decision: String = "approve",
        timestamp: Int64 = 1_742_000_000,
        nonceSeed: UInt8 = 0
    ) throws -> StepUpChallenge {
        try StepUpChallenge(
            approvalId: approvalId,
            decision: decision,
            timestampEpochSeconds: timestamp,
            nonce: Data((0..<16).map { UInt8(truncatingIfNeeded: Int($0 &+ nonceSeed)) })
        )
    }

    @Test("Legitimate signature verifies with the server-equivalent ECDSA P-256 check")
    func legitimateSignatureVerifies() async throws {
        let signer = BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "test-key-1"))
        let challenge = try challenge()
        let spki = try signer.publicKeySpki()

        let proof = try await signer.sign(challenge, localizedReason: "Approve this request")

        #expect(proof.keyId == "test-key-1")
        #expect(proof.approvalId == "APR-123")
        #expect(proof.decision == "approve")
        #expect(StepUpVerifier.verify(proof, against: challenge, publicKeySpki: spki))
        // The signature is DER ECDSA in unpadded base64url.
        #expect(!proof.signatureBase64Url.contains("="))
        #expect(proof.signatureBase64Url.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
    }

    @Test("Tampering with approvalId, decision, or the signature fails verification (replay refused)")
    func tamperAndReplayRejected() async throws {
        let provider = InMemoryStepUpKeyProvider()
        let signer = BiometricStepUpSigner(provider: provider)
        let signed = try challenge()
        let proof = try await signer.sign(signed, localizedReason: "Approve")
        let spki = try signer.publicKeySpki()

        #expect(!StepUpVerifier.verify(proof, against: try challenge(approvalId: "APR-999"), publicKeySpki: spki))
        #expect(!StepUpVerifier.verify(proof, against: try challenge(decision: "reject"), publicKeySpki: spki))
        #expect(!StepUpVerifier.verify(proof, against: try challenge(nonceSeed: 1), publicKeySpki: spki))
        #expect(!StepUpVerifier.verify(proof, against: try challenge(timestamp: 1), publicKeySpki: spki))

        var tampered = [UInt8](Data.decodingBase64URLNoPad(proof.signatureBase64Url)!)
        tampered[tampered.count - 1] ^= 0x21
        let flipped = StepUpProof(
            keyId: proof.keyId,
            approvalId: proof.approvalId,
            decision: proof.decision,
            signatureBase64Url: StepUpChallenge.base64URLNoPad(Data(tampered))
        )
        #expect(!StepUpVerifier.verify(flipped, against: signed, publicKeySpki: spki))
    }

    @Test("Canonical payload is the cross-platform wire format and a JDK SHA256withECDSA signature verifies")
    func canonicalPayloadMatchesJDKVector() throws {
        let challenge = try challenge()
        #expect(
            String(decoding: challenge.canonicalPayload, as: UTF8.self) ==
                "lumenbox-stepup/1\nAPR-123\napprove\n1742000000\nAAECAwQFBgcICQoLDA0ODw"
        )
        // Produced by JDK 17 `Signature.getInstance("SHA256withECDSA")` over the payload above.
        let jdkPublic = try P256.Signing.PublicKey(
            derRepresentation: Data(base64Encoded: "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEh/bnGlw7nvpA3mhYgq6hQe/G8eEy5nevbaGrnDhyH1chRipJ68NHZc36IIqwLIod5OXKj1p9Q1cS8a467SaH2Q==")!
        )
        let jdkSignature = try P256.Signing.ECDSASignature(
            derRepresentation: Data.decodingBase64URLNoPad(
                "MEYCIQCJuWTH-Vyg__uEFVohZcW3Yv0f4xhhp4FjnGxHJeqziAIhAN4dL9k8nnVtC2GA09r2obGKlN4el4wxBBWeKKfHDcn7"
            )!
        )
        #expect(jdkPublic.isValidSignature(jdkSignature, for: challenge.canonicalPayload))

        // The same proof also verifies through the StepUpVerifier path used by the app.
        let jdkProof = StepUpProof(
            keyId: "jdk",
            approvalId: "APR-123",
            decision: "approve",
            signatureBase64Url: "MEYCIQCJuWTH-Vyg__uEFVohZcW3Yv0f4xhhp4FjnGxHJeqziAIhAN4dL9k8nnVtC2GA09r2obGKlN4el4wxBBWeKKfHDcn7"
        )
        #expect(StepUpVerifier.verify(jdkProof, against: challenge, publicKeySpki: jdkPublic.derRepresentation))
    }

    @Test("A dismissed biometric prompt returns a clear error and sends no network request")
    func cancelledBiometricSendsNothing() async throws {
        let cancelled = InMemoryStepUpKeyProvider { _ in throw StepUpError.cancelled }
        let transport = RecordingTransport()
        let submitter = StepUpApprovalSubmitter(signer: BiometricStepUpSigner(provider: cancelled), now: { 1_742_000_000 })

        await #expect(throws: StepUpError.cancelled) {
            try await submitter.submit(
                approvalId: "APR-1",
                decision: "approve",
                scope: .once,
                transport: transport,
                localizedReason: "Approve"
            )
        }
        #expect(transport.requests.isEmpty)
    }

    @Test("A successful step-up submits the proof with the decision and capped scope")
    func successfulStepUpSubmitsProof() async throws {
        let transport = RecordingTransport()
        let submitter = StepUpApprovalSubmitter(
            signer: BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "key-9")),
            now: { 1_742_000_000 }
        )

        let response = try await submitter.submit(
            approvalId: "APR-1",
            decision: "approve",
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
        let body = try JSONDecoder().decode(StepUpApprovalRequest.self, from: try #require(request.body))
        #expect(body.decision == "approve")
        #expect(body.scope == .session)
        #expect(body.stepUpProof.keyId == "key-9")
        #expect(body.stepUpProof.approvalId == "APR-1")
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

    @Test("Weak nonces, empty fields, and line-breaking identifiers are rejected")
    func invalidChallengesRejected() {
        #expect(throws: StepUpError.self) {
            try StepUpChallenge(approvalId: "APR-1", decision: "approve", timestampEpochSeconds: 1, nonce: Data(repeating: 1, count: 8))
        }
        #expect(throws: StepUpError.self) {
            try StepUpChallenge(approvalId: "", decision: "approve", timestampEpochSeconds: 1, nonce: Data(repeating: 1, count: 16))
        }
        #expect(throws: StepUpError.self) {
            try StepUpChallenge(approvalId: "APR\n1", decision: "approve", timestampEpochSeconds: 1, nonce: Data(repeating: 1, count: 16))
        }
        #expect(throws: StepUpError.self) {
            try StepUpChallenge(approvalId: "APR-1", decision: "", timestampEpochSeconds: 1, nonce: Data(repeating: 1, count: 16))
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
        let jwk = try #require(JSONSerialization.jsonObject(with: jwkData) as? [String: String])
        #expect(jwk["kty"] == "EC")
        #expect(jwk["crv"] == "P-256")
        #expect(jwk["x"]?.count == 43)
        #expect(jwk["y"]?.count == 43)
    }

    @Test("StepUpProof JSON keys match the Android contract")
    func proofJSONKeysMatchAndroid() async throws {
        let signer = BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "test-key-1"))
        let proof = try await signer.sign(try challenge(), localizedReason: "Approve")
        let json = try JSONEncoder().encode(proof)

        let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: String])
        #expect(Set(object.keys) == ["keyId", "approvalId", "decision", "signatureBase64Url"])
        #expect(object["keyId"] == "test-key-1")
        #expect(object["approvalId"] == "APR-123")
        #expect(object["decision"] == "approve")
        #expect(object["signatureBase64Url"] == proof.signatureBase64Url)
        #expect(try JSONDecoder().decode(StepUpProof.self, from: json) == proof)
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
