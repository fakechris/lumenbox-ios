import Foundation
import LumenBoxHealth
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// An installation's conversations, and what changed in them since they were last read
/// (`INV-2247`): the list read and cached, brought up to date from `GET /changes` when the app
/// wakes, starts or reconnects, kept current from `GET /events` while the list is on screen, and
/// each conversation's own flow. What it says to the person is the app's to say
/// (`App/Localization.swift`).
///
/// The list itself is kept current too (`INV-2665`): a conversation the ledger says was added or
/// changed — as it happens, or caught up after a drop — reads the list's first page again, once
/// for a run of such changes, without reopening the events stream or any conversation's own.
///
/// The same changes keep the installation's inbox current (`INV-2664`): told of the inbox it is to
/// keep (`keepInboxCurrent`), it has it read again — once for a run of changes — when the ledger
/// says an item arrived or was answered elsewhere, or that everything is to be read anew.
@MainActor
@Observable
public final class ConversationsFlow {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case ready
        case failed(InstallationProblem)
    }

    /// What one reading of the change ledger found.
    public struct CatchUp: Equatable, Sendable {
        /// How many changes it held.
        public let changes: Int
        /// That the ledger no longer reaches back: everything is to be read anew.
        public let reset: Bool
    }

    /// A first message to an agent waiting to be delivered (`POST /api/v1/conversations`), kept
    /// durably in the installation's offline outbound queue under its `clientMessageId` so retries,
    /// reconnects, and app restarts replay the exact same `Idempotency-Key`.
    public struct PendingConversationStart: Identifiable, Equatable, Sendable {
        public enum State: Equatable, Sendable {
            case sending
            case queued
        }

        /// The `clientMessageId` and `Idempotency-Key`, kept across retries.
        public let id: String
        public let agentId: String
        public let text: String
        public let at: Date
        public var state: State

        public init(id: String, agentId: String, text: String, at: Date, state: State) {
            self.id = id
            self.agentId = agentId
            self.text = text
            self.at = at
            self.state = state
        }
    }

    /// A queued opening message that received a final refusal on retry or automatic replay,
    /// kept in memory so the UI can restore the sender's draft and surface the refusal reason.
    public struct FailedConversationStart: Equatable, Sendable {
        public let agentId: String
        public let text: String
        public let problem: InstallationProblem

        public init(agentId: String, text: String, problem: InstallationProblem) {
            self.agentId = agentId
            self.text = text
            self.problem = problem
        }
    }

    /// Outcome of attempting to start a new conversation with an agent (`POST /api/v1/conversations`).
    public enum StartConversationOutcome: Equatable, Sendable {
        case started(ConversationStarted)
        /// Persisted in the offline queue for retry on reconnect/restart (transient failure or offline).
        case queued(PendingConversationStart)
        /// Refused or invalid before/by the server; nothing remains queued.
        case failed(InstallationProblem)
    }

    private static let startConversationKind = "start-conversation"
    private static let startConversationPath = "/api/v1/conversations"

    public private(set) var phase: Phase = .idle
    public private(set) var conversations: [Conversation] = []
    /// Opening messages queued or in-flight to start a new conversation with an agent.
    public private(set) var pendingStarts: [PendingConversationStart] = []
    /// Refused opening messages by agent id so the UI can restore the draft and show the refusal.
    public private(set) var failedStarts: [String: FailedConversationStart] = [:]
    /// Agents with an active `POST /api/v1/conversations` call in flight, preventing duplicate submits.
    private var startingAgentIds: Set<String> = []
    /// Whether persisted `start-conversation` actions have been restored into `pendingStarts`.
    private var restoredPendingStarts = false
    @ObservationIgnored var journeys = Journeys.shared
    @ObservationIgnored private var openingJourneys: [String: UUID] = [:]
    public private(set) var nextCursor: String?
    /// How many times the list's first page was read from the server in this run of the app.
    /// Whether there is a page behind what the list shows is known only after one: what was read
    /// last time shows until then, and says nothing of it (`RosterScreen`).
    public private(set) var firstPageReads = 0
    /// The conversations with something new since they were last read, by id.
    public private(set) var changed: Set<String> = []
    /// What the server says the caller has not looked at in each conversation it listed
    /// (`Conversation.unreadCount`, `INV-2995`), by id: the person's own count, the same on the page
    /// and on their other phones. `nil` for one it said nothing of — a server from before unread
    /// was the server's to keep — and for one it did not list.
    public private(set) var unreadSaid: [String: Int64] = [:]
    /// The change ledger's position: everything up to it has been looked at, and kept for the
    /// next launch.
    public private(set) var durableSeq: Int64 = 0
    public private(set) var lastCatchUp: CatchUp?
    /// Everything is to be read anew: the ledger did not reach back to where this phone was.
    public private(set) var mustReload = false
    /// Why the last read did not go through, when the list before it still shows.
    public private(set) var lastProblem: InstallationProblem?
    /// Whether the installation's `/api/v1/events` is being read (`watch()`).
    public private(set) var watching = false
    /// Why that stream last stopped for good, when it did.
    public private(set) var watchProblem: InstallationProblem?
    private var watcher: (any ServerEventStream)?
    private var watchTask: Task<Void, Never>?
    /// Which watching stands: a new one starts with each `watch()`.
    private var watchRun = 0
    /// Which reading of the list stands (`load()`): an older page asked for before a reload is dropped,
    /// and the reading or the page it superseded waits for the one that stands (`settled`).
    private var generation = 0
    /// Whether the reading of the list that stands is under way (`load()`), which reads the first
    /// page after the ledger: nothing is read behind its back meanwhile. A reading another
    /// superseded does not end it.
    private var reading = false
    /// The readings, and the pages behind the first, that a whole read superseded, each waiting for
    /// the one that stands to end.
    private var superseded: [CheckedContinuation<Void, Never>] = []
    /// Rises with every `conversation` change the ledger or the events stream tells of. The list is
    /// behind while `directoryRead` is lower than it.
    private var directoryChanges = 0
    /// `directoryChanges` as it stood when the first page was last asked for: what came before that
    /// asking is in the answer, and what came after it is still to be read.
    private var directoryRead = 0
    /// The reading under way that brings the first page up to date, while one is.
    private var directoryRefresh: Task<Void, Never>?
    /// Whether pages behind the first were read (`loadMore()`); a first page read again keeps them.
    private var loadedBehind = false
    /// The conversations the ledger says are gone. A page asked for before one of them left does not
    /// bring it back; one the server lists again is back, and a later upsert of it says as much.
    private var gone: Set<String> = []

    /// The inbox kept current with these changes, while there is one to keep.
    private weak var inbox: InboxFlow?
    private var inboxRefreshDelay: TimeInterval = 0.3
    /// Rises with every `inbox` change and every ledger reset the ledger tells of; the inbox is
    /// behind while `inboxRead` is lower than it.
    private var inboxChanges = 0
    private var inboxRead = 0
    /// The reading of the inbox under way, while one is.
    private var inboxRefresh: Task<Void, Never>?
    /// The roster kept current with these changes, while there is one to keep.
    private weak var roster: RosterFlow?
    private var rosterRefreshDelay: TimeInterval = 0.3
    /// Rises with every `work` and `agent` change and every ledger reset; the roster is behind
    /// while `rosterRead` is lower than it.
    private var rosterChanges = 0
    private var rosterRead = 0
    /// The reading of the roster under way, while one is.
    private var rosterRefresh: Task<Void, Never>?
    /// When each conversation was last opened here, as its `updatedAt` stood then (`hasNews`).
    public private(set) var openedAt: [String: String] = [:]
    /// Counts ledger resets so a list read that overlaps a reset never clears `mustReload`.
    private var resetCount = 0
    /// Whether persisted `durableSeq` and `changed` markers have been restored for this flow.
    private var restoredPosition = false
    /// Read, and deleted, while what was kept could not be read (`INV-2994`): what was kept says
    /// nothing of them once it can be read again.
    private var readBeforeRestored: Set<String> = []
    private var clearedBeforeRestored: Set<String> = []
    /// The looks under way to the server, by conversation, and those to tell again once one ends
    /// (`INV-2995`).
    private var telling: Set<String> = []
    private var toTellAgain: Set<String> = []
    /// Whether the server is told of a look at all: not once it said it has no look to be told.
    private var tells = true
    /// The conversations looked at on this phone — opened here, in this launch or one before
    /// (`markOpened`) — kept with the record. Only for these does the record stand over what the
    /// server still counts (`said`); a conversation only ever listed is no look of this phone's, and
    /// the server's word stands (`INV-2995`).
    private var looked: Set<String> = []

    public let connectionId: String
    /// This flow's store, under the session the flow was made in (`INV-2994`): of none once
    /// another stands, so nothing of what this reads or keeps reaches a sign-in that replaced it.
    private let sessionStore: OfflineStoreOfSession
    private let transportProvider: @Sendable () async throws -> any StreamingTransport
    private let reconnectDelay: @Sendable (Int) -> TimeInterval
    private let refreshDelay: @Sendable () -> TimeInterval
    private var children: [String: ConversationFlow] = [:]

    /// - Parameters:
    ///   - reconnectDelay: how long to wait before the `attempt`th reopening of the events
    ///     stream in a row (from 1).
    ///   - refreshDelay: how long to wait after a conversation changed before the list's first page
    ///     is read again, so that a run of changes is one reading.
    public init(
        connectionId: String,
        store: InstallationStore,
        transportProvider: @escaping @Sendable () async throws -> any StreamingTransport,
        reconnectDelay: @escaping @Sendable (Int) -> TimeInterval = PersonalMacFlow.backoff,
        refreshDelay: @escaping @Sendable () -> TimeInterval = { 0.3 }
    ) {
        self.connectionId = connectionId
        self.sessionStore = OfflineStoreOfSession(store: store, connectionId: connectionId)
        self.transportProvider = transportProvider
        self.reconnectDelay = reconnectDelay
        self.refreshDelay = refreshDelay
    }

    // MARK: - Reading

    /// What was last read, from the encrypted cache.
    public func cachedConversations() -> [Conversation] {
        guard let offline = try? sessionStore.offline() else { return [] }
        return (try? offline.value([Conversation].self, table: "conversations", key: "list")) ?? []
    }

    /// The ledger is read first, so the list that follows is the one after what changed; then the
    /// list, written down. With nothing to reach, what was last read shows.
    ///
    /// Another whole read beginning while this one is on its way makes this one's page say nothing:
    /// this one then returns once that one has ended, to the list as it left it — read, or not read.
    public func load() async {
        generation += 1
        let asked = generation
        reading = true
        await readWhole(asked)
        await settled()
    }

    /// `load()`'s reading, the one numbered `asked` (`generation`). The reading that stands ends it;
    /// one another superseded ends nothing here (`settled` waits for that other).
    private func readWhole(_ asked: Int) async {
        defer {
            if asked == generation {
                reading = false
                let waiting = superseded
                superseded = []
                waiting.forEach { $0.resume() }
                readDirectorySoon()
            }
        }
        if conversations.isEmpty {
            conversations = cachedConversations()
            phase = conversations.isEmpty ? .loading : .ready
        }
        readPosition()
        await catchUp()
        guard asked == generation else { return }
        guard let transport = try? await transportProvider() else {
            guard asked == generation else { return }
            if conversations.isEmpty { phase = .failed(.offline) }
            return
        }
        await flushQueued(over: transport)
        guard asked == generation else { return }
        let resetsBefore = resetCount
        let seen = directoryChanges
        let knownGone = gone
        do {
            let page = try JSONDecoder().decode(ConversationPage.self, from: try await get("/api/v1/conversations?limit=50", over: transport))
            guard asked == generation else { return }
            loadedBehind = false
            showFirstPage(page, since: knownGone)
            directoryRead = seen
            if resetCount == resetsBefore { mustReload = false }
        } catch {
            guard asked == generation else { return }
            failed(InstallationProblem.of(error))
        }
    }

    /// The next page. A page that comes back after a whole read of the list began says nothing, and
    /// returns once that read has ended.
    public func loadMore() async {
        guard let cursor = nextCursor else { return }
        let asked = generation
        let knownGone = gone
        guard let transport = try? await transportProvider() else { return }
        do {
            let page = try JSONDecoder().decode(ConversationPage.self, from: try await get("/api/v1/conversations?limit=50&cursor=\(Self.query(cursor))", over: transport))
            guard asked == generation else { await settled(); return }
            // What the list has already is not this page's to say again — least of all whether it may
            // be written, which a first page read again may have changed while this one was on its way.
            let known = Set(conversations.map(\.id)).union(gone.subtracting(knownGone))
            let added = page.items.filter { !known.contains($0.id) }
            conversations += added
            syncChildren(added)
            added.forEach { takeUnread($0) }
            keepUnread()
            nextCursor = page.nextCursor
            loadedBehind = true
            remember()
        } catch let problem as InstallationProblem {
            guard asked == generation else { await settled(); return }
            failed(problem)
        } catch {
            // Asked for again.
            await settled()
        }
    }

    /// Waits, where a whole read of the list is under way, for it to end: what was asked for before
    /// it began returns to the list as that read left it. None under way: nothing to wait for.
    private func settled() async {
        guard reading else { return }
        await withCheckedContinuation { superseded.append($0) }
    }

    /// What changed since the ledger was last read (`GET /changes`), for a phone waking, starting or
    /// reconnecting: each change marks its conversation or its messages as new. The words themselves
    /// are not sent — the list and the conversation are read again.
    @discardableResult
    public func catchUp() async -> CatchUp? {
        readPosition()
        guard let transport = try? await transportProvider() else { return nil }
        var since = durableSeq
        var count = 0
        var reset = false
        do {
            while true {
                let page = try JSONDecoder().decode(Changes.self, from: try await get("/api/v1/changes?since=\(since)&limit=500", over: transport))
                if page.reset {
                    reset = true
                    durableSeq = page.durableSeq
                    resetPosition()
                    ledgerReset()
                }
                for change in page.items {
                    take(change)
                }
                count += page.items.count
                since = page.durableSeq
                guard page.hasMore else { break }
            }
            // Only advance the shared cursor forward on normal catch-up so a concurrent `/events`
            // stream that already moved ahead is never rewound; an explicit ledger reset persists
            // the new server baseline even when it is lower than the stored cursor.
            if reset {
                durableSeq = since
                resetPosition()
            } else if since > durableSeq {
                durableSeq = since
                keepPosition()
            }
            let found = CatchUp(changes: count, reset: reset)
            lastCatchUp = found
            return found
        } catch let problem as InstallationProblem {
            failed(problem)
            return nil
        } catch {
            return nil
        }
    }

    /// Has the installation's inbox read again as its changes come (`INV-2664`) — once for a run of
    /// them, `refreshDelay` after the first — whether or not its screen is open, so what waits is
    /// current and the list of installations shows the right number. The reading is the inbox's own
    /// (`InboxFlow.load()`): one asked for before it is dropped, and it goes to that installation's
    /// inbox and nowhere else. One that could not go through is asked for again at the next change.
    public func keepInboxCurrent(_ inbox: InboxFlow, refreshDelay: TimeInterval = 0.3) {
        self.inbox = inbox
        inboxRefreshDelay = refreshDelay
    }

    /// One change as the ledger tells of it — from the events stream or from `/changes` — for the
    /// list and for the inbox: an item that arrived or was answered elsewhere reads the inbox again.
    private func take(_ change: ChangeRecord) {
        apply(change)
        if case .known(.inbox) = change.type {
            inboxChanged()
        }
        switch change.type {
        case .known(.work), .known(.agent), .known(.inbox):
            rosterChanged()
        default:
            break
        }
    }

    /// Has the installation's roster read again as its changes come (`INV-2697`) — once for a run
    /// of them, `refreshDelay` after the first: work that started or ended, or an agent that
    /// changed. The reading is the roster's own (`RosterFlow.load()`).
    public func keepRosterCurrent(_ roster: RosterFlow, refreshDelay: TimeInterval = 0.3) {
        self.roster = roster
        rosterRefreshDelay = refreshDelay
    }

    private func rosterChanged() {
        rosterChanges += 1
        guard roster != nil, rosterRead < rosterChanges, rosterRefresh == nil else { return }
        rosterRefresh = Task { await self.refreshRoster() }
    }

    private func refreshRoster() async {
        let delay = rosterRefreshDelay
        if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
        defer { rosterRefresh = nil }
        while let roster, rosterRead < rosterChanges {
            rosterRead = rosterChanges
            await roster.load()
        }
    }

    private func inboxChanged() {
        inboxChanges += 1
        guard inbox != nil, inboxRead < inboxChanges, inboxRefresh == nil else { return }
        inboxRefresh = Task { await self.refreshInbox() }
    }

    private func refreshInbox() async {
        let delay = inboxRefreshDelay
        if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
        defer { inboxRefresh = nil }
        while let inbox, inboxRead < inboxChanges {
            inboxRead = inboxChanges
            await inbox.load()
        }
    }

    /// One change as the ledger tells of it: its conversation, or its messages, are new; and the
    /// ledger's position moves to it. A conversation added or changed elsewhere is also the list's
    /// to show: its first page is read again (`refreshDirectory()`); one that is gone leaves the list.
    public func apply(_ change: ChangeRecord) {
        var changedUpdated = false
        switch change.type {
        case .known(.conversation):
            if case .known(.delete) = change.op {
                gone.insert(change.id)
                conversations.removeAll { $0.id == change.id }
                changedUpdated = changed.remove(change.id) != nil
                openedAt[change.id] = nil
                unreadSaid[change.id] = nil
                keepUnread()
                if !restoredPosition { clearedBeforeRestored.insert(change.id) }
                keepOpened()
                remember()
            } else {
                gone.remove(change.id)
                changedUpdated = changed.insert(change.id).inserted
                directoryChanged()
            }
        case .known(.message):
            if let conversation = change.conversationId {
                changedUpdated = changed.insert(conversation).inserted
            }
        default: break
        }
        if changedUpdated { keepChanged() }
        if change.seq > durableSeq {
            durableSeq = change.seq
            keepPosition()
        }
    }

    /// The ledger no longer reaches back to where this phone was: everything is to be read anew.
    private func ledgerReset() {
        mustReload = true
        resetCount += 1
        changed = Set(conversations.map(\.id))
        keepChanged()
        inboxChanged()
        rosterChanged()
    }

    /// Whether the conversation has something new since it was last read.
    public func hasChanged(_ conversation: Conversation) -> Bool {
        changed.contains(conversation.id)
    }

    // MARK: - The list kept current

    /// A conversation was added or changed since the list was read.
    private func directoryChanged() {
        directoryChanges += 1
        readDirectorySoon()
    }

    /// One reading of the first page at a time, and none while the list is being read whole: that
    /// read has the ledger first and the page after it, so what the ledger said meanwhile is its own
    /// to show, and it is asked for here again once it is done, should anything still be behind.
    private func readDirectorySoon() {
        guard directoryRead < directoryChanges, directoryRefresh == nil, !reading else { return }
        directoryRefresh = Task { await self.refreshDirectory() }
    }

    /// Reads the list's first page again after a run of changes — a moment after the first of them —
    /// until the list is where the ledger is. The list is not cleared while it is read, and the
    /// events stream and each conversation's own are left as they are. A page that comes back after
    /// a whole read of the list began says nothing: that read stands (`generation`). One that could
    /// not be read is read again at the next change.
    private func refreshDirectory() async {
        let delay = refreshDelay()
        if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
        // Whether the list may still be behind once this reading is over: so when a page that said
        // nothing (a whole read began after it was asked for) is let go, another is asked for at once.
        // A page that could not be read is not: the next change asks, as before.
        var behind = false
        defer {
            directoryRefresh = nil
            if behind { readDirectorySoon() }
        }
        while directoryRead < directoryChanges {
            guard !reading, let transport = try? await transportProvider() else { return }
            let seen = directoryChanges
            let knownGone = gone
            let asked = generation
            do {
                let page = try JSONDecoder().decode(ConversationPage.self, from: try await get("/api/v1/conversations?limit=50", over: transport))
                guard asked == generation else {
                    behind = directoryRead < directoryChanges
                    return
                }
                directoryRead = max(directoryRead, seen)
                showFirstPage(page, since: knownGone)
            } catch let problem as InstallationProblem {
                guard asked == generation else {
                    behind = directoryRead < directoryChanges
                    return
                }
                failed(problem)
                return
            } catch {
                // Not read, and not understood: the next change asks again.
                return
            }
        }
    }

    /// The first page as the server has it now. With nothing read behind it, it is the list, as a
    /// whole read would have it. With pages behind it read, they stay where they were read: a
    /// conversation that is new or has moved up is where the server has it and nowhere else, and
    /// one that has fallen back a page keeps its place, in front of what was read behind it.
    private func showFirstPage(_ page: ConversationPage, since knownGone: Set<String>) {
        // Asked for before a conversation left: the page may still hold it, and it does not come back.
        let left = gone.subtracting(knownGone)
        let items = page.items.filter { !left.contains($0.id) }
        gone.subtract(Set(items.map(\.id)))
        if loadedBehind {
            let current = Set(items.map(\.id))
            conversations = items + conversations.filter { !current.contains($0.id) }
        } else {
            conversations = items
            nextCursor = page.nextCursor
        }
        syncChildren(items)
        items.forEach { takeUnread($0) }
        keepUnread()
        phase = .ready
        lastProblem = nil
        firstPageReads += 1
        remember()
    }

    // MARK: - The events stream

    /// Reads the installation's `GET /api/v1/events` (`docs/110 §2`) until `unwatch()`: what
    /// changed as it changes, from where the ledger was left (`Last-Event-ID`), so nothing is
    /// missed between the list's readings — and opened again after a drop. A `reset` means the
    /// ledger no longer reaches back: the list is to be read anew (`mustReload`).
    public func watch() async {
        guard !watching else { return }
        // From where the ledger was left, if the list was not read first: the stream is opened as
        // soon as the installation is entered, not only when its conversations are shown.
        readPosition()
        watching = true
        watchProblem = nil
        watchRun += 1
        let number = watchRun
        watchTask = Task { await self.watchLoop(number) }
    }

    public func unwatch() {
        guard watching else { return }
        watching = false
        watchRun += 1
        watchTask?.cancel()
        watchTask = nil
        let open = watcher
        watcher = nil
        Task { await open?.close() }
    }

    private func watchLoop(_ number: Int) async {
        var attempt = 0
        while watching, number == watchRun, !Task.isCancelled {
            guard let transport = try? await transportProvider() else {
                await pause(attempt: &attempt)
                continue
            }
            var openedStream: (any ServerEventStream)?
            do {
                // From where the ledger was left — read now, if it could not be when watching began.
                readPosition()
                let events = try await transport.openEvents(TransportRequest(
                    method: "GET", path: "/api/v1/events",
                    headers: ["accept": "text/event-stream", "last-event-id": String(durableSeq)]
                ))
                guard watching, number == watchRun else {
                    await events.close()
                    return
                }
                openedStream = events
                watcher = events
                attempt = 0
                restorePendingStartsIfNeeded()
                if !pendingStarts.isEmpty {
                    Task { await self.flushPendingStarts(over: transport) }
                }
                while let event = try await events.next() {
                    guard watching, number == watchRun else { break }
                    switch event.name {
                    case "change":
                        if let data = event.data.data(using: .utf8),
                           let change = try? JSONDecoder().decode(ChangeRecord.self, from: data) {
                            take(change)
                        }
                    case "reset":
                        // Before `ready`, the replay of what was missed is a `reset` instead.
                        if let data = event.data.data(using: .utf8),
                           let position = try? JSONDecoder().decode(DurablePosition.self, from: data) {
                            durableSeq = position.durableSeq
                            resetPosition()
                        }
                        ledgerReset()
                    case "ready":
                        // The replay is over; its id is the ledger's latest, when nothing was left to send.
                        if let id = event.id, let latest = Int64(id), latest > durableSeq {
                            durableSeq = latest
                            keepPosition()
                        }
                    default:
                        break
                    }
                }
                await events.close()
                if number == watchRun { watcher = nil }
                openedStream = nil
            } catch {
                if let openedStream {
                    await openedStream.close()
                    if number == watchRun { watcher = nil }
                }
                guard number == watchRun else { return }
                let problem = InstallationProblem.of(error)
                watchProblem = problem
                if case .accessRemoved = problem {
                    failed(.accessRemoved)
                    watching = false
                    return
                }
                if InstallationProblem.isFinal(problem) {
                    // No credential to read it with, or none left: said once.
                    watching = false
                    return
                }
            }
            await pause(attempt: &attempt)
        }
    }

    private func pause(attempt: inout Int) async {
        attempt += 1
        let delay = reconnectDelay(attempt)
        if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
    }

    private struct DurablePosition: Decodable {
        let durableSeq: Int64
    }

    /// Read now: nothing is new in it any more.
    public func markRead(_ conversationId: String) {
        // Read before what was kept could be read: it stays read, whatever was kept says.
        if !restoredPosition { readBeforeRestored.insert(conversationId) }
        if changed.remove(conversationId) != nil {
            keepChanged()
        }
    }

    // MARK: - What is new

    /// Whether something was said in the conversation that the person has not looked at
    /// (`INV-2697`, `INV-2995`).
    ///
    /// Where the server keeps unread (`unreadSaid`), its word is the news: read here, on the page or
    /// on another phone, it is read for the person everywhere. Where it keeps none — a server from
    /// before unread was the server's to keep — this phone keeps it itself: when the conversation
    /// was last opened, as its `updatedAt` stood then, and anything later is news. One never opened
    /// counts from when this phone first listed it, so a new phone does not find every conversation
    /// new.
    public func hasNews(_ conversation: Conversation) -> Bool {
        readPosition()
        if let said = unreadSaid[conversation.id] { return said > 0 }
        return Self.isLater(conversation.updatedAt, than: openedAt[conversation.id])
    }

    /// The conversation was opened, or left: what it holds now is read, and only what is written
    /// after is news.
    public func markOpened(_ conversation: Conversation) {
        readPosition()
        if looked.insert(conversation.id).inserted { keepLooked() }
        // Looked at here: read here at once, whatever the server still counts, and it is told
        // (`INV-2995`).
        if let said = unreadSaid[conversation.id], said > 0 {
            unreadSaid[conversation.id] = 0
            keepUnread()
            tell(conversation.id)
        }
        guard openedAt[conversation.id] != conversation.updatedAt else { return }
        openedAt[conversation.id] = conversation.updatedAt
        keepOpened()
    }

    /// How much the server says the person has not looked at in the conversation, when it keeps
    /// unread (`Conversation.unreadCount`, `INV-2995`); `nil` when it keeps none or did not list
    /// the conversation.
    public func unread(_ conversation: Conversation) -> Int64? {
        unreadSaid[conversation.id]
    }

    /// Whether `updatedAt` is later than a time kept before. Times that cannot be read are compared
    /// as written: the same text is the same moment, and different text is news.
    nonisolated static func isLater(_ updatedAt: String?, than kept: String?) -> Bool {
        guard let updatedAt, !updatedAt.isEmpty, let kept else { return false }
        if let written = APITime.parse(updatedAt), let before = APITime.parse(kept) {
            return written > before
        }
        return updatedAt != kept
    }

    /// The conversation's own flow: its messages and the person's words in it. Opened `readOnly`
    /// where nothing may be written in whatever its record says — a background run's own
    /// conversation (`INV-2996`) — now and for as long as the flow lives.
    public func conversation(_ id: String, readOnly: Bool = false) -> ConversationFlow {
        if let flow = children[id] {
            if readOnly { flow.makeReadOnly() }
            return flow
        }
        // Under the list's own session: replaced with the list, never standing under another.
        let flow = ConversationFlow(
            connectionId: connectionId, conversationId: id, canWrite: conversations.first { $0.id == id }?.canWrite ?? true,
            sessionStore: sessionStore, transportProvider: transportProvider
        )
        flow.journeys = journeys
        children[id] = flow
        if readOnly { flow.makeReadOnly() }
        return flow
    }

    // MARK: - Inside

    public func supportsSidechat() async -> Bool {
        struct Meta: Decodable { let capabilities: [String] }
        guard let data = try? await composerOptions("/api/v1/meta"),
              let meta = try? JSONDecoder().decode(Meta.self, from: data) else { return false }
        return meta.capabilities.contains("startSidechat")
    }

    public func startSidechat(from mainId: String, request: StartSidechat) async throws -> String {
        guard !sessionStore.isReplaced, let main = conversations.first(where: { $0.id == mainId }),
              main.kind == .known(.main), main.mainConversationId == nil, main.canWrite,
              conversation(mainId).canWrite else { throw InstallationProblem.notWritable }
        guard !request.sidePoint.isEmpty, !request.text.isEmpty else { throw InstallationProblem.wordsMissing }
        let transport = try await transportProvider()
        guard !sessionStore.isReplaced else { throw InstallationProblem.accessRemoved }
        let response = try await transport.send(TransportRequest(
            method: "POST", path: ConversationFlow.conversationPath(mainId) + "/sidechats",
            headers: ["accept": "application/json", "content-type": "application/json"],
            body: try JSONEncoder().encode(request), idempotencyKey: request.clientMessageId
        ))
        guard !sessionStore.isReplaced else { throw InstallationProblem.accessRemoved }
        if let problem = InstallationProblem.check(response) { throw problem }
        let sent = try JSONDecoder().decode(MessageSent.self, from: response.body)
        guard sent.clientMessageId == request.clientMessageId,
              !sent.conversationId.isEmpty, sent.conversationId != mainId else {
            throw InstallationProblem.unexpected
        }
        conversation(sent.conversationId).recordStarted(sent, text: request.text, running: false)
        return sent.conversationId
    }

    public func starterPrompts(for agentId: String) async throws -> [StarterPrompt] {
        let data = try await composerOptions("/api/v1/templates")
        return try StarterPrompt.options(from: data, for: agentId)
    }

    public func skills(for agentId: String) async throws -> [Skill] {
        let data = try await composerOptions("/api/v1/skills?agentId=\(ConversationFlow.query(agentId))")
        return try JSONDecoder().decode(SkillPage.self, from: data).items
    }

    private func composerOptions(_ path: String) async throws -> Data {
        guard !sessionStore.isReplaced else { throw InstallationProblem.accessRemoved }
        do {
            let transport = try await transportProvider()
            let response = try await transport.send(TransportRequest(
                method: "GET", path: path,
                headers: ["accept": "application/json", "accept-language": Locale.preferredLanguages.first ?? "en"]
            ))
            guard !sessionStore.isReplaced else { throw InstallationProblem.accessRemoved }
            if let problem = InstallationProblem.check(response) { throw problem }
            return response.body
        } catch {
            guard !sessionStore.isReplaced else { throw InstallationProblem.accessRemoved }
            if InstallationProblem.of(error) == .accessRemoved { failed(.accessRemoved) }
            throw error
        }
    }

    private func get(_ path: String, over transport: any APITransport) async throws -> Data {
        let response = try await transport.send(TransportRequest(method: "GET", path: path, headers: ["accept": "application/json"]))
        if let problem = InstallationProblem.check(response) { throw problem }
        return response.body
    }

    private func failed(_ problem: InstallationProblem) {
        if case .accessRemoved = problem {
            conversations = []
            pendingStarts = []
            failedStarts = [:]
            nextCursor = nil
            changed = []
            loadedBehind = false
            gone = []
            unreadSaid = [:]
        }
        lastProblem = problem
        if conversations.isEmpty { phase = .failed(problem) }
    }

    private func remember() {
        readPosition()
        guard let offline = try? sessionStore.offline() else { return }
        try? offline.put(conversations, table: "conversations", key: "list")
        // A conversation this phone has no record of counts from where it stands now. It is a listing's
        // record, not a look: where the server keeps what the person has not looked at, its word stands
        // over it (`said`, `INV-2995`).
        var counted = false
        for conversation in conversations where conversation.updatedAt != nil && openedAt[conversation.id] == nil {
            openedAt[conversation.id] = conversation.updatedAt
            counted = true
        }
        if counted { try? offline.put(openedAt, table: "conversations", key: "opened") }
    }

    private func readPosition() {
        guard !restoredPosition else { return }
        // A store that cannot be opened just now — a Keychain not unlocked yet — has not said where
        // the ledger was left. Nothing stands in for that: it is asked again, before a stream is
        // opened (`INV-2994`).
        guard let offline = try? sessionStore.offline() else { return }
        restoredPosition = true
        if durableSeq == 0, let kept = try? offline.durableSeq() {
            durableSeq = kept
        }
        if let savedChanged = try? offline.value([String].self, table: "conversations", key: "changed") {
            changed.formUnion(savedChanged)
        }
        // Read late: what was read, and what was cleared, meanwhile stays so.
        changed.subtract(readBeforeRestored)
        if let savedOpened = try? offline.value([String: String].self, table: "conversations", key: "opened") {
            // What was marked as opened since is not unmarked.
            for (id, at) in savedOpened where openedAt[id] == nil && !clearedBeforeRestored.contains(id) { openedAt[id] = at }
        }
        if let savedLooked = try? offline.value([String].self, table: "conversations", key: "looked") {
            looked.formUnion(savedLooked)
        }
        // What the server last said of each conversation is kept with the record; said since, it stands.
        if let savedUnread = try? offline.value([String: Int64].self, table: "conversations", key: "unread") {
            unreadSaid.merge(savedUnread) { current, _ in current }
        }
        if !readBeforeRestored.isEmpty || !clearedBeforeRestored.isEmpty {
            // What was kept could not be told of them when they happened: it is told now.
            keepChanged()
            keepOpened()
        }
        readBeforeRestored = []
        clearedBeforeRestored = []
    }

    /// The server's count of what the person has not looked at in the conversation, as this phone's
    /// own record stands (`INV-2995`): nothing later than what was opened here — in this launch or
    /// one before — is unread here, whatever the server still counts. When this phone listed the
    /// conversation and never opened it, its record is no look, and the server's count stands.
    private func said(_ counted: Int64, of conversation: Conversation) -> Int64 {
        guard counted > 0, looked.contains(conversation.id), let opened = openedAt[conversation.id] else { return counted }
        return Self.isLater(conversation.updatedAt, than: opened) ? counted : 0
    }

    /// What the server says of a conversation's unread, taken as the list is read (`INV-2995`).
    ///
    /// A page from before a look here may still count what was opened here since: it is read all the
    /// same, and the look is told again, so the page and the person's other phones come to say so.
    /// What the server counts nothing of was read — here, on the page or on another phone — and this
    /// phone's own record says so too.
    private func takeUnread(_ item: Conversation) {
        guard let counted = item.unreadCount else {
            // A server from before unread was the server's to keep: this phone's own record decides.
            unreadSaid[item.id] = nil
            return
        }
        unreadSaid[item.id] = said(counted, of: item)
        guard unreadSaid[item.id] == 0 else { return }
        if Self.isLater(item.updatedAt, than: openedAt[item.id]) {
            openedAt[item.id] = item.updatedAt
            keepOpened()
        }
        if counted > 0 { tell(item.id) }
    }

    /// Has the server told of a look at the conversation (`POST /conversations/{id}/read`,
    /// `INV-2995`): the person's own unread is gone there, on the page and on their other phones;
    /// another member's is not touched. One look under way at a time to a conversation, and one asked
    /// for meanwhile goes after it. Nothing is waited for: what the phone shows is its own.
    private func tell(_ conversationId: String) {
        guard tells else { return }
        if telling.contains(conversationId) {
            toTellAgain.insert(conversationId)
            return
        }
        telling.insert(conversationId)
        Task { await self.tellRead(conversationId) }
    }

    private func tellRead(_ conversationId: String) async {
        defer {
            telling.remove(conversationId)
            if toTellAgain.remove(conversationId) != nil { tell(conversationId) }
        }
        guard !sessionStore.isReplaced, let transport = try? await transportProvider() else { return }
        let response: TransportResponse
        do {
            response = try await transport.send(TransportRequest(
                method: "POST", path: "/api/v1/conversations/\(Self.query(conversationId))/read",
                headers: ["accept": "application/json"]
            ))
        } catch {
            // Not told: the next listing that still counts it unread asks again.
            return
        }
        // The answer says what the list says when it is read again; nothing is taken from it here,
        // where a page read since may already stand beyond it.
        if let problem = InstallationProblem.check(response) {
            if case .accessRemoved = problem { failed(problem) }
            // By the status alone, as "send now" is (`ConversationFlow.refuseSendNow`): a 404 with no
            // code of the server's is a server without the look, and it is asked no more. One that
            // names no conversation (`api-not-found`) is that conversation's alone — gone, or no longer
            // the person's to read — and nothing more is said of it until the list is.
            if case .refused(let code, _, 404) = problem {
                if code == "api-not-found" {
                    unreadSaid[conversationId] = nil
                    keepUnread()
                } else {
                    tells = false
                }
            }
        }
    }

    private func keepLooked() {
        guard let offline = try? sessionStore.offline() else { return }
        try? offline.put(Array(looked).sorted(), table: "conversations", key: "looked")
    }

    /// What the server said of each conversation is written down as it is read, so a launch with
    /// nothing to reach still knows what is news and what was looked at.
    private func keepUnread() {
        guard let offline = try? sessionStore.offline() else { return }
        try? offline.put(unreadSaid, table: "conversations", key: "unread")
    }

    private func keepOpened() {
        guard let offline = try? sessionStore.offline() else { return }
        try? offline.put(openedAt, table: "conversations", key: "opened")
    }

    private func keepPosition() {
        guard let offline = try? sessionStore.offline() else { return }
        try? offline.advanceDurableSeq(durableSeq)
    }

    private func resetPosition() {
        guard let offline = try? sessionStore.offline() else { return }
        try? offline.resetDurableSeq(to: durableSeq)
    }

    private func keepChanged() {
        guard let offline = try? sessionStore.offline() else { return }
        try? offline.put(Array(changed).sorted(), table: "conversations", key: "changed")
    }

    /// Keeps already-instantiated child flows in sync with the server's latest word on each
    /// conversation: whether it may be written in, and what the agent has not taken in yet.
    private func syncChildren(_ items: [Conversation]) {
        for item in items {
            children[item.id]?.follow(item)
        }
    }

    // MARK: - Starting a new conversation

    /// Any queued or in-flight opening message for `agentId`, restored from the durable offline
    /// queue after an app restart.
    public func pendingStart(for agentId: String) -> PendingConversationStart? {
        restorePendingStartsIfNeeded()
        return pendingStarts.first { $0.agentId == agentId }
    }

    /// The last final refusal recorded for a queued opening message to `agentId`, if any.
    public func failedStart(for agentId: String) -> FailedConversationStart? {
        failedStarts[agentId]
    }

    /// Clears a recorded final refusal once the UI has restored its text and surfaced the error.
    public func clearFailedStart(for agentId: String) {
        failedStarts.removeValue(forKey: agentId)
    }

    /// Whether a `POST /api/v1/conversations` attempt is currently in flight for `agentId`.
    public func isStartingConversation(for agentId: String) -> Bool {
        startingAgentIds.contains(agentId)
    }

    /// Starts a new `main` conversation with `agentId` (`POST /api/v1/conversations`) using the
    /// `StartConversation` contract and the same `clientMessageId` / `Idempotency-Key` semantics
    /// as `ShareOutbox`.
    ///
    /// - Rejects empty/whitespace-only text (`.wordsMissing`), read-only callers (`.notWritable`),
    ///   replaced sessions (`.notSignedIn`), and concurrent duplicate submissions (`.busy`).
    /// - Persists the payload durably in `ConnectionOfflineStore` before sending so transient
    ///   network failures, reconnects, and app restarts replay under the exact same idempotency key.
    @discardableResult
    public func startConversation(
        agentId: String,
        text: String,
        canWrite: Bool = true
    ) async -> StartConversationOutcome {
        guard !sessionStore.isReplaced else {
            lastProblem = .notSignedIn
            return .failed(.notSignedIn)
        }
        guard canWrite else {
            lastProblem = .notWritable
            return .failed(.notWritable)
        }
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else {
            return .failed(.wordsMissing)
        }
        restorePendingStartsIfNeeded()
        guard !startingAgentIds.contains(agentId) else {
            return .failed(.busy)
        }
        startingAgentIds.insert(agentId)
        defer { startingAgentIds.remove(agentId) }
        failedStarts.removeValue(forKey: agentId)

        guard let offline = try? sessionStore.offline() else {
            lastProblem = .unexpected
            return .failed(.unexpected)
        }

        // Reuse any already-queued start for this agent under its existing `clientMessageId` /
        // `Idempotency-Key` so retrying after a transient failure never creates a duplicate send.
        let action: PendingOutboundAction
        if let existing = pendingStartActions(in: offline).first(where: { Self.decodeStartPayload($0)?.agentId == agentId }) {
            action = existing
            setPendingStartState(id: existing.clientMessageId, state: .sending)
        } else {
            let journey = journeys.begin(.firstReply)
            let clientMessageId = "start_\(UUID().uuidString.lowercased())"
            journeys.submitted(clientMessageId)
            let body = StartConversation(clientMessageId: clientMessageId, agentId: agentId, text: words)
            guard let data = try? JSONEncoder().encode(body),
                  let payload = String(data: data, encoding: .utf8) else {
                journeys.finish(journey, .invalid)
                lastProblem = .unexpected
                return .failed(.unexpected)
            }
            let nowDate = Date()
            do {
                action = try offline.enqueueOutboundAction(OutboundActionDraft(
                    idempotencyKey: clientMessageId,
                    clientMessageId: clientMessageId,
                    kind: Self.startConversationKind,
                    path: Self.startConversationPath,
                    payloadJSON: payload,
                    enqueuedAtEpochMillis: Int64(nowDate.timeIntervalSince1970 * 1_000)
                ))
            } catch {
                journeys.finish(journey, .other)
                lastProblem = .unexpected
                return .failed(.unexpected)
            }
            openingJourneys[clientMessageId] = journey
            upsertPendingStart(PendingConversationStart(
                id: clientMessageId,
                agentId: agentId,
                text: words,
                at: nowDate,
                state: .sending
            ))
        }

        return await deliverPendingStart(action, over: nil)
    }

    /// Retries a queued start for `agentId` under its persisted `clientMessageId` /
    /// `Idempotency-Key`. Returns `nil` when no pending start exists for `agentId`.
    @discardableResult
    public func retryPendingStart(for agentId: String) async -> StartConversationOutcome? {
        guard !sessionStore.isReplaced else {
            lastProblem = .notSignedIn
            return .failed(.notSignedIn)
        }
        restorePendingStartsIfNeeded()
        guard !startingAgentIds.contains(agentId) else {
            return .failed(.busy)
        }
        guard let offline = try? sessionStore.offline(),
              let action = pendingStartActions(in: offline).first(where: { Self.decodeStartPayload($0)?.agentId == agentId }) else {
            return nil
        }
        startingAgentIds.insert(agentId)
        defer { startingAgentIds.remove(agentId) }
        failedStarts.removeValue(forKey: agentId)
        setPendingStartState(id: action.clientMessageId, state: .sending)
        return await deliverPendingStart(action, over: nil)
    }

    /// Discards a queued (non-in-flight) start for `agentId` from the offline queue.
    public func discardPendingStart(for agentId: String) {
        restorePendingStartsIfNeeded()
        guard !startingAgentIds.contains(agentId) else { return }
        if let offline = try? sessionStore.offline() {
            for action in pendingStartActions(in: offline) where Self.decodeStartPayload(action)?.agentId == agentId {
                journeys.finish(openingJourneys.removeValue(forKey: action.clientMessageId), .cancelled)
                _ = try? offline.acknowledgeOutboundAction(clientMessageId: action.clientMessageId)
            }
        }
        pendingStarts.removeAll { $0.agentId == agentId }
        failedStarts.removeValue(forKey: agentId)
    }

    /// Replays all persisted `start-conversation` actions in FIFO order under their original
    /// `Idempotency-Key`s (called on reconnect/restart via `load()` and callable directly).
    public func flushPendingStarts(over preferredTransport: (any APITransport)? = nil) async {
        guard !sessionStore.isReplaced else { return }
        restorePendingStartsIfNeeded()
        guard let offline = try? sessionStore.offline() else { return }
        let actions = pendingStartActions(in: offline)
        for action in actions {
            guard !sessionStore.isReplaced else { return }
            guard pendingStartActions(in: offline).contains(where: { $0.clientMessageId == action.clientMessageId }) else {
                continue
            }
            guard let decoded = Self.decodeStartPayload(action) else {
                _ = try? offline.acknowledgeOutboundAction(clientMessageId: action.clientMessageId)
                pendingStarts.removeAll { $0.id == action.clientMessageId }
                continue
            }
            guard !startingAgentIds.contains(decoded.agentId) else { continue }
            startingAgentIds.insert(decoded.agentId)
            setPendingStartState(id: action.clientMessageId, state: .sending)
            _ = await deliverPendingStart(action, over: preferredTransport)
            startingAgentIds.remove(decoded.agentId)
        }
    }

    private func deliverPendingStart(
        _ action: PendingOutboundAction,
        over preferredTransport: (any APITransport)?
    ) async -> StartConversationOutcome {
        let outcome = await submitPendingStart(action, over: preferredTransport)
        switch outcome {
        case .queued: break
        case .failed(let problem):
            journeys.finish(openingJourneys.removeValue(forKey: action.clientMessageId), .failure(problem))
        case .started(let started):
            if let id = openingJourneys.removeValue(forKey: action.clientMessageId) {
                guard started.sent.clientMessageId == action.clientMessageId,
                      started.sent.conversationId == started.conversation.id else {
                    journeys.finish(id, .invalid)
                    return outcome
                }
                conversation(started.conversation.id).awaitReply(FirstReply(id: id, sent: started.sent, store: journeys))
            }
        }
        return outcome
    }

    private func submitPendingStart(
        _ action: PendingOutboundAction,
        over preferredTransport: (any APITransport)?
    ) async -> StartConversationOutcome {
        guard let decoded = Self.decodeStartPayload(action) else {
            if let offline = try? sessionStore.offline() {
                _ = try? offline.acknowledgeOutboundAction(clientMessageId: action.clientMessageId)
            }
            pendingStarts.removeAll { $0.id == action.clientMessageId }
            lastProblem = .unexpected
            return .failed(.unexpected)
        }
        let queuedPending = PendingConversationStart(
            id: action.clientMessageId,
            agentId: decoded.agentId,
            text: decoded.text,
            at: Date(timeIntervalSince1970: Double(action.enqueuedAtEpochMillis) / 1_000),
            state: .queued
        )

        let transport: any APITransport
        if let preferredTransport {
            transport = preferredTransport
        } else {
            do {
                transport = try await transportProvider()
            } catch {
                let problem = InstallationProblem.of(error)
                if case .accessRemoved = problem {
                    acknowledgePendingStart(action.clientMessageId)
                    failed(.accessRemoved)
                    return .failed(.accessRemoved)
                }
                lastProblem = problem
                upsertPendingStart(queuedPending)
                return .queued(queuedPending)
            }
        }

        guard !sessionStore.isReplaced else {
            upsertPendingStart(queuedPending)
            return .failed(.notSignedIn)
        }

        do {
            let response = try await transport.send(TransportRequest(
                method: "POST",
                path: action.path,
                headers: ["content-type": "application/json", "accept": "application/json"],
                body: Data(action.payloadJSON.utf8),
                idempotencyKey: action.idempotencyKey
            ).tracingSends(in: journeys))
            if let problem = InstallationProblem.check(response) {
                if InstallationProblem.isFinal(problem) {
                    acknowledgePendingStart(action.clientMessageId)
                    if case .accessRemoved = problem {
                        failed(.accessRemoved)
                    } else {
                        failedStarts[decoded.agentId] = FailedConversationStart(
                            agentId: decoded.agentId,
                            text: decoded.text,
                            problem: problem
                        )
                        lastProblem = problem
                    }
                    return .failed(problem)
                }
                lastProblem = problem
                upsertPendingStart(queuedPending)
                return .queued(queuedPending)
            }
            let started = try JSONDecoder().decode(ConversationStarted.self, from: response.body)
            guard let offline = try? sessionStore.offline(),
                  (try? offline.acknowledgeOutboundAction(clientMessageId: action.clientMessageId)) != nil else {
                upsertPendingStart(queuedPending)
                return .queued(queuedPending)
            }
            pendingStarts.removeAll { $0.id == action.clientMessageId }
            failedStarts.removeValue(forKey: decoded.agentId)
            adoptStarted(started, text: decoded.text)
            return .started(started)
        } catch {
            let problem = InstallationProblem.of(error)
            if case .accessRemoved = problem {
                acknowledgePendingStart(action.clientMessageId)
                failed(.accessRemoved)
                return .failed(.accessRemoved)
            }
            if InstallationProblem.isFinal(problem) {
                acknowledgePendingStart(action.clientMessageId)
                failedStarts[decoded.agentId] = FailedConversationStart(
                    agentId: decoded.agentId,
                    text: decoded.text,
                    problem: problem
                )
                lastProblem = problem
                return .failed(problem)
            }
            lastProblem = problem
            upsertPendingStart(queuedPending)
            return .queued(queuedPending)
        }
    }

    private func adoptStarted(_ started: ConversationStarted, text: String) {
        let item = started.conversation
        gone.remove(item.id)
        conversations.removeAll { $0.id == item.id }
        conversations.insert(item, at: 0)
        syncChildren([item])
        takeUnread(item)
        keepUnread()
        phase = .ready
        lastProblem = nil
        remember()
        let flow = conversation(item.id)
        flow.recordStarted(started.sent, text: text, running: item.running)
    }

    private func restorePendingStartsIfNeeded() {
        guard !restoredPendingStarts else { return }
        guard let offline = try? sessionStore.offline() else { return }
        restoredPendingStarts = true
        for action in pendingStartActions(in: offline) {
            guard let decoded = Self.decodeStartPayload(action) else { continue }
            if !pendingStarts.contains(where: { $0.id == action.clientMessageId }) {
                pendingStarts.append(PendingConversationStart(
                    id: action.clientMessageId,
                    agentId: decoded.agentId,
                    text: decoded.text,
                    at: Date(timeIntervalSince1970: Double(action.enqueuedAtEpochMillis) / 1_000),
                    state: startingAgentIds.contains(decoded.agentId) ? .sending : .queued
                ))
            }
        }
    }

    private func pendingStartActions(in offline: ConnectionOfflineStore) -> [PendingOutboundAction] {
        ((try? offline.pendingOutboundActions()) ?? []).filter { $0.kind == Self.startConversationKind }
    }

    private func acknowledgePendingStart(_ clientMessageId: String) {
        if let offline = try? sessionStore.offline() {
            _ = try? offline.acknowledgeOutboundAction(clientMessageId: clientMessageId)
        }
        pendingStarts.removeAll { $0.id == clientMessageId }
    }

    private func upsertPendingStart(_ item: PendingConversationStart) {
        if let index = pendingStarts.firstIndex(where: { $0.id == item.id }) {
            pendingStarts[index] = item
        } else {
            pendingStarts.append(item)
        }
    }

    private func setPendingStartState(id: String, state: PendingConversationStart.State) {
        guard let index = pendingStarts.firstIndex(where: { $0.id == id }) else { return }
        pendingStarts[index].state = state
    }

    private static func decodeStartPayload(_ action: PendingOutboundAction) -> StartConversation? {
        try? JSONDecoder().decode(StartConversation.self, from: Data(action.payloadJSON.utf8))
    }

    /// The words kept from before go first, each under its own key, routed through each
    /// conversation's own serialized drain so a stall in one conversation never blocks another.
    private func flushQueued(over transport: any APITransport) async {
        await flushPendingStarts(over: transport)
        guard let offline = try? sessionStore.offline() else { return }
        var seen: Set<String> = []
        var ids: [String] = []
        for action in (try? offline.pendingOutboundActions()) ?? [] where action.kind == "message" {
            if let id = ConversationFlow.conversationId(inMessagesPath: action.path), seen.insert(id).inserted {
                ids.append(id)
            }
        }
        for id in ids {
            await conversation(id).flush(over: transport)
        }
    }

    static func query(_ value: String) -> String { ConversationFlow.component(value) }
}
