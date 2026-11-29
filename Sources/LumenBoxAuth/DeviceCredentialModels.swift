import Foundation
import LumenBoxContract
import LumenBoxSecurity

// The device-credential models are `LumenBoxContract` since INV-2346: field for field as the
// contract package names them, with nothing from the sign-in machinery in them. These are the
// initializers that take this module's own PKCE pair and the device's step-up key.

extension OAuthStartRequest {
    /// `POST /api/v1/auth/oauth/start` for a PKCE pair this module made.
    public init(provider: String, pkce: PKCECode, redirectUri: String, state: String?) {
        self.init(provider: provider, codeChallenge: pkce.challenge, codeChallengeMethod: PKCECode.method, redirectUri: redirectUri, state: state)
    }
}

extension OAuthExchangeRequest {
    public init(code: String, pkce: PKCECode, provider: String, redirectUri: String, deviceName: String, stepUp: StepUpKeyRegistration?) {
        self.init(code: code, codeVerifier: pkce.verifier, provider: provider, redirectUri: redirectUri, deviceName: deviceName, stepUp: stepUp)
    }
}

extension StepUpKeyRegistration {
    /// The device's step-up key as its signer holds it (`docs/110 §4.4`): the key is made on
    /// first use, and its id is read after that, so a new device registers a key it really has.
    public init(signer: any StepUpSigning) throws {
        let publicKey = try signer.publicKeySpki()
        self.init(stepUpKeyId: signer.keyId, stepUpPublicKey: PKCECode.base64URL(publicKey))
    }
}
