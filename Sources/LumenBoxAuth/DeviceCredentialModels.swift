import Foundation
import LumenBoxContract
import LumenBoxSecurity

// The device-credential part of `/api/v1`, field for field as `docs/api/v1.openapi.json` names it
// (contracts 1.3; INV-2214 part 1). Enumerations the server marks extensible arrive as
// `OpenEnum`: a value this client was not built with is kept as `.other(raw)`, never a failure.

/// A sign-in channel a device can sign in through (`AuthProvider`).
public struct AuthProvider: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case dingtalk
        case feishu
    }

    public let id: String
    public let type: OpenEnum<Kind>
    public let displayName: String

    public init(id: String, type: OpenEnum<Kind>, displayName: String) {
        self.id = id
        self.type = type
        self.displayName = displayName
    }

    enum CodingKeys: String, CodingKey {
        case id, type
        case displayName
    }
}

/// `POST /api/v1/auth/oauth/start`.
public struct OAuthStartRequest: Codable, Sendable, Equatable {
    public let provider: String
    public let codeChallenge: String
    public let codeChallengeMethod: String
    public let redirectUri: String
    public let state: String?

    public init(provider: String, pkce: PKCECode, redirectUri: String, state: String?) {
        self.provider = provider
        codeChallenge = pkce.challenge
        codeChallengeMethod = PKCECode.method
        self.redirectUri = redirectUri
        self.state = state
    }
}

/// `OAuthStarted`: where to send the person.
public struct OAuthStarted: Codable, Sendable, Equatable {
    public let authorizationUrl: String
    public let state: String?
    /// When this sign-in can no longer be finished (ten minutes).
    public let expiresAt: String
}

/// The device's step-up signing key, registered with the credential (`docs/110 §4.4`).
public struct StepUpKeyRegistration: Codable, Sendable, Equatable {
    public let stepUpKeyId: String
    /// P-256 `SubjectPublicKeyInfo` DER, base64url without padding.
    public let stepUpPublicKey: String

    public init(stepUpKeyId: String, stepUpPublicKey: String) {
        self.stepUpKeyId = stepUpKeyId
        self.stepUpPublicKey = stepUpPublicKey
    }

    /// The device's step-up key as its signer holds it (`docs/110 §4.4`): the key is made on
    /// first use, and its id is read after that, so a new device registers a key it really has.
    public init(signer: any StepUpSigning) throws {
        let publicKey = try signer.publicKeySpki()
        self.init(stepUpKeyId: signer.keyId, stepUpPublicKey: PKCECode.base64URL(publicKey))
    }
}

/// `POST /api/v1/auth/oauth/exchange`: the code the app's `redirectUri` received.
public struct OAuthExchangeRequest: Codable, Sendable, Equatable {
    public let code: String
    public let codeVerifier: String
    public let provider: String
    /// The `redirectUri` the sign-in started with, exactly (RFC 6749 §4.1.3).
    public let redirectUri: String
    public let deviceName: String
    public let platform: String
    public let stepUpKeyId: String?
    public let stepUpPublicKey: String?

    public init(code: String, pkce: PKCECode, provider: String, redirectUri: String, deviceName: String, stepUp: StepUpKeyRegistration?) {
        self.code = code
        codeVerifier = pkce.verifier
        self.provider = provider
        self.redirectUri = redirectUri
        self.deviceName = String(deviceName.prefix(60))
        platform = "ios"
        stepUpKeyId = stepUp?.stepUpKeyId
        stepUpPublicKey = stepUp?.stepUpPublicKey
    }
}

/// `DevicePairing`: `POST /api/v1/auth/pair` with a code a signed-in page showed.
public struct DevicePairingRequest: Codable, Sendable, Equatable {
    public let code: String
    public let deviceName: String
    public let platform: String
    public let stepUpKeyId: String?
    public let stepUpPublicKey: String?

    public init(code: String, deviceName: String, stepUp: StepUpKeyRegistration?) {
        self.code = code
        self.deviceName = String(deviceName.prefix(60))
        platform = "ios"
        stepUpKeyId = stepUp?.stepUpKeyId
        stepUpPublicKey = stepUp?.stepUpPublicKey
    }
}

