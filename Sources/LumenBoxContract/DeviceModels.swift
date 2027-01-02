import Foundation

// The device-credential part of `/api/v1`, field for field as the contract package names it
// (`Contracts/lumenbox-contract`, `lumenbox-contract` 1.34.30; INV-2214 part 1, INV-2346, INV-2663).
// Enumerations the server marks extensible (`x-extensible-enum`) arrive as `OpenEnum`: a value this
// client was not built with is kept as `.other(raw)`, never a failure. Times stay the server's
// strings. Nothing from the sign-in machinery is in here: the initializers that take this app's PKCE
// pair or its step-up key are in `LumenBoxAuth`.

/// A sign-in channel a device can sign in through (`AuthProvider`).
public struct AuthProvider: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case dingtalk
        case feishu
    }

    /// What `POST /auth/oauth/start` names as `provider`.
    public let id: String
    /// Which vendor.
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

/// `AuthProviderList`: the channels.
public struct AuthProviderList: Codable, Sendable, Equatable {
    public let items: [AuthProvider]

    public init(items: [AuthProvider]) {
        self.items = items
    }
}

/// `POST /api/v1/auth/oauth/start` (`OAuthStart`).
public struct OAuthStartRequest: Codable, Sendable, Equatable {
    /// An `AuthProvider.id`.
    public let provider: String
    /// `BASE64URL(SHA-256(code verifier))`, without padding: 43 characters.
    public let codeChallenge: String
    public let codeChallengeMethod: String
    /// Back to the app: the server takes exactly what is registered for it (`docs/110 §4.4`).
    public let redirectUri: String
    /// Given back unchanged on `redirectUri`: the app checks it is its own.
    public let state: String?

    public init(provider: String, codeChallenge: String, codeChallengeMethod: String, redirectUri: String, state: String?) {
        self.provider = provider
        self.codeChallenge = codeChallenge
        self.codeChallengeMethod = codeChallengeMethod
        self.redirectUri = redirectUri
        self.state = state
    }
}

/// `OAuthStarted`: where to send the person.
public struct OAuthStarted: Codable, Sendable, Equatable {
    /// An address on the server that hands the person to the vendor's sign-in and back.
    public let authorizationUrl: String
    /// The `state` that was given.
    public let state: String?
    /// When this sign-in can no longer be finished (ten minutes).
    public let expiresAt: String

    public init(authorizationUrl: String, state: String? = nil, expiresAt: String) {
        self.authorizationUrl = authorizationUrl
        self.state = state
        self.expiresAt = expiresAt
    }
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
}

/// `POST /api/v1/auth/oauth/exchange` (`OAuthExchange`): the code the app's `redirectUri` received.
public struct OAuthExchangeRequest: Codable, Sendable, Equatable {
    public let code: String
    /// The PKCE code verifier (RFC 7636 §4.1).
    public let codeVerifier: String
    /// When given, it must be the one the sign-in started with.
    public let provider: String
    /// The `redirectUri` the sign-in started with, exactly (RFC 6749 §4.1.3).
    public let redirectUri: String
    public let deviceName: String
    public let platform: String
    public let stepUpKeyId: String?
    public let stepUpPublicKey: String?

    public init(code: String, codeVerifier: String, provider: String, redirectUri: String, deviceName: String, stepUp: StepUpKeyRegistration?) {
        self.code = code
        self.codeVerifier = codeVerifier
        self.provider = provider
        self.redirectUri = redirectUri
        self.deviceName = String(deviceName.prefix(Self.deviceNameLimit))
        platform = "ios"
        stepUpKeyId = stepUp?.stepUpKeyId
        stepUpPublicKey = stepUp?.stepUpPublicKey
    }

