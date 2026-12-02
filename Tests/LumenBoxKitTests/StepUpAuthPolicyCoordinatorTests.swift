import Foundation
import LocalAuthentication
import Testing
@testable import LumenBoxContract
@testable import LumenBoxSecurity
@testable import LumenBoxStorage

private final class FakeLocalAuthGate: LocalAuthGateEvaluating, @unchecked Sendable {
    var capability: DeviceAuthCapability
    var biometricError: (any Error)?
    var passcodeError: (any Error)?
    private(set) var biometricCalls = 0
    private(set) var passcodeCalls = 0

    init(capability: DeviceAuthCapability) {
        self.capability = capability
    }

    func probeCapability() -> DeviceAuthCapability {
        capability
    }

    func authenticateBiometric(localizedReason: String) async throws -> LAContext? {
        biometricCalls += 1
        if let biometricError { throw biometricError }
        return nil
    }

    func authenticateDeviceOwnerPasscode(localizedReason: String) async throws -> LAContext? {
        passcodeCalls += 1
        if let passcodeError { throw passcodeError }
        return nil
    }
}

private struct FakeExplicitChallengePrompter: ExplicitStepUpChallengePrompting {
    let enteredValue: String?

    func confirmExplicitChallenge(expectedCode: String, summary: String) async throws -> String {
        enteredValue ?? expectedCode
    }
}

@Suite("Three-tier Step-Up non-biometric Passcode & challenge fallback (INV-2287)")
struct StepUpAuthPolicyCoordinatorTests {
    private func sampleChallenge(id: String = "APR-2287", decision: String = "allow:once") throws -> StepUpChallenge {
        try StepUpChallenge(deviceId: "dev_2287", itemId: id, decision: decision)
    }

    @Test("Face ID / Touch ID primary unlock produces hardware_biometric assurance")
    func biometricPrimaryPath() async throws {
        let keyStore = InMemoryUserPresenceKeyStore(keyId: "up-ios-1")
        let gate = FakeLocalAuthGate(capability: .biometricAvailable)
        let coordinator = StepUpAuthPolicyCoordinator(keyStore: keyStore, authEvaluator: gate)

        let challenge = try sampleChallenge()
        let proof = try await coordinator.sign(challenge, localizedReason: "Approve deploy")

        #expect(gate.biometricCalls == 1)
        #expect(gate.passcodeCalls == 0)
        #expect(proof.assuranceLevel == .hardwareBiometric)
        #expect(proof.challengeConfirmationCode == nil)
        #expect(StepUpVerifier.verify(proof, against: challenge, publicKeySpki: try coordinator.publicKeySpki()))
    }

    @Test("Biometry not enrolled or locked out seamlessly falls back to iOS Passcode (device_credential) on the same key")
    func passcodeFallbackForNonBiometricAndLockout() async throws {
        let keyStore = InMemoryUserPresenceKeyStore(keyId: "up-ios-passcode")
        let spkiBefore = try keyStore.publicKeySpki()

        // 1. Device without Face ID / Touch ID enrolled, Passcode set
        let unenrolledGate = FakeLocalAuthGate(capability: .passcodeOnly(reason: .biometryNotEnrolled))
        let unenrolledCoord = StepUpAuthPolicyCoordinator(keyStore: keyStore, authEvaluator: unenrolledGate)
        let challenge = try sampleChallenge()
        let passcodeProof = try await unenrolledCoord.sign(challenge, localizedReason: "Approve via Passcode")

        #expect(unenrolledGate.biometricCalls == 0)
        #expect(unenrolledGate.passcodeCalls == 1)
        #expect(passcodeProof.assuranceLevel == .deviceCredential)
        #expect(try unenrolledCoord.publicKeySpki() == spkiBefore)
        #expect(StepUpVerifier.verify(passcodeProof, against: challenge, publicKeySpki: spkiBefore))

        // 2. Face ID enters biometryLockout mid-flight -> seamlessly prompts system Passcode
        let lockoutGate = FakeLocalAuthGate(capability: .biometricAvailable)
        lockoutGate.biometricError = StepUpError.biometryUnavailable("biometryLockout")
        let lockoutCoord = StepUpAuthPolicyCoordinator(keyStore: keyStore, authEvaluator: lockoutGate)
        let lockoutProof = try await lockoutCoord.sign(challenge, localizedReason: "Approve after lockout")

        #expect(lockoutGate.biometricCalls == 1)
        #expect(lockoutGate.passcodeCalls == 1)
        #expect(lockoutProof.assuranceLevel == .deviceCredential)
        #expect(StepUpVerifier.verify(lockoutProof, against: challenge, publicKeySpki: spkiBefore))
    }

