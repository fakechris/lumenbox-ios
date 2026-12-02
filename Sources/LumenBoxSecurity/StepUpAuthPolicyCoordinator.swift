import CryptoKit
import Foundation
import LocalAuthentication
import LumenBoxContract
import LumenBoxStorage
import Security

// MARK: - Non-Biometric Three-Tier Step-Up Fallback Policy (`INV-2287`)

public enum PasscodeFallbackReason: String, Sendable, Equatable {
    case biometryNotEnrolled
    case biometryNotAvailable
    case biometryLockout
}

/// Detected authentication posture of the current iPhone / iPad (`INV-2287`).
public enum DeviceAuthCapability: Sendable, Equatable {
    /// Face ID / Touch ID / Optic ID is enrolled and immediately evaluable.
    case biometricAvailable
    /// Biometrics are unavailable, not enrolled, or temporarily locked out (`biometryLockout`),
    /// while a system Passcode is configured (`.deviceOwnerAuthentication` / `.userPresence`).
    case passcodeOnly(reason: PasscodeFallbackReason)
    /// Neither biometrics nor a system Passcode is configured on the device.
    case unsecured
}

public struct StepUpSecurityPolicy: Sendable, Equatable {
    /// Organisation servers default to requiring at least a system Passcode (`true`);
    /// personal Mac connections allow falling back to an explicit 2-digit confirmation challenge (`false`)
    /// when a development or spare device has no screen lock set.
    public let requireSystemScreenLock: Bool

    public init(requireSystemScreenLock: Bool) {
        self.requireSystemScreenLock = requireSystemScreenLock
    }

    public static let organisationDefault = StepUpSecurityPolicy(requireSystemScreenLock: true)
    public static let personalDefault = StepUpSecurityPolicy(requireSystemScreenLock: false)
}

public enum StepUpPolicyError: Error, Sendable, Equatable {
    /// Organisation policy requires a system Passcode or biometric lock; provides the exact
    /// iOS Settings path hint so the UI can guide the user immediately.
    case screenLockRequiredByPolicy(settingsNavigationHint: String)
    /// User entered a wrong 2-digit confirmation code during the unsecured personal-mode challenge.
    case explicitChallengeMismatch
}

extension StepUpChallenge {
    /// Deterministic 2-digit anti-mis-tap confirmation code (`10`–`99`) derived from SHA-256 of
    /// `canonicalPayload` for unsecured devices running in personal mode (`app_explicit_challenge`).
    public var expectedExplicitConfirmationCode: String {
        let digest = SHA256.hash(data: canonicalPayload)
        var iterator = digest.makeIterator()
        let hi = UInt16(iterator.next() ?? 0)
        let lo = UInt16(iterator.next() ?? 0)
        let code = Int(((hi << 8) | lo) % 90) + 10
        return String(format: "%02d", code)
    }
}

/// Injectable local-authentication gate so unit tests exercise Face ID, Passcode fallback,
/// `biometryLockout` mid-flight recovery, cancellation, and unsecured device states deterministically
/// without triggering real OS Touch ID / Face ID modal dialogs.
public protocol LocalAuthGateEvaluating: Sendable {
    func probeCapability() -> DeviceAuthCapability
    func authenticateBiometric(localizedReason: String) async throws -> LAContext?
    func authenticateDeviceOwnerPasscode(localizedReason: String) async throws -> LAContext?
}

/// Interactive anti-mis-tap challenge handler used ONLY when `DeviceAuthCapability == .unsecured`
/// and `policy.requireSystemScreenLock == false`.
public protocol ExplicitStepUpChallengePrompting: Sendable {
    func confirmExplicitChallenge(expectedCode: String, summary: String) async throws -> String
}

/// Production `LAContext` evaluator (`INV-2287`) probing `.deviceOwnerAuthenticationWithBiometrics`
/// first, falling back to `.deviceOwnerAuthentication` (iOS system Passcode), and reporting `.unsecured`
/// when `passcodeNotSet` holds. Returns the authenticated `LAContext` so Secure Enclave `.userPresence`
/// private keys unlock without popping a second OS prompt.
public struct SystemLocalAuthGateEvaluator: LocalAuthGateEvaluating {
    public static let settingsPasscodeHint = "Settings > Face ID & Passcode"

