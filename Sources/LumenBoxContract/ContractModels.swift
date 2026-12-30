import Foundation

// What the inbox, the board, conversations and desktops send and take, field for field as the
// contract package names it (`Contracts/lumenbox-contract`, `lumenbox-contract` 1.34.30). Written
// from `openapi/v1.openapi.json`; `ContractPackageTests` reads every example in the package with
// these, and fails when the package names a resource that has no model here. As in
// `DeviceModels.swift`: extensible enumerations arrive as `OpenEnum`, and times stay strings.

// MARK: - Agents

/// `Agent`: one of the installation's agents.
public struct Agent: Codable, Sendable, Equatable, Identifiable {
    public private(set) var unreadCount: Int64?
    public private(set) var unreadIn: [AgentUnreadIn]?
    public private(set) var pause: AgentPause?

    public enum Status: String, Codable, Sendable, Equatable {
        /// In a turn now.
        case working
        /// Not.
        case idle
    }

    public let id: String
    public let name: String
    /// A short subtitle.
    public let title: String?
    /// What the agent is for, as its profile says.
    public let description: String?
    /// The box the agent works in.
    public let boxId: String
    public let boxName: String
    /// The teams the agent is on.
    public let teams: [String]
    public let status: OpenEnum<Status>
    /// Whether a direct message from the person reaches this agent.
    public let isHome: Bool
    /// Whether its sandbox has a desktop to watch now (`POST /desktops/{agentId}/tickets`). Like
    /// `status`, not a durable fact.
    public let hasDesktop: Bool?

    public init(
        id: String,
        name: String,
        title: String? = nil,
        description: String? = nil,
        boxId: String,
        boxName: String,
        teams: [String],
        status: OpenEnum<Status>,
        isHome: Bool,
        hasDesktop: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.title = title
        self.description = description
        self.boxId = boxId
        self.boxName = boxName
        self.teams = teams
        self.status = status
        self.isHome = isHome
        self.hasDesktop = hasDesktop
    }
}

/// `AgentPage`.
public struct AgentPage: Codable, Sendable, Equatable {
    public let items: [Agent]
    /// The next page's cursor; absent on the last page.
    public let nextCursor: String?

    public init(items: [Agent], nextCursor: String? = nil) {
        self.items = items
        self.nextCursor = nextCursor
    }
}

// MARK: - Work and the board

/// The board's state (`Work.state`, and the `id` of a `BoardColumn`).
public enum WorkState: String, Codable, Sendable, Equatable, CaseIterable {
    /// Asked for, not started (the page's "ready").
    case open
    /// Being worked on (the page's "in progress").
    case doing
    /// Waiting on something or somebody.
    case blocked
    /// Handed in, waiting for a reviewer. When the person is that somebody, `waitsOnMe` is true.
    case review
    /// Accepted.
    case done
    /// Given up, kept for the record.
    case dropped
}

/// `DeliverableRef`: what a work handed over, as `Work` lists it.
public struct DeliverableRef: Codable, Sendable, Equatable, Identifiable {
    public private(set) var path: String?

    /// What `GET /deliverables/{id}` names. Opaque.
    public let id: String
    public let name: String
    public let sizeBytes: Int64
    /// What it is, in the agent's words.
    public let note: String?
    /// When it was handed over.
    public let at: String

    public init(id: String, name: String, sizeBytes: Int64, note: String? = nil, at: String) {
        self.id = id
        self.name = name
        self.sizeBytes = sizeBytes
        self.note = note
        self.at = at
    }
}

/// `Work`: one card of the board.
public struct Work: Codable, Sendable, Equatable, Identifiable {
    public let displayState: String?
    public let activity: String?
    public private(set) var stage: String?
    public private(set) var needsPerson: Bool?
    public private(set) var waitReason: String?
    public private(set) var waitEndsWhen: String?
    public private(set) var settled: String?
    public private(set) var settledAt: String?

    /// What the person owes on it, when `waitsOnMe`.
    public enum WaitKind: String, Codable, Sendable, Equatable {
        case question, review
        case closeProposal = "close-proposal"
        case reauthorize, flagged, nudged
        case waiting
    }

    public let id: String
    /// What it is, in a line.
    public let title: String
    public let state: OpenEnum<WorkState>
    /// The top-level work this belongs to: its own id when nothing made it, else the id of the work
    /// at the top of what made it.
    public let topLevelId: String
    /// The work this was made for, when it was made for another.
    public let parentId: String?
    /// The agent doing it, when one is and the caller may read that agent.
    public let agentId: String?
    public let agentName: String?
    /// The conversation it was asked in. Present when the caller may read that conversation.
    public let conversationId: String?
    /// Whether the person owes something on it now: an answer, a review, a decision.
    public let waitsOnMe: Bool
    public let waitKind: OpenEnum<WaitKind>?
    /// The newest thing said about what was done (the result so far), cut to 700 characters.
    public let summary: String?
    /// The request in full. Absent for a service credential whose view does not include
    /// conversation text.
    public let description: String?
    /// What it handed over: ids within this work.
    public let deliverableIds: [String]
    /// What it handed over, newest last.
    public let deliverables: [DeliverableRef]?
    /// When it is due: a date (`2026-12-01`) or a time, as given.
    public let due: String?
    public let createdAt: String
    public let updatedAt: String