    @Test("User cancellation during Face ID never auto-falls back to Passcode")
    func explicitCancelDoesNotFallback() async throws {
        let gate = FakeLocalAuthGate(capability: .biometricAvailable)
        gate.biometricError = StepUpError.cancelled
        let coordinator = StepUpAuthPolicyCoordinator(
            keyStore: InMemoryUserPresenceKeyStore(),
            authEvaluator: gate
        )

        await #expect(throws: StepUpError.cancelled) {
            _ = try await coordinator.sign(try sampleChallenge(), localizedReason: "Approve")
        }
        #expect(gate.passcodeCalls == 0)
    }

    @Test("Unsecured device (no Passcode) is blocked in organisation mode and uses 2-digit confirmation in personal mode")
    func unsecuredDeviceOrganisationVsPersonalPolicy() async throws {
        let keyStore = InMemoryUserPresenceKeyStore(keyId: "up-ios-personal")
        let gate = FakeLocalAuthGate(capability: .unsecured)
        let challenge = try sampleChallenge()

        // Organisation mode (`requireSystemScreenLock: true`) blocks and points to Settings
        let orgCoordinator = StepUpAuthPolicyCoordinator(
            keyStore: keyStore,
            authEvaluator: gate,
            explicitPrompter: FakeExplicitChallengePrompter(enteredValue: nil),
            defaultPolicy: .organisationDefault
        )
        await #expect(
            throws: StepUpPolicyError.screenLockRequiredByPolicy(
                settingsNavigationHint: SystemLocalAuthGateEvaluator.settingsPasscodeHint
            )
        ) {
            _ = try await orgCoordinator.sign(challenge, localizedReason: "Org approval")
        }

        // Personal mode rejects wrong confirmation code
        let mismatchCoord = StepUpAuthPolicyCoordinator(
            keyStore: keyStore,
            authEvaluator: gate,
            explicitPrompter: FakeExplicitChallengePrompter(enteredValue: "00"),
            defaultPolicy: .personalDefault
        )
        await #expect(throws: StepUpPolicyError.explicitChallengeMismatch) {
            _ = try await mismatchCoord.sign(challenge, localizedReason: "Personal approval")
        }

        // Personal mode succeeds with matching 2-digit code and tags app_explicit_challenge
        let personalCoord = StepUpAuthPolicyCoordinator(
            keyStore: keyStore,
            authEvaluator: gate,
            explicitPrompter: FakeExplicitChallengePrompter(enteredValue: nil),
            defaultPolicy: .personalDefault
        )
        let proof = try await personalCoord.sign(challenge, localizedReason: "Personal approval")
        #expect(proof.assuranceLevel == .appExplicitChallenge)
        #expect(proof.challengeConfirmationCode == challenge.expectedExplicitConfirmationCode)
        #expect(StepUpVerifier.verify(proof, against: challenge, publicKeySpki: try personalCoord.publicKeySpki()))
    }

    @Test("One coordinator, two policies: the organisation's refuses a phone with no screen lock, the personal Mac's asks for two digits, both with the same key (INV-2589)")
    func boundToAPolicy() async throws {
        let keyStore = InMemoryUserPresenceKeyStore(keyId: "up-ios-shared")
        let gate = FakeLocalAuthGate(capability: .unsecured)
        let coordinator = StepUpAuthPolicyCoordinator(keyStore: keyStore, authEvaluator: gate, explicitPrompter: FakeExplicitChallengePrompter(enteredValue: nil))
        let challenge = try sampleChallenge()

        let organisation = PolicyBoundStepUpSigning(coordinator: coordinator, policy: .organisationDefault)
        #expect(organisation.keyId == "up-ios-shared")
        await #expect(throws: StepUpPolicyError.screenLockRequiredByPolicy(settingsNavigationHint: SystemLocalAuthGateEvaluator.settingsPasscodeHint)) {
            _ = try await organisation.sign(challenge, localizedReason: "Org approval")
        }

        let personal = PolicyBoundStepUpSigning(coordinator: coordinator, policy: .personalDefault)
        #expect(personal.keyId == organisation.keyId)
        let proof = try await personal.sign(challenge, localizedReason: "Personal approval")
        #expect(proof.assuranceLevel == .appExplicitChallenge)
        #expect(StepUpVerifier.verify(proof, against: challenge, publicKeySpki: try keyStore.publicKeySpki()))
        #expect(try personal.publicKeySpki() == (try organisation.publicKeySpki()), "one key, registered once, signs for both")
    }

    @Test("UserPresenceStepUpKeyProvider selects one consistent key for unsecured devices and keeps it across passcode changes")
    func userPresenceProviderUnsecuredConsistency() async throws {
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func get() -> Bool { lock.withLock { value } }
            func set(_ newValue: Bool) { lock.withLock { value = newValue } }
        }
        let keychain = InMemoryKeychainStore()
        let hasPasscode = Flag()
        let provider = UserPresenceStepUpKeyProvider(
            keychain: keychain,
            enclaveAvailable: true,
            hasDevicePasscode: { hasPasscode.get() }
        )
        let gate = FakeLocalAuthGate(capability: .unsecured)
        let coordinator = StepUpAuthPolicyCoordinator(
            keyStore: provider,
            authEvaluator: gate,
            explicitPrompter: FakeExplicitChallengePrompter(enteredValue: nil),
            defaultPolicy: .personalDefault
        )
        let challenge = try sampleChallenge()

        let spkiAtPairing = try provider.publicKeySpki()
        #expect(!provider.requiresDeviceAuthenticationToSign)

        let proof = try await coordinator.sign(challenge, localizedReason: "Personal approval")
        #expect(proof.assuranceLevel == .appExplicitChallenge)
        #expect(StepUpVerifier.verify(proof, against: challenge, publicKeySpki: spkiAtPairing))

        // Turning a passcode on later keeps the already-registered key instead of silently minting a new one.
        hasPasscode.set(true)
        #expect(try provider.publicKeySpki() == spkiAtPairing)
        let passcodeGate = FakeLocalAuthGate(capability: .passcodeOnly(reason: .biometryNotEnrolled))
        let passcodeCoord = StepUpAuthPolicyCoordinator(
            keyStore: provider,
            authEvaluator: passcodeGate,
            defaultPolicy: .organisationDefault
        )
        let passcodeProof = try await passcodeCoord.sign(challenge, localizedReason: "Org approval")
        #expect(passcodeProof.assuranceLevel == .deviceCredential)
        #expect(StepUpVerifier.verify(passcodeProof, against: challenge, publicKeySpki: spkiAtPairing))
    }

    @Test("Existing enclave key refuses to silently sign with a mismatched software key when device becomes unsecured")
    func existingEnclaveKeyDoesNotFallbackToSoftwareKey() async throws {
        let keychain = InMemoryKeychainStore()
        try keychain.write(namespace: "stepup.user-presence", key: "se-user-presence-p256", data: Data([0x01, 0x02, 0x03]))
        let provider = UserPresenceStepUpKeyProvider(
            keychain: keychain,
            enclaveAvailable: true,
            hasDevicePasscode: { false }
        )
        #expect(provider.requiresDeviceAuthenticationToSign)

        #expect(throws: StepUpError.biometryUnavailable("Secure Enclave step-up key requires device authentication")) {
            _ = try provider.signPreAuthenticated(Data("payload".utf8), authenticatedContext: nil)
        }

        // Coordinator fails cleanly before showing the explicit 2-digit prompt if the key requires device auth.
        final class CountingPrompter: ExplicitStepUpChallengePrompting, @unchecked Sendable {
            private let lock = NSLock()
            private(set) var calls = 0
            func confirmExplicitChallenge(expectedCode: String, summary: String) async throws -> String {
                lock.withLock { calls += 1 }
                return expectedCode
            }
        }
        struct EnclaveStubKeyStore: UserPresenceStepUpKeyStoring {
            let inner = InMemoryUserPresenceKeyStore(keyId: "up-enclave")
            var keyId: String { inner.keyId }
            var requiresDeviceAuthenticationToSign: Bool { true }
            func publicKeySpki() throws -> Data { try inner.publicKeySpki() }
            func signPreAuthenticated(_ payload: Data, authenticatedContext: LAContext?) throws -> Data {
                try inner.signPreAuthenticated(payload, authenticatedContext: authenticatedContext)
            }
            func rotateKey() throws -> Data { try inner.rotateKey() }
        }
        let prompter = CountingPrompter()
        let coordinator = StepUpAuthPolicyCoordinator(
            keyStore: EnclaveStubKeyStore(),
            authEvaluator: FakeLocalAuthGate(capability: .unsecured),
            explicitPrompter: prompter,
            defaultPolicy: .personalDefault
        )
        await #expect(throws: StepUpError.biometryUnavailable("Secure Enclave step-up key requires device authentication")) {
            _ = try await coordinator.sign(try sampleChallenge(), localizedReason: "Personal approval")
        }
        #expect(prompter.calls == 0)
    }
}