    public init() {}

    public func probeCapability() -> DeviceAuthCapability {
        let context = LAContext()
        var bioError: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &bioError) {
            return .biometricAvailable
        }
        var ownerError: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &ownerError) {
            let reason: PasscodeFallbackReason
            if let code = bioError.flatMap({ LAError.Code(rawValue: $0.code) }) {
                switch code {
                case .biometryLockout:
                    reason = .biometryLockout
                case .biometryNotEnrolled:
                    reason = .biometryNotEnrolled
                default:
                    reason = .biometryNotAvailable
                }
            } else {
                reason = .biometryNotAvailable
            }
            return .passcodeOnly(reason: reason)
        }
        return .unsecured
    }

    public func authenticateBiometric(localizedReason: String) async throws -> LAContext? {
        try await evaluate(policy: .deviceOwnerAuthenticationWithBiometrics, localizedReason: localizedReason)
    }

    public func authenticateDeviceOwnerPasscode(localizedReason: String) async throws -> LAContext? {
        try await evaluate(policy: .deviceOwnerAuthentication, localizedReason: localizedReason)
    }

    private func evaluate(policy: LAPolicy, localizedReason: String) async throws -> LAContext {
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        do {
            let ok = try await context.evaluatePolicy(policy, localizedReason: localizedReason)
            if !ok {
                throw StepUpError.biometryUnavailable("evaluatePolicy returned false")
            }
            return context
        } catch let laError as LAError {
            switch laError.code {
            case .userCancel, .appCancel, .systemCancel:
                throw StepUpError.cancelled
            case .passcodeNotSet:
                throw StepUpPolicyError.screenLockRequiredByPolicy(
                    settingsNavigationHint: Self.settingsPasscodeHint
                )
            default:
                throw StepUpError.biometryUnavailable(laError.localizedDescription)
            }
        } catch let stepErr as StepUpError {
            throw stepErr
        } catch let policyErr as StepUpPolicyError {
            throw policyErr
        } catch {
            throw StepUpError.biometryUnavailable(error.localizedDescription)
        }
    }
}

// MARK: - Pluggable Raw Key Store & `.userPresence` Secure Enclave Provider (`INV-2287`)

/// Raw key storage abstraction consumed by `StepUpAuthPolicyCoordinator` after policy gating
/// has already succeeded.
public protocol UserPresenceStepUpKeyStoring: Sendable {
    var keyId: String { get }
    /// Whether the stored key requires an authenticated `LAContext` to sign (e.g. a Secure Enclave
    /// `.userPresence` key created while a system passcode was set).
    var requiresDeviceAuthenticationToSign: Bool { get }
    func publicKeySpki() throws -> Data
    func signPreAuthenticated(_ payload: Data, authenticatedContext: LAContext?) throws -> Data
    @discardableResult
    func rotateKey() throws -> Data
}

public extension UserPresenceStepUpKeyStoring {
    var requiresDeviceAuthenticationToSign: Bool { false }
}

/// Deterministic in-memory P-256 key store for hermetic unit tests (never touches Secure Enclave
/// or OS Touch ID prompts on developer Macs / CI runners).
public final class InMemoryUserPresenceKeyStore: UserPresenceStepUpKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var privateKey: P256.Signing.PrivateKey
    private var keyIdValue: String

    public init(
        keyId: String = "up-mem-\(UUID().uuidString.lowercased())",
        privateKey: P256.Signing.PrivateKey = P256.Signing.PrivateKey()
    ) {
        self.keyIdValue = keyId
        self.privateKey = privateKey
    }

    public var keyId: String {
        lock.withLock { keyIdValue }
    }

    public func publicKeySpki() throws -> Data {
        StepUpVerifier.spkiDER(for: lock.withLock { privateKey }.publicKey)
    }

    public func signPreAuthenticated(_ payload: Data, authenticatedContext: LAContext?) throws -> Data {
        let key = lock.withLock { privateKey }
        return try key.signature(for: payload).derRepresentation
    }

    @discardableResult
    public func rotateKey() throws -> Data {
        let key: P256.Signing.PrivateKey = lock.withLock {
            privateKey = P256.Signing.PrivateKey()
            keyIdValue = "up-mem-\(UUID().uuidString.lowercased())"
            return privateKey
        }
        return StepUpVerifier.spkiDER(for: key.publicKey)
    }
}

