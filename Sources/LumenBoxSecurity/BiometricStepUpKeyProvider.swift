import CryptoKit
import Foundation
import LocalAuthentication
import LumenBoxStorage
import Security

/// Face ID / Touch ID gate shared by both hardware providers (`docs/110 §4.4`).
enum BiometricGate {
    /// Requires a fresh biometric match on every call (no reuse window) and maps system failures to
    /// `StepUpError` values.
    static func evaluate(_ context: LAContext, reason: String) async throws {
        context.touchIDAuthenticationAllowableReuseDuration = 0
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) else {
            throw map(error ?? NSError(domain: LAErrorDomain, code: LAError.Code.biometryNotAvailable.rawValue))
        }
        do {
            try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason)
        } catch {
            throw map(error)
        }
    }

    static func map(_ error: Error) -> StepUpError {
        let code = (error as? LAError)?.code
            ?? LAError.Code(rawValue: (error as NSError).code)
            ?? LAError.Code.biometryNotAvailable
        switch code {
        case .userCancel, .userFallback, .appCancel, .systemCancel:
            return .cancelled
        case .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet:
            return .biometryUnavailable(code.rawValue.description)
        case .biometryLockout, .authenticationFailed:
            return .biometryUnavailable(code.rawValue.description)
        default:
            return .biometryUnavailable(error.localizedDescription)
        }
    }

    /// `SecAccessControlCreateWithFlags(nil, …, [.privateKeyUsage, .biometryCurrentSet])`.
    static func biometryCurrentSetAccessControl() throws -> SecAccessControl {
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [.privateKeyUsage, .biometryCurrentSet],
            &error
        ) else {
            if let failure = error?.takeRetainedValue() { throw failure }
            throw StepUpError.biometryUnavailable("SecAccessControlCreateWithFlags")
        }
        return access
    }

    /// Stable public key identifier: truncated SHA-256 of the uncompressed point.
    static func keyId(prefix: String, point: Data) -> String {
        prefix + StepUpChallenge.base64URLNoPad(Data(SHA256.hash(data: point)).prefix(12))
    }
}

/// Secure Enclave resident ECDSA P-256 key (`docs/110 §4.4`): the private key never leaves the
/// enclave, every signature needs a fresh Face ID / Touch ID match, and a changed biometry set
/// invalidates the key so the app must rotate and re-register its public key.
public final class SecureEnclaveStepUpKeyProvider: HardwareStepUpKeyProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let keychain: any KeychainStoreProtocol
    private let namespace: String
    private let account = "se-p256"

    /// - Parameters:
    ///   - keychain: non-migratable store for the enclave key's `dataRepresentation`.
    ///   - namespace: Keychain namespace for that representation.
    public init(
        keychain: any KeychainStoreProtocol = SystemKeychainStore(),
        namespace: String = "stepup.secure-enclave"
    ) {
        self.keychain = keychain
        self.namespace = namespace
    }

    public var keyId: String {
        guard let key = try? loadKey(createIfMissing: false) else { return "unregistered" }
        return BiometricGate.keyId(prefix: "se-", point: StepUpVerifier.uncompressedPoint(for: key.publicKey))
    }

    public func publicKeySpki() throws -> Data {
        StepUpVerifier.spkiDER(for: try loadKey(createIfMissing: true).publicKey)
    }

    public func sign(_ payload: Data, localizedReason: String) async throws -> Data {
        let key = try loadKey(createIfMissing: false)
        let context = LAContext()
        try await BiometricGate.evaluate(context, reason: localizedReason)
        do {
            // The enclave only releases the private key operation through the freshly
            // authenticated context; an invalidated key fails to load here.
            let unlocked = try SecureEnclave.P256.Signing.PrivateKey(
                dataRepresentation: key.dataRepresentation,
                authenticationContext: context
            )
            return try unlocked.signature(for: payload).derRepresentation
        } catch {
            throw BiometricGate.map(error)
        }
    }

    @discardableResult
    public func rotateKey() throws -> Data {
        try lock.withLock {
            try keychain.deleteNamespace(namespace)
            let key = try loadKeyLocked(createIfMissing: true)
            return StepUpVerifier.spkiDER(for: key.publicKey)
        }
    }

    private func loadKey(createIfMissing: Bool) throws -> SecureEnclave.P256.Signing.PrivateKey {
        try lock.withLock { try loadKeyLocked(createIfMissing: createIfMissing) }
    }

    private func loadKeyLocked(createIfMissing: Bool) throws -> SecureEnclave.P256.Signing.PrivateKey {
        if let representation = try keychain.read(namespace: namespace, key: account) {
            do {
                return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: representation)
            } catch {
                // `.biometryCurrentSet`: the stored key is unusable after the biometry set changed.
                throw StepUpError.biometryChanged
            }
        }
        guard createIfMissing else { throw StepUpError.keyMissing }
        do {
            let key = try SecureEnclave.P256.Signing.PrivateKey(
                accessControl: try BiometricGate.biometryCurrentSetAccessControl()
            )
            try keychain.write(namespace: namespace, key: account, data: key.dataRepresentation)
            return key
        } catch let error as StepUpError {
            throw error
        } catch {
            throw StepUpError.biometryUnavailable(error.localizedDescription)
        }
    }
}

