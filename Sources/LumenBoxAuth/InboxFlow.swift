import Foundation
import LumenBoxContract
import LumenBoxSecurity
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// What waits on the person in one installation, and their answers (`docs/106 §4.2`, `docs/110 §1`,
/// `§4`): the `Needs you` list read and cached, and each kind of item answered where a phone may
/// answer it. The views read the state and call the methods; nothing here touches SwiftUI, so the
/// whole flow runs in `swift test`. What it says to the person is the app's to say
/// (`App/Localization.swift`).
///
/// - Approvals: `allow` for this call or this session (`always` does not exist on a phone, and the
///   server refuses it), or `deny`. Allowing what leaves the box or touches authority
///   (`stepUpRequired`) carries a proof from the device's key.
/// - Questions and paused runs: words, or one of the question's options.
/// - Drafts: approved as they stand, edited, or rejected with a reason. Approving and editing leave
///   the box, so both carry a proof whatever the item says; the edit's covers the words sent instead.
/// - Secrets: a value that goes to the server's vault and nowhere else — never the cache, never the
///   queue — with a proof over its digest.
/// - Work: counted done, kept open, put off or stopped (`POST /work/{id}/decisions`).
///
/// A proof is made before anything is queued or sent, so a dismissed prompt leaves nothing behind.
/// An answer that is not a secret is written to the installation's queue first, with the
/// `Idempotency-Key` it will be sent under, and acknowledged once the server took it. What could not
/// be sent stays there and goes with the next load under the same key, so it is not done twice; a
/// refusal is dropped, as the server will not take it later either.
@MainActor
@Observable
public final class InboxFlow {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case ready
        case failed(Problem)
    }

    /// Why a read or an answer did not go through (`InstallationProblem`).
    public typealias Problem = InstallationProblem

    /// What went wrong with the last answer, and for which item.
    public struct AnswerProblem: Equatable, Sendable {
        public let itemId: String
        public let problem: Problem

        public init(itemId: String, problem: Problem) {
            self.itemId = itemId
            self.problem = problem
        }
    }

    public private(set) var phase: Phase = .idle
    public private(set) var items: [InboxItem] = []
    public private(set) var nextCursor: String?
    /// The item an answer is under way for — its prompt, then its request. Nothing else is
    /// answered meanwhile.
    public private(set) var answering: String?
    /// Whether what is under way is several approvals at once (`allowTogether`): `answering` is
    /// then the first of them.
    public private(set) var answeringTogether = false
    public private(set) var lastAnswerProblem: AnswerProblem?
    /// What the server did with the last answer that reached it.
    public private(set) var lastOutcome: DecisionAck?
    /// Answers made on this phone that the server has not taken yet.
    public private(set) var queued: Int = 0
    /// Whether the list as it stands was read from the installation on its latest reading (`load()`):
    /// a reading that could not reach it leaves what was read before standing, and says so here. An
    /// answer made from a notification is made on a list read now, never on one kept
    /// (`NeedsYouActionRunner`, `INV-2699`).
    public private(set) var readOnLatestLoading = false
    /// Why the latest reading did not go through, when it did not: said where a list kept from before
    /// still stands and the phase cannot say it (`INV-2699`).
    public private(set) var lastReadProblem: Problem?
    /// Whether the answer made last waits to go — it did not reach the installation, and is kept under
    /// its key — rather than having been taken (`INV-2699`).
    public private(set) var lastAnswerWaits = false
    /// The last answer made from a notification banner (`INV-2699`): shown as a one-line receipt
    /// where the card stood if the agent's conversation is opened right after and nothing else of
    /// that agent waits.
    public private(set) var lastBannerReceipt: NeedDockState.Receipt?

    public struct ApprovalStatus: Equatable, Sendable {
        public enum Result: Equatable, Sendable { case pending, allowed, denied, unknown }
        public let item: InboxItem
        public let result: Result
        public let by: InboxReceiptBy?
    }

    private var receiptFeed: InboxReceiptsFlow?
    // Unlike retiredInReading, a terminal approval outlives the cursor and the next refresh.
    private var resolved = Set<String>()
    public private(set) var approvalStatuses: [ApprovalStatus] = []
    public private(set) var accessRemoved = false

    public func follow(_ feed: InboxReceiptsFlow) {
        guard feed.connectionId == connectionId else { return }
        receiptFeed = feed
        feed.onPage = { [weak self] page in self?.reconcile(page) }
        feed.onAccessRemoved = { [weak self] in self?.failedRead(.accessRemoved) }
        reconcile(feed.cached().reversed())
    }

    public func isVisible(_ item: InboxItem) -> Bool {
        !accessRemoved && !resolved.contains(item.id) && !pendingApprovalIDs.contains(item.id)
    }

    private var pendingApprovalIDs = Set<String>()

    private func record(_ item: InboxItem, _ result: ApprovalStatus.Result, by: InboxReceiptBy? = nil) {
        guard !accessRemoved, item.kind == .known(.approval) else { return }
        if result == .pending {
            pendingApprovalIDs.insert(item.id)
        } else {
            pendingApprovalIDs.remove(item.id)
            resolved.insert(item.id)
        }
        approvalStatuses.removeAll {
            $0.item.id == item.id || ($0.item.agentId == item.agentId && $0.result != .pending)
        }
        approvalStatuses.insert(.init(item: item, result: result, by: by), at: 0)
    }

    private func reconcile(_ page: [InboxReceipt]) {
        guard !accessRemoved, !sessionStore.isReplaced else { return }
        for receipt in page where receipt.kind == "approval" {
            let id = receipt.itemId
            resolved.insert(id)
            // Do not surface unrelated historical receipts in an open conversation.
            guard let item = items.first(where: { $0.id == id })
                ?? approvalStatuses.first(where: { $0.item.id == id })?.item else { continue }
            let result: ApprovalStatus.Result = switch receipt.outcome {
            case "allowed": .allowed
            case "denied": .denied
            default: .unknown
            }
            record(item, result, by: receipt.by)
        }
        let count = items.count
        items.removeAll { resolved.contains($0.id) }
        if count != items.count { remember() }
    }

    /// Whether `lastAnswerProblem` came from a failed read before an answer was submitted
    /// (`noteAnswerProblem`), so a subsequent successful fresh read clears it while preserving
    /// unrelated server refusals.
    private var lastProblemWasFromRead = false
    /// Which reading of the list stands (`load()`): a page asked for by an earlier one is dropped.
    private var generation = 0
    /// What waits here as it was last written down, for `onCountChange`: told only when the number moves.
    private var counted: Int?
    /// Told, with the number, when what waits here changes count (`remember()`): the list of
    /// installations shows it, whether the list was read from its own screen or kept current from
    /// the installation's changes (`ConversationsFlow.keepInboxCurrent`, `INV-2664`).
    public var onCountChange: (@MainActor (_ count: Int) -> Void)?
    /// Told, with the time, when an answer of the person's was taken — or kept to go, under its
    /// key — so 我 can count loop ① on this phone (`LoopLedger`, `INV-2701`). The time alone:
    /// never what was answered, nor to what.
    public var onAnswered: (@MainActor (_ at: Date) -> Void)?
    /// Whether a reading of the list goes on behind its first page (`load()`). What waits is
    /// counted across installations (`NeedsYouBox`, `INV-2697`), and the badge on the icon with it;
    /// a count of one page alone would be short. A list read this way holds every page it is given.
    public var readsBehindFirstPage = false
    /// Set while the pages behind the first are being read: they are written down once, at the end.
    private var readingBehind = false
    /// The most pages one reading reads, the first included — 50,000 items, which no inbox a
    /// person means to answer reaches. There is a bound because a server that always has another
    /// page must not keep the phone reading, on every refresh. A list longer than this is left as
    /// read, and says a page is still behind (`share`); nothing more is asked for until the person
    /// asks or the list changes.
    private static let pagesAtMost = 1_000
    /// The answers whose request is on its way (`act`), by `clientMessageId`: the queue already
    /// holds them, and `flushQueued` leaves them to the request that has them.
    private var inFlight: Set<String> = []

    private var flushing = false
    public let connectionId: String
    private let store: InstallationStore
    /// This flow's store, under the session the flow was made in (`INV-2994`): of none once
    /// another stands, so nothing of what this reads or keeps reaches a sign-in that replaced it.
    private let sessionStore: OfflineStoreOfSession
    private let transportProvider: @Sendable () async throws -> any APITransport
    private let deviceId: @Sendable () async -> String?
    /// Signs the step-up proofs with the key this device registered at its sign-in; nil when this
    /// phone has none.
    private let signer: (any StepUpSigning)?
    private let now: @Sendable () -> Date

    /// - Parameters:
    ///   - transportProvider: the installation's `/api/v1` transport, with its credential.
    ///   - deviceId: this device's credential id there, the first line of every step-up text.
    ///   - signer: the device's step-up key, the one registered at sign-in.
    public init(
        connectionId: String,
        store: InstallationStore,
        transportProvider: @escaping @Sendable () async throws -> any APITransport,
        deviceId: @escaping @Sendable () async -> String?,
        signer: (any StepUpSigning)?,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.connectionId = connectionId
        self.store = store
        self.sessionStore = OfflineStoreOfSession(store: store, connectionId: connectionId)
        self.transportProvider = transportProvider
        self.deviceId = deviceId
        self.signer = signer
        self.now = now
        if let offline = try? sessionStore.offline() {
            let waiting = ownWaiting(offline)
            queued = waiting.count
            pendingApprovalIDs = Set(waiting.filter { $0.kind.hasPrefix("tool_approval|") }.compactMap(Self.item(of:)))
        }
    }

    /// The key the server is asked for, when a step-up is needed.
    public var stepUpKeyId: String? { signer?.keyId }

    // MARK: - Reading

    /// What was last read, from the encrypted cache: what there is to browse while the Mac sleeps
    /// or is away.
    public func cachedItems() -> [InboxItem] {
        guard let offline = try? sessionStore.offline() else { return [] }
        return ((try? InboxCache.items(in: offline)) ?? []).filter { isVisible($0) }
    }

    /// Answers kept from before go first, each under its own key; then the list is read anew and
    /// written down, with the count the list of installations shows. With nothing to reach, what was
    /// last read still shows.
    public func load() async {
        guard !accessRemoved else { return }
        // A reading of the list before this one is not this list: whatever it still has to say —
        // its page, its failure — is dropped once another has begun.
        generation += 1
        retiredInReading.removeAll()
        let asked = generation
        readOnLatestLoading = false
        lastReadProblem = nil
        if items.isEmpty {
            items = cachedItems()
            phase = items.isEmpty ? .loading : .ready
        }
        await receiptFeed?.synchronize()
        guard asked == generation, !accessRemoved else { return }
        if let current = try? store.currentConnection(byId: connectionId) {
            await flushQueued(expected: current, synchronized: true)
        }
        guard asked == generation else { return }
        let transport: any APITransport
        do {
            transport = try await transportProvider()
        } catch {
            guard asked == generation else { return }
            let problem = InstallationProblem.of(error)
            lastReadProblem = problem
            failedRead(problem)
            return
        }
        guard asked == generation else { return }
        do {
            let page = try JSONDecoder().decode(InboxPage.self, from: try await get("/api/v1/inbox", over: transport))
            guard asked == generation else { return }
            // What was answered since this reading began is left out: the server listed it when the
            // reading was asked (`retiredInReading`).
            let waiting = answeredHere().union(retiredInReading)
            items = page.items.filter { !waiting.contains($0.id) && isVisible($0) }
            nextCursor = page.nextCursor
            phase = .ready
            readOnLatestLoading = true
            remember()
            if readsBehindFirstPage { await readBehindFirstPage(asked) }
            if asked == generation, let failure = lastAnswerProblem,
               lastProblemWasFromRead || (nextCursor == nil && !items.contains(where: { $0.id == failure.itemId })) {
                lastAnswerProblem = nil
                lastProblemWasFromRead = false
            }
            if asked == generation, let receipt = lastBannerReceipt,
               items.contains(where: { $0.agentId == receipt.item.agentId }) {
                lastBannerReceipt = nil
            }
        } catch let problem as Problem {
            guard asked == generation else { return }
            lastReadProblem = problem
            failedRead(problem)
        } catch {
            guard asked == generation else { return }
            let problem = InstallationProblem.of(error)
            lastReadProblem = problem
            failedRead(problem)
        }
    }

    /// What this inbox contributes across installations (`NeedsYouBox`, `INV-2697`): what waits
    /// here in the shared order, and whether it is anything to go by. Read now, or read before and
    /// still what was waiting, counts; a reading that did not go through is said; one still waited
    /// for says nothing yet. A page still behind what was read says the count is at least this.
    public func share(installationId: String, installationName: String) -> NeedsYouShare {
        let reach: NeedsYouShare.Reach
        switch phase {
        case .ready: reach = .counted
        case .failed: reach = .unreachable
        case .idle, .loading: reach = .unknown
        }
        return NeedsYouShare(
            installationId: installationId,
            installationName: installationName,
            items: NeedsYouOrdering.sorted(items),
            reach: reach,
            isWhole: nextCursor == nil
        )
    }

    /// The pages behind the first, in turn: until a page says there is no next, a cursor comes
    /// round again, or another reading of the list began since. One that did not go through is left
    /// for the next reading — what was read shows, and the cursor still names the page to ask for.
    private func readBehindFirstPage(_ asked: Int) async {
        readingBehind = true
        defer { readingBehind = false }
        var cursors = Set<String>()
        var pages = 0
        while asked == generation, let cursor = nextCursor, cursors.insert(cursor).inserted, pages + 1 < Self.pagesAtMost {
            pages += 1
            await loadMore()
        }
        // The pages behind are one reading: written down once, with the count.
        if asked == generation { remember() }
    }

    /// The next page, when the last one said there is one. What cannot be read now can be asked
    /// for again.
    public func loadMore() async {
        // Asked for by the list as it stands now: the cursor and the reading are taken together,
        // before anything is awaited, so a page of a list before this one is dropped.
        guard let cursor = nextCursor else { return }
        let asked = generation
        guard let transport = try? await transportProvider() else { return }
        do {
            let page = try JSONDecoder().decode(InboxPage.self, from: try await get("/api/v1/inbox?cursor=\(Self.query(cursor))", over: transport))
            guard asked == generation else { return }
            let known = Set(items.map(\.id)).union(answeredHere()).union(retiredInReading)
            items += page.items.filter { !known.contains($0.id) && isVisible($0) }
            nextCursor = page.nextCursor
            if !readingBehind { remember() }
        } catch let problem as Problem {
            guard asked == generation else { return }
            failedRead(problem)
        } catch {
            if asked == generation, Problem.of(error) == .accessRemoved { failedRead(.accessRemoved) }
        }
    }

    // MARK: - Approvals

    /// Answers an approval (`POST /api/v1/approvals/{id}`): allow it for this call or for the
    /// session. Only what the item offers is asked for.
    /// - Parameter prompt: what the step-up prompt says it is for, in the person's language.
    /// Returns why it did not go through, or nil once it was taken or kept to go.
    @discardableResult
    public func allow(_ item: InboxItem, scope: ApprovalGrantScope, prompt: String) async -> Problem? {
        guard let approval = item.approval, item.allows(.allow), approval.scopes.contains(.known(scope)) else {
            return failed(item, .notAllowedHere)
        }
        lastAnswerProblem = nil
        return await act(item, kind: "tool_approval", path: "/api/v1/approvals/\(Self.component(approval.id))") { [signer, deviceId] in
            var proof: StepUpProof?
            if item.stepUpRequired {
                proof = try await Self.sign(with: signer, deviceId: deviceId, prompt: prompt) { deviceId in
                    try StepUpChallenge.approval(deviceId: deviceId, approvalId: approval.id, scope: scope)
                }
            }
            return try JSONEncoder().encode(ApprovalDecision(decision: .allow, scope: scope, stepUp: proof))
        }
    }

    /// Refuses an approval, telling the agent `reason`. Refusing has no effect to guard, so it
    /// carries no proof.
    /// Returns why it did not go through, or nil once it was taken or kept to go.
    @discardableResult
    public func deny(_ item: InboxItem, reason: String?) async -> Problem? {
        guard let approval = item.approval, item.allows(.deny) else {
            return failed(item, .notAllowedHere)
        }
        return await act(item, kind: "tool_approval", path: "/api/v1/approvals/\(Self.component(approval.id))") {
            try JSONEncoder().encode(ApprovalDecision(decision: .deny, reason: reason))
        }
    }

    /// Allows several approvals at once (`POST /api/v1/inbox/allow`, `InboxBatch`; `INV-2997`):
    /// each named by its id and by the fingerprint it was listed with, and checked by the server on
    /// its own. What was allowed leaves the list; what was refused stays, with why. Nothing is
    /// queued: a request that did not go through leaves its approvals waiting, to be asked for
    /// again. Items that may not go together are not asked for, and come back in the report.
    @discardableResult
    public func allowTogether(_ chosen: [InboxItem]) async -> InboxBatchReport {
        let waiting = answeredHere()
        let available = chosen.filter { isVisible($0) && !waiting.contains($0.id) }
        var report = InboxBatchReport(leftOut: InboxBatch.leftOut(available) + chosen.filter { !isVisible($0) || waiting.contains($0.id) })
        let groups = InboxBatch.groups(of: available)
        guard !groups.isEmpty else { return report }
        // One answer at a time, as with one item: a second would take over the first's place.
        guard answering == nil else {
            report.problem = .busy
            return report
        }
        // Of a sign-in that was replaced: nothing is asked of the person for it (`INV-2994`).
        guard !sessionStore.isReplaced else {
            report.problem = .notAllowedHere
            return report
        }
        answering = groups.first?.first?.id
        answeringTogether = true
        defer {
            answering = nil
            answeringTogether = false
        }
        lastAnswerProblem = nil
        lastAnswerWaits = false
        for group in groups {
            guard let transport = try? await transportProvider() else {
                report.problem = .offline
                break
            }
            // The sign-in can be replaced while the transport is got, or while a group is on its way.
            guard !sessionStore.isReplaced else {
                report.problem = .notAllowedHere
                break
            }
            let eligible = group.filter { isVisible($0) }
            guard !eligible.isEmpty else { continue }
            do {
                let response = try await transport.send(TransportRequest(
                    method: "POST",
                    path: "/api/v1/inbox/allow",
                    headers: Self.json,
                    // For this call each: `once` is the contract's own default, and all a batch asks.
                    body: try JSONEncoder().encode(InboxAllowRequest(items: eligible.map { item in
                        InboxAllowItem(id: item.id, fingerprint: item.approval?.fingerprint ?? "")
                    })),
                    idempotencyKey: UUID().uuidString.lowercased()
                ))
                // A sign-in replaced while it was on its way: what came is not this phone's to keep.
                guard !sessionStore.isReplaced else {
                    report.problem = .notAllowedHere
                    break
                }
                if let problem = Problem.check(response) { throw problem }
                let result = try JSONDecoder().decode(InboxAllowResult.self, from: response.body)
                for outcome in result.results {
                    if outcome.outcome == "allowed" {
                        guard let item = eligible.first(where: { $0.id == outcome.id }) else { continue }
                        if !resolved.contains(item.id) { record(item, .allowed) }
                        report.allowed.append(outcome.id)
                        // Answered, whether or not it stands in the list read here: an unread list is not
                        // written over from, and a reading on its way does not bring it back.
                        retireFromReading(outcome.id)
                        if let standing = items.first(where: { $0.id == outcome.id }) {
                            done(standing, nil)
                        } else {
                            onAnswered?(now())
                        }
                    } else {
                        report.refused.append(InboxBatchReport.Refused(id: outcome.id, reason: .init(wire: outcome.refusal)))
                    }
                }
            } catch let problem as Problem {
                if problem == .accessRemoved { failedRead(problem) }
                report.problem = problem
                break
            } catch {
                // Not sent, or not understood: what it named waits as it was.
                report.problem = Problem.of(error)
                if report.problem == .accessRemoved { failedRead(.accessRemoved) }
                break
            }
        }
        return report
    }

    // MARK: - Words: a question, or a run that paused

    /// Answers with words (`InboxAnswer { action: answer, text }`): the person's own, or one of the
    /// question's options.
    /// Returns why it did not go through, or nil once it was taken or kept to go.
    @discardableResult
    public func answer(_ item: InboxItem, with words: String) async -> Problem? {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else {
            return failed(item, .wordsMissing)
        }
        guard item.allows(.answer) else {
            return failed(item, .notAllowedHere)
        }
        return await act(item, kind: "question_answer", path: Self.answerPath(item)) {
            try JSONEncoder().encode(InboxAnswer(action: .answer, text: words))
        }
    }

    // MARK: - Drafts

    /// Sends a draft as it stands, or other words in its place. Both leave the box, so both carry a
    /// proof whatever the item says of itself; the edit's covers the words sent instead.
    /// - Parameter prompt: what the step-up prompt says it is for, in the person's language.
    /// Returns why it did not go through, or nil once it was taken or kept to go.
    @discardableResult
    public func sendDraft(_ item: InboxItem, editedTo words: String? = nil, prompt: String) async -> Problem? {
        let edited = words?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard item.allows(edited == nil ? .approve : .edit) else {
            return failed(item, .notAllowedHere)
        }
        if words != nil, edited?.isEmpty == true {
            return failed(item, .wordsMissing)
        }
        return await act(item, kind: "draft_decision", path: Self.answerPath(item)) { [signer, deviceId] in
            let proof = try await Self.sign(with: signer, deviceId: deviceId, prompt: prompt) { deviceId in
                guard let edited else { return try StepUpChallenge.draftApproval(deviceId: deviceId, itemId: item.id) }
                return try StepUpChallenge.draftEdit(deviceId: deviceId, itemId: item.id, words: edited)
            }
            return try JSONEncoder().encode(InboxAnswer(action: edited == nil ? .approve : .edit, body: edited, stepUp: proof))
        }
    }

    /// Refuses to send a draft, telling the agent why.
    /// Returns why it did not go through, or nil once it was taken or kept to go.
    @discardableResult
    public func rejectDraft(_ item: InboxItem, reason: String) async -> Problem? {
        let reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reason.isEmpty else {
            return failed(item, .wordsMissing)
        }
        guard item.allows(.reject) else {
            return failed(item, .notAllowedHere)
        }
        return await act(item, kind: "draft_decision", path: Self.answerPath(item)) {
            try JSONEncoder().encode(InboxAnswer(action: .reject, reason: reason))
        }
    }

    // MARK: - Secrets

    /// Saves a secret (`InboxAnswer { action: save, value }`): straight to the server's vault, with
    /// a proof over the value's digest, and through nothing else. It is never queued and nothing of
    /// it is written down; with no line to the server the person is told so.
    /// - Parameter prompt: what the step-up prompt says it is for, in the person's language.
    /// Returns why it did not go through, or nil once it was taken or kept to go.
    @discardableResult
    public func saveSecret(_ item: InboxItem, value: String, prompt: String) async -> Problem? {
        // As typed, spaces included: the proof and the vault get exactly what the person wrote.
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return failed(item, .wordsMissing)
        }
        guard item.allows(.save), case .known = item.kind else {
            return failed(item, .notAllowedHere)
        }
        guard answering == nil else { return failed(item, .busy) }
        answering = item.id
        lastAnswerProblem = nil
        defer { answering = nil }
        do {
            let proof = try await Self.sign(with: signer, deviceId: deviceId, prompt: prompt) { deviceId in
                try StepUpChallenge.secret(deviceId: deviceId, itemId: item.id, value: value)
            }
            let body = try JSONEncoder().encode(InboxAnswer(action: .save, value: value, stepUp: proof))
            guard let transport = try? await transportProvider() else { throw Problem.offline }
            let response = try await transport.send(TransportRequest(method: "POST", path: Self.answerPath(item), headers: Self.json, body: body))
            if let problem = InstallationProblem.check(response) { throw problem }
            done(item, try JSONDecoder().decode(DecisionAck.self, from: response.body))
        } catch let problem as Problem {
            return failed(item, problem)
        } catch {
            return failed(item, InstallationProblem.of(error))
        }
        return nil
    }

    /// Declines to give the secret.
    /// Returns why it did not go through, or nil once it was taken or kept to go.
    @discardableResult
    public func dismissSecret(_ item: InboxItem) async -> Problem? {
        guard item.allows(.dismiss) else {
            return failed(item, .notAllowedHere)
        }
        return await act(item, kind: "secret_dismiss", path: Self.answerPath(item)) {
            try JSONEncoder().encode(InboxAnswer(action: .dismiss))
        }
    }

    // Recovery must never be replayed by the offline queue. Only retain the key for an
    // ambiguous attempt, scoped to this flow and this exact preview and choice.
    private struct ReplyAttempt: Hashable {
        let itemID: String
        let token: String
        let action: ReplyDecision
    }
    private var attempts: [ReplyAttempt: String] = [:]
    /// What was answered on this phone while a reading of the list was on its way (`INV-3148`): the
    /// server listed the item when that reading was asked, so its page still names it. Left out of
    /// every page such a reading brings (`load`, `loadMore`) until the next reading begins — one that
    /// begins after the answer sees the server as it stands then.
    private var retiredInReading: Set<String> = []
    private let replyScope = UUID()

    public struct Preview: Sendable {
        public let reply: InboxReply
        fileprivate let scope: UUID
        fileprivate let installation: InstallationConnection
    }

    private func replyPath(_ id: String) -> String {
        "/api/v1/inbox/\(Self.component(id))/reply"
    }

    /// An answer taken, or kept to go: a reading of the list that began before it does not bring the
    /// item back (`retiredInReading`, `INV-3148`).
    private func retireFromReading(_ id: String) {
        retiredInReading.insert(id)
    }

    private func retireReply(_ id: String) {
        attempts = attempts.filter { $0.key.itemID != id }
        retiredInReading.insert(id)
        items.removeAll { $0.id == id }
        remember()
    }

    private func checkReply(_ response: TransportResponse, id: String) throws {
        if let problem = InstallationProblem.check(response) {
            if case .refused("api-not-found", _, 404) = problem { retireReply(id) }
            throw problem
        }
    }

    public func previewReply(_ item: InboxItem) async throws -> Preview {
        guard item.canPreviewReply, items.contains(item),
              let installation = try store.currentConnection(byId: connectionId) else { throw Problem.notAllowedHere }
        let transport = try await transportProvider()
        guard store.isCurrentInstallation(installation) else { throw Problem.notAllowedHere }
        let response = try await transport.send(TransportRequest(method: "GET", path: replyPath(item.id), headers: ["accept": "application/json"]))
        guard store.isCurrentInstallation(installation) else { throw Problem.notAllowedHere }
        try checkReply(response, id: item.id)
        let reply = try JSONDecoder().decode(InboxReply.self, from: response.body)
        guard reply.id == item.id, items.contains(item) else { throw Problem.unexpected }
        return Preview(reply: reply, scope: replyScope, installation: installation)
    }

    public func recoverReply(_ preview: Preview, action: ReplyDecision) async throws -> String {
        let reply = preview.reply
        guard preview.scope == replyScope, store.isCurrentInstallation(preview.installation),
              let item = items.first(where: { $0.id == reply.id }),
              item.permits(action, preview: reply) else { throw Problem.notAllowedHere }
        guard answering == nil else { throw Problem.busy }
        answering = item.id
        defer { answering = nil }
        let transport = try await transportProvider()
        guard items.contains(item), store.isCurrentInstallation(preview.installation) else { throw Problem.notAllowedHere }
        try Task.checkCancellation()
        let attempt = ReplyAttempt(itemID: item.id, token: reply.recoveryToken, action: action)
        let key = attempts[attempt] ?? UUID().uuidString.lowercased()
        attempts[attempt] = key
        let body = InboxReplyDecision(action: action.rawValue, recoveryToken: reply.recoveryToken)
        let response = try await transport.send(TransportRequest(
            method: "POST", path: replyPath(item.id), headers: Self.json,
            body: try JSONEncoder().encode(body), idempotencyKey: key
        ))
        guard store.isCurrentInstallation(preview.installation) else { throw Problem.notAllowedHere }
        try checkReply(response, id: item.id)
        let ack = try JSONDecoder().decode(InboxReplyAck.self, from: response.body)
        guard ack.id == item.id else { throw Problem.unexpected }
        if ack.outcome == "sent" || ack.outcome == "discarded" {
            retireReply(item.id)
            onAnswered?(now())
        }
        return ack.outcome
    }

    // MARK: - Work

    /// Decides about the work an item is of (`POST /api/v1/work/{id}/decisions`): counted done, kept
    /// open, put off until a time (tomorrow when none is given), or stopped.
    /// Returns why it did not go through, or nil once it was taken or kept to go.
    @discardableResult
    public func decideWork(_ item: InboxItem, _ decision: WorkDecision.Decision, note: String? = nil, until: Date? = nil) async -> Problem? {
        guard let workId = item.workId, item.allows(Self.action(of: decision)) else {
            return failed(item, .notAllowedHere)
        }
        let putOffUntil = decision == .putOff ? until ?? now().addingTimeInterval(24 * 60 * 60) : nil
        return await act(item, kind: "work_decision", path: "/api/v1/work/\(Self.component(workId))/decisions") {
            try JSONEncoder().encode(WorkDecision(decision: .known(decision), until: putOffUntil.map(Self.timestamp), note: note))
        }
    }

    // MARK: - The queue

    /// One foreground retry loop per live sign-in. An idle inbox does no network work.
    public func retryWaiting(for installation: InstallationConnection) async {
        var delay = 2
        while !Task.isCancelled, connectionId == installation.id,
              store.isCurrentInstallation(installation) {
            await flushQueued(expected: installation)
            guard queued > 0 else { return }
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            delay = min(60, delay * 2)
        }
    }

    /// Sends the answers that waited, each under the key it was made with, oldest first. A refusal
    /// is dropped: the server will not take it later either. What still cannot be sent stays, and
    /// the ones after it wait for it.
    public func flushQueued() async {
        guard let expected = try? store.currentConnection(byId: connectionId) else { return }
        await flushQueued(expected: expected)
    }

    private func flushQueued(expected: InstallationConnection, synchronized: Bool = false) async {
        guard !flushing, !accessRemoved else { return }
        flushing = true
        defer { flushing = false }
        guard let offline = try? sessionStore.offline() else { return }
        // None whose send is under way (`act`): an answer is sent once.
        let pending = ownWaiting(offline).filter { !inFlight.contains($0.clientMessageId) }
        guard !pending.isEmpty else {
            queued = ownWaiting(offline).count
            return
        }
        if !synchronized, pending.contains(where: { $0.kind.hasPrefix("tool_approval|") }) {
            await receiptFeed?.synchronize()
            guard !accessRemoved, store.isCurrentInstallation(expected) else { return }
        }
        guard let transport = try? await transportProvider() else {
            queued = pending.count
            return
        }
        for action in pending {
            guard !Task.isCancelled, !accessRemoved, store.isCurrentInstallation(expected) else { break }
            if let id = Self.item(of: action), resolved.contains(id) {
                pendingApprovalIDs.remove(id)
                _ = try? offline.acknowledgeOutboundAction(clientMessageId: action.clientMessageId)
                continue
            }
            let response: TransportResponse
            do {
                response = try await transport.send(TransportRequest(
                    method: "POST", path: action.path, headers: Self.json,
                    body: Data(action.payloadJSON.utf8), idempotencyKey: action.idempotencyKey
                ))
            } catch {
                if Problem.of(error) == .accessRemoved { failedRead(.accessRemoved) }
                break
            }
            guard store.isCurrentInstallation(expected) else { break }
            var taken = false
            do {
                if let problem = InstallationProblem.check(response) { throw problem }
                taken = true
            } catch let problem as Problem where !InstallationProblem.isFinal(problem) {
                // The server may take it later.
                break
            } catch let refusal {
                // Refused for good: dropped, and said for its item, as it leaves no trace otherwise.
                if let problem = refusal as? Problem, let itemId = Self.item(of: action) {
                    failed(itemId, problem)
                    // Kept to go, it was left out of the readings on its way as good as answered. Refused,
                    // it waits as before, and a reading that began before may bring it back — unless the
                    // server says there is no such item (`INV-3148`).
                    var missing = false
                    if case .refused("api-not-found", _, 404) = problem { missing = true }
                    if !missing { retiredInReading.remove(itemId) }
                }
            }
            // Taken: a reading of the list that began before now does not bring its item back.
            if taken, let itemId = Self.item(of: action) {
                retireFromReading(itemId)
                if action.kind.hasPrefix("tool_approval|"), !resolved.contains(itemId) {
                    pendingApprovalIDs.remove(itemId)
                    resolved.insert(itemId)
                    if let status = approvalStatuses.first(where: { $0.item.id == itemId }) {
                        recordAck(try? JSONDecoder().decode(DecisionAck.self, from: response.body), for: status.item)
                    }
                }
            }
            _ = try? offline.acknowledgeOutboundAction(clientMessageId: action.clientMessageId)
        }
        queued = ownWaiting(offline).count
    }

    // MARK: - Inside

    /// Makes the body of one answer, proof included.
    private typealias Body = @Sendable () async throws -> Data

    /// Between an answer's kind and the item it is for, in what the queue keeps.
    nonisolated private static let queuedMark: Character = "|"

    private static func queued(_ kind: String, of item: InboxItem) -> String {
        kind + String(Self.queuedMark) + item.id
    }

    /// This list's answers that still wait to be taken. The installation's queue holds other
    /// flows' too — a conversation's messages wait for their own flow — so only what carries the
    /// mark is this list's, and counted as such.
    private func ownWaiting(_ offline: ConnectionOfflineStore) -> [PendingOutboundAction] {
        let waiting = (try? offline.pendingOutboundActions()) ?? []
        return waiting.filter { $0.kind.contains(Self.queuedMark) }
    }

    /// The items whose answers are still waiting to be taken: answered on this phone, and not to
    /// be answered twice because the server still lists them.
    private func answeredHere() -> Set<String> {
        guard let offline = try? sessionStore.offline() else { return [] }
        return Set(ownWaiting(offline).compactMap { Self.item(of: $0) })
    }

    /// The item a queued answer is for, from what its kind carries after the mark. The kind is
    /// this app's own, with no mark in it, so the first one is the mark; the item's id is opaque
    /// and may hold anything.
    nonisolated private static func item(of action: PendingOutboundAction) -> String? {
        guard let mark = action.kind.firstIndex(of: queuedMark) else { return nil }
        return String(action.kind[action.kind.index(after: mark)...])
    }

    /// An answer that is not a secret: its body made first (the proof before anything is kept), then
    /// queued with its key, then sent under it, and acknowledged when the server took it. What is
    /// not sent, or what the server failed to take, stays queued; the item leaves the list all the
    /// same, as it is answered on this phone. A refusal keeps the item.
    private func act(_ item: InboxItem, kind: String, path: String, body: Body) async -> Problem? {
        // A kind this app was not built with is not answered here, whatever actions it lists.
        guard case .known = item.kind else { return failed(item, .notAllowedHere) }
        guard isVisible(item) else { return .notAllowedHere }
        // One answer at a time: a second would take over the first's place, and end its showing.
        guard answering == nil else { return failed(item, .busy) }
        if item.approval != nil, answeredHere().contains(item.id) { return .notAllowedHere }
        answering = item.id
        lastAnswerProblem = nil
        lastAnswerWaits = false
        defer { answering = nil }
        // Of a sign-in that was replaced: nothing is asked of the person for it (`INV-2994`).
        guard !sessionStore.isReplaced else { return failed(item, .notAllowedHere) }
        let idempotencyKey = UUID().uuidString.lowercased()
        let clientMessageId = "dec_\(UUID().uuidString.lowercased())"
        inFlight.insert(clientMessageId)
        defer { inFlight.remove(clientMessageId) }
        // The store is taken after the proof, not before it: the sign-in can be replaced while the
        // person answers it, and what is queued here is then not the replacement's to send.
        let offline: ConnectionOfflineStore
        let payload: Data
        do {
            payload = try await body()
            guard isVisible(item) else { return .notAllowedHere }
            if item.approval != nil, answeredHere().contains(item.id) { return .notAllowedHere }
            guard !Task.isCancelled else { return .offline }
            guard !sessionStore.isReplaced else { return failed(item, .notAllowedHere) }
            guard let taken = try? sessionStore.offline() else {
                return failed(item, .unexpected)
            }
            offline = taken
            guard !Task.isCancelled else { return .offline }
            _ = try offline.enqueueOutboundAction(OutboundActionDraft(
                idempotencyKey: idempotencyKey,
                clientMessageId: clientMessageId,
                // The item travels with the action, so a refreshed list knows what is answered here.
                kind: Self.queued(kind, of: item),
                path: path,
                payloadJSON: String(decoding: payload, as: UTF8.self),
                enqueuedAtEpochMillis: Int64(now().timeIntervalSince1970 * 1_000)
            ))
        } catch let problem as Problem {
            return failed(item, problem)
        } catch {
            return failed(item, .unexpected)
        }
        do {
            let transport = try await transportProvider()
            guard isVisible(item), !sessionStore.isReplaced else {
                _ = try? offline.acknowledgeOutboundAction(clientMessageId: clientMessageId)
                return .notAllowedHere
            }
            let response = try await transport.send(TransportRequest(method: "POST", path: path, headers: Self.json, body: payload, idempotencyKey: idempotencyKey))
            guard !accessRemoved, !sessionStore.isReplaced else { return .notAllowedHere }
            if let problem = InstallationProblem.check(response) { throw problem }
            let outcome = try JSONDecoder().decode(DecisionAck.self, from: response.body)
            _ = try? offline.acknowledgeOutboundAction(clientMessageId: clientMessageId)
            done(item, outcome)
        } catch let problem as Problem {
            if InstallationProblem.isFinal(problem) {
                _ = try? offline.acknowledgeOutboundAction(clientMessageId: clientMessageId)
                return failed(item, problem)
            }
            keptToGo(item)
        } catch {
            if Problem.of(error) == .accessRemoved {
                _ = try? offline.acknowledgeOutboundAction(clientMessageId: clientMessageId)
                return failed(item, .accessRemoved)
            }
            // Not sent, or not understood: it waits here, under the same key.
            keptToGo(item)
        }
        return nil
    }

    /// A proof from the device's key over the challenge, after the person unlocked it. Nothing is
    /// made when the prompt is dismissed.
    static func sign(
        with signer: (any StepUpSigning)?,
        deviceId: @Sendable () async -> String?,
        prompt: String,
        _ challenge: @Sendable (_ deviceId: String) throws -> StepUpChallenge
    ) async throws -> StepUpProof {
        guard let signer else { throw Problem.stepUpUnavailable }
        guard let deviceId = await deviceId() else { throw Problem.notSignedIn }
        do {
            return try await signer.sign(try challenge(deviceId), localizedReason: prompt)
        } catch let problem as Problem {
            throw problem
        } catch StepUpError.cancelled {
            throw Problem.stepUpCancelled
        } catch StepUpError.biometryChanged {
            throw Problem.keyChanged
        } catch let policy as StepUpPolicyError {
            switch policy {
            case .screenLockRequiredByPolicy(let hint): throw Problem.screenLockRequired(hint: hint)
            case .explicitChallengeMismatch: throw Problem.challengeMismatch
            }
        } catch StepUpError.biometryUnavailable(_) {
            throw Problem.stepUpUnavailable
        } catch {
            throw Problem.unexpected
        }
    }

    private func get(_ path: String, over transport: any APITransport) async throws -> Data {
        let response = try await transport.send(TransportRequest(method: "GET", path: path, headers: ["accept": "application/json"]))
        if let problem = InstallationProblem.check(response) { throw problem }
        return response.body
    }

    private func failedRead(_ problem: Problem) {
        if case .accessRemoved = problem {
            generation += 1
            accessRemoved = true
            items = []
            nextCursor = nil
            approvalStatuses = []
            pendingApprovalIDs = []
            lastBannerReceipt = nil
            lastOutcome = nil
            lastAnswerProblem = nil
            receiptFeed?.clear()
            remember()
        }
        if items.isEmpty { phase = .failed(problem) }
    }

    /// Records why an answer made from a notification banner could not even reach the server
    /// (`INV-2699`), so tapping the failure notice opens the item's dock card with why and how to
    /// recover. Cleared automatically on the next successful fresh read.
    public func noteAnswerProblem(_ problem: Problem, for itemId: String) {
        lastAnswerProblem = AnswerProblem(itemId: itemId, problem: problem)
        lastProblemWasFromRead = true
    }

    /// Records the receipt of an answer taken (or kept to go) from a notification banner
    /// (`INV-2699`), so an open conversation of the same agent shows its one-line receipt where
    /// the card stood.
    public func noteBannerReceipt(
        item: InboxItem,
        answer: NeedDockState.Answer,
        yetToGo: Bool = false,
        now: Date
    ) {
        let ack = yetToGo ? nil : lastOutcome.flatMap { NeedDock.acknowledges($0, item) ? $0 : nil }
        lastBannerReceipt = NeedDockState.Receipt(
            item: item,
            answer: answer,
            at: ack.flatMap { APITime.parse($0.at) } ?? now,
            yetToGo: yetToGo || ack == nil
        )
    }

    private func recordAck(_ ack: DecisionAck?, for item: InboxItem) {
        guard let ack, NeedDock.acknowledges(ack, item) else {
            record(item, .unknown)
            return
        }
        switch ack.outcome {
        case .known(.allowed): record(item, .allowed)
        case .known(.denied): record(item, .denied)
        default: record(item, .unknown)
        }
    }

    /// The answer went through, or waits to: the item is answered on this phone.
    private func done(_ item: InboxItem, _ outcome: DecisionAck?) {
        if !resolved.contains(item.id) {
            if lastAnswerWaits { record(item, .pending) }
            else { recordAck(outcome, for: item) }
        }
        retireFromReading(item.id)
        items.removeAll { $0.id == item.id }
        lastAnswerProblem = nil
        lastProblemWasFromRead = false
        if let receipt = lastBannerReceipt, receipt.item.agentId == item.agentId {
            lastBannerReceipt = nil
        }
        if let outcome { lastOutcome = outcome }
        remember()
        onAnswered?(now())
    }

    /// The answer did not go through, and is kept to go under its key: the item is answered on this
    /// phone all the same (`INV-2699`).
    private func keptToGo(_ item: InboxItem) {
        lastAnswerWaits = true
        done(item, nil)
    }

    private func failed(_ item: InboxItem, _ problem: Problem) -> Problem {
        failed(item.id, problem)
        return problem
    }

    private func failed(_ itemId: String, _ problem: Problem) {
        if problem == .accessRemoved { failedRead(problem); return }
        pendingApprovalIDs.remove(itemId)
        let pending = approvalStatuses.first { $0.item.id == itemId && $0.result == .pending }
        if let pending { approvalStatuses.removeAll { $0 == pending } }
        // A bare 404 can mean an older server without this endpoint. Only the
        // API's own missing-item refusal retires the card and its badge.
        if case .refused("api-not-found", _, 404) = problem,
           let item = items.first(where: { $0.id == itemId }) ?? pending?.item {
            record(item, .unknown)
            items.removeAll { $0.id == itemId }
            remember()
        }
        lastAnswerProblem = AnswerProblem(itemId: itemId, problem: problem)
        lastProblemWasFromRead = false
    }

    /// Writes the list down, with the count the list of installations shows, and counts what waits.
    private func remember() {
        guard let offline = try? sessionStore.offline() else { return }
        try? InboxCache.write(items, to: offline)
        try? store.setNeedsYouCount(items.count, forConnectionId: connectionId)
        if counted != items.count {
            counted = items.count
            onCountChange?(items.count)
        }
        queued = ownWaiting(offline).count
    }

    private static let json: [String: String] = ["content-type": "application/json", "accept": "application/json"]

    /// `POST /inbox/{id}/answer`, with the item's id written into the path encoded.
    private static func answerPath(_ item: InboxItem) -> String {
        "/api/v1/inbox/\(component(item.id))/answer"
    }

    /// An id written into a path encoded, as the server's own tests write theirs.
    static func component(_ id: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
    }

    nonisolated static func query(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// The words to at most `most` Unicode scalars — what the contract counts — in whole characters.
    nonisolated static func limited(_ words: String, scalarsAtMost most: Int) -> String {
        var scalars = 0
        var end = words.startIndex
        for index in words.indices {
            scalars += words[index].unicodeScalars.count
            if scalars > most { break }
            end = words.index(after: index)
        }
        return String(words[..<end])
    }

    /// A time as `/api/v1` writes them: RFC 3339, UTC, to the second.
    nonisolated static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    /// The `actions` entry of a work decision.
    public static func action(of decision: WorkDecision.Decision) -> InboxAction {
        switch decision {
        case .done: .done
        case .keepOpen: .keepOpen
        case .putOff: .putOff
        case .stop: .stop
        }
    }
}