    public init(
        id: String,
        title: String,
        state: OpenEnum<WorkState>,
        topLevelId: String,
        parentId: String? = nil,
        agentId: String? = nil,
        agentName: String? = nil,
        conversationId: String? = nil,
        waitsOnMe: Bool,
        waitKind: OpenEnum<WaitKind>? = nil,
        displayState: String? = nil,
        activity: String? = nil,
        stage: String? = nil,
        needsPerson: Bool? = nil,
        waitReason: String? = nil,
        waitEndsWhen: String? = nil,
        settled: String? = nil,
        settledAt: String? = nil,
        summary: String? = nil,
        description: String? = nil,
        deliverableIds: [String],
        deliverables: [DeliverableRef]? = nil,
        due: String? = nil,
        createdAt: String,
        updatedAt: String
    ) {
        self.id = id
        self.title = title
        self.state = state
        self.topLevelId = topLevelId
        self.parentId = parentId
        self.agentId = agentId
        self.agentName = agentName
        self.conversationId = conversationId
        self.waitsOnMe = waitsOnMe
        self.waitKind = waitKind
        self.displayState = displayState
        self.activity = activity
        self.stage = stage
        self.needsPerson = needsPerson
        self.waitReason = waitReason
        self.waitEndsWhen = waitEndsWhen
        self.settled = settled
        self.settledAt = settledAt
        self.summary = summary
        self.description = description
        self.deliverableIds = deliverableIds
        self.deliverables = deliverables
        self.due = due
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

/// All authorized matches before paging. waitsOnMe overlaps the activity buckets.
public struct WorkCounts: Codable, Sendable, Equatable {
    public let running, queued, waiting, blocked, ended, unknown, waitsOnMe: Int
}

/// `WorkPage`.
public struct WorkPage: Codable, Sendable, Equatable {
    public let items: [Work]
    public let counts: WorkCounts?
    public let nextCursor: String?

    public init(items: [Work], nextCursor: String? = nil, counts: WorkCounts? = nil) {
        self.counts = counts
        self.items = items
        self.nextCursor = nextCursor
    }
}

/// `BoardColumn`: one state of the board.
public struct BoardColumn: Codable, Sendable, Equatable {
    /// The column's state.
    public let id: OpenEnum<WorkState>
    /// The column's name, in the request's language.
    public let title: String
    /// How much work is in the column; `cards` holds the first `limit` of it. The rest:
    /// `GET /work?state=`.
    public let total: Int
    /// The column's work, in board order.
    public let cards: [Work]

    public init(id: OpenEnum<WorkState>, title: String, total: Int, cards: [Work]) {
        self.id = id
        self.title = title
        self.total = total
        self.cards = cards
    }
}

/// `Board`: one column per state, in board order.
public struct Board: Codable, Sendable, Equatable {
    public let columns: [BoardColumn]

    public init(columns: [BoardColumn]) {
        self.columns = columns
    }
}

/// `WorkChange`: one line of a work's history.
public struct WorkChange: Codable, Sendable, Equatable {
    /// Who made the change.
    public enum ByKind: String, Codable, Sendable, Equatable {
        case person, agent
        /// The installation itself (a reminder, a check, a restart).
        case system
    }

    /// When.
    public let at: String
    public let byKind: OpenEnum<ByKind>
    /// Their id, for a person or an agent.
    public let byId: String?
    public let byName: String?
    /// The state it moved to, when it moved.
    public let state: OpenEnum<WorkState>?
    /// The agent it was handed to, when this change handed it on.
    public let agentId: String?
    /// What was said with it. Absent for a service credential whose view does not include
    /// conversation text.
    public let note: String?

    public init(
        at: String,
        byKind: OpenEnum<ByKind>,
        byId: String? = nil,
        byName: String? = nil,
        state: OpenEnum<WorkState>? = nil,
        agentId: String? = nil,
        note: String? = nil
    ) {
        self.at = at
        self.byKind = byKind
        self.byId = byId
        self.byName = byName
        self.state = state
        self.agentId = agentId
        self.note = note
    }
}

/// `WorkChangePage`.
public struct WorkChangePage: Codable, Sendable, Equatable {
    public let items: [WorkChange]
    public let nextCursor: String?

    public init(items: [WorkChange], nextCursor: String? = nil) {
        self.items = items
        self.nextCursor = nextCursor
    }
}

// MARK: - The change ledger

/// `ChangeRecord`: one change, as `GET /changes` lists and `/events` pushes.
public struct ChangeRecord: Codable, Sendable, Equatable {
    /// What changed.
    public enum ChangeType: String, Codable, Sendable, Equatable {
        case work, agent, inbox, conversation, message, deliverable
    }

    public enum Op: String, Codable, Sendable, Equatable {
        /// It is new or changed.
        case upsert
        /// It is gone.
        case delete
    }

    /// Rises with every change, across restarts: the position to resume from.
    public let seq: Int64
    /// When it changed.
    public let at: String
    public let type: OpenEnum<ChangeType>
    /// Its id.
    public let id: String
    public let op: OpenEnum<Op>
    /// For a `message`: the conversation it is in.
    public let conversationId: String?
    /// For a `deliverable`: the work it was handed over for.
    public let workId: String?

    public init(seq: Int64, at: String, type: OpenEnum<ChangeType>, id: String, op: OpenEnum<Op>, conversationId: String? = nil, workId: String? = nil) {
        self.seq = seq
        self.at = at
        self.type = type
        self.id = id
        self.op = op
        self.conversationId = conversationId
        self.workId = workId
    }
}

/// `Changes`: the answer of `GET /changes`.
public struct Changes: Codable, Sendable, Equatable {
    /// The changes the caller may be told of.
    public let items: [ChangeRecord]
    /// Send it as `since` next time: everything up to it has been looked at.
    public let durableSeq: Int64
    /// Whether more changes follow `durableSeq` now: ask again at once.
    public let hasMore: Bool
    /// Whether the client must reload instead.
    public let reset: Bool

    public init(items: [ChangeRecord], durableSeq: Int64, hasMore: Bool, reset: Bool) {
        self.items = items
        self.durableSeq = durableSeq
        self.hasMore = hasMore
        self.reset = reset
    }
}

// MARK: - Conversations

/// `Conversation`.
public struct Conversation: Codable, Sendable, Equatable, Identifiable {
    public private(set) var mainConversationId: String?
    public private(set) var routineId: String?
    public private(set) var hasUnread: Bool?
    public private(set) var unreadCount: Int64?
    public private(set) var lastActivityAt: String?
    public private(set) var lastViewedAt: String?
    public private(set) var latest: ConversationLatest?

    public enum Kind: String, Codable, Sendable, Equatable {
        /// The agent's own, the page's chat.
        case main
        /// An outside chat's (DingTalk, Feishu).
        case chat
        /// Another thread.
        case other
    }

    /// The conversation: what `/conversations/{id}/…` names. Opaque.
    public let id: String
    /// The agent it is with.
    public let agentId: String
    public let agentName: String
    public let kind: OpenEnum<Kind>
    /// Its first line, or the agent's name for `main`.
    public let title: String
    /// When something was last written in it.
    public let updatedAt: String?
    /// Whether the agent is in a turn in it now.
    public let running: Bool
    /// Whether the caller may send in it: a driver's credential with `chat:write`.
    public let canWrite: Bool
    /// What the caller sent here that the agent has not read yet, oldest first: queued behind what
    /// it is doing, or held (`unreadSentIds`). Absent when there is none.
    public let unreadSentIds: [String]?

    public init(id: String, agentId: String, agentName: String, kind: OpenEnum<Kind>, title: String, updatedAt: String? = nil, running: Bool, canWrite: Bool, unreadSentIds: [String]? = nil) {
        self.id = id
        self.agentId = agentId
        self.agentName = agentName
        self.kind = kind
        self.title = title
        self.updatedAt = updatedAt
        self.running = running
        self.canWrite = canWrite
        self.unreadSentIds = unreadSentIds
    }
}

/// `ConversationPage`.
public struct ConversationPage: Codable, Sendable, Equatable {
    public let items: [Conversation]
    public let nextCursor: String?

    public init(items: [Conversation], nextCursor: String? = nil) {
        self.items = items
        self.nextCursor = nextCursor
    }
}

/// `MessageCard`: a card the agent put in the conversation.
public struct MessageCard: Codable, Sendable, Equatable {
    /// The card: what `POST …/card-actions` names.
    public let surfaceId: String
    public let title: String?
    /// The card as A2UI v0.9 messages, a JSON array in a string, as the page draws it.
    public let a2ui: String
    /// The agent took the card away.
    public let closed: Bool?

    public init(surfaceId: String, title: String? = nil, a2ui: String, closed: Bool? = nil) {
        self.surfaceId = surfaceId
        self.title = title
        self.a2ui = a2ui
        self.closed = closed
    }
}

/// `MessageQuestion`: what a `question` message asks.
public struct MessageQuestion: Codable, Sendable, Equatable {
    public let question: String
    /// The answers it offered.
    public let options: [String]?
    /// What it does with no answer.
    public let fallback: String?

    public init(question: String, options: [String]? = nil, fallback: String? = nil) {
        self.question = question
        self.options = options
        self.fallback = fallback
    }
}

public struct SidechatLink: Codable, Sendable, Equatable {
    public let conversationId: String
    public let title: String
}

public struct StartSidechat: Codable, Sendable, Equatable {
    public let sidePoint: String
    public let text: String
    public let clientMessageId: String

    public init(sidePoint: String, text: String, clientMessageId: String = UUID().uuidString) {
        self.sidePoint = sidePoint
        self.text = text
        self.clientMessageId = clientMessageId
    }
}

public struct MessageFileReference: Codable, Sendable, Equatable {
    public let href: String
    public let name: String
    public let deliverableId: String

    /// No sent copy: go directly through the authorized deliverable endpoint.
    public var attachment: MessageAttachment {
        MessageAttachment(id: deliverableId, name: name, sizeBytes: nil, mimeType: nil,
                          deliverableId: deliverableId, unavailable: true, unavailableReason: nil)
    }
}

/// `Message`: one message of a conversation. Ids rise in the order of the conversation.
public struct Message: Codable, Sendable, Equatable, Identifiable {
    public private(set) var fileReferences: [MessageFileReference]?
    public private(set) var sidePoint: String?
    public private(set) var sidechats: [SidechatLink]?
    public private(set) var attachments: [MessageAttachment]?
    public private(set) var routineId: String?

    public enum Kind: String, Codable, Sendable, Equatable {
        /// What a person said.
        case person
        /// What the agent said.
        case agent
        /// Another agent's message.
        case teammate
        case notice, status, card, question, steps
    }

    /// The message. Opaque.
    public let id: String
    public let conversationId: String
    public let kind: OpenEnum<Kind>
    /// When it was written, when the record kept the time.
    public let at: String?
    /// The words, for `person`, `agent`, `teammate` and `status`.
    public let text: String?
    /// Who it is from: a teammate's name, or the chat a person wrote in.
    public let from: String?
    /// An agent's words beside its steps: commentary rather than its answer.
    public let aside: Bool?
    /// For a `notice`: what started the turn.
    public let label: String?
    /// Files the agent sent with these words.
    public let files: [String]?
    /// For `person`: the `messageId`s of what was sent and is answered here.
    public let sentIds: [String]?
    public let card: MessageCard?
    public let question: MessageQuestion?
    /// For `steps`: what the agent did, one line each.
    public let steps: [String]?

    public init(
        id: String,
        conversationId: String,
        kind: OpenEnum<Kind>,
        at: String? = nil,
        text: String? = nil,
        from: String? = nil,
        aside: Bool? = nil,
        label: String? = nil,
        files: [String]? = nil,
        sentIds: [String]? = nil,
        card: MessageCard? = nil,
        question: MessageQuestion? = nil,
        steps: [String]? = nil,
        attachments: [MessageAttachment]? = nil,
        fileReferences: [MessageFileReference]? = nil,
        sidePoint: String? = nil,
        sidechats: [SidechatLink]? = nil
    ) {
        self.sidePoint = sidePoint
        self.sidechats = sidechats
        self.id = id
        self.conversationId = conversationId
        self.kind = kind
        self.at = at
        self.text = text
        self.from = from
        self.aside = aside
        self.label = label
        self.files = files
        self.sentIds = sentIds
        self.card = card
        self.question = question
        self.steps = steps
        self.attachments = attachments
        self.fileReferences = fileReferences
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        conversationId = try fields.decode(String.self, forKey: .conversationId)
        kind = try fields.decode(OpenEnum<Kind>.self, forKey: .kind)
        at = try fields.decodeIfPresent(String.self, forKey: .at)
        text = try fields.decodeIfPresent(String.self, forKey: .text)
        from = try fields.decodeIfPresent(String.self, forKey: .from)
        aside = try fields.decodeIfPresent(Bool.self, forKey: .aside)
        label = try fields.decodeIfPresent(String.self, forKey: .label)
        files = try fields.decodeIfPresent([String].self, forKey: .files)
        sentIds = try fields.decodeIfPresent([String].self, forKey: .sentIds)
        card = try? fields.decodeIfPresent(MessageCard.self, forKey: .card)
        question = try fields.decodeIfPresent(MessageQuestion.self, forKey: .question)
        steps = try fields.decodeIfPresent([String].self, forKey: .steps)
        sidePoint = try? fields.decodeIfPresent(String.self, forKey: .sidePoint)
        sidechats = try? fields.decodeIfPresent([SidechatLink].self, forKey: .sidechats)
        routineId = try fields.decodeIfPresent(String.self, forKey: .routineId)
        if fields.contains(.fileReferences) {
            fileReferences = (try? fields.decode([MessageFileReference].self, forKey: .fileReferences)) ?? []
        }
        if var items = try? fields.nestedUnkeyedContainer(forKey: .attachments) {
            var cards: [MessageAttachment] = []
            while !items.isAtEnd {
                let item = try items.superDecoder()
                if let card = try? MessageAttachment(from: item) {
                    cards.append(card)
                }
            }
            attachments = cards
        }
    }
}

/// `MessagePage`.
public struct MessagePage: Codable, Sendable, Equatable {
    public let items: [Message]
    public let nextCursor: String?

    public init(items: [Message], nextCursor: String? = nil) {
        self.items = items
        self.nextCursor = nextCursor
    }
}

/// `SendMessage`: the body of `POST /conversations/{id}/messages`.
public struct SendMessage: Codable, Sendable, Equatable {
    /// The client's own id for this message, kept across retries: a UUID.
    public let clientMessageId: String
    /// The words.
    public let text: String
    /// Files uploaded to this conversation to send with it (`POST /uploads`), at most 10.
    public let attachmentIds: [String]?

    public init(clientMessageId: String, text: String, attachmentIds: [String]? = nil) {
        self.clientMessageId = clientMessageId
        self.text = text
        self.attachmentIds = attachmentIds
    }
}

/// `MessageSent`: what the server answers a message, or a card action, with.
public struct MessageSent: Codable, Sendable, Equatable {
    /// The message's id on the record.
    public let messageId: String
    /// The `clientMessageId` that was sent.
    public let clientMessageId: String
    public let conversationId: String
    /// When it was taken.
    public let acceptedAt: String

    public init(messageId: String, clientMessageId: String, conversationId: String, acceptedAt: String) {
        self.messageId = messageId
        self.clientMessageId = clientMessageId
        self.conversationId = conversationId
        self.acceptedAt = acceptedAt
    }
}

/// `CardAction`: the body of `POST /conversations/{id}/card-actions`.
public struct CardAction: Codable, Sendable, Equatable {
    /// As in `SendMessage`.
    public let clientMessageId: String
    /// The card's `surfaceId`.
    public let surfaceId: String
    /// The action's name, as the card's A2UI names it.
    public let action: String
    /// The action's context, a JSON object in a string, when the card gives one.
    public let contextJson: String?

    public init(clientMessageId: String, surfaceId: String, action: String, contextJson: String? = nil) {
        self.clientMessageId = clientMessageId
        self.surfaceId = surfaceId
        self.action = action
        self.contextJson = contextJson
    }
}

/// `TurnStop`: the answer of `POST /conversations/{id}/stop`.
public struct TurnStop: Codable, Sendable, Equatable {
    public let conversationId: String
    /// Whether a turn was running in it to stop.
    public let stopped: Bool
    /// When.
    public let at: String

    public init(conversationId: String, stopped: Bool, at: String) {
        self.conversationId = conversationId
        self.stopped = stopped
        self.at = at
    }
}

/// `StreamText`: the `text` of a `text` event.
public struct StreamText: Codable, Sendable, Equatable {
    /// The next words.
    public let delta: String
    /// The stable id of the turn writing these words; absent when the server has no turn to name.
    public let turnId: String?

    public init(delta: String, turnId: String? = nil) {
        self.delta = delta
        self.turnId = turnId
    }
}

/// `StreamStep`: the `step` of a `step` event.
public struct StreamStep: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable, Equatable {
        case started, ended
    }

    /// What it is doing, in the request's language.
    public let phrase: String
    public let state: OpenEnum<State>
    /// For `ended`: whether it worked.
    public let ok: Bool?
    /// The stable id of the turn taking this step; absent when the server has no turn to name.
    public let turnId: String?

    public init(phrase: String, state: OpenEnum<State>, ok: Bool? = nil, turnId: String? = nil) {
        self.phrase = phrase
        self.state = state
        self.ok = ok
        self.turnId = turnId
    }
}

/// `StreamTurn`: the `turn` of a `turn` event.
public struct StreamTurn: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable, Equatable {
        case started, ended, failed, stopped
    }

