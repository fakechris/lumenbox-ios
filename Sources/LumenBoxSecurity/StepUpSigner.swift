import CryptoKit
import Foundation
import LumenBoxContract
import Security

/// Errors surfaced while producing a biometric step-up proof (`docs/106 §4.2`, `docs/110 §4.4`).
public enum StepUpError: Error, Sendable, Equatable {
    /// The user dismissed the Face ID / Touch ID prompt; no proof was produced.
    case cancelled
    /// The enrolled biometry set changed since the key was created (`.biometryCurrentSet`):
    /// rotate the key and re-register its public key before the next high-risk approval.
    case biometryChanged
    /// Biometry is unavailable, unenrolled, or locked out on this device.
    case biometryUnavailable(String)
    /// No step-up key exists for this installation yet.
    case keyMissing
    /// The produced signature failed the on-device self-check against the public key.
    case signatureInvalid
    /// The challenge is malformed: an empty field, or one that would break a line of the text.
    case invalidChallenge(String)
}

/// One decision with an outside effect, answered from this phone (`docs/106 §4.2`, `docs/110
/// §4.4`): a `stepUpRequired: true` item is signed by a biometric-gated hardware key. What is signed
/// is the server's own text (`src/web/client-api/step-up.ts`, `stepUpText`):
///
///     lumenbox-step-up/1\n<deviceId>\n<item id>\n<decision>\n<detail>
///
/// this device, this item, this answer, and — for an edited draft or a saved secret — the SHA-256
/// of the words. An item is answered once on the server, so a proof cannot be used twice; what the
/// text binds is the answer itself, not a clock or a nonce.
public struct StepUpChallenge: Sendable, Equatable, Hashable {
    /// Domain separator shared by iOS and Android; neither platform may change the wire format.
    public static let canonicalPrefix = "lumenbox-step-up/1"
    /// `detail` when the answer has no words of its own to bind.
    public static let defaultDetail = "-"

    /// The device credential's id: the `deviceId` the sign-in (or the pairing) answered with.
    public let deviceId: String
    /// The approval's id for `POST /approvals/{id}`; the inbox item's id for `POST /inbox/{id}/answer`.
    public let itemId: String
    /// `allow:once`, `allow:session`, `deny`; or the inbox `action` that needs a proof: `approve`, `edit`, `save`.
    public let decision: String
    /// `-`, or the SHA-256 of the words an edit sends or a secret saves ([wordsDigest]).
    public let detail: String

    public init(deviceId: String, itemId: String, decision: String, detail: String = StepUpChallenge.defaultDetail) throws {
        for (name, value) in [("deviceId", deviceId), ("itemId", itemId), ("decision", decision), ("detail", detail)] {
            // A line break would let a value pass for two lines of the server's text.
            guard !value.isEmpty, !value.contains(where: \.isAsciiControl) else {
                throw StepUpError.invalidChallenge(name)
            }
        }
        self.deviceId = deviceId
        self.itemId = itemId
        self.decision = decision
        self.detail = detail
    }

    /// Canonical signing payload, byte for byte the server's `stepUpText`: five UTF-8 lines joined
    /// by `\n` with no trailing newline. Mirrors `StepUpChallenge.canonicalPayload()` in
    /// `lumenbox-android` `:core`.
    public var canonicalPayload: Data {
        Data(Self.stepUpText(deviceId: deviceId, itemId: itemId, decision: decision, detail: detail).utf8)
    }

    /// The server's text, as `stepUpText` in `src/web/client-api/step-up.ts` writes it.
    public static func stepUpText(deviceId: String, itemId: String, decision: String, detail: String = defaultDetail) -> String {
        [canonicalPrefix, deviceId, itemId, decision, detail].joined(separator: "\n")
    }

    /// The SHA-256 of some words, base64url without padding: the server's `wordsDigest`, and the
    /// `detail` of an edited draft's or a saved secret's proof.
    public static func wordsDigest(_ words: String) -> String {
        base64URLNoPad(Data(SHA256.hash(data: Data(words.utf8))))
    }

    /// `decision` for allowing an approval: `allow:<scope>`.
    public static func allowDecision(_ scope: ApprovalGrantScope) -> String {
        "allow:\(scope.rawValue)"
    }

    /// Allowing an approval at `POST /api/v1/approvals/{id}`.
    public static func approval(deviceId: String, approvalId: String, scope: ApprovalGrantScope) throws -> StepUpChallenge {
        try StepUpChallenge(deviceId: deviceId, itemId: approvalId, decision: allowDecision(scope))
    }

