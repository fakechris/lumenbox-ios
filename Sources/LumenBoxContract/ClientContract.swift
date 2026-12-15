import Foundation

/// Forward-compatible wrapper for string-backed enums (`docs/106 §4.1`, `docs/110 §1`):
/// unknown server enum values decode into `.other(rawTag)` instead of failing JSON decoding.
public enum OpenEnum<Known: RawRepresentable & Codable & Sendable & Equatable>: Codable, Sendable, Equatable
where Known.RawValue == String {
    case known(Known)
    case other(String)

    public var rawValue: String {
        switch self {
        case .known(let value): return value.rawValue
        case .other(let raw): return raw
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        if let known = Known(rawValue: raw) {
            self = .known(known)
        } else {
            self = .other(raw)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// The contract package this client is built against: `Contracts/lumenbox-contract/`, the server's
/// `clients/contract/` at one version (`docs/110 §6.1`), taken by `Scripts/sync-contract.sh <tag>`.
/// Moving to a newer server is that and a pull request which changes the version here with it;
/// `ContractPackageTests` fails when the two disagree or a file of the package was edited.
public enum VendoredContract {
    public static let packageName = "lumenbox-contract"
    /// `manifest.json` `version`: the package the models in this module were written from.
    public static let packageVersion = "1.29.27"
    /// `manifest.json` `api`, the `/api/v1` revision the package documents (`Meta.api`).
    public static let api = "1.29"
}

public enum InstallationMode: String, Codable, Sendable, Equatable {
    case singleMachine = "single-machine"
    case organisation = "organisation"
}

public struct ServerInstallationDescriptor: Codable, Sendable, Equatable {
    public private(set) var id: String?

    public let mode: OpenEnum<InstallationMode>
    public let name: String?
    public let redactLockScreenNotifications: Bool?
    public let requireSystemScreenLock: Bool?

    public init(
        mode: OpenEnum<InstallationMode>,
        name: String? = nil,
        redactLockScreenNotifications: Bool? = nil,
        requireSystemScreenLock: Bool? = nil
    ) {
        self.mode = mode
        self.name = name
        self.redactLockScreenNotifications = redactLockScreenNotifications
        self.requireSystemScreenLock = requireSystemScreenLock
    }
}

/// `Meta.build`: which server build answered. Mobile clients keep their own build separately;
/// what a client reads for compatibility is `Meta.api` and `Meta.capabilities`.
public struct ServerBuild: Codable, Sendable, Equatable {
    /// The server release.
    public let version: String
    /// The server commit, or unknown.
    public let commit: String

    public init(version: String, commit: String) {
        self.version = version
        self.commit = commit
    }
}

public struct ServerMeta: Codable, Sendable, Equatable {
    public let api: String
    public let server: String
    public let installation: ServerInstallationDescriptor
    public let capabilities: [String]
    public let preview: [String]
    /// The server's own build, from contract 1.11; absent from an older server.
    public let build: ServerBuild?

    public init(
        api: String,
        server: String,
        installation: ServerInstallationDescriptor,
        capabilities: [String] = [],
        preview: [String] = [],
        build: ServerBuild? = nil
    ) {
        self.api = api
        self.server = server
        self.installation = installation
        self.capabilities = capabilities
        self.preview = preview
        self.build = build
    }
}

/// Device credentials intentionally exclude `"always"` standing approvals (`docs/106 §4.2`, `docs/110 §4`).
public enum ApprovalGrantScope: String, Codable, Sendable, Equatable {
    case once
    case session
}

/// Three-tier step-up assurance level (`INV-2266`, `INV-2273`, `INV-2287`):
/// - `hardware_biometric`: Face ID / Touch ID / strong biometric unlocked hardware key.
/// - `device_credential`: System Passcode / PIN / Pattern unlocked hardware key.
/// - `app_explicit_challenge`: Explicit interactive anti-mis-tap challenge on devices without a screen lock.
///
/// How the key was unlocked on this phone. The server is not told: it checks the signature, not how
/// the key was made (docs/110 §4.4), so this never appears in what is sent.
public enum StepUpAssuranceLevel: String, Codable, Sendable, Equatable {
    case hardwareBiometric = "hardware_biometric"
    case deviceCredential = "device_credential"
    case appExplicitChallenge = "app_explicit_challenge"
}

/// `StepUpProof` in the contract: the key the device registered at its sign-in, and that key's
/// signature over `StepUpChallenge.canonicalPayload` (`LumenBoxSecurity`) — the server's own
/// `stepUpText` (`src/web/client-api/step-up.ts`). What goes on the wire is `keyId` and
/// `signature` and nothing else; how the key was unlocked stays on the phone, and is not coded.
public struct StepUpProof: Codable, Sendable, Equatable {
    /// The `stepUpKeyId` the device registered.
    public let keyId: String
    /// The signature: ECDSA P-256 over SHA-256, DER, base64url without padding.
    public let signature: String

    public init(keyId: String, signature: String) {
        self.keyId = keyId
        self.signature = signature
    }

    /// How the key was unlocked for this proof, for the app's own records.
    public var assuranceLevel: StepUpAssuranceLevel?
    /// The two digits the person typed on a phone with no screen lock, for the app's own check.
    public var challengeConfirmationCode: String?

    enum CodingKeys: String, CodingKey {
        case keyId, signature
    }
}

/// `decision` of `ApprovalDecision`: the server's list is open, and a phone sends one of these two.
public enum ApprovalVerdict: String, Codable, Sendable, Equatable {
    case allow
    case deny
}

/// `ApprovalDecision`: the body of `POST /api/v1/approvals/{id}` (`docs/110 §4.4`). Allowing what
/// leaves the box or touches authority (`InboxItem.stepUpRequired`) carries a proof; refusing never
/// does, because refusing has no effect to guard.
public struct ApprovalDecision: Codable, Sendable, Equatable {
    public let decision: ApprovalVerdict
    /// For `allow`: `once` (this call) or `session` (this agent's turn). `always` is refused.
    public let scope: ApprovalGrantScope?
    /// For `deny`: what the agent is told.
    public let reason: String?
    public let stepUp: StepUpProof?

    public init(decision: ApprovalVerdict, scope: ApprovalGrantScope? = nil, reason: String? = nil, stepUp: StepUpProof? = nil) {
        self.decision = decision
        self.scope = scope
        self.reason = reason
        self.stepUp = stepUp
    }
}

/// `action` of `InboxAnswer`: one of the item's `actions`, as the contract names them.
public enum InboxAction: String, Codable, Sendable, Equatable, CaseIterable {
    case allow, deny, approve, edit, reject, answer, save, dismiss, done, stop
    case keepOpen = "keep-open"
    case putOff = "put-off"
    /// Resuming an agent LumenBox paused, from an item that ends the pause: never an answer to
    /// the item — `POST /agents/{id}/resume` takes it (`AgentControlFlow`).
    case resume
    case openOnPage = "open-on-page"
}

/// `InboxAnswer`: the body of `POST /api/v1/inbox/{id}/answer`. Approving or editing a draft and
/// saving a secret carry a proof (`src/web/client-api/inbox.ts`: the edit's covers the words sent
/// instead, the save's the value). A `value` goes to the vault and nowhere else: it is never written
/// to a transcript, a log, or a retry's memory, so an answer with one is never queued.
public struct InboxAnswer: Codable, Sendable, Equatable {
    public let action: InboxAction
    /// For `answer`: the words, or one of the question's `options`.
    public let text: String?
    /// For `edit`: the words to send instead.
    public let body: String?
    /// For `reject`: what the agent is told.
    public let reason: String?
    /// For `save`: the secret.
    public let value: String?
    public let stepUp: StepUpProof?

    public init(action: InboxAction, text: String? = nil, body: String? = nil, reason: String? = nil, value: String? = nil, stepUp: StepUpProof? = nil) {
        self.action = action
        self.text = text
        self.body = body
        self.reason = reason
        self.value = value
        self.stepUp = stepUp
    }
}

public struct WakePayload: Codable, Sendable, Equatable {
    public let connId: String
    public let seq: Int

    public init(connId: String, seq: Int) {
        self.connId = connId
        self.seq = seq
    }
}

public struct ApiErrorEnvelope: Codable, Sendable, Equatable, Error {
    public let code: String
    public let error: String
    public let requestId: String?

    public var isAccessRemoved: Bool {
        code == "access-removed"
    }

    public init(code: String, error: String, requestId: String? = nil) {
        self.code = code
        self.error = error
        self.requestId = requestId
    }
}