    public let state: OpenEnum<State>
    /// The stable id of this turn; absent when the server has none to name.
    public let turnId: String?

    public init(state: OpenEnum<State>, turnId: String? = nil) {
        self.state = state
        self.turnId = turnId
    }
}

/// `StreamTurnSnapshot`: the `turnSnapshot` of the `turn_snapshot` event, which is the stream's
/// first event each time it opens (`INV-2600`). An absent `activeTurnId` means no turn is running;
/// a present one is the turn every following `turnId` of the stream belongs to, so a client that
/// reconnects can tell a turn still under way from one that ended while it was away.
public struct StreamTurnSnapshot: Codable, Sendable, Equatable {
    /// The stable id of the turn that is running; absent when idle.
    public let activeTurnId: String?

    public init(activeTurnId: String? = nil) {
        self.activeTurnId = activeTurnId
    }

    /// Whether a turn is running.
    public var isRunning: Bool { activeTurnId != nil }
}

/// `StreamMessage`: the `sent` or `message` of an event: an id.
public struct StreamMessage: Codable, Sendable, Equatable {
    public let id: String

    public init(id: String) {
        self.id = id
    }
}

/// `ConversationEvent`: one event of `GET /conversations/{id}/stream`, whose name on the wire is
/// its `kind` and whose data is the object of the same name.
public struct ConversationEvent: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        /// The agent's words as they come.
        case text
        /// A step starting or ending.
        case step
        /// A turn starting or ending.
        case turn
        /// The turn running when the stream opened: always the stream's first event.
        case turnSnapshot = "turn_snapshot"
        /// A message was taken for the record.
        case sent
        /// A message was written to the record.
        case message
    }

    public let kind: OpenEnum<Kind>
    public let text: StreamText?
    public let step: StreamStep?
    public let turn: StreamTurn?
    public let turnSnapshot: StreamTurnSnapshot?
    public let sent: StreamMessage?
    public let message: StreamMessage?

    public init(kind: OpenEnum<Kind>, text: StreamText? = nil, step: StreamStep? = nil, turn: StreamTurn? = nil, turnSnapshot: StreamTurnSnapshot? = nil, sent: StreamMessage? = nil, message: StreamMessage? = nil) {
        self.kind = kind
        self.text = text
        self.step = step
        self.turn = turn
        self.turnSnapshot = turnSnapshot
        self.sent = sent
        self.message = message
    }
}

