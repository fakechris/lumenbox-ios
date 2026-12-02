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

    /// Why a read or an answer did not go through.
    public enum Problem: Error, Equatable, Sendable {
        /// Nothing could be reached. An answer that is not a secret is kept, to go with the next load.
        case offline
        case accessRemoved
        /// The server's refusal, by its code; `status` is the HTTP status it came with.
        case refused(code: String, message: String, status: Int)
        /// No device id to sign with: sign in again.
        case notSignedIn
        /// This phone holds no step-up key, so what needs one cannot be answered from here.
        case stepUpUnavailable
        /// The person dismissed the prompt; nothing was queued or sent.
        case stepUpCancelled
        /// The phone has no screen lock, and the organisation's policy asks for one.
        case screenLockRequired(hint: String)
        /// The biometry set changed since the key was made: signing in again registers a new key.
        case keyChanged
        /// The server refused the step-up proof (`step-up-invalid`): signing in again registers the
        /// key this phone holds.
        case stepUpRejected
        /// The explicit challenge's digits were not the challenge's.
        case challengeMismatch
        /// The words the answer needs are missing.
        case wordsMissing
        /// What was asked of this item is not among the things that may be done with it here.
        case notAllowedHere
        /// Another answer is still on its way; this one was not made.
        case busy
        case unexpected
    }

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
    public private(set) var lastAnswerProblem: AnswerProblem?
    /// What the server did with the last answer that reached it.
    public private(set) var lastOutcome: DecisionAck?
    /// Answers made on this phone that the server has not taken yet.
    public private(set) var queued: Int = 0
    /// Which reading of the list stands (`load()`): a page asked for by an earlier one is dropped.
    private var generation = 0
    /// The answers whose request is on its way (`act`), by `clientMessageId`: the queue already
    /// holds them, and `flushQueued` leaves them to the request that has them.
    private var inFlight: Set<String> = []

    public let connectionId: String
    private let store: InstallationStore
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
        self.transportProvider = transportProvider
        self.deviceId = deviceId
        self.signer = signer
        self.now = now
    }

    /// The key the server is asked for, when a step-up is needed.
    public var stepUpKeyId: String? { signer?.keyId }

    // MARK: - Reading

    /// What was last read, from the encrypted cache: what there is to browse while the Mac sleeps
    /// or is away.
    public func cachedItems() -> [InboxItem] {
        guard let offline = try? store.offlineStore(forConnectionId: connectionId) else { return [] }
        return (try? InboxCache.items(in: offline)) ?? []
    }

    /// Answers kept from before go first, each under its own key; then the list is read anew and
    /// written down, with the count the list of installations shows. With nothing to reach, what was
    /// last read still shows.
    public func load() async {
        // A reading of the list before this one is not this list: whatever it still has to say —
        // its page, its failure — is dropped once another has begun.
        generation += 1
        let asked = generation
        if items.isEmpty {
            items = cachedItems()
            phase = items.isEmpty ? .loading : .ready
        }
        await flushQueued()
        guard asked == generation else { return }
        guard let transport = try? await transportProvider() else {
            guard asked == generation else { return }
            if items.isEmpty { phase = .failed(.offline) }
            return
        }
        do {
            let page = try JSONDecoder().decode(InboxPage.self, from: try await get("/api/v1/inbox", over: transport))
            guard asked == generation else { return }
            let waiting = answeredHere()
            items = page.items.filter { !waiting.contains($0.id) }
            nextCursor = page.nextCursor
            phase = .ready
            remember()
        } catch let problem as Problem {
            guard asked == generation else { return }
            failedRead(problem)
        } catch {
            guard asked == generation else { return }
            failedRead(Self.readProblem(error))
        }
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
            let known = Set(items.map(\.id)).union(answeredHere())
            items += page.items.filter { !known.contains($0.id) }
            nextCursor = page.nextCursor
            remember()
        } catch let problem as Problem {
            guard asked == generation else { return }
            failedRead(problem)
        } catch {
            // Asked for again.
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
            try Self.check(response)
            done(item, try JSONDecoder().decode(DecisionAck.self, from: response.body))
        } catch let problem as Problem {
            return failed(item, problem)
        } catch {
            return failed(item, .offline)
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

    /// Sends the answers that waited, each under the key it was made with, oldest first. A refusal
    /// is dropped: the server will not take it later either. What still cannot be sent stays, and
    /// the ones after it wait for it.
    public func flushQueued() async {
        guard let offline = try? store.offlineStore(forConnectionId: connectionId) else { return }
        // None whose send is under way (`act`): an answer is sent once.
        let pending = ownWaiting(offline).filter { !inFlight.contains($0.clientMessageId) }
        guard !pending.isEmpty else {
            queued = ownWaiting(offline).count
            return
        }
        guard let transport = try? await transportProvider() else {
            queued = pending.count
            return
        }
        for action in pending {
            let response: TransportResponse
            do {
                response = try await transport.send(TransportRequest(
                    method: "POST", path: action.path, headers: Self.json,
                    body: Data(action.payloadJSON.utf8), idempotencyKey: action.idempotencyKey
                ))
            } catch {
                break
            }
            do {
                try Self.check(response)
            } catch let problem as Problem where !Self.isFinal(problem) {
                // The server may take it later.
                break
            } catch let refusal {
                // Refused for good: dropped, and said for its item, as it leaves no trace otherwise.
                if let problem = refusal as? Problem, let itemId = Self.item(of: action) { failed(itemId, problem) }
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
        guard let offline = try? store.offlineStore(forConnectionId: connectionId) else { return [] }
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
        // One answer at a time: a second would take over the first's place, and end its showing.
        guard answering == nil else { return failed(item, .busy) }
        answering = item.id
        lastAnswerProblem = nil
        defer { answering = nil }
        guard let offline = try? store.offlineStore(forConnectionId: connectionId) else {
            return failed(item, .unexpected)
        }
        let idempotencyKey = UUID().uuidString.lowercased()
        let clientMessageId = "dec_\(UUID().uuidString.lowercased())"
        inFlight.insert(clientMessageId)
        defer { inFlight.remove(clientMessageId) }
        let payload: Data
        do {
            payload = try await body()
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
        guard let transport = try? await transportProvider() else {
            done(item, nil)
            return nil
        }
        do {
            let response = try await transport.send(TransportRequest(method: "POST", path: path, headers: Self.json, body: payload, idempotencyKey: idempotencyKey))
            do {
                try Self.check(response)
            } catch let problem as Problem {
                if Self.isFinal(problem) { _ = try? offline.acknowledgeOutboundAction(clientMessageId: clientMessageId) }
                throw problem
            }
            let outcome = try JSONDecoder().decode(DecisionAck.self, from: response.body)
            _ = try? offline.acknowledgeOutboundAction(clientMessageId: clientMessageId)
            done(item, outcome)
        } catch let problem as Problem {
            if Self.isFinal(problem) { return failed(item, problem) }
            done(item, nil)
        } catch {
            // Not sent, or not understood: it waits here, under the same key.
            done(item, nil)
        }
        return nil
    }

    /// A proof from the device's key over the challenge, after the person unlocked it. Nothing is
    /// made when the prompt is dismissed.
    private static func sign(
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

    /// A refusal the server will give again later too.
    private static func isFinal(_ problem: Problem) -> Bool {
        switch problem {
        // `429` is the server asking to be asked again later, not a refusal for good.
        case .refused(_, _, let status): (400..<500).contains(status) && status != 429
        case .accessRemoved, .keyChanged, .stepUpRejected: true
        default: false
        }
    }

    private static func check(_ response: TransportResponse) throws {
        if (200..<300).contains(response.statusCode) { return }
        let envelope = try? JSONDecoder().decode(ApiErrorEnvelope.self, from: response.body)
        if response.statusCode == 401, envelope?.isAccessRemoved == true { throw Problem.accessRemoved }
        // The server did not accept the proof (e.g. its registered key is not the one this phone
        // signs with); keep this separate from device-observed biometry-set invalidation.
        if envelope?.code == "step-up-invalid" { throw Problem.stepUpRejected }
        throw Problem.refused(code: envelope?.code ?? "http-\(response.statusCode)", message: envelope?.error ?? "", status: response.statusCode)
    }

    private func get(_ path: String, over transport: any APITransport) async throws -> Data {
        let response = try await transport.send(TransportRequest(method: "GET", path: path, headers: ["accept": "application/json"]))
        try Self.check(response)
        return response.body
    }

    private func failedRead(_ problem: Problem) {
        if case .accessRemoved = problem { items = []; nextCursor = nil }
        if items.isEmpty { phase = .failed(problem) }
    }

    /// Why a read did not go through, from what the way threw rather than from an answer: the
    /// server's refusal as the authenticated transports throw it once the installation is wiped,
    /// an answer that could not be understood, or — a line that dropped, a Mac asleep — nothing
    /// to reach.
    private static func readProblem(_ error: any Error) -> Problem {
        if let problem = error as? Problem { return problem }
        if let envelope = error as? ApiErrorEnvelope {
            return envelope.isAccessRemoved ? .accessRemoved : .refused(code: envelope.code, message: envelope.error, status: 401)
        }
        if error is DecodingError { return .unexpected }
        return .offline
    }

    /// The answer went through, or waits to: the item is answered on this phone.
    private func done(_ item: InboxItem, _ outcome: DecisionAck?) {
        items.removeAll { $0.id == item.id }
        lastAnswerProblem = nil
        if let outcome { lastOutcome = outcome }
        remember()
    }

    @discardableResult
    private func failed(_ item: InboxItem, _ problem: Problem) -> Problem {
        failed(item.id, problem)
        return problem
    }

    private func failed(_ itemId: String, _ problem: Problem) {
        lastAnswerProblem = AnswerProblem(itemId: itemId, problem: problem)
    }

    /// Writes the list down, with the count the list of installations shows, and counts what waits.
    private func remember() {
        guard let offline = try? store.offlineStore(forConnectionId: connectionId) else { return }
        try? InboxCache.write(items, to: offline)
        try? store.setNeedsYouCount(items.count, forConnectionId: connectionId)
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

    private static func query(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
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