/// Production Secure Enclave P-256 key provider bound to `.userPresence` (`SecAccessControlCreateWithFlags`),
/// allowing the exact same hardware-resident ECDSA P-256 key to be unlocked via Face ID / Touch ID
/// OR the iOS system Passcode when biometrics are not enrolled or temporarily locked out (`INV-2287`).
/// Passes the freshly evaluated `LAContext` into `SecureEnclave.P256.Signing.PrivateKey(dataRepresentation:authenticationContext:)`
/// so iOS unlocks the hardware key silently after the single biometric/Passcode prompt.
public final class UserPresenceStepUpKeyProvider: UserPresenceStepUpKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private let keychain: any KeychainStoreProtocol
    private let namespace: String
    private let enclaveAccount = "se-user-presence-p256"
    private let softwareAccount = "sw-fallback-p256"
    private let enclaveAvailable: Bool
    private let hasDevicePasscode: @Sendable () -> Bool

    public init(
        keychain: any KeychainStoreProtocol = SystemKeychainStore(),
        namespace: String = "stepup.user-presence",
        enclaveAvailable: Bool = SecureEnclave.isAvailable,
        hasDevicePasscode: @escaping @Sendable () -> Bool = {
            LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
        }
    ) {
        self.keychain = keychain
        self.namespace = namespace
        self.enclaveAvailable = enclaveAvailable
        self.hasDevicePasscode = hasDevicePasscode
    }

    public var keyId: String {
        guard let spki = try? publicKeySpki(), spki.count >= 65 else { return "unregistered" }
        return BiometricGate.keyId(prefix: "up-", point: spki.suffix(65))
    }

    public var requiresDeviceAuthenticationToSign: Bool {
        lock.withLock {
            (try? keychain.read(namespace: namespace, key: enclaveAccount)) != nil
        }
    }

    public func publicKeySpki() throws -> Data {
        try lock.withLock {
            // Once a key exists in either slot, keep using it so registration, verification, and
            // signing always address the exact same key until `rotateKey()` is called.
            if let rep = try keychain.read(namespace: namespace, key: enclaveAccount) {
                guard enclaveAvailable,
                      let seKey = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: rep) else {
                    throw StepUpError.biometryUnavailable("Secure Enclave step-up key is unavailable")
                }
                return StepUpVerifier.spkiDER(for: seKey.publicKey)
            }
            if let raw = try keychain.read(namespace: namespace, key: softwareAccount) {
                let swKey = try P256.Signing.PrivateKey(rawRepresentation: raw)
                return StepUpVerifier.spkiDER(for: swKey.publicKey)
            }
            // Only bind a brand-new key to Secure Enclave `.userPresence` when a device passcode
            // exists; an unsecured device uses the software slot so personal explicit-challenge
            // signing matches the registered public key.
            if enclaveAvailable, hasDevicePasscode(),
               let seKey = try createEnclaveKeyLocked(context: nil) {
                return StepUpVerifier.spkiDER(for: seKey.publicKey)
            }
            let swKey = try createSoftwareKeyLocked()
            return StepUpVerifier.spkiDER(for: swKey.publicKey)
        }
    }

    public func signPreAuthenticated(_ payload: Data, authenticatedContext: LAContext?) throws -> Data {
        try lock.withLock {
            if let rep = try keychain.read(namespace: namespace, key: enclaveAccount) {
                // Never fall back to a separate software key when the registered key lives in the
                // Secure Enclave; without an authenticated context the `.userPresence` key cannot sign.
                guard enclaveAvailable, let context = authenticatedContext else {
                    throw StepUpError.biometryUnavailable("Secure Enclave step-up key requires device authentication")
                }
                let seKey = try SecureEnclave.P256.Signing.PrivateKey(
                    dataRepresentation: rep,
                    authenticationContext: context
                )
                return try seKey.signature(for: payload).derRepresentation
            }
            if let raw = try keychain.read(namespace: namespace, key: softwareAccount) {
                let swKey = try P256.Signing.PrivateKey(rawRepresentation: raw)
                return try swKey.signature(for: payload).derRepresentation
            }
            if enclaveAvailable, let context = authenticatedContext, hasDevicePasscode(),
               let seKey = try createEnclaveKeyLocked(context: context) {
                return try seKey.signature(for: payload).derRepresentation
            }
            let swKey = try createSoftwareKeyLocked()
            return try swKey.signature(for: payload).derRepresentation
        }
    }

    @discardableResult
    public func rotateKey() throws -> Data {
        try lock.withLock {
            try keychain.deleteNamespace(namespace)
        }
        return try publicKeySpki()
    }

    private func createEnclaveKeyLocked(
        context: LAContext?
    ) throws -> SecureEnclave.P256.Signing.PrivateKey? {
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [.privateKeyUsage, .userPresence],
            &error
        ) else {
            return nil
        }
        guard let created = try? SecureEnclave.P256.Signing.PrivateKey(
            accessControl: access,
            authenticationContext: context
        ) else {
            return nil
        }
        try keychain.write(namespace: namespace, key: enclaveAccount, data: created.dataRepresentation)
        return created
    }

    private func createSoftwareKeyLocked() throws -> P256.Signing.PrivateKey {
        let created = P256.Signing.PrivateKey()
        try keychain.write(namespace: namespace, key: softwareAccount, data: created.rawRepresentation)
        return created
    }
}