/// `SendNow`: what `POST /conversations/{id}/messages/{messageId}/send-now` answers. The sender
/// asked that the agent read a queued message now: it interrupts only the current step if it can,
/// or waits for that step, and only the sender may ask, while the message is still queued.
public struct SendNow: Codable, Sendable, Equatable {
    /// The `messageId` that was sent.
    public let messageId: String
    public let conversationId: String

    public init(messageId: String, conversationId: String) {
        self.messageId = messageId
        self.conversationId = conversationId
    }
}

// MARK: - Files, deliverables, desktops

/// `Upload`: what `POST /uploads` answers.
public struct Upload: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case image, voice, file
    }

    /// What `SendMessage.attachmentIds` names.
    public let id: String
    /// The conversation it was uploaded to: only a message there sends it.
    public let conversationId: String
    /// Its name in the sandbox, which may differ from the one given when a file of that name was there.
    public let name: String
    /// The `Content-Type` it was sent with.
    public let mimeType: String
    /// What it is, by `Content-Type`.
    public let kind: OpenEnum<Kind>
    public let sizeBytes: Int64
    /// When `id` stops naming it; the file stays in the sandbox.
    public let expiresAt: String

    public init(id: String, conversationId: String, name: String, mimeType: String, kind: OpenEnum<Kind>, sizeBytes: Int64, expiresAt: String) {
        self.id = id
        self.conversationId = conversationId
        self.name = name
        self.mimeType = mimeType
        self.kind = kind
        self.sizeBytes = sizeBytes
        self.expiresAt = expiresAt
    }
}