/// `TokenRefresh`: `POST /api/v1/auth/refresh`.
public struct TokenRefreshRequest: Codable, Sendable, Equatable {
    public let refreshToken: String

    public init(refreshToken: String) {
        self.refreshToken = refreshToken
    }
}

/// `DeviceTokens`. The access token is kept in memory only; the refresh token is kept in the
/// device's keychain and spent by the next refresh, which answers a new pair.
public struct DeviceTokens: Codable, Sendable, Equatable {
    public let deviceId: String
    public let tokenType: String
    /// `lbxd_…`, for fifteen minutes.
    public let accessToken: String
    /// Seconds the access token works for; schedule the next refresh from `accessTokenExpiresAt`.
    public let expiresInSeconds: Int
    public let accessTokenExpiresAt: String
    /// `lbxr_…`: used once.
    public let refreshToken: String
    public let refreshTokenExpiresAt: String
    public let scopes: [String]
}

/// What the person may do: `viewer` watches, `driver` instructs agents, `admin` runs the installation.
public enum PersonRole: String, Codable, Sendable, Equatable {
    case viewer
    case driver
    case admin
}

public enum CredentialKind: String, Codable, Sendable, Equatable {
    case personal
    case service
    case device
}

/// `Credential`: the credential a request was made with. Never the token.
public struct Credential: Codable, Sendable, Equatable {
    public let id: String
    public let kind: OpenEnum<CredentialKind>
    public let label: String
    public let scopes: [String]
    public let createdAt: String
    public let expiresAt: String
    public let lastUsedAt: String?

    public init(id: String, kind: OpenEnum<CredentialKind>, label: String, scopes: [String], createdAt: String, expiresAt: String, lastUsedAt: String? = nil) {
        self.id = id
        self.kind = kind
        self.label = label
        self.scopes = scopes
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.lastUsedAt = lastUsedAt
    }
}

/// `Me`: the person the credential acts for.
public struct Me: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let role: OpenEnum<PersonRole>
    /// The agent a direct message from this person reaches, when there is one.
    public let homeAgentId: String?
    public let credential: Credential?

    public init(id: String, name: String, role: OpenEnum<PersonRole>, homeAgentId: String? = nil, credential: Credential? = nil) {
        self.id = id
        self.name = name
        self.role = role
        self.homeAgentId = homeAgentId
        self.credential = credential
    }
}

/// `DeviceSignIn`: the end of a device's sign-in. `authenticated` carries `tokens` and `me`;
/// `asked_to_join` means the person is not let in yet and no credential is issued.
public struct DeviceSignIn: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable, Equatable {
        case authenticated
        case askedToJoin = "asked_to_join"
    }

    public let status: OpenEnum<Status>
    public let tokens: DeviceTokens?
    public let me: Me?
    /// For `asked_to_join`: what to tell the person.
    public let message: String?

    /// `.authenticated` with both `tokens` and `me`; anything else is not a sign-in this client knows.
    public var authenticated: (tokens: DeviceTokens, me: Me)? {
        guard status == .known(.authenticated), let tokens, let me else { return nil }
        return (tokens, me)
    }

    public var askedToJoin: String? {
        guard status == .known(.askedToJoin) else { return nil }
        return message ?? ""
    }
}

/// `Device`: one of the person's signed-in devices.
public struct Device: Codable, Sendable, Equatable, Identifiable {
    public enum SignInMethod: String, Codable, Sendable, Equatable {
        case oauth
        case pairing
    }

    public let id: String
    public let name: String
    public let platform: String
    public let signInMethod: OpenEnum<SignInMethod>
    public let providerId: String?
    public let scopes: [String]
    public let createdAt: String
    public let lastUsedAt: String?
    /// Whether it is the device making the request.
    public let current: Bool
    public let stepUpKey: Bool
}

/// `DevicePage`, newest first.
public struct DevicePage: Codable, Sendable, Equatable {
    public let items: [Device]
    public let nextCursor: String?
}

/// `DeviceEnded`: its tokens stopped working and its open streams closed.
public struct DeviceEnded: Codable, Sendable, Equatable {
    public let id: String
    public let endedAt: String
}
