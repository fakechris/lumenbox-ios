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

public enum InstallationMode: String, Codable, Sendable, Equatable {
    case singleMachine = "single-machine"
    case organisation = "organisation"
}

public struct ServerInstallationDescriptor: Codable, Sendable, Equatable {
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

public struct ServerMeta: Codable, Sendable, Equatable {
    public let api: String
    public let server: String
    public let installation: ServerInstallationDescriptor
    public let capabilities: [String]
    public let preview: [String]

    public init(
        api: String,
        server: String,
        installation: ServerInstallationDescriptor,
        capabilities: [String] = [],
        preview: [String] = []
    ) {
        self.api = api
        self.server = server
        self.installation = installation
        self.capabilities = capabilities
        self.preview = preview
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
public enum StepUpAssuranceLevel: String, Codable, Sendable, Equatable {
    case hardwareBiometric = "hardware_biometric"
    case deviceCredential = "device_credential"
    case appExplicitChallenge = "app_explicit_challenge"
}

public struct StepUpProof: Codable, Sendable, Equatable {
    public let keyId: String
    public let approvalId: String
    public let decision: String
    public let signatureBase64Url: String
    public let assuranceLevel: OpenEnum<StepUpAssuranceLevel>?
    public let challengeConfirmationCode: String?

    public init(
        keyId: String,
        approvalId: String,
        decision: String,
        signatureBase64Url: String,
        assuranceLevel: OpenEnum<StepUpAssuranceLevel>? = nil,
        challengeConfirmationCode: String? = nil
    ) {
        self.keyId = keyId
        self.approvalId = approvalId
        self.decision = decision
        self.signatureBase64Url = signatureBase64Url
        self.assuranceLevel = assuranceLevel
        self.challengeConfirmationCode = challengeConfirmationCode
    }
}

/// Discriminated `/api/v1/inbox` item (`docs/106 §4.2`, `docs/110 §1`):
/// unknown future decision kinds decode into `.other` with their summary sentence so older store
/// builds keep rendering the inbox and linking out cleanly.
public enum InboxDecisionItem: Codable, Sendable, Equatable, Identifiable {
    case toolApproval(id: String, summary: String, toolName: String, stepUpRequired: Bool)
    case outboxDraft(id: String, summary: String, channel: String)
    case question(id: String, summary: String, options: [String])
    case secretPrompt(id: String, summary: String, secretName: String)
    case closeProposal(id: String, summary: String, workId: String)
    case other(id: String, rawKind: String, summary: String)

    public var id: String {
        switch self {
        case .toolApproval(let id, _, _, _),
             .outboxDraft(let id, _, _),
             .question(let id, _, _),
             .secretPrompt(let id, _, _),
             .closeProposal(let id, _, _),
             .other(let id, _, _):
            return id
        }
    }

    public var summary: String {
        switch self {
        case .toolApproval(_, let summary, _, _),
             .outboxDraft(_, let summary, _),
             .question(_, let summary, _),
             .secretPrompt(_, let summary, _),
             .closeProposal(_, let summary, _),
             .other(_, _, let summary):
            return summary
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case kind
        case summary
        case toolName
        case stepUpRequired
        case channel
        case options
        case secretName
        case workId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decode(String.self, forKey: .id)
        let kind = try c.decode(String.self, forKey: .kind)
        let summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? kind

        switch kind {
        case "tool_approval":
            let toolName = try c.decodeIfPresent(String.self, forKey: .toolName) ?? "tool"
            let stepUp = try c.decodeIfPresent(Bool.self, forKey: .stepUpRequired) ?? false
            self = .toolApproval(id: id, summary: summary, toolName: toolName, stepUpRequired: stepUp)
        case "outbox_draft":
            let channel = try c.decodeIfPresent(String.self, forKey: .channel) ?? "external"
            self = .outboxDraft(id: id, summary: summary, channel: channel)
        case "question":
            let options = try c.decodeIfPresent([String].self, forKey: .options) ?? []
            self = .question(id: id, summary: summary, options: options)
        case "secret_prompt":
            let name = try c.decodeIfPresent(String.self, forKey: .secretName) ?? "SECRET"
            self = .secretPrompt(id: id, summary: summary, secretName: name)
        case "close_proposal":
            let workId = try c.decodeIfPresent(String.self, forKey: .workId) ?? ""
            self = .closeProposal(id: id, summary: summary, workId: workId)
        default:
            self = .other(id: id, rawKind: kind, summary: summary)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(summary, forKey: .summary)
        switch self {
        case .toolApproval(_, _, let toolName, let stepUpRequired):
            try c.encode("tool_approval", forKey: .kind)
            try c.encode(toolName, forKey: .toolName)
            try c.encode(stepUpRequired, forKey: .stepUpRequired)
        case .outboxDraft(_, _, let channel):
            try c.encode("outbox_draft", forKey: .kind)
            try c.encode(channel, forKey: .channel)
        case .question(_, _, let options):
            try c.encode("question", forKey: .kind)
            try c.encode(options, forKey: .options)
        case .secretPrompt(_, _, let secretName):
            try c.encode("secret_prompt", forKey: .kind)
            try c.encode(secretName, forKey: .secretName)
        case .closeProposal(_, _, let workId):
            try c.encode("close_proposal", forKey: .kind)
            try c.encode(workId, forKey: .workId)
        case .other(_, let rawKind, _):
            try c.encode(rawKind, forKey: .kind)
        }
    }
}

public struct DeviceTokenPair: Codable, Sendable, Equatable {
    public let accessToken: String
    public let refreshToken: String
    public let expiresInSeconds: Int

    public init(accessToken: String, refreshToken: String, expiresInSeconds: Int) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresInSeconds = expiresInSeconds
    }
}

public struct NotificationSummary: Codable, Sendable, Equatable {
    public let seq: Int
    public let kind: String
    public let title: String
    public let body: String
    public let createdAt: String

    public init(seq: Int, kind: String, title: String, body: String, createdAt: String) {
        self.seq = seq
        self.kind = kind
        self.title = title
        self.body = body
        self.createdAt = createdAt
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
