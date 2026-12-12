// Additional API v1.29 resources. Wire values remain open to additions from newer servers.

public struct InboxReply: Codable, Sendable, Equatable {
    public let id: String
    public let destination: String
    public let at: String
    public let content: String
    public let fate: String
    public let canResend: Bool
    public let canDiscard: Bool
    public let recoveryToken: String
}

public struct InboxReplyDecision: Codable, Sendable, Equatable {
    public let action: String
    public let recoveryToken: String

    public init(
        action: String,
        recoveryToken: String
    ) {
        self.action = action
        self.recoveryToken = recoveryToken
    }
}

public struct InboxReplyAck: Codable, Sendable, Equatable {
    public let id: String
    public let outcome: String
    public let at: String
}

public struct PushDiagnostics: Codable, Sendable, Equatable {
    public let deviceId: String
    public let pushOn: Bool
    public let registered: Bool
    public let level: String?
    public let quietNow: Bool?
    public let quietCatchUp: String?
    public let items: [PushDispatch]
}

public struct PushDispatch: Codable, Sendable, Equatable {
    public let at: String
    public let seq: Int64?
    public let kind: String?
    public let outcome: String
    public let gatewayError: String?
    public let reason: String
}

public struct LedgerEvent: Codable, Sendable, Equatable {
    public let id: String
    public let at: String
    public let agentId: String
    public let agentName: String?
    public let source: EventSource
    public let urgency: String
    public let words: String?
    public let replyTo: EventReply
    public let disposition: String
    public let open: Bool
    public let conversationId: String?
    public let routineId: String?
    public let routineName: String?
    public let steps: [EventStep]
    public let background: [EventWork]
}

public struct EventSource: Codable, Sendable, Equatable {
    public let kind: String
    public let name: String
}

public struct EventReply: Codable, Sendable, Equatable {
    public let kind: String
    public let chat: String?
}

public struct EventStep: Codable, Sendable, Equatable {
    public let how: String
    public let at: String
    public let detail: String?
    public let cause: String?
    public let since: String?
    public let by: String?
}

public struct EventWork: Codable, Sendable, Equatable {
    public let forkId: String
    public let state: String
}

public struct EventPage: Codable, Sendable, Equatable {
    public let items: [LedgerEvent]
    public let nextCursor: String?
}

public struct RoutineRun: Codable, Sendable, Equatable {
    public let startedAt: String
    public let endedAt: String?
    public let outcome: String
    public let reason: String?
    public let code: String?
    public let agentId: String?
    public let agentName: String?
    public let conversationId: String?
    public let output: String?
    public let manual: Bool?
    public let retry: Int64?
    public let check: String?
    public let checkSaid: String?
    public let tokens: Int64?
}

public struct RoutineStall: Codable, Sendable, Equatable {
    public let count: Int64
    public let since: String
    public let latestAt: String
    public let code: String
    public let reason: String
    public let card: RoutineStallCard?
    public let by: String?
    public let wayOut: String
    public let held: Bool
}

public struct RoutineStallCard: Codable, Sendable, Equatable {
    public let id: String
    public let title: String?
}

public struct RoutineHold: Codable, Sendable, Equatable {
    public let at: String
    public let by: String
    public let code: String
    public let reason: String
}

public struct RoutineRunPage: Codable, Sendable, Equatable {
    public let routineId: String
    public let routineName: String?
    public let items: [RoutineRun]
    public let stall: RoutineStall?
    public let hold: RoutineHold?
    public let failures: Int64
    public let doneMeans: String
}

public struct Fork: Codable, Sendable, Equatable {
    public let id: String
    public let conversationId: String
    public let parentConversationId: String
    public let agentId: String
    public let agentName: String?
    public let title: String
    public let brief: String
    public let status: String
    public let reason: String?
    public let waitingFor: String?
    public let waitingApprovalId: String?
    public let activity: String?
    public let workId: String?
    public let handover: ForkHandover?
    public let mode: String?
    public let model: String?
    public let worktreeBranch: String?
    public let worktreeStatus: String?
    public let tokens: Int64?
    public let modelCalls: Int64?
    public let startedAt: String
    public let updatedAt: String
    public let steps: [ForkStep]?
}