    /// Approving a draft as it stands (`InboxAnswer { action: approve }`).
    public static func draftApproval(deviceId: String, itemId: String) throws -> StepUpChallenge {
        try StepUpChallenge(deviceId: deviceId, itemId: itemId, decision: "approve")
    }

    /// Sending other words in a draft's place (`InboxAnswer { action: edit, body }`).
    public static func draftEdit(deviceId: String, itemId: String, words: String) throws -> StepUpChallenge {
        try StepUpChallenge(deviceId: deviceId, itemId: itemId, decision: "edit", detail: wordsDigest(words))
    }

    /// Saving a secret (`InboxAnswer { action: save, value }`): a planted value is an effect, so the
    /// proof covers the value itself.
    public static func secret(deviceId: String, itemId: String, value: String) throws -> StepUpChallenge {
        try StepUpChallenge(deviceId: deviceId, itemId: itemId, decision: "save", detail: wordsDigest(value))
    }

    static func base64URLNoPad(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private extension Character {
    /// ASCII control characters that would break the line-oriented canonical payload.
    var isAsciiControl: Bool {
        guard let scalar = unicodeScalars.first else { return false }
        return scalar.value < 0x20 || scalar.value == 0x7f
    }
}

/// Injectable hardware-backed step-up key (`docs/110 §4.4`). Production wires the Secure Enclave
/// provider (or the Keychain-protected fallback); unit tests inject an in-memory P-256 provider
/// with a simulated biometric gate.
public protocol HardwareStepUpKeyProvider: Sendable {
    /// Stable identifier of the current key, echoed in `StepUpProof.keyId`.
    var keyId: String { get }

    /// X.509 `SubjectPublicKeyInfo` DER of the current ECDSA P-256 public key, for device-credential
    /// registration.
    func publicKeySpki() throws -> Data

    /// Produces a DER-encoded ECDSA signature over `payload` after a fresh biometric unlock.
    /// Throws `StepUpError.cancelled` when the user dismisses the prompt and
    /// `StepUpError.biometryChanged` when the stored key was invalidated.
    func sign(_ payload: Data, localizedReason: String) async throws -> Data

    /// Generates a fresh key pair and returns the new SPKI public key to re-register.
    @discardableResult
    func rotateKey() throws -> Data
}

/// What a high-risk approval needs from its signer, so UI and network code stay testable.
public protocol StepUpSigning: Sendable {
    var keyId: String { get }
    func publicKeySpki() throws -> Data
    func sign(_ challenge: StepUpChallenge, localizedReason: String) async throws -> StepUpProof
    /// Rotates the key and returns the new SPKI public key to re-register.
    @discardableResult
    func rotateKey() throws -> Data
}

/// In-memory P-256 provider for tests, previews, and the no-hardware fallback path.
/// `biometricGate` runs before every signature: make it throw `StepUpError.cancelled` to simulate a
/// dismissed prompt. `invalidate()` simulates a changed biometry set until `rotateKey()`.
public final class InMemoryStepUpKeyProvider: HardwareStepUpKeyProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let biometricGate: @Sendable (_ reason: String) async throws -> Void
    private var privateKey: P256.Signing.PrivateKey
    private var keyIdValue: String
    private var invalidated = false

    public init(
        keyId: String = "p256-\(UUID().uuidString.lowercased())",
        privateKey: P256.Signing.PrivateKey = P256.Signing.PrivateKey(),
        biometricGate: @escaping @Sendable (_ reason: String) async throws -> Void = { _ in }
    ) {
        self.keyIdValue = keyId
        self.privateKey = privateKey
        self.biometricGate = biometricGate
    }

    public var keyId: String {
        lock.withLock { keyIdValue }
    }

    /// Marks the key as invalidated by a biometry-set change, like `.biometryCurrentSet` on device.
    public func invalidate() {
        lock.withLock { invalidated = true }
    }

    public func publicKeySpki() throws -> Data {
        StepUpVerifier.spkiDER(for: lock.withLock { privateKey }.publicKey)
    }

    public func sign(_ payload: Data, localizedReason: String) async throws -> Data {
        if lock.withLock({ invalidated }) { throw StepUpError.biometryChanged }
        try await biometricGate(localizedReason)
        let key = lock.withLock { privateKey }
        return try key.signature(for: payload).derRepresentation
    }

    @discardableResult
    public func rotateKey() throws -> Data {
        let key: P256.Signing.PrivateKey = lock.withLock {
            privateKey = P256.Signing.PrivateKey()
            keyIdValue = "p256-\(UUID().uuidString.lowercased())"
            invalidated = false
            return privateKey
        }
        return StepUpVerifier.spkiDER(for: key.publicKey)
    }
}

/// Produces `StepUpProof`s with a hardware key provider and self-checks every signature before
/// it leaves the device.
public final class BiometricStepUpSigner: StepUpSigning, Sendable {
    private let provider: any HardwareStepUpKeyProvider