/// `Deliverable`: what `GET /deliverables/{id}` answers.
public struct Deliverable: Codable, Sendable, Equatable, Identifiable {
    /// The deliverable.
    public let id: String
    /// The work it was handed over for.
    public let workId: String
    public let name: String
    /// Its type, by its name: what it is sent as when it is one a client may show; otherwise
    /// `application/octet-stream`.
    public let mimeType: String
    public let sizeBytes: Int64
    /// The SHA-256 of its bytes, hex: the link's answer carries the same in `X-Content-SHA256`.
    public let sha256: String
    /// What it is, in the agent's words.
    public let note: String?
    /// When it was handed over.
    public let at: String
    /// Where its bytes are: a path on this server, `GET` with no credential.
    public let url: String
    /// When `url` stops working.
    public let urlExpiresAt: String

    public init(id: String, workId: String, name: String, mimeType: String, sizeBytes: Int64, sha256: String, note: String? = nil, at: String, url: String, urlExpiresAt: String) {
        self.id = id
        self.workId = workId
        self.name = name
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.note = note
        self.at = at
        self.url = url
        self.urlExpiresAt = urlExpiresAt
    }
}

/// `DesktopTicketRequest`: the body of `POST /desktops/{agentId}/tickets`.
public struct DesktopTicketRequest: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable, Equatable {
        /// Watch.
        case view
        /// Not offered through v1, and refused.
        case control
    }

    public let mode: OpenEnum<Mode>?

    public init(mode: OpenEnum<Mode>? = nil) {
        self.mode = mode
    }
}