public struct ForkHandover: Codable, Sendable, Equatable {
    public let forwardedRequest: String?
    public let scope: String?
    public let doNotTouch: [String]?
    public let doneWhen: String?
}

public struct ForkStep: Codable, Sendable, Equatable {
    public let event: String
    public let at: String
    public let status: String?
    public let detail: String?
}

public struct ForkList: Codable, Sendable, Equatable {
    public let items: [Fork]
    public let total: Int64
    public let done: Int64
    public let active: Int64
}

public struct ForkCancel: Codable, Sendable, Equatable {
    public let reason: String?

    public init(
        reason: String? = nil
    ) {
        self.reason = reason
    }
}

public struct ForkCancelled: Codable, Sendable, Equatable {
    public let id: String
    public let status: String
    public let stopped: Bool
    public let at: String
}

public struct MessageAttachment: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let sizeBytes: Int64?
    public let mimeType: String?
    public let deliverableId: String?
    public let unavailable: Bool?
    public let unavailableReason: String?
}

public struct Attachment: Codable, Sendable, Equatable {
    public let id: String
    public let conversationId: String
    public let name: String
    public let mimeType: String
    public let sizeBytes: Int64
    public let sha256: String
    public let url: String
    public let urlExpiresAt: String
}

public struct StartConversation: Codable, Sendable, Equatable {
    public let clientMessageId: String
    public let agentId: String
    public let text: String
    public let attachmentIds: [String]?
    public let forwardedContext: ForwardedContext?

    public init(
        clientMessageId: String,
        agentId: String,
        text: String,
        attachmentIds: [String]? = nil,
        forwardedContext: ForwardedContext? = nil
    ) {
        self.clientMessageId = clientMessageId
        self.agentId = agentId
        self.text = text
        self.attachmentIds = attachmentIds
        self.forwardedContext = forwardedContext
    }
}

public struct ForwardedContext: Codable, Sendable, Equatable {
    public let sourceApp: String?
    public let title: String?
    public let url: String?
    public let records: [ForwardedRecord]?

    public init(
        sourceApp: String? = nil,
        title: String? = nil,
        url: String? = nil,
        records: [ForwardedRecord]? = nil
    ) {
        self.sourceApp = sourceApp
        self.title = title
        self.url = url
        self.records = records
    }
}

public struct ForwardedRecord: Codable, Sendable, Equatable {
    public let from: String?
    public let at: String?
    public let text: String

    public init(
        from: String? = nil,
        at: String? = nil,
        text: String
    ) {
        self.from = from
        self.at = at
        self.text = text
    }
}

public struct ConversationStarted: Codable, Sendable, Equatable {
    public let conversation: Conversation
    public let sent: MessageSent
}

public struct Template: Codable, Sendable, Equatable {
    public let id: String
    public let kind: String
    public let name: String
    public let title: String?
    public let summary: String?
    public let domain: String?
    public let skills: [String]
    public let routines: [String]
    public let connectors: [String]
    public let team: [TemplateMember]?
}

public struct TemplateMember: Codable, Sendable, Equatable {
    public let name: String
    public let title: String?
}

public struct TemplatePage: Codable, Sendable, Equatable {
    public let items: [Template]
}

public struct Skill: Codable, Sendable, Equatable {
    public let slug: String
    public let name: String
    public let description: String
    public let useText: String
}

public struct SkillPage: Codable, Sendable, Equatable {
    public let items: [Skill]
}