    public init(provider: any HardwareStepUpKeyProvider) {
        self.provider = provider
    }

    public var keyId: String { provider.keyId }

    public func publicKeySpki() throws -> Data {
        try provider.publicKeySpki()
    }

    public func sign(_ challenge: StepUpChallenge, localizedReason: String) async throws -> StepUpProof {
        let der = try await provider.sign(challenge.canonicalPayload, localizedReason: localizedReason)
        let proof = StepUpProof(keyId: provider.keyId, signature: StepUpChallenge.base64URLNoPad(der))
        guard StepUpVerifier.verify(proof, against: challenge, publicKeySpki: try provider.publicKeySpki()) else {
            throw StepUpError.signatureInvalid
        }
        return proof
    }

    /// After `StepUpError.biometryChanged`: creates a fresh key pair. The returned SPKI must be
    /// re-registered with the server before the next `stepUpRequired` approval.
    @discardableResult
    public func rotateKey() throws -> Data {
        try provider.rotateKey()
        return try provider.publicKeySpki()
    }
}

/// Server-equivalent ECDSA P-256 verification (OpenSSL `SHA256withECDSA`, DER `dsaEncoding`).
public enum StepUpVerifier {
    public static func spkiDER(for publicKey: P256.Signing.PublicKey) -> Data {
        publicKey.derRepresentation
    }

    public static func publicKey(fromSpki der: Data) throws -> P256.Signing.PublicKey {
        do {
            return try P256.Signing.PublicKey(derRepresentation: der)
        } catch {
            throw StepUpError.invalidChallenge("publicKeySpki")
        }
    }

    /// Uncompressed EC point `04 || X || Y` (65 bytes), the tail of every SPKI encoding.
    public static func uncompressedPoint(for publicKey: P256.Signing.PublicKey) -> Data {
        publicKey.x963Representation
    }

    /// RFC 7517 JWK for the same key (`kty: EC`, `crv: P-256`, unpadded base64url `x` / `y`).
    public static func publicKeyJWK(for publicKey: P256.Signing.PublicKey) throws -> Data {
        let point = uncompressedPoint(for: publicKey)
        let jwk: [String: String] = [
            "kty": "EC",
            "crv": "P-256",
            "x": StepUpChallenge.base64URLNoPad(point.subdata(in: 1..<33)),
            "y": StepUpChallenge.base64URLNoPad(point.subdata(in: 33..<65)),
        ]
        return try JSONSerialization.data(withJSONObject: jwk, options: [.sortedKeys])
    }

    /// True when the proof is the key's signature over the challenge's text, as the server's
    /// `verifyStepUp` sees it, and the two-digit confirmation code is the challenge's when the key
    /// was unlocked that way (the server is not told how; this is the app's own check).
    public static func verify(_ proof: StepUpProof, against challenge: StepUpChallenge, publicKeySpki: Data) -> Bool {
        guard !proof.keyId.isEmpty,
            let signatureData = Data.decodingBase64URLNoPad(proof.signature),
            let publicKey = try? publicKey(fromSpki: publicKeySpki),
            let signature = signature(from: signatureData)
        else { return false }
        if proof.assuranceLevel == .appExplicitChallenge,
            proof.challengeConfirmationCode != challenge.expectedExplicitConfirmationCode
        {
            return false
        }
        return publicKey.isValidSignature(signature, for: challenge.canonicalPayload)
    }

    /// DER, or raw `r||s` (64 bytes): both are what the server's `verifyStepUp` takes, by length.
    static func signature(from data: Data) -> P256.Signing.ECDSASignature? {
        data.count == 64 ? try? P256.Signing.ECDSASignature(rawRepresentation: data)
            : try? P256.Signing.ECDSASignature(derRepresentation: data)
    }
}

extension Data {
    /// Strict unpadded base64url decoder (rejects `+`, `/`, and `=` so the wire format is canonical).
    static func decodingBase64URLNoPad(_ input: String) -> Data? {
        guard !input.isEmpty,
            input.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
            input.count % 4 != 1
        else { return nil }
        var base64 = input
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: base64)
    }
}