/// `DesktopTicket`. `ticket` is a credential for one use: keep it out of logs.
public struct DesktopTicket: Codable, Sendable, Equatable {
    public enum Mode: String, Codable, Sendable, Equatable {
        case view, control
    }

    /// The ticket. It is in `path` already.
    public let ticket: String
    /// Where to open the socket over HTTPS, ticket included.
    public let path: String
    /// Where to open it through the encrypted relay (a personal installation), ticket included.
    public let relayPath: String
    public let mode: OpenEnum<Mode>
    /// Seconds it is good for, from when it was issued.
    public let expiresInSeconds: Int
    /// When it can no longer be used.
    public let expiresAt: String

    public init(ticket: String, path: String, relayPath: String, mode: OpenEnum<Mode>, expiresInSeconds: Int, expiresAt: String) {
        self.ticket = ticket
        self.path = path
        self.relayPath = relayPath
        self.mode = mode
        self.expiresInSeconds = expiresInSeconds
        self.expiresAt = expiresAt
    }
}

/// `DesktopClipboardRequest`: the body of `POST /desktops/{agentId}/clipboard`. To read the
/// desktop's clipboard, send an empty body; `text` set is a write, and an empty string clears it.
/// `x-secret-answer`: the request or the answer may hold a secret, and is never kept in a log.
public struct DesktopClipboardRequest: Codable, Sendable, Equatable {
    /// Text to put on the desktop clipboard.
    public let text: String?
    /// When writing text, also paste it into the desktop's active window.
    public let paste: Bool?

    public init(text: String? = nil, paste: Bool? = nil) {
        self.text = text
        self.paste = paste
    }
}

/// `DesktopClipboardResult`: the desktop clipboard after the operation.
public struct DesktopClipboardResult: Codable, Sendable, Equatable {
    /// The clipboard's text, which may be empty.
    public let text: String
    /// Present and true only when a direct paste happened.
    public let pasted: Bool?

    public init(text: String, pasted: Bool? = nil) {
        self.text = text
        self.pasted = pasted
    }
}

// MARK: - The inbox

/// `InboxApproval`: the action an `approval` item asks consent for.
public struct InboxApproval: Codable, Sendable, Equatable {
    public private(set) var fingerprint: String?

    /// What the action does, in the policy gate's classes: `reach`, `spend`, `credential`,
    /// `irreversible` and `run-later` leave the box or touch authority.
    public enum Tier: String, Codable, Sendable, Equatable {
        case observe, `self`, reach, spend, credential, irreversible
        case runLater = "run-later"
    }

    /// The approval: what `POST /approvals/{id}` names.
    public let id: String
    /// The action exactly as it will run: what consent is given to.
    public let description: String
    /// What the tool does, in the host's words, when it says.
    public let action: String?
    /// The agent's one-line case for it.
    public let why: String?
    public let tier: OpenEnum<Tier>?
    /// `once`, and `session` unless only this one call may be allowed.
    public let scopes: [OpenEnum<ApprovalGrantScope>]
    /// When it was asked.
    public let requestedAt: String

    public init(id: String, description: String, action: String? = nil, why: String? = nil, tier: OpenEnum<Tier>? = nil, scopes: [OpenEnum<ApprovalGrantScope>], requestedAt: String) {
        self.id = id
        self.description = description
        self.action = action
        self.why = why
        self.tier = tier
        self.scopes = scopes
        self.requestedAt = requestedAt
    }
}

/// `InboxDraft`: the `draft` of an `outbox` item.
public struct InboxDraft: Codable, Sendable, Equatable {
    /// What the step is.
    public enum Kind: String, Codable, Sendable, Equatable {
        case message, publish, submit, email, other
    }

    public let kind: OpenEnum<Kind>
    /// Who or where it is for, as the agent named it.
    public let target: String
    /// The words, or the command.
    public let body: String
    /// The agent's one-line case for sending it.
    public let why: String
    /// What the agent says led to it.
    public let background: String?

