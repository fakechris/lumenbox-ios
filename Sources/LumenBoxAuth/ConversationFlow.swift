import CryptoKit
import Foundation
import LumenBoxHealth
import LumenBoxContract
import LumenBoxRelay
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// One conversation: its record, the person's words into it, and the agent's as they come
/// (`docs/106 §4.2`, `docs/110 §2`, `INV-2247`). The views read the state and call the methods;
/// nothing here touches SwiftUI, so the whole flow runs in `swift test`. What it says to the person
/// is the app's to say (`App/Localization.swift`).
///
/// - The record is `GET /conversations/{id}/messages`, newest page first read and cached; what came
///   before it is read a page at a time.
/// - While the conversation is on screen its stream is read: the agent's words as they come, the
///   steps it says it is taking, and when a turn ends. Nothing is replayed on the stream, so after
///   it reconnects — and at each turn's end, and whenever the server says it kept a message — the
///   record's newest page is read again and merged by id. What came off the stream stands in for
///   the message that keeps it until the server says that message is kept.
/// - Each time the stream opens the server says first which turn is running (`turn_snapshot`), and
///   each event says which turn it is of (`turnId`; `INV-2663`). So a turn still under way across a
///   dropped line is shown with what was said in between missing, and a turn that ended while the
///   line was down gives way to the record instead of staying as a half answer under a Stop button.
/// - What a person sent that the agent has not taken in yet is marked not read (`unreadSentIds`),
///   as the list of conversations says of it and as the turn's start and end and each step's end
///   say again, and "send now" asks for it to be read at once (`INV-2667`).
/// - A message sent from here is queued with its `clientMessageId` as its `Idempotency-Key` before
///   it is sent, and acknowledged once the server took it; one that could not be sent stays and goes
///   later under the same key, so it is one message to the server whatever happens on the way. A
///   refusal marks it failed. What the person sent shows at once, and leaves when the record has it.
/// - What is sent from here is this phone's to keep until it is settled (`KeptMessage`, `INV-2993`):
///   still waiting, or refused for good with its words and files, it is found again in this
///   conversation after a relaunch — for the person to take back or to let go of — and goes with
///   the installation.
@MainActor
@Observable
public final class ConversationFlow {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case ready
        case failed(InstallationProblem)
    }

    /// What the person sent from here that the server has not taken yet.
    public struct Pending: Identifiable, Equatable, Sendable {
        public enum State: Equatable, Sendable {
            case sending
            /// Kept here until delivery is confirmed.
            case queued
            case failed(InstallationProblem)
        }

        /// The `clientMessageId`: the same on every attempt.
        public let id: String
        public let text: String
        public let attachmentIds: [String]
        /// The files as the server described them when they were put where the message's files go
        /// (`Upload`): to show by name, and to know when the server has let them go. None for a
        /// message queued before this phone kept them (`INV-2993`).
        public let attachments: [Upload]
        public let at: Date
        public var state: State
        public var checkOnly = false
    }

    /// The turn under way: the agent's words as they come, and the steps it says it is taking.
    public struct Live: Equatable, Sendable {
        public struct Step: Equatable, Sendable {
            public let phrase: String
            public var ended = false
            public var ok: Bool?
        }

        public var text = ""
        public var steps: [Step] = []
        public var running = false
        /// The turn these words are from, as the server names it: the stream's `turn_snapshot` when
        /// it opens onto a turn, the `turn` that starts one, or the first event of it that says.
        /// A server that does not name its turns leaves it nil, and every event is taken as its word.
        public var turnId: String?
        /// The stream opened onto this turn, or came back to it after a drop: what was said before
        /// is not here. The record has it once the turn's message is kept, which is why this is said.
        public var missedWords = false

        public init() {}
    }

    /// What a stand-in for the message that keeps a turn's words is named, until the server says
    /// that message is kept and the record shows it.
    nonisolated public static let standInPrefix = "live-"

    /// A List must not discard the visible cell when its temporary message gets a server ID.
    public private(set) var liveRowID = standInPrefix + UUID().uuidString
    public private(set) var savedRowIDs: [String: String] = [:]
    private var liveBaseline = Set<String>()
    private var earlyAnswerID: String?
    /// A checkpoint may still be incomplete several turns later. Keep its replacement
    /// at the checkpoint's own position, independent of whichever turn is now live.
    private var checkpointReplacements: [String: Message] = [:]

    /// Keep the durable copy in messages (and the offline cache), but do not draw
    /// both a server checkpoint and the longer stream that already contains it.
    public var displayedMessages: [Message] {
        guard earlyAnswerID != nil || !checkpointReplacements.isEmpty else { return messages }
        return messages.compactMap { message in
            if message.id == earlyAnswerID, !displayedLive.text.isEmpty { return nil }
            return checkpointReplacements[message.id] ?? message
        }
    }

    public private(set) var phase: Phase = .idle
    public private(set) var messages: [Message] = []
    /// The person's messages the server took that the record does not show yet.
    public private(set) var echoes: [Message] = []
    public private(set) var pending: [Pending] = []
    public private(set) var live = Live() {
        didSet {
            if composing, live.running, displayedLive.running, !displayedLive.text.isEmpty,
               live.text.utf8.count >= 1024, live.text.utf8.count > displayedLive.text.utf8.count,
               live.turnId == displayedLive.turnId, live.missedWords == displayedLive.missedWords,
               live.steps == displayedLive.steps {
                guard liveRefresh == nil else { return }
                liveRefresh = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                    self?.publishLive()
                }
            } else {
                publishLive()
            }
        }
    }

    /// Only the view samples long replies during composition. The stream and the
    /// terminal record always use the complete, ordered text in live.
    public private(set) var displayedLive = Live()
    @ObservationIgnored private var composing = false
    @ObservationIgnored private var liveRefresh: Task<Void, Never>?

    public func setComposing(_ editing: Bool) {
        composing = editing
        if !editing { publishLive() }
    }

    private func publishLive() {
        liveRefresh?.cancel()
        liveRefresh = nil
        displayedLive = live
    }

    /// The stand-ins whose words are known to be incomplete (`Live.missedWords`), for as long as
    /// they stand: the note the live words carried stays with them until the record replaces them.
    public private(set) var incompleteStandIns: Set<String> = []
    public private(set) var streaming = false
    /// Whether the conversation's live SSE stream is currently open and reachable.
    /// Immediately flips to `false` when the stream drops, fails, or stops so honest working
    /// indicators never animate while disconnected (`INV-2281`).
    public private(set) var streamConnected = false
    public private(set) var hasOlder = false
    public private(set) var canWrite: Bool
    public private(set) var lastProblem: InstallationProblem?
    /// Messages made on this phone that the server has not taken yet.
    public private(set) var queued = 0
    /// What a person sent here that the agent has not taken in yet — the `messageId`s the server
    /// answered `POST …/messages` with, oldest first (`Conversation.unreadSentIds`, `INV-2667`).
    /// Delivered, and queued behind what the agent is doing: so not `pending`, which is not
    /// delivered yet and goes again from here. A person's message in the record is one of these
    /// when its `sentIds` names one; an echo is one by its own id.
    public private(set) var unreadSentIds: [String] = []
    /// Of those, what a "send now" was taken for: the agent takes it in once the step under way
    /// ends. Not offered the action again while the server still lists it.
    public private(set) var askedToReadNow: Set<String> = []
    /// Of those, what was sent from here while a turn was under way and no reading of the list has
    /// named yet. A reading that began before the send cannot hold it, so it is kept through that
    /// one, as this phone's own word, until a reading names it or begins after it.
    private var unconfirmedSentIds: Set<String> = []
    /// This flow's own readings of the list (`refreshQueued`), by the order they began, and the
    /// newest begun whose page has landed.
    private var queuedReadSeq = 0
    private var appliedQueuedReadSeq = 0
    /// The "send now" under way, by sent id, while one is.
    public private(set) var sendingNow: String?
    /// What the last "send now" could not do, by the sent id it was asked for.
    public private(set) var sendNowFailure: SendNowFailure?
    /// Whether this server has no "send now" to ask — an older one, which answered 404 with no
    /// code of its own. The action is not offered again.
    public private(set) var sendNowUnsupported = false

    public struct SendNowFailure: Equatable, Sendable {
        public let sentId: String
        public let problem: InstallationProblem
    }

    public let conversationId: String
    /// Whether this conversation belongs to the paired personal Mac installation.
    public var isPersonalMac: Bool { sessionStore.kind.map { $0 == .personalMac } ?? (connectionId == PersonalRelaySession.installationId) }
    /// The installation this conversation is of (`InstallationConnection.id`).
    public let connectionId: String
    /// This conversation's store, under the session the conversation was opened in (`INV-2994`):
    /// of none once another stands.
    private let sessionStore: OfflineStoreOfSession
    /// Whether what was sent from here and not settled was read out of the store. A store that
    /// could not be opened when the conversation was opened — a Keychain not unlocked yet — is
    /// asked again, until it can be (`INV-2994`).
    private var foundWhatWasKept = false
    /// The ids of what was sent from this phone in the conversation — the server's message ids and
    /// the `clientMessageId`s each went out under (`INV-2995`) — the newest `keptSentIds` of them,
    /// kept with the record. `nil` until read out of the store; a store that cannot be opened just
    /// now is asked again (`INV-2994`).
    private var sentFromHere: Set<String>?
    /// The same ids in the order they were sent, oldest first.
    private var sentInOrder: [String] = []
    /// Whether this conversation's persisted sent-id record has been read in this run, so that a
    /// rewrite adds what it keeps to what an earlier run kept, and does not take its place
    /// (`INV-3025`).
    private var sentIdsLoadedFromDisk = false
    /// Whether `sentInOrder` holds ids not yet written, because a write failed (`INV-3025`). The
    /// whole record is written again by the next send — and by a read, once `sentIdsRetryInterval`
    /// has passed since the last try — and this is cleared only by a write that succeeds.
    private var sentIdsNeedRewrite = false
    private var lastSentIdsTry: ContinuousClock.Instant?
    private static let keptSentIds = 1000
    /// How long a read leaves it before asking again for a write that failed: the record is asked
    /// of every message drawn, and a disk that stays full is not written at for each of them.
    var sentIdsRetryInterval: Duration = .seconds(2)
    /// Reads the raw persisted sent-id bytes; overridable in tests to simulate a transient read failure (`INV-3025`).
    var readSentIds: (ConnectionOfflineStore, String) throws -> Data? = { offline, key in
        try offline.data(table: "messages", key: key)
    }
    /// Persists the conversation's sent-id list; overridable in tests to simulate a transient write failure (`INV-3025`).
    var writeSentIds: (ConnectionOfflineStore, [String], String) throws -> Void = { offline, ids, key in
        try offline.put(ids, table: "messages", key: key)
    }
    private let transportProvider: @Sendable () async throws -> any StreamingTransport
    private let reconnectDelay: @Sendable (Int) -> TimeInterval
    private let now: @Sendable () -> Date
    private var stream: (any ServerEventStream)?
    private var streamTask: Task<Void, Never>?
    /// Server message ids already present when a stand-in was appended; the stand-in stays until
    /// a newly persisted agent message (outside this baseline) appears in the record.
    private var standInBaselineIds: Set<String>?
    /// Which streaming session stands: a new one starts with each `start()`.
    private var run = 0
    /// Which reading of the record stands (`load()`): an older page asked for before a reload is dropped.
    private var generation = 0
    /// Monotonic ticket across all newest-page reads so a slower earlier snapshot never overwrites a newer one.
    private var newestReadSeq = 0
    private var committedNewestSeq = 0
    /// Whether an earlier page has been loaded; `refreshNewest()` must not overwrite `olderCursor` then.
    private var loadedOlder = false
    /// Active per-conversation outbound drain so sends and flushes stay strictly serialized in FIFO order.
    private var activeDrain: Task<Bool, Never>?
    private var drainRequestedAgain = false
    private var pendingDrainTransport: (any APITransport)?
    /// Tracks `send(_:attachmentIds:)` calls currently awaiting delivery so a rejection (including
    /// `accessRemoved`, which clears `pending`) is still returned to the composer.
    private var inFlightSendIds: Set<String> = []
    private var rejectedSendResults: [String: InstallationProblem] = [:]

    /// - Parameter reconnectDelay: how long to wait before the `attempt`th reconnect in a row (from 1).
    public convenience init(
        connectionId: String,
        conversationId: String,
        canWrite: Bool,
        store: InstallationStore,
        transportProvider: @escaping @Sendable () async throws -> any StreamingTransport,
        reconnectDelay: @escaping @Sendable (Int) -> TimeInterval = PersonalMacFlow.backoff,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            connectionId: connectionId, conversationId: conversationId, canWrite: canWrite,
            sessionStore: OfflineStoreOfSession(store: store, connectionId: connectionId),
            transportProvider: transportProvider, reconnectDelay: reconnectDelay, now: now
        )
    }

    /// Under the session of the list that opens it (`ConversationsFlow.conversation(_:)`): replaced
    /// with the list, and never standing under another sign-in than the list's (`INV-2994`).
    init(
        connectionId: String,
        conversationId: String,
        canWrite: Bool,
        sessionStore: OfflineStoreOfSession,
        transportProvider: @escaping @Sendable () async throws -> any StreamingTransport,
        reconnectDelay: @escaping @Sendable (Int) -> TimeInterval = PersonalMacFlow.backoff,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.connectionId = connectionId
        self.conversationId = conversationId
        self.canWrite = canWrite
        self.sessionStore = sessionStore
        self.transportProvider = transportProvider
        self.reconnectDelay = reconnectDelay
        self.now = now
        // What this phone keeps of what was sent from here and not settled: found again where it
        // was sent, after a relaunch or a switch of conversations (`INV-2993`). A store that cannot
        // be opened just now says nothing; it is asked again (`findWhatWasKept`).
        if let found = try? Self.found(in: sessionStore, conversationId: conversationId) {
            pending = found
            queued = found.filter { $0.state == .queued }.count
            foundWhatWasKept = true
        }
    }

    /// What is not settled in a conversation, as this phone keeps it (`INV-2993`): each message
    /// still in the queue, with the files kept for it; and each the server refused for good, which
    /// is kept no longer in the queue but here, until the person takes its words back or lets it go.
    /// A message kept with neither — in the queue it is not, and refused it was not — was taken as
    /// the app died, and is let go of. Oldest first.
    private static func found(in sessionStore: OfflineStoreOfSession, conversationId: String) throws -> [Pending] {
        guard let offline = try sessionStore.offline() else { return [] }
        return try found(in: offline, conversationId: conversationId)
    }

    /// Throws when the queue cannot be read: it says nothing about what is in it, so nothing is
    /// found for now, and nothing is let go of below as taken — and it is asked again.
    private static func found(in offline: ConnectionOfflineStore, conversationId: String) throws -> [Pending] {
        var found: [Pending] = []
        var seen: Set<String> = []
        let waiting = try offline.pendingOutboundActions()
        let path = messagesPath(conversationId)
        for action in waiting where action.kind == "message" && action.path == path {
            let body = try? JSONDecoder().decode(SendMessage.self, from: Data(action.payloadJSON.utf8))
            let kept = keptFor(action.clientMessageId, in: offline, conversationId: conversationId)
            found.append(Pending(
                id: action.clientMessageId,
                text: body?.text ?? "",
                attachmentIds: body?.attachmentIds ?? [],
                attachments: kept?.files ?? [],
                at: Date(timeIntervalSince1970: Double(action.enqueuedAtEpochMillis) / 1_000),
                state: kept?.refusal.map { .failed($0.problem) } ?? .queued
            ))
            seen.insert(action.clientMessageId)
        }
        for (id, message) in KeptMessages.all(in: offline) where message.conversationId == conversationId && !seen.contains(id) {
            if let refusal = message.refusal {
                found.append(Pending(
                    id: id, text: message.text, attachmentIds: message.files.map(\.id), attachments: message.files,
                    at: Date(timeIntervalSince1970: Double(message.atEpochMillis) / 1_000), state: .failed(refusal.problem)
                ))
            } else {
                try? KeptMessages.letGo(clientMessageId: id, in: offline)
            }
        }
        return found.sorted { $0.at < $1.at }
    }

    /// Finds what was sent from here and not settled, unless it was found when the conversation was
    /// opened: a store that could not be read then is asked again whenever the conversation
    /// drains — as it does to load, and after every send — until it answers. What it says joins
    /// what is shown by id — a send under way stands as it is — and comes first, as it is older
    /// (`INV-2994`).
    private func findWhatWasKept() {
        guard !foundWhatWasKept,
              let found = try? Self.found(in: sessionStore, conversationId: conversationId) else { return }
        foundWhatWasKept = true
        let shown = Set(pending.map(\.id))
        pending = found.filter { !shown.contains($0.id) } + pending
    }

    /// What is kept for a queued message, when it is kept for it in this conversation and not in another.
    private static func keptFor(_ clientMessageId: String, in offline: ConnectionOfflineStore, conversationId: String) -> KeptMessage? {
        KeptMessages.kept(clientMessageId: clientMessageId, in: offline).flatMap { $0.conversationId == conversationId ? $0 : nil }
    }

    /// Whether the credential may write here, as the list of conversations says of it — unless
    /// nothing may be written in from here whatever the record says (`makeReadOnly()`).
    public func update(canWrite: Bool) {
        self.canWrite = canWrite && !readOnlyByKind
    }

    /// Whether nothing may be written in from this phone, whatever the record says of the
    /// credential: a background run's own conversation is read-only (`fork-read-only`), and its
    /// record does not say so (`INV-2996`).
    private var readOnlyByKind = false

    /// Nothing may be written in from here, whatever the record says of the credential.
    public func makeReadOnly() {
        readOnlyByKind = true
        canWrite = false
    }

    /// Takes what the list of conversations says of this one now (`ConversationsFlow`): whether
    /// the credential may write here, and what the agent has not taken in yet. What is no longer
    /// listed is over, however it went — but for what was sent from here and not settled by a
    /// reading yet, which stays: the list's reading cannot say when it began.
    public func follow(_ conversation: Conversation) {
        follow(conversation, keeping: unconfirmedSentIds)
    }

    /// `keeping` is marked even where the page does not name it: all that is unsettled for the
    /// list's reading, and only what was sent while the reading was on its way for this flow's own
    /// (`refreshQueued`), whose page could not have held it.
    private func follow(_ conversation: Conversation, keeping: Set<String>) {
        update(canWrite: conversation.canWrite)
        let listed = conversation.unreadSentIds ?? []
        // Named by the page, or not kept: settled, as the page says.
        unconfirmedSentIds.formIntersection(keeping)
        // What is kept comes after the page's, in the order it was sent in: the oldest is asked for first.
        let named = Set(listed)
        takeUnread(listed + unreadSentIds.filter { keeping.contains($0) && !named.contains($0) })
    }

    private func takeUnread(_ ids: [String]) {
        unreadSentIds = ids
        askedToReadNow.formIntersection(Set(ids))
        if let failure = sendNowFailure, !ids.contains(failure.sentId) { sendNowFailure = nil }
    }

    /// Whether a person's message is one this phone sent (`INV-2995`). In an organisation every member with
    /// access to the agent writes in its own conversation, and the record says of a person on the page
    /// or on a phone no `from`: a person's words are this phone's by the ids the server answered its
    /// sends with — an echo's own id is one — here or before a relaunch. Whose they are otherwise
    /// is not said (`MessageSpeaker`).
    public func wasSentFromHere(_ message: Message) -> Bool {
        let known = sentFromHereIds()
        return (message.sentIds ?? [message.id]).contains { known.contains($0) }
    }

    /// The ids read out of the store, once it can be; none while it cannot. Where a write failed
    /// (`sentIdsNeedRewrite`, `INV-3025`), a read writes the whole record again — no sooner than
    /// `sentIdsRetryInterval` after the last try.
    private func sentFromHereIds() -> Set<String> {
        if !sentIdsLoadedFromDisk, let offline = try? sessionStore.offline() {
            _ = loadSentIdsFromDiskIfNeeded(using: offline)
        }
        if sentIdsNeedRewrite, sentIdsTryIsDue { rewriteSentIds() }
        return sentFromHere ?? Set(sentInOrder)
    }

    private var sentIdsTryIsDue: Bool {
        guard let lastSentIdsTry else { return true }
        return lastSentIdsTry.duration(to: ContinuousClock.Instant.now) >= sentIdsRetryInterval
    }

    private func rememberSent(_ ids: [String]) {
        for id in ids where !sentInOrder.contains(id) { sentInOrder.append(id) }
        Self.trim(&sentInOrder)
        sentFromHere = Set(sentInOrder)
        sentIdsNeedRewrite = true
        rewriteSentIds()
    }

    /// Reads the persisted sent-id list once, when the store can be read: what an earlier run kept
    /// comes first, then what was sent in this run before it could be read. False while it cannot
    /// be read, so that nothing is written over a record that was not read.
    private func loadSentIdsFromDiskIfNeeded(using offline: ConnectionOfflineStore) -> Bool {
        if sentIdsLoadedFromDisk { return true }
        do {
            let raw = try readSentIds(offline, Self.sentKey(conversationId))
            var merged = raw.flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
            for id in sentInOrder where !merged.contains(id) { merged.append(id) }
            Self.trim(&merged)
            sentInOrder = merged
            sentFromHere = Set(sentInOrder)
            sentIdsLoadedFromDisk = true
            return true
        } catch {
            return false
        }
    }

    /// Writes the whole sent-id record — what an earlier run kept with what was sent since — and
    /// marks it written (`sentIdsNeedRewrite`) only once that is done. Nothing is written before
    /// what an earlier run kept could be read; under a sign-in that replaced this one there is no
    /// store to write to (`INV-2994`).
    private func rewriteSentIds() {
        lastSentIdsTry = .now
        guard let offline = try? sessionStore.offline(),
              loadSentIdsFromDiskIfNeeded(using: offline) else { return }
        do {
            try writeSentIds(offline, sentInOrder, Self.sentKey(conversationId))
            sentIdsNeedRewrite = false
        } catch {
            // Still unwritten: the next send writes it, and a read does once the interval is past.
        }
    }

    private static func trim(_ ids: inout [String]) {
        if ids.count > keptSentIds { ids.removeFirst(ids.count - keptSentIds) }
    }

    private static func sentKey(_ conversationId: String) -> String { "sent:" + conversationId }

    /// A message shown, and the agent has not taken it in yet: a person's, whose `sentIds` names
    /// one that is queued. An echo, whose id is that sent id, by it.
    public func isUnread(_ message: Message) -> Bool {
        guard message.kind == .known(.person) else { return false }
        return (message.sentIds ?? [message.id]).contains { unreadSentIds.contains($0) }
    }

    /// A message marked not read, and a "send now" was taken for all it still had queued: the
    /// server still lists it, and it is not offered the action again. One with more than one sent
    /// id, of which one is not asked for yet, is still offered it, so is not said to be asked.
    public func wasAskedToReadNow(_ message: Message) -> Bool {
        guard message.kind == .known(.person) else { return false }
        return queuedSentId(for: message) == nil && !askedToReadNow.isDisjoint(with: message.sentIds ?? [message.id])
    }

    /// The sent id a "send now" asks for, for a message marked not read yet: the oldest of what
    /// it sent that is still queued and was not asked for already.
    public func queuedSentId(for message: Message) -> String? {
        guard message.kind == .known(.person) else { return nil }
        let sent = message.sentIds ?? [message.id]
        return unreadSentIds.first { sent.contains($0) && !askedToReadNow.contains($0) }
    }

    // MARK: - The record

    /// What was last read, from the encrypted cache.
    public func cachedMessages() -> [Message] {
        guard let offline = try? sessionStore.offline() else { return [] }
        return (try? offline.value([Message].self, table: "messages", key: conversationId)) ?? []
    }

    /// The record's newest page, after what waited went. With nothing to reach, what was last read
    /// shows.
    public func load() async {
        generation += 1
        let asked = generation
        if messages.isEmpty {
            messages = cachedMessages()
            phase = messages.isEmpty ? .loading : .ready
        }
        standInBaselineIds = nil
        earlyAnswerID = nil
        await flush()
        guard asked == generation else { return }
        do {
            try await refreshNewest(expectedGeneration: asked, expectedRun: nil)
            guard asked == generation else { return }
            phase = .ready
            lastProblem = nil
        } catch {
            guard asked == generation else { return }
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem {
                clearForAccessRemoved()
            } else {
                if messages.isEmpty { phase = .failed(problem) }
                lastProblem = problem
            }
        }
    }

    @ObservationIgnored private var sourceCursors: [String: String] = [:]

    /// Refresh older links in place, without moving the page or replacing newer messages.
    public func refreshSidechatSource(_ source: Message) async {
        guard let cursor = sourceCursors[source.id] else {
            try? await refreshNewest()
            return
        }
        let asked = generation
        let path = "\(Self.messagesPath(conversationId))?limit=50&cursor=\(Self.query(cursor))"
        guard let transport = try? await transportProvider(),
              let data = try? await get(path, over: transport),
              let page = try? JSONDecoder().decode(MessagePage.self, from: data),
              generation == asked, !sessionStore.isReplaced,
              let updated = page.items.first(where: { $0.id == source.id }),
              let index = messages.firstIndex(where: { $0.id == source.id && $0.sidePoint == source.sidePoint }) else { return }
        messages[index] = updated
        remember()
    }

    private func prepend(_ page: MessagePage) {
        let known = Set(messages.map(\.id))
        messages = page.items.filter { !known.contains($0.id) } + messages
        checkReply()
        olderCursor = page.nextCursor
        hasOlder = page.nextCursor != nil
        loadedOlder = true
        remember()
        if !pending.isEmpty, let offline = try? sessionStore.offline() { reconcile(in: offline) }
    }

    /// The page before the first one read.
    public func loadOlder() async {
        guard let cursor = olderCursor else { return }
        let asked = generation
        guard let transport = try? await transportProvider() else { return }
        do {
            let page = try JSONDecoder().decode(MessagePage.self, from: try await get("\(Self.messagesPath(conversationId))?limit=50&cursor=\(Self.query(cursor))", over: transport))
            guard asked == generation else { return }
            guard olderCursor == cursor else { return }
            for message in page.items where message.sidePoint != nil { sourceCursors[message.id] = cursor }
            prepend(page)
        } catch {
            guard asked == generation else { return }
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem {
                clearForAccessRemoved()
            } else {
                lastProblem = problem
            }
        }
    }

    /// The newest page, merged by id: what is here and not there is older than the page and stays
    /// before it; a stand-in gives way to the record, once the server kept the message it stands
    /// for; an echo the record now shows leaves.
    public func refreshNewest() async throws {
        try await refreshNewest(expectedGeneration: nil, expectedRun: nil)
    }

    /// Reads what the agent has not taken in yet as the server says of it now: the list of
    /// conversations, where this one is while it is being written to (`GET /conversations`: a
    /// conversation is not read alone) — its newest page, of the most the server gives at once,
    /// and up to nine pages behind it (a thousand conversations) for one that is held behind many
    /// newer ones; past those it is not looked for, and the list screen's own word stands. Said for at
    /// a turn's start and end, at a step's end while anything is marked (a turn takes in what is
    /// queued at a step's end, and "send now" interrupts the step for it) and whenever the stream
    /// opens, and after a "send now". A reading that fails changes nothing, but access removed
    /// ends the conversation as every read does. Of two readings under way, one begun before the
    /// other says nothing once that other has landed.
    public func refreshQueued() async {
        guard let transport = try? await transportProvider() else { return }
        // The page cannot hold what is sent while it is on its way.
        let readingBegan = unconfirmedSentIds
        queuedReadSeq += 1
        let reading = queuedReadSeq
        do {
            var path = "/api/v1/conversations?limit=100"
            for _ in 0..<10 {
                let page = try JSONDecoder().decode(ConversationPage.self, from: try await get(path, over: transport))
                if let row = page.items.first(where: { $0.id == conversationId }) {
                    guard reading > appliedQueuedReadSeq else { return }
                    appliedQueuedReadSeq = reading
                    follow(row, keeping: unconfirmedSentIds.subtracting(readingBegan))
                    return
                }
                guard let next = page.nextCursor else { return }
                path = "/api/v1/conversations?limit=100&cursor=\(Self.query(next))"
            }
        } catch {
            if case .accessRemoved = InstallationProblem.of(error) { clearForAccessRemoved() }
        }
    }

    private func refreshNewest(expectedGeneration: Int?, expectedRun: Int?) async throws {
        newestReadSeq += 1
        let ticket = newestReadSeq
        let transport = try await transportProvider()
        let page = try JSONDecoder().decode(MessagePage.self, from: try await get("\(Self.messagesPath(conversationId))?limit=50", over: transport))
        if let expectedGeneration, expectedGeneration != generation { return }
        if let expectedRun, (!streaming || expectedRun != run) { return }
        guard ticket > committedNewestSeq else { return }
        committedNewestSeq = ticket
        merge(page, preserveExistingCursor: loadedOlder)
        if phase != .ready {
            phase = .ready
            lastProblem = nil
        }
    }

    @ObservationIgnored var journeys = Journeys.shared
    @ObservationIgnored private var firstReply: FirstReply?

    func awaitReply(_ reply: FirstReply) {
        finishReply(.abandoned)
        firstReply = reply
        checkReply()
    }

    private func checkReply() {
        guard firstReply != nil else { return }
        if let result = firstReply?.read(messages) { finishReply(result) }
    }

    private func finishReply(_ result: JourneyResult) {
        guard let reply = firstReply else { return }
        firstReply = nil
        reply.store.finish(reply.id, result)
    }

    private func merge(_ page: MessagePage, preserveExistingCursor: Bool) {
        let fetched = page.items
        let fetchedIds = Set(fetched.map(\.id))
        for saved in fetched {
            guard let temporary = checkpointReplacements[saved.id] else { continue }
            let text = temporary.text ?? ""
            if saved.text != text, text.hasPrefix(saved.text ?? "") { continue }
            savedRowIDs[saved.id] = temporary.id
            checkpointReplacements[saved.id] = nil
        }
        if !live.text.isEmpty, let answer = fetched.last(where: {
            $0.isAgentAnswer && !liveBaseline.contains($0.id)
        }), let text = answer.text, !text.isEmpty {
            earlyAnswerID = live.text.hasPrefix(text) ? answer.id : nil
        }
        if let baseline = standInBaselineIds,
           let saved = fetched.last(where: { $0.isAgentAnswer && !baseline.contains($0.id) && $0.id != earlyAnswerID }),
           let temporary = messages.last(where: { $0.id.hasPrefix(Self.standInPrefix) }) {
            savedRowIDs[saved.id] = temporary.id
            standInBaselineIds = nil
        }
        let standIns = standInBaselineIds != nil ? messages.filter { $0.id.hasPrefix(Self.standInPrefix) } : []
        let older = messages.filter { !$0.id.hasPrefix(Self.standInPrefix) && !fetchedIds.contains($0.id) }
        messages = older + fetched + standIns
        checkReply()
        if !preserveExistingCursor {
            olderCursor = page.nextCursor
            hasOlder = page.nextCursor != nil
        }
        // An echo stands for a person's message by the id the server answered its send with, which
        // the record's message carries in its `sentIds` (`MessageSent.messageId`; the record gives
        // the message an id of its own, by its place). A server that gives both one id is read too.
        echoes.removeAll { echo in
            fetchedIds.contains(echo.id) || fetched.contains { ($0.sentIds ?? []).contains(echo.id) }
        }
        if !incompleteStandIns.isEmpty {
            incompleteStandIns.formIntersection(Set(displayedMessages.map(\.id)))
        }
        remember()
        if !pending.isEmpty, let offline = try? sessionStore.offline() {
            reconcile(in: offline)
        }
    }

    private func clearForAccessRemoved() {
        finishReply(.auth)
        // Invalidate every in-flight record read (including public `refreshNewest()` calls that
        // began before access removal) so no older response can restore revoked messages or cache.
        generation += 1
        newestReadSeq += 1
        committedNewestSeq = newestReadSeq
        for id in inFlightSendIds {
            rejectedSendResults[id] = .accessRemoved
        }
        messages = []
        checkpointReplacements = [:]
        savedRowIDs = [:]
        sourceCursors.removeAll()
        echoes = []
        pending = []
        incompleteStandIns = []
        unreadSentIds = []
        askedToReadNow = []
        unconfirmedSentIds = []
        sendingNow = nil
        sendNowFailure = nil
        // The stream is not the person's to read either: its run ends here, whatever was reading
        // it — a catch-up page still on its way finds its run over and says nothing (`INV-2281`).
        endStreamRun()
        standInBaselineIds = nil
        olderCursor = nil
        hasOlder = false
        loadedOlder = false
        phase = .failed(.accessRemoved)
        lastProblem = .accessRemoved
    }

    // MARK: - The stream

    /// Reads the record, then the stream, and keeps reading it — reconnecting after a drop, and
    /// reading the record's newest page after each reconnect — until `stop()`.
    /// Calling `start()` again while already streaming retries the record if the initial load failed.
    public func start() async {
        if streaming {
            if case .failed = phase { await load() }
            return
        }
        streaming = true
        run += 1
        let number = run
        await load()
        guard streaming, number == run else { return }
        streamTask = Task { await self.streamLoop(number) }
    }

    public func stop() {
        finishReply(.abandoned)
        endStreamRun()
    }

    /// Ends the stream's run: whatever was reading it, or about to, finds its run over and the
    /// socket closed, and nothing says the host is reachable any more.
    private func endStreamRun() {
        streaming = false
        streamConnected = false
        run += 1
        streamTask?.cancel()
        streamTask = nil
        let open = stream
        stream = nil
        live = Live()
        liveBaseline.removeAll()
        earlyAnswerID = nil
        Task { await open?.close() }
    }

    private func streamLoop(_ number: Int) async {
        var attempt = 0
        var needsCatchUp = false
        while streaming, number == run, !Task.isCancelled {
            guard let transport = try? await transportProvider() else {
                if number == run { streamConnected = false }
                needsCatchUp = true
                await pause(attempt: &attempt)
                continue
            }
            // Subscribe before opening so a reconnect during a failed read also wakes the retry.
            let paths = await (transport as? PersonalSessionTransport)?.session.pathUpdates()
            var openedStream: (any ServerEventStream)?
            do {
                let events = try await transport.openEvents(TransportRequest(
                    method: "GET", path: "\(Self.conversationPath(conversationId))/stream", headers: ["accept": "text/event-stream"]
                ))
                guard streaming, number == run else {
                    await events.close()
                    return
                }
                openedStream = events
                stream = events
                if needsCatchUp {
                    let caughtUp = await catchUpAfterDrop(run: number)
                    guard streaming, number == run else {
                        await events.close()
                        if number == run {
                            stream = nil
                            streamConnected = false
                        }
                        return
                    }
                    if !caughtUp {
                        await events.close()
                        if number == run {
                            stream = nil
                            streamConnected = false
                        }
                        openedStream = nil
                        await pause(attempt: &attempt, paths: paths)
                        continue
                    }
                    needsCatchUp = false
                }
                attempt = 0
                streamConnected = true
                while let event = try await events.next() {
                    guard streaming, number == run else { break }
                    switch apply(event) {
                    case .none: break
                    case .readRecord:
                        do {
                            try await refreshNewest(expectedGeneration: nil, expectedRun: number)
                        } catch {
                            guard streaming, number == run else { break }
                            let problem = InstallationProblem.of(error)
                            if case .accessRemoved = problem {
                                // Closes the stream too (`clearForAccessRemoved`).
                                clearForAccessRemoved()
                                return
                            }
                            lastProblem = problem
                        }
                    case .turnEnded:
                        await settle(run: number)
                        await refreshQueued()
                    case .readQueued: await refreshQueued()
                    }
                }
                if number == run { streamConnected = false }
                await events.close()
                if number == run { stream = nil }
                openedStream = nil
                needsCatchUp = true
            } catch {
                if number == run { streamConnected = false }
                if let openedStream {
                    await openedStream.close()
                    if number == run { stream = nil }
                }
                guard streaming, number == run else { return }
                let problem = InstallationProblem.of(error)
                if case .accessRemoved = problem {
                    // Closes the stream too (`clearForAccessRemoved`).
                    clearForAccessRemoved()
                    return
                }
                lastProblem = problem
                if InstallationProblem.isFinal(problem) {
                    // Not a conversation this credential may stream, or no credential to: said once.
                    streaming = false
                    return
                }
                needsCatchUp = true
            }
            await pause(attempt: &attempt, paths: paths)
        }
    }

    /// Nothing is replayed on the stream: retry any queued messages first, then read what was
    /// written while it was down from the record. If more than one page arrived during the drop,
    /// walks backwards until the fetched pages meet a known message (up to a bounded page limit)
    /// so no gap is left unreachable. Returns `false` when catch-up failed transiently and must be
    /// retried before resuming normal idle streaming.
    private func catchUpAfterDrop(run number: Int) async -> Bool {
        await flush()
        guard streaming, number == run else { return false }
        newestReadSeq += 1
        let ticket = newestReadSeq
        do {
            let transport = try await transportProvider()
            let first = try JSONDecoder().decode(MessagePage.self, from: try await get("\(Self.messagesPath(conversationId))?limit=50", over: transport))
            guard streaming, number == run else { return false }
            guard ticket > committedNewestSeq else { return true }
            let existingIds = Set(messages.filter { !$0.id.hasPrefix(Self.standInPrefix) }.map(\.id))
            var combined = first.items
            var cursor = first.nextCursor
            var reachedOverlap = existingIds.isEmpty || combined.contains(where: { existingIds.contains($0.id) })
            var extraPages = 0
            let maxGapPages = 10
            while !reachedOverlap, let next = cursor, extraPages < maxGapPages {
                let page = try JSONDecoder().decode(MessagePage.self, from: try await get("\(Self.messagesPath(conversationId))?limit=50&cursor=\(Self.query(next))", over: transport))
                guard streaming, number == run else { return false }
                guard ticket > committedNewestSeq else { return true }
                let seen = Set(combined.map(\.id))
                combined = page.items.filter { !seen.contains($0.id) } + combined
                cursor = page.nextCursor
                extraPages += 1
                if page.items.isEmpty || page.items.contains(where: { existingIds.contains($0.id) }) {
                    reachedOverlap = true
                }
            }
            committedNewestSeq = ticket
            merge(MessagePage(items: combined, nextCursor: first.nextCursor), preserveExistingCursor: loadedOlder && reachedOverlap)
            if !reachedOverlap, cursor != nil {
                olderCursor = cursor
                hasOlder = true
            }
            phase = .ready
            lastProblem = nil
            return true
        } catch {
            guard streaming, number == run else { return false }
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem {
                clearForAccessRemoved()
                streaming = false
                return false
            }
            lastProblem = problem
            if InstallationProblem.isFinal(problem) {
                streaming = false
            }
            return false
        }
    }

    private func pause(attempt: inout Int, paths: AsyncStream<RelayPath>? = nil) async {
        attempt += 1
        let delay = reconnectDelay(attempt)
        guard delay > 0 else { return }
        guard let paths else {
            try? await Task.sleep(for: .seconds(delay))
            return
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await Task.sleep(for: .seconds(delay)) }
            group.addTask {
                for await _ in paths { break }
            }
            await group.next()
            group.cancelAll()
        }
    }

    /// What one event of the stream asks for once it is applied.
    private enum FollowUp {
        case none
        /// The server kept a message: the record has it.
        case readRecord
        case turnEnded
        /// What the agent has taken in may have changed: read what is queued.
        case readQueued
    }

    /// One event of the stream, and what it asks for.
    private func apply(_ event: ServerEvent) -> FollowUp {
        guard let data = event.data.data(using: .utf8),
              let change = try? JSONDecoder().decode(ConversationEvent.self, from: data)
        else { return .none }
        switch change.kind {
        case .known(.turnSnapshot):
            guard let snapshot = change.turnSnapshot else { break }
            opened(into: snapshot)
            // Opened onto a turn or onto none: either may have taken in what was queued.
            return .readQueued
        case .known(.text):
            guard let text = change.text, isOfTheTurn(text.turnId) else { break }
            if live.text.isEmpty {
                earlyAnswerID = nil
                liveBaseline = Set(messages.map(\.id))
            }
            if let id = text.turnId, live.turnId != id { live.turnId = id }
            live.text += text.delta
            if firstReply?.sawQuestion == true, !text.delta.isEmpty { finishReply(.success) }
            if !live.running { live.running = true }
        case .known(.step):
            guard let step = change.step, isOfTheTurn(step.turnId) else { break }
            live.turnId = step.turnId ?? live.turnId
            live.running = true
            switch step.state {
            case .known(.started):
                live.steps.append(.init(phrase: step.phrase))
            case .known(.ended):
                if let open = live.steps.lastIndex(where: { $0.phrase == step.phrase && !$0.ended }) {
                    live.steps[open].ended = true
                    live.steps[open].ok = step.ok
                }
                // A step's end is where a turn takes in what was queued: the server's word on what
                // still is follows, while anything is marked.
                if !unreadSentIds.isEmpty { return .readQueued }
            case .other:
                break
            }
        case .known(.turn):
            guard let turn = change.turn else { break }
            switch turn.state {
            case .known(.started):
                // A turn beginning is a clean page — unless it is the one already under way, as the
                // snapshot named it: then its words stand and what was said before is still missing.
                if turn.turnId == nil || turn.turnId != live.turnId {
                    live = Live()
                    live.turnId = turn.turnId
                }
                live.running = true
                // A turn begins on what was queued: the server's word on what still is follows.
                return .readQueued
            case .known(.ended), .known(.failed), .known(.stopped):
                guard isOfTheTurn(turn.turnId) else { break }
                if firstReply?.sawQuestion == true {
                    if case .known(.failed) = turn.state { finishReply(.other) }
                    if case .known(.stopped) = turn.state { finishReply(.cancelled) }
                }
                live.running = false
                return .turnEnded
            case .other:
                break
            }
        case .known(.sent):
            // A person's message was persisted; refresh the record without clearing an unrelated
            // agent stand-in that has not yet been written to the record.
            guard change.sent?.id != nil else { break }
            return .readRecord
        case .known(.message):
            // The server kept an agent/teammate message: read the record so it replaces any stand-in.
            guard change.message?.id != nil else { break }
            return .readRecord
        case .other:
            break
        }
        return .none
    }

    /// The stream opened, and the server says which turn is running: its `turn_snapshot` is the
    /// first event each time (`INV-2600`). What was under way when the stream dropped stands only
    /// if it is that same turn, and then with what was said in between missing, which is said. A
    /// turn that ended while the line was down gives way — the record, read just now, has what was
    /// kept — and a turn that started gives its id, so the Stop button and the working word are
    /// true from the first moment, not from the first event after them.
    private func opened(into snapshot: StreamTurnSnapshot) {
        if let active = snapshot.activeTurnId, active == live.turnId {
            live.running = true
            live.missedWords = true
            return
        }
        live = Live()
        earlyAnswerID = nil
        if let active = snapshot.activeTurnId {
            live.turnId = active
            live.running = true
            live.missedWords = true
        }
    }

    /// Whether an event that says which turn it is of (`turnId`) is of the turn under way. An event
    /// that names none is taken as the server's word, and so is every event while no turn is named
    /// here: a server that does not name its turns is still read. One that names another turn came
    /// late, after its turn gave way to this one, and is not shown.
    private func isOfTheTurn(_ turnId: String?) -> Bool {
        turnId == nil || live.turnId == nil || turnId == live.turnId
    }

    /// A turn ended: what came off the stream stands in for the message that keeps it, until the
    /// server says that message is kept; the record is read again meanwhile, even when nothing
    /// streamed (e.g. a card or error status kept by the server). A stand-in whose words are known
    /// to be incomplete keeps saying so for as long as it stands.
    private func settle(run number: Int) async {
        guard streaming, number == run else { return }
        let shown = live
        live = Live()
        if !shown.text.isEmpty || !shown.steps.isEmpty {
            let standIn = Message(
                id: liveRowID,
                conversationId: conversationId,
                kind: .known(.agent),
                at: Self.timestamp(now()),
                text: shown.text,
                steps: shown.steps.isEmpty ? nil : shown.steps.map(\.phrase)
            )
            if let earlyAnswerID {
                checkpointReplacements[earlyAnswerID] = standIn
                self.earlyAnswerID = nil
            } else {
                standInBaselineIds = Set(messages.filter { !$0.id.hasPrefix(Self.standInPrefix) }.map(\.id))
                messages.append(standIn)
            }
            liveRowID = Self.standInPrefix + UUID().uuidString
            if shown.missedWords, !shown.text.isEmpty {
                incompleteStandIns.insert(standIn.id)
            }
        }
        do {
            try await refreshNewest(expectedGeneration: nil, expectedRun: number)
        } catch {
            guard streaming, number == run else { return }
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem {
                // Closes the stream too (`clearForAccessRemoved`).
                clearForAccessRemoved()
                return
            }
            lastProblem = problem
        }
    }

    // MARK: - The person's words

    /// Sends a message (`POST /conversations/{id}/messages`): shown at once, taken into the record
    /// once the server has it, and one message to the server however many times the way drops.
    /// Returns why it was not sent at all — the words are to stay where they were written — or nil
    /// once the server took it or it is kept to go.
    ///
    /// What is sent is this phone's to keep until it is settled (`INV-2993`): the words, and the
    /// files by `uploads` as the server described them — so they are found again where they were
    /// sent after a relaunch, still waiting or refused for good, and never sent under another
    /// conversation's name.
    ///
    /// - Parameter uploads: what `attachmentIds` names, as `POST /uploads` answered for each. Those
    ///   not named are not kept.
    @discardableResult
    public func send(_ words: String, attachmentIds: [String] = [], uploads: [Upload] = []) async -> InstallationProblem? {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sessionStore.isReplaced else {
            // The sign-in this conversation was opened under was replaced. Its own way of sending
            // went with it, and what is written here is not the new sign-in's to send from here:
            // it stays with the person, to send from the conversation as the new sign-in opens it.
            lastProblem = .notSignedIn
            return lastProblem
        }
        guard canWrite else {
            lastProblem = .notWritable
            return lastProblem
        }
        guard !words.isEmpty || !attachmentIds.isEmpty else {
            lastProblem = .wordsMissing
            return lastProblem
        }
        let message = Pending(
            id: "msg_\(UUID().uuidString.lowercased())",
            text: words,
            attachmentIds: attachmentIds,
            attachments: uploads.filter { attachmentIds.contains($0.id) },
            at: now(),
            state: .sending
        )
        pending.append(message)
        journeys.submitted(message.id)
        inFlightSendIds.insert(message.id)
        defer {
            inFlightSendIds.remove(message.id)
            rejectedSendResults.removeValue(forKey: message.id)
        }
        await deliver(message)
        if let rejected = rejectedSendResults.removeValue(forKey: message.id) { return rejected }
        if case .failed(let problem)? = pending.first(where: { $0.id == message.id })?.state { return problem }
        return nil
    }

    /// The person lets go of a message the server refused for good — its words are back in the
    /// composer, or they do not want them (`INV-2993`): it is not shown here again, nor found
    /// after a relaunch. One still waiting is not let go of from here: it goes when the line is
    /// back, and is the server's to take or refuse.
    ///
    /// Returns false when it could not be let go of — what is kept for it would not go — and then
    /// it stays shown, to be let go of again; it would only come back after a relaunch.
    @discardableResult
    public func letGo(of id: String) -> Bool {
        guard case .failed? = pending.first(where: { $0.id == id })?.state else { return false }
        guard let offline = try? sessionStore.offline(),
              acknowledgeHead(id, in: offline),
              (try? KeptMessages.letGo(clientMessageId: id, in: offline)) != nil else {
            lastProblem = .unexpected
            return false
        }
        pending.removeAll { $0.id == id }
        return true
    }

    /// Sends what waited in this conversation, serialized through one FIFO drain per conversation so
    /// a later message never overtakes an earlier in-flight message or jumps past a transient failure.
    public func flush() async {
        await flush(over: nil)
    }

    func flush(over preferredTransport: (any APITransport)?) async {
        if let existing = activeDrain {
            drainRequestedAgain = true
            if let preferredTransport { pendingDrainTransport = preferredTransport }
            _ = await existing.value
            return
        }
        // One owner task runs the active pass and all follow-up passes requested while it is in
        // flight, clearing `activeDrain` synchronously before exiting so two passes never overlap.
        let task = Task<Bool, Never> { @MainActor in
            var transport = preferredTransport
            var stalled = false
            while true {
                self.drainRequestedAgain = false
                stalled = await self.drainOnce(over: transport)
                let nextTransport = self.pendingDrainTransport
                self.pendingDrainTransport = nil
                if !self.drainRequestedAgain { break }
                if stalled && nextTransport == nil { break }
                transport = nextTransport
            }
            self.pendingDrainTransport = nil
            self.activeDrain = nil
            return stalled
        }
        activeDrain = task
        _ = await task.value
    }

    /// Asks the agent to take in what the person sent, now (`POST …/messages/{id}/send-now`): it
    /// interrupts the step under way if it can, or waits for the step to end. One ask at a time,
    /// each with its own `Idempotency-Key`, and only for what is marked not read yet. Taken as
    /// asked once the server says so, and read once it stops listing it. A refusal is said by the
    /// message it was asked for, except the two that are the server's 404: its own says the message
    /// is no longer queued — read already, or never this person's to send — and the mark goes; any
    /// other is a server without the operation, which is not asked again.
    public func sendNow(sentId: String) async {
        guard sendingNow == nil, !sendNowUnsupported, unreadSentIds.contains(sentId) else { return }
        sendingNow = sentId
        sendNowFailure = nil
        defer { sendingNow = nil }
        do {
            let transport = try await transportProvider()
            let response = try await transport.send(TransportRequest(
                method: "POST",
                path: "\(Self.messagesPath(conversationId))/\(Self.component(sentId))/send-now",
                headers: ["accept": "application/json"]
            ))
            if let problem = InstallationProblem.check(response) {
                refuseSendNow(problem, sentId: sentId, status: response.statusCode)
                return
            }
            _ = try JSONDecoder().decode(SendNow.self, from: response.body)
            // The list may have stopped naming it while the ask was on its way: read already, so not asked.
            if unreadSentIds.contains(sentId) { askedToReadNow.insert(sentId) }
            // The step is interrupted or ends; what is queued is read after it, and this says when.
            await refreshQueued()
        } catch {
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem {
                clearForAccessRemoved()
                return
            }
            sendNowFailure = SendNowFailure(sentId: sentId, problem: problem)
        }
    }

    private func refuseSendNow(_ problem: InstallationProblem, sentId: String, status: Int) {
        if case .accessRemoved = problem {
            clearForAccessRemoved()
            return
        }
        // By the status alone: a 404 with no envelope of the server's is a server without the operation too.
        if status == 404 {
            if case .refused("api-not-found", _, _) = problem {
                unconfirmedSentIds.remove(sentId)
                takeUnread(unreadSentIds.filter { $0 != sentId })
            } else {
                sendNowUnsupported = true
            }
            return
        }
        sendNowFailure = SendNowFailure(sentId: sentId, problem: problem)
    }

    public func previewExport(_ ids: [String]) async throws -> MessageExport {
        try await MessageExport.load(ids, path: Self.conversationPath(conversationId), over: transportProvider())
    }

    public func confirmExport(_ preview: MessageExport) async throws {
        try await preview.verify(path: Self.conversationPath(conversationId), over: transportProvider())
    }

    /// Asks the agent to stop the turn (`POST /conversations/{id}/stop`).
    public func stopTurn() async {
        await post("\(Self.conversationPath(conversationId))/stop", data: nil, idempotencyKey: "stop_\(UUID().uuidString.lowercased())")
    }

    /// Presses a button of a card the agent put in (`POST /conversations/{id}/card-actions`).
    @discardableResult
    public func act(surfaceId: String, action: String, contextJson: String? = nil) async -> InstallationProblem? {
        let body = CardAction(clientMessageId: "act_\(UUID().uuidString.lowercased())", surfaceId: surfaceId, action: action, contextJson: contextJson)
        return await post("\(Self.conversationPath(conversationId))/card-actions", data: try? JSONEncoder().encode(body), idempotencyKey: body.clientMessageId)
    }

    /// Puts a file where a file sent in this conversation goes (`POST /uploads`), to send with a
    /// message: its id is an `attachmentIds` entry.
    /// Puts a file where a file sent in this conversation goes (`POST /uploads`). Over what its
    /// kind may be, it is refused here and asked of no server (`UploadPolicy`); the server's own
    /// three refusals of an upload come back as `UploadRefused` (`INV-2666`), and any other
    /// refusal as the `InstallationProblem` it always was.
    public func upload(_ data: Data, name: String, mimeType: String) async throws -> Upload {
        try await upload(ConversationUpload(data: data, name: name, mimeType: mimeType))
    }

    public func upload(_ upload: ConversationUpload) async throws -> Upload {
        if let reason = UploadPolicy.refusal(bytes: upload.data.count, mimeType: upload.mimeType) {
            throw UploadRefused(reason: reason)
        }
        let transport = try await transportProvider()
        let query = Self.query(conversationId), file = Self.query(upload.name)
        let response = try await transport.send(TransportRequest(
            method: "POST",
            path: "/api/v1/uploads?conversationId=\(query)&name=\(file)",
            headers: ["content-type": upload.mimeType],
            body: upload.data,
            idempotencyKey: upload.requestKey
        ))
        if let problem = InstallationProblem.check(response) {
            throw UploadRefused.of(problem, mimeType: upload.mimeType) ?? problem
        }
        return try JSONDecoder().decode(Upload.self, from: response.body)
    }

    // MARK: - Inside

    private var olderCursor: String?

    private func deliver(_ message: Pending) async {
        lastProblem = nil
        guard let offline = try? sessionStore.offline() else {
            set(message.id, .failed(.unexpected))
            lastProblem = .unexpected
            return
        }
        let body = try? JSONEncoder().encode(SendMessage(
            clientMessageId: message.id, text: message.text, attachmentIds: message.attachmentIds.isEmpty ? nil : message.attachmentIds
        ))
        guard let body, let payload = String(data: body, encoding: .utf8) else {
            set(message.id, .failed(.unexpected))
            lastProblem = .unexpected
            return
        }
        do {
            _ = try offline.enqueueOutboundAction(OutboundActionDraft(
                idempotencyKey: message.id,
                clientMessageId: message.id,
                kind: "message",
                path: Self.messagesPath(conversationId),
                payloadJSON: payload,
                enqueuedAtEpochMillis: Int64(now().timeIntervalSince1970 * 1_000)
            ))
        } catch {
            // Only proceed if the exact message is already durably present in the queue; otherwise
            // report failure so the composer does not discard the draft.
            let confirmed = ownWaiting(offline).contains { $0.clientMessageId == message.id }
            guard confirmed else {
                set(message.id, .failed(.unexpected))
                lastProblem = .unexpected
                return
            }
        }
        // The files, to show by name and to find again after a relaunch (`INV-2993`). The queue's
        // row is what sends; this says more of the same message, and is kept after it only if the
        // server refuses it for good.
        try? KeptMessages.keep(
            KeptMessage(
                conversationId: conversationId, text: message.text, files: message.attachments,
                atEpochMillis: Int64(message.at.timeIntervalSince1970 * 1_000), refusal: nil
            ),
            clientMessageId: message.id, in: offline
        )
        queued = ownWaiting(offline).count
        await flush(over: nil)
        // If an earlier message stalled on a transient error before reaching this one, mark it queued.
        if case .sending? = pending.first(where: { $0.id == message.id })?.state {
            set(message.id, .queued)
        }
    }

    /// Runs one FIFO drain pass for this conversation. Returns `true` if draining stalled on a
    /// transient failure or unavailable transport (so callers do not immediately hammer or reorder).
    private func drainOnce(over preferredTransport: (any APITransport)?) async -> Bool {
        findWhatWasKept()
        guard let offline = try? sessionStore.offline() else { return false }
        let initial = ownWaiting(offline)
        queued = initial.count
        guard !initial.isEmpty else { return false }
        let transport: any APITransport
        if let preferredTransport {
            transport = preferredTransport
        } else if let fetched = try? await transportProvider() {
            transport = fetched
        } else {
            for action in initial { set(action.clientMessageId, .queued) }
            return true
        }
        var askedOf: String?
        var checkedRecord = false
        var checkOnly = Set<String>()
        while true {
            let waiting = ownWaiting(offline)
            queued = waiting.count
            guard let next = waiting.first(where: { !checkOnly.contains($0.clientMessageId) }) else { return false }
            // Asked of in this pass and still first: it did not go, whatever said to go on. It is
            // not asked of again here — that would ask the server without end; the next pass will.
            if next.clientMessageId == askedOf { return true }
            askedOf = next.clientMessageId
            if let refused = Self.keptFor(next.clientMessageId, in: offline, conversationId: conversationId)?.refusal {
                guard acknowledgeHead(next.clientMessageId, in: offline) else { return true }
                set(next.clientMessageId, .failed(refused.problem))
                continue
            }
            if pending.first(where: { $0.id == next.clientMessageId })?.state != .sending {
                do {
                    if !checkedRecord {
                        try await checkRecord(over: transport, offline: offline)
                        checkedRecord = true
                    }
                } catch {
                    if InstallationProblem.of(error) == .accessRemoved { clearForAccessRemoved() }
                    return true
                }
                guard !sessionStore.isReplaced, !Task.isCancelled else { return true }
                guard ownWaiting(offline).contains(where: { $0.clientMessageId == next.clientMessageId }) else { continue }
                // Once outside v1's replay window keep checking, without blocking new messages.
                if let first = Self.keptFor(next.clientMessageId, in: offline, conversationId: conversationId)?.attemptedAt,
                   !(0..<86_400).contains(now().timeIntervalSince(first)) {
                    checkOnly.insert(next.clientMessageId)
                    if let i = pending.firstIndex(where: { $0.id == next.clientMessageId }) {
                        pending[i].checkOnly = true
                    }
                    continue
                }
            }
            guard !sessionStore.isReplaced else { return true }
            let keepGoing = await sendOne(next, over: transport, offline: offline)
            if !keepGoing {
                for action in ownWaiting(offline) { set(action.clientMessageId, .queued) }
                return true
            }
        }
    }

    private var recordPersonId: String?
    private var postingClientId: String?

    private func checkRecord(over transport: any APITransport, offline: ConnectionOfflineStore) async throws {
        if recordPersonId == nil {
            if let me = try? offline.value(Me.self, table: "identity", key: "me") {
                recordPersonId = me.id
            } else {
                let data = try await get("/api/v1/me", over: transport)
                recordPersonId = try JSONDecoder().decode(Me.self, from: data).id
            }
        }
        guard !sessionStore.isReplaced, !Task.isCancelled else { return }
        reconcile(in: offline)
        guard !ownWaiting(offline).isEmpty else { return }
        newestReadSeq += 1
        let ticket = newestReadSeq
        let data: Data
        do {
            data = try await get("\(Self.messagesPath(conversationId))?limit=50", over: transport)
        } catch let problem as InstallationProblem {
            // The conversation is gone or inaccessible. Keep the reason and the draft,
            // without treating a failed identity lookup or a temporary outage as final.
            if case .refused(_, _, let status) = problem, [403, 404, 410].contains(status),
               !sessionStore.isReplaced, ticket > committedNewestSeq {
                for action in ownWaiting(offline) {
                    guard refuse(action, problem, in: offline) else { break }
                    set(action.clientMessageId, .failed(problem))
                }
                queued = ownWaiting(offline).count
            }
            throw problem
        }
        guard !sessionStore.isReplaced, !Task.isCancelled else { throw CancellationError() }
        if ticket > committedNewestSeq {
            let page = try JSONDecoder().decode(MessagePage.self, from: data)
            committedNewestSeq = ticket
            merge(page, preserveExistingCursor: loadedOlder)
        }

        let asked = generation
        var visited = Set<String>()
        while !ownWaiting(offline).isEmpty, let cursor = olderCursor {
            guard visited.insert(cursor).inserted else { throw InstallationProblem.unexpected }
            let path = "\(Self.messagesPath(conversationId))?limit=50&cursor=\(Self.query(cursor))"
            let page = try JSONDecoder().decode(MessagePage.self, from: try await get(path, over: transport))
            guard !sessionStore.isReplaced, !Task.isCancelled, generation == asked else { throw CancellationError() }
            if olderCursor == cursor { prepend(page) }
        }
    }

    // v1 chat.once names the message from these four fields. The transcript has that
    // sent id, not the client id; identical words, even from this phone, are not proof.
    static func recordId(person: String, conversation: String, client: String) -> String {
        let key = "message\n\(person)\n\(conversation)\n\(client)"
        return "v1-" + SHA256.hash(data: Data(key.utf8)).prefix(20).map { String(format: "%02x", $0) }.joined()
    }

    private func reconcile(in offline: ConnectionOfflineStore) {
        guard !sessionStore.isReplaced,
              let person = recordPersonId ?? (try? offline.value(Me.self, table: "identity", key: "me"))?.id else { return }
        let ids = Set(messages.filter { $0.conversationId == conversationId && $0.kind == .known(.person) }
            .flatMap { ($0.sentIds ?? []) + [$0.id] })
        for action in ownWaiting(offline) {
            let client = action.clientMessageId
            let sent = Self.recordId(person: person, conversation: conversationId, client: client)
            guard ids.contains(sent), acknowledgeHead(client, in: offline) else { continue }
            rememberSent([sent, client])
            if postingClientId == client { markUnreadIfRunning(sent) }
            pending.removeAll { $0.id == client }
            try? KeptMessages.letGo(clientMessageId: client, in: offline)
            queued = ownWaiting(offline).count
        }
    }

    private func acknowledgeHead(_ clientMessageId: String, in offline: ConnectionOfflineStore) -> Bool {
        do {
            _ = try offline.acknowledgeOutboundAction(clientMessageId: clientMessageId)
            return !ownWaiting(offline).contains { $0.clientMessageId == clientMessageId }
        } catch {
            return false
        }
    }

    /// One waiting message of this conversation: sent under the key it was made with; acknowledged
    /// when taken, kept when not, and dropped with its failure when refused.
    ///
    /// Returns `true` when flushing may continue to subsequent queued messages in this conversation,
    /// or `false` on a transient failure or failed queue acknowledgement so FIFO ordering is preserved.
    private func sendOne(_ action: PendingOutboundAction, over transport: any APITransport, offline: ConnectionOfflineStore) async -> Bool {
        queued = ownWaiting(offline).count
        var firstAttempt: KeptMessage?
        do {
            if var kept = Self.keptFor(action.clientMessageId, in: offline, conversationId: conversationId), kept.attemptedAt == nil {
                firstAttempt = kept
                kept.attemptedAt = now()
                try KeptMessages.keep(kept, clientMessageId: action.clientMessageId, in: offline)
            }
            postingClientId = action.clientMessageId
            defer { postingClientId = nil }
            let response = try await transport.send(TransportRequest(
                method: "POST", path: action.path, headers: Self.json,
                body: Data(action.payloadJSON.utf8), idempotencyKey: action.idempotencyKey
            ).tracingSends(in: journeys))
            guard !sessionStore.isReplaced else { return false }
            // A concurrent history read may already have settled this send.
            guard ownWaiting(offline).contains(where: { $0.clientMessageId == action.clientMessageId }) else { return true }
            if let problem = InstallationProblem.check(response) {
                if InstallationProblem.isFinal(problem) {
                    if case .accessRemoved = problem {
                        _ = try? offline.acknowledgeOutboundAction(clientMessageId: action.clientMessageId)
                        clearForAccessRemoved()
                        queued = ownWaiting(offline).count
                        return false
                    }
                    // The refusal goes down while the message is still in the queue, and only then
                    // does the message leave it (`refuse`).
                    guard refuse(action, problem, in: offline) else {
                        set(action.clientMessageId, .queued)
                        lastProblem = .unexpected
                        queued = ownWaiting(offline).count
                        return false
                    }
                    set(action.clientMessageId, .failed(problem))
                    // Said to a `send` still waiting on this message, whatever becomes of its row here.
                    if inFlightSendIds.contains(action.clientMessageId) { rejectedSendResults[action.clientMessageId] = problem }
                    lastProblem = problem
                    queued = ownWaiting(offline).count
                    return true
                } else {
                    set(action.clientMessageId, .queued)
                    queued = ownWaiting(offline).count
                    return false
                }
            }
            let sent = try JSONDecoder().decode(MessageSent.self, from: response.body)
            guard sent.clientMessageId == action.clientMessageId, sent.conversationId == conversationId,
                  !sent.messageId.isEmpty else { return false }
            guard acknowledgeHead(action.clientMessageId, in: offline) else {
                // Local DELETE failed: stall the drain and keep the same idempotency key for a
                // later retry instead of spinning on the same head row.
                set(action.clientMessageId, .queued)
                queued = ownWaiting(offline).count
                return false
            }
            taken(sent, queued: action)
            // Taken: nothing of it is this phone's to keep any more (`INV-2993`).
            try? KeptMessages.letGo(clientMessageId: action.clientMessageId, in: offline)
            queued = ownWaiting(offline).count
            return true
        } catch {
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem {
                _ = try? offline.acknowledgeOutboundAction(clientMessageId: action.clientMessageId)
                clearForAccessRemoved()
                queued = ownWaiting(offline).count
                return false
            }
            if (error as? URLError)?.code == .notConnectedToInternet, let firstAttempt,
               !sessionStore.isReplaced, ownWaiting(offline).contains(where: { $0.clientMessageId == action.clientMessageId }) {
                try? KeptMessages.keep(firstAttempt, clientMessageId: action.clientMessageId, in: offline)
            }
            // Not sent, or not understood: it waits here, under the same key.
            set(action.clientMessageId, .queued)
            return false
        }
    }

    /// The server refused a message for good: kept with its refusal — so the words are found
    /// again, as failed, after a relaunch, until the person takes them back or lets it go
    /// (`INV-2993`) — and then out of the queue.
    ///
    /// In that order. The record is written while the queue still has the message, so there is
    /// never a moment with neither. If interrupted, the recorded refusal suppresses replay.
    private func refuse(_ action: PendingOutboundAction, _ problem: InstallationProblem, in offline: ConnectionOfflineStore) -> Bool {
        let body = try? JSONDecoder().decode(SendMessage.self, from: Data(action.payloadJSON.utf8))
        do {
            try KeptMessages.keep(
                KeptMessage(
                    conversationId: conversationId, text: body?.text ?? "",
                    files: Self.keptFor(action.clientMessageId, in: offline, conversationId: conversationId)?.files ?? [],
                    atEpochMillis: action.enqueuedAtEpochMillis, refusal: KeptMessage.Refusal(problem)
                ),
                clientMessageId: action.clientMessageId, in: offline
            )
        } catch {
            return false
        }
        return acknowledgeHead(action.clientMessageId, in: offline)
    }

    private func markUnreadIfRunning(_ id: String) {
        if live.running, !unreadSentIds.contains(id) {
            unreadSentIds.append(id)
            unconfirmedSentIds.insert(id)
        }
    }

    /// The server took the message: it shows as the record will show it, until the record does.
    /// Its words are the ones shown as pending, or — after a relaunch, when the list sent what
    /// waited — the queued action's.
    private func taken(_ sent: MessageSent, queued action: PendingOutboundAction) {
        rememberSent([sent.messageId, sent.clientMessageId])
        let message = pending.first { $0.id == sent.clientMessageId }
        pending.removeAll { $0.id == sent.clientMessageId }
        markUnreadIfRunning(sent.messageId)
        guard !messages.contains(where: { $0.id == sent.messageId || ($0.sentIds ?? []).contains(sent.messageId) }),
              !echoes.contains(where: { $0.id == sent.messageId }) else { return }
        let queued = try? JSONDecoder().decode(SendMessage.self, from: Data(action.payloadJSON.utf8))
        echoes.append(Message(
            id: sent.messageId, conversationId: conversationId, kind: .known(.person), at: sent.acceptedAt,
            text: message?.text ?? queued?.text ?? ""
        ))
    }

    /// Records the opening message accepted by `POST /api/v1/conversations` so attribution
    /// (`wasSentFromHere`) persists across restarts and the opening message renders immediately
    /// while the conversation record and live stream connect.
    func recordStarted(_ sent: MessageSent, text: String, running: Bool) {
        rememberSent([sent.messageId, sent.clientMessageId])
        if (running || live.running), !unreadSentIds.contains(sent.messageId) {
            unreadSentIds.append(sent.messageId)
            unconfirmedSentIds.insert(sent.messageId)
        }
        guard !messages.contains(where: { $0.id == sent.messageId || ($0.sentIds ?? []).contains(sent.messageId) }),
              !echoes.contains(where: { $0.id == sent.messageId }) else { return }
        echoes.append(Message(
            id: sent.messageId, conversationId: conversationId, kind: .known(.person), at: sent.acceptedAt,
            text: text
        ))
    }

    /// This conversation's messages that still wait to be taken. The installation's queue holds
    /// every conversation's, and the list's answers, so only what is `message` and names this
    /// conversation is this flow's, and counted as such.
    private func ownWaiting(_ offline: ConnectionOfflineStore) -> [PendingOutboundAction] {
        let path = Self.messagesPath(conversationId)
        return ((try? offline.pendingOutboundActions()) ?? []).filter { $0.kind == "message" && $0.path == path }
    }

    private func set(_ id: String, _ state: Pending.State) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        if case .failed = pending[index].state, state == .queued { return }
        pending[index].state = state
    }

    @discardableResult
    private func post(_ path: String, data: Data?, idempotencyKey: String?) async -> InstallationProblem? {
        lastProblem = nil
        do {
            let transport = try await transportProvider()
            let headers = data == nil ? ["accept": "application/json"] : Self.json
            let response = try await transport.send(TransportRequest(method: "POST", path: path, headers: headers, body: data, idempotencyKey: idempotencyKey))
            let problem = InstallationProblem.check(response)
            if let problem { lastProblem = problem }
            return problem
        } catch {
            let problem = InstallationProblem.of(error)
            lastProblem = problem
            return problem
        }
    }

    private func get(_ path: String, over transport: any APITransport) async throws -> Data {
        let response = try await transport.send(TransportRequest(method: "GET", path: path, headers: ["accept": "application/json"]))
        if let problem = InstallationProblem.check(response) { throw problem }
        return response.body
    }

    private func remember() {
        guard let offline = try? sessionStore.offline() else { return }
        let kept = messages.filter { !$0.id.hasPrefix(Self.standInPrefix) }
        try? offline.put(Array(kept.suffix(100)), table: "messages", key: conversationId)
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func conversationPath(_ conversationId: String) -> String {
        "/api/v1/conversations/\(component(conversationId))"
    }

    static func messagesPath(_ conversationId: String) -> String {
        "\(conversationPath(conversationId))/messages"
    }

    /// The conversation a queued message's path names.
    static func conversationId(inMessagesPath path: String) -> String? {
        let pieces = path.split(separator: "/")
        guard pieces.count == 5, pieces[0] == "api", pieces[1] == "v1", pieces[2] == "conversations", pieces[4] == "messages" else { return nil }
        return String(pieces[3]).removingPercentEncoding
    }

    private static let json: [String: String] = ["content-type": "application/json", "accept": "application/json"]

    /// An id written into a path encoded.
    static func component(_ id: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
    }

    static func query(_ value: String) -> String { component(value) }
}