// MARK: - Three-Tier StepUpAuthPolicyCoordinator (`INV-2287`)

/// Coordinates `StepUpProof` generation across all iOS device postures (`INV-2287`):
/// 1. `hardware_biometric`: Face ID / Touch ID primary unlock; if biometrics fail due to lockout or
///    sensor unavailability (never on explicit user cancel!), seamlessly transitions to system Passcode.
/// 2. `device_credential`: iOS system Passcode (`.deviceOwnerAuthentication` + `.userPresence`)
///    unlocking the registered key and reporting `assuranceLevel = "device_credential"`.
/// 3. `app_explicit_challenge`: When the device has no Passcode set (`unsecured`), organisation policy
///    (`requireSystemScreenLock == true`) blocks and guides the user to `Settings > Face ID & Passcode`,
///    while personal mode prompts for a 2-digit anti-mis-tap confirmation code and reports
///    `assuranceLevel = "app_explicit_challenge"`.
public final class StepUpAuthPolicyCoordinator: StepUpSigning, Sendable {
    private let keyStore: any UserPresenceStepUpKeyStoring
    private let authEvaluator: any LocalAuthGateEvaluating
    private let explicitPrompter: (any ExplicitStepUpChallengePrompting)?
    private let defaultPolicy: StepUpSecurityPolicy

    public init(
        keyStore: any UserPresenceStepUpKeyStoring = UserPresenceStepUpKeyProvider(),
        authEvaluator: any LocalAuthGateEvaluating = SystemLocalAuthGateEvaluator(),
        explicitPrompter: (any ExplicitStepUpChallengePrompting)? = nil,
        defaultPolicy: StepUpSecurityPolicy = .organisationDefault
    ) {
        self.keyStore = keyStore
        self.authEvaluator = authEvaluator
        self.explicitPrompter = explicitPrompter
        self.defaultPolicy = defaultPolicy
    }

    public var keyId: String { keyStore.keyId }

    public func publicKeySpki() throws -> Data {
        try keyStore.publicKeySpki()
    }

    @discardableResult
    public func rotateKey() throws -> Data {
        try keyStore.rotateKey()
    }

    public func sign(_ challenge: StepUpChallenge, localizedReason: String) async throws -> StepUpProof {
        try await sign(challenge, localizedReason: localizedReason, policy: defaultPolicy)
    }