    public init(kind: OpenEnum<Kind>, target: String, body: String, why: String, background: String? = nil) {
        self.kind = kind
        self.target = target
        self.body = body
        self.why = why
        self.background = background
    }
}

/// `InboxQuestion`: the `question` of a `question` item.
public struct InboxQuestion: Codable, Sendable, Equatable {
    /// Choices offered, when the agent offered some.
    public let options: [String]?
    /// What the agent does with no answer by the item's `deadline`.
    public let fallback: String?
    /// The conversation the answer goes into.
    public let conversation: String?

    public init(options: [String]? = nil, fallback: String? = nil, conversation: String? = nil) {
        self.options = options
        self.fallback = fallback
        self.conversation = conversation
    }
}

/// `InboxSecret`: the `secret` of a `secret` item.
public struct InboxSecret: Codable, Sendable, Equatable {
    /// The name it will be saved under.
    public let name: String
    /// What the agent says it is for.
    public let description: String

    public init(name: String, description: String) {
        self.name = name
        self.description = description
    }
}

/// `InboxCloseProposal`: the `closeProposal` of a `close-proposal` item.
public struct InboxCloseProposal: Codable, Sendable, Equatable {
    /// Who proposes it.
    public let by: String
    /// Why.
    public let reason: String
    /// Say nothing until then and it closes.
    public let decideBy: String?

    public init(by: String, reason: String, decideBy: String? = nil) {
        self.by = by
        self.reason = reason
        self.decideBy = decideBy
    }
}

/// `InboxItem`: one thing in the person's inbox (`docs/106 §4.2`). What may be done with it is its
/// `actions`; a kind this client was not built with reads as `.other`, with its title and detail,
/// so it can still be shown and opened on the page.
public struct InboxItem: Codable, Sendable, Equatable, Identifiable {
    public private(set) var ifIgnored: String?
    public private(set) var urgent: Bool?
    public private(set) var event: LedgerEvent?
    public private(set) var forkId: String?
    public private(set) var routineId: String?

    public enum Kind: String, Codable, Sendable, Equatable, CaseIterable {
        case approval, outbox, question, secret
        case closeProposal = "close-proposal"
        case review, reauthorize, flagged, nudged, paused
        case routinePaused = "routine-paused"
        case exception, undeliverable, unanswered, verification
        case orgKnowledge = "org-knowledge"
    }

    /// The item: what `POST /inbox/{id}/answer` names. Opaque.
    public let id: String
    public let kind: OpenEnum<Kind>
    /// What it is about, in a line.
    public let title: String
    /// One line a person can act on without opening anything.
    public let detail: String
    /// Whether the person's answer changes what happens next (a decision), rather than something
    /// to know (a notice).
    public let decision: Bool
    /// What may be done here. Empty: open it on the page.
    public let actions: [OpenEnum<InboxAction>]
    /// Whether allowing or approving needs a step-up proof (`stepUp`): the action leaves the box or
    /// touches authority.
    public let stepUpRequired: Bool
    /// When the clock runs out and the default happens, when there is one.
    public let deadline: String?
    /// The agent it is with, when one is and the caller may read it.
    public let agentId: String?
    /// That agent's name, or the person it is with.
    public let agentName: String?
    /// The work it is about, when it is about work.
    public let workId: String?
    /// The conversation an `answer` goes into (a question, a paused chain), when the caller may
    /// read it.
    public let conversationId: String?
    public let approval: InboxApproval?
    public let draft: InboxDraft?
    public let question: InboxQuestion?
    public let secret: InboxSecret?
    public let closeProposal: InboxCloseProposal?

    public init(
        id: String,
        kind: OpenEnum<Kind>,
        title: String,
        detail: String,
        decision: Bool,
        actions: [OpenEnum<InboxAction>],
        stepUpRequired: Bool,
        deadline: String? = nil,
        agentId: String? = nil,
        agentName: String? = nil,
        workId: String? = nil,
        conversationId: String? = nil,
        approval: InboxApproval? = nil,
        draft: InboxDraft? = nil,
        question: InboxQuestion? = nil,
        secret: InboxSecret? = nil,
        closeProposal: InboxCloseProposal? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.detail = detail
        self.decision = decision
        self.actions = actions
        self.stepUpRequired = stepUpRequired
        self.deadline = deadline
        self.agentId = agentId
        self.agentName = agentName
        self.workId = workId
        self.conversationId = conversationId
        self.approval = approval
        self.draft = draft
        self.question = question
        self.secret = secret
        self.closeProposal = closeProposal
    }

    /// Whether `action` is among what may be done here.
    public func allows(_ action: InboxAction) -> Bool {
        actions.contains(.known(action))
    }
}

/// `InboxPage`.
public struct InboxPage: Codable, Sendable, Equatable {
    public let items: [InboxItem]
    public let nextCursor: String?

    public init(items: [InboxItem], nextCursor: String? = nil) {
        self.items = items
        self.nextCursor = nextCursor
    }
}

/// `DecisionAck`: what the server answers an approval, an inbox answer or a work decision with.
public struct DecisionAck: Codable, Sendable, Equatable {
    public enum Outcome: String, Codable, Sendable, Equatable {
        case allowed, denied, approved, edited, rejected, answered, saved, dismissed, done
        case keptOpen = "kept-open"
        case putOff = "put-off"
        case stopped
    }