public struct Routine: Codable, Sendable, Equatable {
    public let id: String
    public let boxId: String?
    public let name: String
    public let kind: String
    public let schedule: String
    public let described: String
    public let timezone: String?
    public let agentId: String?
    public let agentName: String?
    public let enabled: Bool
    public let hold: RoutineHold?
    public let mode: String
    public let running: Bool
    public let nextRunAt: String?
    public let lastRunAt: String?
    public let failures: Int64
}

public struct RoutinePage: Codable, Sendable, Equatable {
    public let items: [Routine]
}

public struct RoutineUpdate: Codable, Sendable, Equatable {
    public let enabled: Bool

    public init(
        enabled: Bool
    ) {
        self.enabled = enabled
    }
}

public struct Box: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let state: String
    public let handedFrom: BoxHandOver?
    public let needsYou: Int64?
}

public struct BoxHandOver: Codable, Sendable, Equatable {
    public let name: String
    public let at: String
    public let signIns: String
}

public struct BoxList: Codable, Sendable, Equatable {
    public let items: [Box]
}

public struct InboxReceipt: Codable, Sendable, Equatable {
    public let id: String
    public let itemId: String
    public let kind: String
    public let outcome: String
    public let at: String
    public let by: InboxReceiptBy
    public let agentId: String?
    public let agentName: String?
    public let workId: String?
    public let title: String?
    public let text: String?
    public let files: [InboxReceiptFile]?
    public let approval: InboxReceiptApproval?
}

public struct InboxReceiptBy: Codable, Sendable, Equatable {
    public let kind: String
    public let name: String?
    public let you: Bool?
    public let door: String?
    public let agentId: String?
    public let deviceId: String?
}

public struct InboxReceiptFile: Codable, Sendable, Equatable {
    public let name: String
    public let mimeType: String?
    public let sizeBytes: Int64?
}

public struct InboxReceiptApproval: Codable, Sendable, Equatable {
    public let id: String
    public let decision: String
    public let action: String?
    public let detail: String?
    public let reason: String?
}

public struct InboxReceiptPage: Codable, Sendable, Equatable {
    public let items: [InboxReceipt]
    public let durableSeq: Int64
    public let hasMore: Bool
    public let reset: Bool
}

public struct AgentUnreadIn: Codable, Sendable, Equatable {
    public let conversationId: String
    public let count: Int64
}

public struct ConversationLatest: Codable, Sendable, Equatable {
    public let messageId: String
    public let kind: String
    public let from: String?
    public let at: String?
    public let summary: String?
}

public struct AgentPause: Codable, Sendable, Equatable {
    public let at: String?
    public let by: String
    public let reason: String?
}

public struct AgentPauseRequest: Codable, Sendable, Equatable {
    public let reason: String?

    public init(
        reason: String? = nil
    ) {
        self.reason = reason
    }
}

public struct AgentResumeRequest: Codable, Sendable, Equatable {
    public let stepUp: StepUpProof?

    public init(
        stepUp: StepUpProof? = nil
    ) {
        self.stepUp = stepUp
    }
}

public struct AgentPauseAck: Codable, Sendable, Equatable {
    public let agentId: String
    public let outcome: String
    public let paused: Bool
    public let pause: AgentPause?
    public let at: String
}

public struct InboxAllowRequest: Codable, Sendable, Equatable {
    public let items: [InboxAllowItem]

    public init(
        items: [InboxAllowItem]
    ) {
        self.items = items
    }
}

public struct InboxAllowItem: Codable, Sendable, Equatable {
    public let id: String
    public let fingerprint: String
    public let scope: String?

    public init(
        id: String,
        fingerprint: String,
        scope: String? = nil
    ) {
        self.id = id
        self.fingerprint = fingerprint
        self.scope = scope
    }
}

public struct InboxAllowResult: Codable, Sendable, Equatable {
    public let results: [InboxAllowOutcome]
    public let at: String
}

public struct InboxAllowOutcome: Codable, Sendable, Equatable {
    public let id: String
    public let outcome: String
    public let refusal: String?
}