    public func sign(
        _ challenge: StepUpChallenge,
        localizedReason: String,
        policy: StepUpSecurityPolicy
    ) async throws -> StepUpProof {
        _ = try keyStore.publicKeySpki()
        let capability = authEvaluator.probeCapability()

        switch capability {
        case .biometricAvailable:
            do {
                let authCtx = try await authEvaluator.authenticateBiometric(localizedReason: localizedReason)
                return try makeVerifiedProof(
                    challenge: challenge,
                    authenticatedContext: authCtx,
                    assurance: .hardwareBiometric,
                    confirmationCode: nil
                )
            } catch StepUpError.cancelled {
                // Explicit user cancel must never fall back to Passcode or issue network traffic.
                throw StepUpError.cancelled
            } catch StepUpError.biometryChanged {
                throw StepUpError.biometryChanged
            } catch {
                // Biometric lockout or sensor failure mid-attempt: fall back to system Passcode!
                let passCtx = try await authEvaluator.authenticateDeviceOwnerPasscode(localizedReason: localizedReason)
                return try makeVerifiedProof(
                    challenge: challenge,
                    authenticatedContext: passCtx,
                    assurance: .deviceCredential,
                    confirmationCode: nil
                )
            }

        case .passcodeOnly:
            let passCtx = try await authEvaluator.authenticateDeviceOwnerPasscode(localizedReason: localizedReason)
            return try makeVerifiedProof(
                challenge: challenge,
                authenticatedContext: passCtx,
                assurance: .deviceCredential,
                confirmationCode: nil
            )

        case .unsecured:
            if policy.requireSystemScreenLock {
                throw StepUpPolicyError.screenLockRequiredByPolicy(
                    settingsNavigationHint: SystemLocalAuthGateEvaluator.settingsPasscodeHint
                )
            }
            guard let prompter = explicitPrompter else {
                throw StepUpPolicyError.screenLockRequiredByPolicy(
                    settingsNavigationHint: SystemLocalAuthGateEvaluator.settingsPasscodeHint
                )
            }
            if keyStore.requiresDeviceAuthenticationToSign {
                throw StepUpError.biometryUnavailable("Secure Enclave step-up key requires device authentication")
            }
            let expected = challenge.expectedExplicitConfirmationCode
            let entered = try await prompter.confirmExplicitChallenge(
                expectedCode: expected,
                summary: localizedReason
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            guard entered == expected else {
                throw StepUpPolicyError.explicitChallengeMismatch
            }
            return try makeVerifiedProof(
                challenge: challenge,
                authenticatedContext: nil,
                assurance: .appExplicitChallenge,
                confirmationCode: entered
            )
        }
    }

    private func makeVerifiedProof(
        challenge: StepUpChallenge,
        authenticatedContext: LAContext?,
        assurance: StepUpAssuranceLevel,
        confirmationCode: String?
    ) throws -> StepUpProof {
        let der = try keyStore.signPreAuthenticated(
            challenge.canonicalPayload,
            authenticatedContext: authenticatedContext
        )
        let spki = try keyStore.publicKeySpki()
        var proof = StepUpProof(keyId: keyStore.keyId, signature: StepUpChallenge.base64URLNoPad(der))
        // How the key was unlocked stays on the phone: the server checks the signature, not this.
        proof.assuranceLevel = assurance
        proof.challengeConfirmationCode = confirmationCode
        guard StepUpVerifier.verify(proof, against: challenge, publicKeySpki: spki) else {
            throw StepUpError.signatureInvalid
        }
        return proof
    }
}

/// A coordinator bound to one policy, so it can stand wherever a `StepUpSigning` is asked for: the
/// app signs for an organisation under `organisationDefault` and for a personal Mac under
/// `personalDefault` (`INV-2589`), with the same key — the one each sign-in registered.
public struct PolicyBoundStepUpSigning: StepUpSigning {
    private let coordinator: StepUpAuthPolicyCoordinator
    private let policy: StepUpSecurityPolicy

    public init(coordinator: StepUpAuthPolicyCoordinator, policy: StepUpSecurityPolicy) {
        self.coordinator = coordinator
        self.policy = policy
    }

    public var keyId: String { coordinator.keyId }

    public func publicKeySpki() throws -> Data {
        try coordinator.publicKeySpki()
    }

    public func sign(_ challenge: StepUpChallenge, localizedReason: String) async throws -> StepUpProof {
        try await coordinator.sign(challenge, localizedReason: localizedReason, policy: policy)
    }

    @discardableResult
    public func rotateKey() throws -> Data {
        try coordinator.rotateKey()
    }
}