    /// The most of a device's name the server takes (`deviceName` `maxLength`); the rest is cut.
    public static let deviceNameLimit = 60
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
        self.deviceName = String(deviceName.prefix(OAuthExchangeRequest.deviceNameLimit))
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
    /// The device: what `DELETE /devices/{id}` names.
    public let deviceId: String
    /// `Bearer`.
    public let tokenType: String
    /// `lbxd_…`, for fifteen minutes.
    public let accessToken: String
    /// Seconds the access token works for, counted when it was issued; schedule the next refresh
    /// from `accessTokenExpiresAt`.
    public let expiresInSeconds: Int
    public let accessTokenExpiresAt: String
    /// `lbxr_…`: used once.
    public let refreshToken: String
    /// When the refresh token stops if it is not used: thirty days, never past a year from the sign-in.
    public let refreshTokenExpiresAt: String
    /// What the credential may be used for.
    public let scopes: [String]

    public init(
        deviceId: String,
        tokenType: String,
        accessToken: String,
        expiresInSeconds: Int,
        accessTokenExpiresAt: String,
        refreshToken: String,
        refreshTokenExpiresAt: String,
        scopes: [String]
    ) {
        self.deviceId = deviceId
        self.tokenType = tokenType
        self.accessToken = accessToken
        self.expiresInSeconds = expiresInSeconds
        self.accessTokenExpiresAt = accessTokenExpiresAt
        self.refreshToken = refreshToken
        self.refreshTokenExpiresAt = refreshTokenExpiresAt
        self.scopes = scopes
    }
}

/// What the person may do (`Me.role`): `viewer` watches, `driver` instructs agents, `admin` runs the
/// installation.
public enum PersonRole: String, Codable, Sendable, Equatable {
    case viewer
    case driver
    case admin
}

/// `Credential.kind`: whose credential it is.
public enum CredentialKind: String, Codable, Sendable, Equatable {
    /// A person's script.
    case personal
    /// An integration an Admin named, reading through its view.
    case service
    /// A signed-in phone or desktop.
    case device
}

/// `ServiceView`: what a `service` credential may read.
public struct ServiceView: Codable, Sendable, Equatable {
    /// Every agent the Admin may reach.
    public let allAgents: Bool
    /// These agents, when `allAgents` is false.
    public let agentIds: [String]
    /// All work the readable agents hold.
    public let allWork: Bool
    /// This work and the work made for it, when `allWork` is false.
    public let workIds: [String]
    /// Whether conversation text and work descriptions are included; false: titles, states and
    /// results only.
    public let conversationText: Bool

    public init(allAgents: Bool, agentIds: [String], allWork: Bool, workIds: [String], conversationText: Bool) {
        self.allAgents = allAgents
        self.agentIds = agentIds
        self.allWork = allWork
        self.workIds = workIds
        self.conversationText = conversationText
    }
}

/// `Credential`: the credential a request was made with. Never the token.
public struct Credential: Codable, Sendable, Equatable {
    /// The credential's id: what revoking it names.
    public let id: String
    public let kind: OpenEnum<CredentialKind>
    /// The name it was given when it was minted.
    public let label: String
    public let scopes: [String]
    public let createdAt: String
    /// When it stops working.
    public let expiresAt: String
    /// When it was last used, to the minute; absent before its first use.
    public let lastUsedAt: String?
    /// For `service`: what it may read.
    public let view: ServiceView?

    public init(
        id: String,
        kind: OpenEnum<CredentialKind>,
        label: String,
        scopes: [String],
        createdAt: String,
        expiresAt: String,
        lastUsedAt: String? = nil,
        view: ServiceView? = nil
    ) {
        self.id = id
        self.kind = kind
        self.label = label
        self.scopes = scopes
        self.createdAt = createdAt
        self.expiresAt = expiresAt
        self.lastUsedAt = lastUsedAt
        self.view = view
    }
}