/// Fallback for devices without a Secure Enclave: a P-256 key whose private half lives in the
/// Keychain under the same `.biometryCurrentSet` access control, so every signature still needs a
/// fresh biometric match and a changed biometry set still invalidates the key (`docs/110 §4.4`).
/// The public half is kept in a separate unprotected item so device registration never prompts.
public final class KeychainProtectedStepUpKeyProvider: HardwareStepUpKeyProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let service: String
    private let accessGroup: String?
    private let privateAccount = "stepup.p256.private"
    private let publicAccount = "stepup.p256.public"

    public init(service: String = "com.lumenopen.lumenbox.stepup", accessGroup: String? = nil) {
        self.service = service
        self.accessGroup = accessGroup
    }

    private func baseQuery(account: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        return query
    }

    private func readData(account: String, context: LAContext? = nil) throws -> Data? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        if let context { query[kSecUseAuthenticationContext as String] = context }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return result as? Data
    }

    private func readPublicSpkiLocked() throws -> Data? {
        try readData(account: publicAccount)
    }

    public var keyId: String {
        guard let spki = try? lock.withLock({ try readPublicSpkiLocked() }),
            let point = spki.suffix(65).first, point == 0x04 else { return "unregistered" }
        return BiometricGate.keyId(prefix: "p256-", point: spki.suffix(65))
    }

    public func publicKeySpki() throws -> Data {
        try lock.withLock { try readPublicSpkiLocked() ?? createKeyLocked() }
    }

    public func sign(_ payload: Data, localizedReason: String) async throws -> Data {
        try lock.withLock { _ = try registeredSpkiLocked() }
        let context = LAContext()
        try await BiometricGate.evaluate(context, reason: localizedReason)
        // The private half is only readable through the freshly authenticated context.
        guard let raw = try readData(account: privateAccount, context: context) else {
            throw StepUpError.biometryChanged
        }
        return try P256.Signing.PrivateKey(rawRepresentation: raw).signature(for: payload).derRepresentation
    }

    @discardableResult
    public func rotateKey() throws -> Data {
        try lock.withLock {
            for account in [privateAccount, publicAccount] {
                let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
                guard status == errSecSuccess || status == errSecItemNotFound else {
                    throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
                }
            }
            return try createKeyLocked()
        }
    }
    /// The public half exists only alongside the biometric-protected private half.
    private func registeredSpkiLocked() throws -> Data {
        guard let spki = try readPublicSpkiLocked() else { throw StepUpError.keyMissing }
        return spki
    }

    private func createKeyLocked() throws -> Data {
        let key = P256.Signing.PrivateKey()
        let spki = StepUpVerifier.spkiDER(for: key.publicKey)

        var privateAttributes = baseQuery(account: privateAccount)
        privateAttributes[kSecValueData as String] = key.rawRepresentation
        privateAttributes[kSecAttrAccessControl as String] = try BiometricGate.biometryCurrentSetAccessControl()
        let status = SecItemAdd(privateAttributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }

        var publicAttributes = baseQuery(account: publicAccount)
        publicAttributes[kSecValueData as String] = spki
        publicAttributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(publicAttributes as CFDictionary, nil) == errSecSuccess else {
            SecItemDelete(baseQuery(account: privateAccount) as CFDictionary)
            throw StepUpError.keyMissing
        }
        return spki
    }
}

public enum BiometricStepUpKeyProvider {
    /// Secure Enclave key when the device has one, otherwise the Keychain-protected fallback.
    public static func bestAvailable(
        keychain: any KeychainStoreProtocol = SystemKeychainStore(),
        service: String = "com.lumenopen.lumenbox.stepup"
    ) -> any HardwareStepUpKeyProvider {
        if SecureEnclave.isAvailable {
            return SecureEnclaveStepUpKeyProvider(keychain: keychain)
        }
        return KeychainProtectedStepUpKeyProvider(service: service)
    }
}