    /// What was answered.
    public let id: String
    /// What happened.
    public let outcome: OpenEnum<Outcome>
    /// When.
    public let at: String

    public init(id: String, outcome: OpenEnum<Outcome>, at: String) {
        self.id = id
        self.outcome = outcome
        self.at = at
    }
}

/// `WorkDecision`: the body of `POST /work/{id}/decisions`.
public struct WorkDecision: Codable, Sendable, Equatable {
    public enum Decision: String, Codable, Sendable, Equatable {
        /// Count it as done.
        case done
        /// Refuse a proposal to close it.
        case keepOpen = "keep-open"
        /// Ask again at `until`.
        case putOff = "put-off"
        case stop
    }

    public let decision: OpenEnum<Decision>
    /// For `put-off`: when to ask again.
    public let until: String?
    /// What is said with it.
    public let note: String?

    public init(decision: OpenEnum<Decision>, until: String? = nil, note: String? = nil) {
        self.decision = decision
        self.until = until
        self.note = note
    }
}

// MARK: - Wakes

/// `DevicePushRequest`: the body of `PUT /devices/self/push`.
public struct DevicePushRequest: Codable, Sendable, Equatable {
    public enum Level: String, Codable, Sendable, Equatable {
        /// The default.
        case needsYou = "needs-you"
        case needsYouAndCompletions = "needs-you-and-completions"
    }

    /// What the push gateway gave this app for this phone: `LumenPushToken[…]`. Kept here, sent
    /// only to the gateway.
    public let pushToken: String
    /// The app's own name for this connection, which the wake carries back to it so it knows whom
    /// to ask.
    public let connId: String
    public let level: OpenEnum<Level>?
    /// Quiet hours start, local time `HH:MM`: nothing wakes it from then until `quietUntil`.
    public let quietFrom: String?
    public let quietUntil: String?
    /// The IANA time zone quiet hours are in (`Asia/Shanghai`).
    public let timeZone: String?

    public init(pushToken: String, connId: String, level: OpenEnum<Level>? = nil, quietFrom: String? = nil, quietUntil: String? = nil, timeZone: String? = nil) {
        self.pushToken = pushToken
        self.connId = connId
        self.level = level
        self.quietFrom = quietFrom
        self.quietUntil = quietUntil
        self.timeZone = timeZone
    }
}

/// `DevicePush`: what the server says a device is woken for.
public struct DevicePush: Codable, Sendable, Equatable {
    public private(set) var quietCatchUp: String?

    public let deviceId: String
    /// Its handle, as given.
    public let connId: String
    public let level: OpenEnum<DevicePushRequest.Level>
    /// Quiet hours start, `HH:MM`, when it has them.
    public let quietFrom: String?
    public let quietUntil: String?
    /// Their time zone.
    public let timeZone: String?
    /// When it was said.
    public let updatedAt: String

    public init(deviceId: String, connId: String, level: OpenEnum<DevicePushRequest.Level>, quietFrom: String? = nil, quietUntil: String? = nil, timeZone: String? = nil, updatedAt: String) {
        self.deviceId = deviceId
        self.connId = connId
        self.level = level
        self.quietFrom = quietFrom
        self.quietUntil = quietUntil
        self.timeZone = timeZone
        self.updatedAt = updatedAt
    }
}

/// `DevicePushRemoved`: what `DELETE /devices/self/push` answers.
public struct DevicePushRemoved: Codable, Sendable, Equatable {
    public let deviceId: String
    /// Whether it was woken before this.
    public let removed: Bool

    public init(deviceId: String, removed: Bool) {
        self.deviceId = deviceId
        self.removed = removed
    }
}

/// Where a work ended, in a notification about work.
public struct NotificationWork: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable, Equatable {
        case done, dropped
    }

    /// The work: what `GET /work/{id}` names.
    public let id: String
    public let state: OpenEnum<State>

    public init(id: String, state: OpenEnum<State>) {
        self.id = id
        self.state = state
    }
}

/// `Notification`: what `GET /notifications/{seq}` answers for a wake (`docs/110 §4.6`).
public struct NotificationSummary: Codable, Sendable, Equatable {
    public private(set) var actions: [String]?
    public private(set) var stepUpRequired: Bool?
    public private(set) var agentId: String?
    public private(set) var agentName: String?
    public private(set) var conversationId: String?
    public private(set) var workId: String?
    public private(set) var ifIgnored: String?
    public private(set) var silent: Bool?
    public private(set) var urgent: Bool?

    public enum Kind: String, Codable, Sendable, Equatable {
        case approval, outbox, question, secret
        case closeProposal = "close-proposal"
        case review, reauthorize, flagged, nudged, paused
        case routinePaused = "routine-paused"
        case exception, undeliverable, unanswered, verification
        case orgKnowledge = "org-knowledge"
        /// A work ended.
        case work
    }

    /// The position in the change record the push named.
    public let seq: Int64
    /// The inbox item; for `work`, the work's id.
    public let itemId: String
    public let kind: OpenEnum<Kind>
    /// A line for the notification's title.
    public let title: String
    /// A line for its body.
    public let body: String
    /// When it arrived.
    public let at: String
    public let work: NotificationWork?

    public init(seq: Int64, itemId: String, kind: OpenEnum<Kind>, title: String, body: String, at: String, work: NotificationWork? = nil) {
        self.seq = seq
        self.itemId = itemId
        self.kind = kind
        self.title = title
        self.body = body
        self.at = at
        self.work = work
    }
}