/// `Me`: the person the credential acts for.
public struct Me: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    /// The person's name as the installation shows it.
    public let name: String
    public let role: OpenEnum<PersonRole>
    /// The agent a direct message from this person reaches, when there is one the credential may read.
    public let homeAgentId: String?
    public let credential: Credential

    public init(id: String, name: String, role: OpenEnum<PersonRole>, homeAgentId: String? = nil, credential: Credential) {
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
    /// For `asked_to_join`: what to tell the person, in the request's language.
    public let message: String?
    /// For `asked_to_join`: what this device asks with until an Admin let the person in (client API
    /// 1.37). Nil from a server that does not offer it.
    public let wait: JoinWaitOffer?

    public init(
        status: OpenEnum<Status>, tokens: DeviceTokens? = nil, me: Me? = nil, message: String? = nil, wait: JoinWaitOffer? = nil
    ) {
        self.status = status
        self.tokens = tokens
        self.me = me
        self.message = message
        self.wait = wait
    }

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

/// `JoinWait`: lets a device finish its sign-in once its person is let in, without signing in again.
public struct JoinWaitOffer: Codable, Sendable, Equatable {
    public let token: String
    public let checkAgainInSeconds: Int

    public init(token: String, checkAgainInSeconds: Int) {
        self.token = token
        self.checkAgainInSeconds = checkAgainInSeconds
    }
}

/// `JoinCheck`, the body of `POST /api/v1/auth/join/check`.
public struct JoinCheckRequest: Encodable, Sendable, Equatable {
    public let waitToken: String
    public let deviceName: String
    public let platform: String
    public let stepUpKeyId: String?
    public let stepUpPublicKey: String?

    public init(waitToken: String, deviceName: String, stepUp: StepUpKeyRegistration?) {
        self.waitToken = waitToken
        self.deviceName = String(deviceName.prefix(OAuthExchangeRequest.deviceNameLimit))
        platform = "ios"
        stepUpKeyId = stepUp?.stepUpKeyId
        stepUpPublicKey = stepUp?.stepUpPublicKey
    }
}

/// `Device`: one of the person's signed-in devices.
public struct Device: Codable, Sendable, Equatable, Identifiable {
    public enum SignInMethod: String, Codable, Sendable, Equatable {
        /// Signed in through a channel.
        case oauth
        /// Scanned a code a signed-in page showed.
        case pairing
    }

    public let id: String
    /// What it was called when it signed in.
    public let name: String
    /// Its system.
    public let platform: String
    public let signInMethod: OpenEnum<SignInMethod>
    /// The channel, for `oauth`.
    public let providerId: String?
    /// What its credential may be used for.
    public let scopes: [String]
    public let createdAt: String
    /// When it was last used, to the minute.
    public let lastUsedAt: String?
    /// Whether it is the device making the request.
    public let current: Bool
    /// Whether it registered a step-up signing key.
    public let stepUpKey: Bool
    /// Whether it is woken when something waits on the person (`PUT /devices/self/push`).
    public let push: Bool?

    public init(
        id: String,
        name: String,
        platform: String,
        signInMethod: OpenEnum<SignInMethod>,
        providerId: String? = nil,
        scopes: [String],
        createdAt: String,
        lastUsedAt: String? = nil,
        current: Bool,
        stepUpKey: Bool,
        push: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.platform = platform
        self.signInMethod = signInMethod
        self.providerId = providerId
        self.scopes = scopes
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt
        self.current = current
        self.stepUpKey = stepUpKey
        self.push = push
    }
}

/// `DevicePage`, newest first.
public struct DevicePage: Codable, Sendable, Equatable {
    public let items: [Device]
    /// The next page's cursor; absent on the last page.
    public let nextCursor: String?

    public init(items: [Device], nextCursor: String? = nil) {
        self.items = items
        self.nextCursor = nextCursor
    }
}

/// `DeviceEnded`: its tokens stopped working and its open streams closed.
public struct DeviceEnded: Codable, Sendable, Equatable {
    public let id: String
    public let endedAt: String

    public init(id: String, endedAt: String) {
        self.id = id
        self.endedAt = endedAt
    }
}
