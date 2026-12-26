import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxSecurity
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// Answering what waits from the phone (`INV-2246`), over a scripted `/api/v1`: what each kind of
/// item sends, the proof each step-up makes and what it is bound to, the queue an answer that cannot
/// be sent waits in, and the secret that goes through none of that.
@Suite("Answering what waits", .timeLimit(.minutes(2)))
@MainActor
struct InboxFlowTests {
    /// What the server is told to answer, and what it was asked.
    private final class Server: APITransport, @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [TransportRequest] = []
        var inbox: [InboxItem] = []
        /// The page behind `cursor=`, when there is one.
        var more: [InboxItem]?
        var nextCursor: String?
        var status = 200
        var refusal = ""
        /// A refusal for answers only, while the list can still be read.
        var refusalForAnswers: (status: Int, code: String)?
        /// Holds the page behind `cursor=` until the test lets it go.
        var holdMore: Gate?
        /// Holds the next answer's POST until the test lets it go.
        var answerStarted: Gate?
        var holdNextAnswer: Gate?
        /// Holds the next reading of the list until the test lets it go.
        var holdNextRead: Gate?
        var readStarted: Gate?
        /// What the list is answered with instead of a page, when set.
        var inboxPage: Data?
        var replyOutcome = "sent"
        var remoteOutcome: String?
        var down = false

        func send(_ request: TransportRequest) async throws -> TransportResponse {
            lock.withLock { asked.append(request) }
            if down { throw URLError(.notConnectedToInternet) }
            let refused: (status: Int, code: String)? = request.method == "POST" ? refusalForAnswers : nil
            if status != 200 || refused != nil {
                let envelope = ["code": refused?.code ?? refusal, "error": "refused for the test", "requestId": "r-1"] as [String: Any]
                return TransportResponse(statusCode: refused?.status ?? status, body: try JSONSerialization.data(withJSONObject: envelope))
            }
            if request.path.hasSuffix("/reply") {
                if request.method == "GET" {
                    return TransportResponse(statusCode: 200, body: try ContractPackageFiles.data("examples/responses/getInboxReply.json"))
                }
                let body = ["id": "undeliverable:reply:fixture-reply", "outcome": replyOutcome, "at": "2026-11-28T10:00:00Z"]
                return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(body))
            }
            if request.method == "POST", let gate = holdNextAnswer {
                holdNextAnswer = nil
                await answerStarted?.release()
                await gate.wait()
            }
            if request.method == "GET" {
                if request.path.contains("/inbox/receipts") {
                    let receipt = remoteOutcome.map {
                        #"{"id":"rc-other","itemId":"approval:ap-1","kind":"approval","outcome":"\#($0)","at":"2026-12-01T12:00:00Z","by":{"kind":"person","name":"Alex"}}"#
                    } ?? ""
                    let page = #"{"items":[\#(receipt)],"durableSeq":1,"hasMore":false,"reset":false}"#
                    return TransportResponse(statusCode: 200, body: Data(page.utf8))
                }
                if request.path.contains("cursor="), let gate = holdMore {
                    await gate.wait()
                } else if !request.path.contains("cursor="), let gate = holdNextRead {
                    holdNextRead = nil
                    await readStarted?.release()
                    await gate.wait()
                }
                if !request.path.contains("cursor="), let raw = inboxPage { return TransportResponse(statusCode: 200, body: raw) }
                let page = request.path.contains("cursor=") ? InboxPage(items: more ?? []) : InboxPage(items: inbox, nextCursor: nextCursor)
                return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(page))
            }
            let ack = DecisionAck(id: "item", outcome: .known(.allowed), at: "2026-12-01T12:00:00Z")
            return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(ack))
        }

        var requests: [TransportRequest] {
            lock.lock()
            defer { lock.unlock() }
            return asked
        }

        /// What was read.
        func reads() -> [TransportRequest] {
            requests.filter { $0.method == "GET" }
        }
    }

    /// Counts calls, from any task.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = 0

        var count: Int {
            lock.withLock { stored }
        }

        @discardableResult
        func next() -> Int {
            lock.withLock {
                stored += 1
                return stored
            }
        }
    }

    /// Holds every proof until the test opens it.
    private actor Gate {
        private var held: [CheckedContinuation<Void, Never>] = []
        private var open = false

        func wait() async {
            if open { return }
            await withCheckedContinuation { held.append($0) }
        }

        func release() {
            open = true
            held.forEach { $0.resume() }
            held = []
        }
    }

    private struct World {
        let server: Server
        let store: InstallationStore
        let root: URL
        let signer: BiometricStepUpSigner
        let provider: InMemoryStepUpKeyProvider
    }

    private let deviceId = "dev_phone"

    private func makeWorld(gate: @escaping @Sendable (String) async throws -> Void = { _ in }) throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        try store.addConnection(InstallationConnection(
            id: "org-acme", connId: "conn-acme", kind: .organisation,
            displayName: "Acme", serverOriginOrRelayURL: "https://box.example.net"
        ))
        let provider = InMemoryStepUpKeyProvider(keyId: "iphone-15.stepup", biometricGate: gate)
        return World(server: Server(), store: store, root: root, signer: BiometricStepUpSigner(provider: provider), provider: provider)
    }

    private func makeFlow(_ world: World, online: Bool = true, signer: (any StepUpSigning)? = nil, now: Date = Date(timeIntervalSince1970: 1_795_856_400)) -> InboxFlow {
        let server = world.server
        return InboxFlow(
            connectionId: "org-acme",
            store: world.store,
            transportProvider: {
                guard online else { throw URLError(.notConnectedToInternet) }
                return server as any APITransport
            },
            deviceId: { self.deviceId },
            signer: signer ?? world.signer,
            now: { now }
        )
    }

    // MARK: - Items

    private func pendingReply() throws -> InboxItem {
        let data = try ContractPackageFiles.data("examples/responses/listInbox.json")
        return try #require(JSONDecoder().decode(InboxPage.self, from: data).items.first { $0.canPreviewReply })
    }

    @Test("Recovery is bound to the flow, the preview, its permissions and the original idempotency key")
    func replyRecovery() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let item = try pendingReply()
        world.server.inbox = [item]
        let flow = makeFlow(world)
        await flow.load()
        let preview = try await flow.previewReply(item)
        #expect(preview.reply.destination == "feishu:oc_fixture")
        #expect(world.server.requests.last?.path == "/api/v1/inbox/undeliverable%3Areply%3Afixture-reply/reply")
        let other = makeFlow(world)
        await other.load()
        await #expect(throws: InstallationProblem.notAllowedHere) {
            try await other.recoverReply(preview, action: .resend)
        }
        #expect(!self.question().canPreviewReply)
        #expect(!world.server.requests.contains { $0.method == "POST" })
        world.server.down = true
        await #expect(throws: URLError.self) { try await flow.recoverReply(preview, action: .resend) }
        await #expect(throws: URLError.self) { try await flow.recoverReply(preview, action: .discard) }
        world.server.down = false
        world.server.replyOutcome = "unconfirmed"
        let result = try await flow.recoverReply(preview, action: .resend)
        #expect(result == "unconfirmed")
        #expect(flow.items == [item])
        let posts = world.server.requests.filter { $0.method == "POST" }
        #expect(posts.count == 3)
        #expect(posts[1].idempotencyKey != posts.first?.idempotencyKey)
        #expect(posts.first?.idempotencyKey != nil && posts.first?.idempotencyKey == posts.last?.idempotencyKey)
        let body = try JSONDecoder().decode(InboxReplyDecision.self, from: #require(posts.last?.body))
        #expect(body.action == "resend" && body.recoveryToken == preview.reply.recoveryToken)
        #expect(try offline(world).pendingOutboundActions().isEmpty)
        #expect(!String(decoding: try JSONEncoder().encode(flow.cachedItems()), as: UTF8.self).contains(preview.reply.content))
        world.server.replyOutcome = "discarded"
        let fresh = try await flow.previewReply(item)
        _ = try await flow.recoverReply(fresh, action: .discard)
        #expect(flow.items.isEmpty && flow.cachedItems().isEmpty)
        #expect(world.server.requests.last?.idempotencyKey != posts.first?.idempotencyKey)
        #expect(world.store.topLevelNeedsYouProjection().first?.needsYouCount == 0)
    }

    @Test("A removed installation cannot send a preview. A sent receipt retires only its own card.")
    func retiredReply() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let item = try pendingReply()
        world.server.inbox = [item, question()]
        let flow = makeFlow(world)
        await flow.load()
        let preview = try await flow.previewReply(item)
        world.server.inbox.append(question(id: "question:other"))
        let slow = Gate()
        let started = Gate()
        world.server.readStarted = started
        world.server.holdNextRead = slow
        let refresh = Task { await flow.load() }
        await started.wait()
        let result = try await flow.recoverReply(preview, action: .resend)
        #expect(result == "sent")
        #expect(flow.items == [question()])
        await slow.release()
        await refresh.value
        #expect(flow.items == [question(), question(id: "question:other")])
        await flow.load()
        let fresh = try await flow.previewReply(item)
        try world.store.wipeConnection(id: "org-acme")
        await #expect(throws: InstallationProblem.notAllowedHere) {
            try await flow.recoverReply(fresh, action: .resend)
        }
        #expect(world.server.requests.filter { $0.method == "POST" }.count == 1)
    }

    @Test("A changed preview or a missing route keeps the card. A confirmed missing reply retires it.")
    func replyChanged() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let item = try pendingReply()
        world.server.inbox = [item]
        let flow = makeFlow(world)
        await flow.load()
        let preview = try await flow.previewReply(item)
        for (status, code) in [(409, "reply-recovery-refused"), (403, "api-role-needed"), (404, "missing-route")] {
            world.server.refusalForAnswers = (status, code)
            await #expect(throws: InstallationProblem.self) { try await flow.recoverReply(preview, action: .discard) }
            #expect(flow.cachedItems() == [item])
        }
        world.server.status = 404
        world.server.refusal = "api-not-found"
        await #expect(throws: InstallationProblem.self) { try await flow.previewReply(item) }
        #expect(flow.items.isEmpty && flow.cachedItems().isEmpty)
    }

    private func approval(id: String = "ap-1", stepUp: Bool = false, scopes: [ApprovalGrantScope] = [.once, .session]) -> InboxItem {
        InboxItem(
            id: "approval:\(id)", kind: .known(.approval), title: "Allow git push", detail: "git push origin main",
            decision: true, actions: [.known(.allow), .known(.deny)], stepUpRequired: stepUp,
            approval: InboxApproval(id: id, description: "git push origin main", scopes: scopes.map { .known($0) }, requestedAt: "2026-12-01T11:00:00Z")
        )
    }

    private func question(id: String = "question:q-1", options: [String]? = nil) -> InboxItem {
        InboxItem(
            id: id, kind: .known(.question), title: "Staging or production?", detail: "Pick one",
            decision: true, actions: [.known(.answer)], stepUpRequired: false,
            question: InboxQuestion(options: options)
        )
    }

    private func draft(id: String = "outbox:dr-1") -> InboxItem {
        InboxItem(
            id: id, kind: .known(.outbox), title: "Send an email", detail: "To Ada",
            decision: true, actions: [.known(.approve), .known(.edit), .known(.reject)], stepUpRequired: false,
            draft: InboxDraft(kind: .known(.email), target: "ada@example.net", body: "Hello Ada", why: "She asked")
        )
    }

    private func secret(id: String = "secret:TOKEN") -> InboxItem {
        InboxItem(
            id: id, kind: .known(.secret), title: "A token is needed", detail: "GITHUB_TOKEN",
            decision: true, actions: [.known(.save), .known(.dismiss)], stepUpRequired: true,
            secret: InboxSecret(name: "GITHUB_TOKEN", description: "For the release")
        )
    }

    private func work(id: String = "review:w-1") -> InboxItem {
        InboxItem(
            id: id, kind: .known(.review), title: "Is it done?", detail: "The agent says so",
            decision: true, actions: [.known(.done), .known(.keepOpen), .known(.putOff), .known(.stop)], stepUpRequired: false,
            workId: "w-1"
        )
    }

    private func offline(_ world: World) throws -> ConnectionOfflineStore {
        try world.store.offlineStore(forConnectionId: "org-acme")
    }

    private func decode<T: Decodable>(_ type: T.Type, _ request: TransportRequest) throws -> T {
        try JSONDecoder().decode(type, from: try #require(request.body))
    }

    private func last(_ world: World) throws -> TransportRequest {
        try #require(world.server.requests.last)
    }

    private func answers(_ world: World) -> [TransportRequest] {
        world.server.requests.filter { $0.method == "POST" }
    }

    /// Lets the main actor run until the condition holds.
    private func until(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<2_000 where !condition() { await Task.yield() }
    }

    // MARK: - Reading

    @Test("The list is read, written down, and counted where the list of installations reads it")
    func reading() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval(), question()]
        let flow = makeFlow(world)

        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.items.map(\.id) == ["approval:ap-1", "question:q-1"])
        #expect(flow.cachedItems().map(\.id) == flow.items.map(\.id))
        #expect(world.store.topLevelNeedsYouProjection().first?.needsYouCount == 2)
    }

    @Test("The number of what waits is told as it changes, and only then: the list of installations shows it")
    func countIsTold() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        var told: [Int] = []
        flow.onCountChange = { told.append($0) }

        world.server.inbox = [approval()]
        await flow.load()
        #expect(told == [1], "written down, and told")
        #expect(try world.store.connection(byId: "org-acme")?.needsYouCount == 1)

        await flow.load()
        #expect(told == [1], "the same number is not news")

        world.server.inbox = [approval(), question()]
        await flow.load()
        #expect(told == [1, 2])
        #expect(try world.store.connection(byId: "org-acme")?.needsYouCount == 2)
    }

    @Test("With nothing to reach, what was last read still shows; with nothing read, the reason")
    func offlineReading() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval()]
        await makeFlow(world).load()

        let away = makeFlow(world, online: false)
        await away.load()
        #expect(away.phase == .ready)
        #expect(away.items.map(\.id) == ["approval:ap-1"], "from the cache")

        let nothing = try makeWorld()
        let fresh = makeFlow(nothing, online: false)
        await fresh.load()
        #expect(fresh.phase == .failed(.offline))
    }

    @Test("The next page is appended, and an item on both pages appears once")
    func pages() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval(), question()]
        world.server.nextCursor = "page-2"
        world.server.more = [question(), work()]
        let flow = makeFlow(world)
        await flow.load()
        #expect(flow.nextCursor == "page-2")
        await flow.loadMore()
        #expect(flow.items.map(\.id) == ["approval:ap-1", "question:q-1", "review:w-1"])
        #expect(flow.nextCursor == nil, "the last page")
        #expect(world.server.requests.last?.path == "/api/v1/inbox?cursor=page-2")
    }

    @Test("A page asked for by the list before it was read anew changes nothing of the new list")
    func stalePage() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let gate = Gate()
        world.server.holdMore = gate
        world.server.inbox = [approval()]
        world.server.nextCursor = "page-2"
        world.server.more = [question()]
        let flow = makeFlow(world)
        await flow.load()
        let older = Task { await flow.loadMore() }
        // The old list's page is on its way…
        await until { world.server.requests.contains { $0.path.contains("cursor=page-2") } }
        #expect(world.server.requests.contains { $0.path.contains("cursor=page-2") })
        // …when the list is read anew, with more after it than the old page had.
        world.server.inbox = [approval(), work()]
        world.server.nextCursor = "page-3"
        world.server.more = [question(id: "question:q-9")]
        await flow.load()
        #expect(flow.nextCursor == "page-3")
        await gate.release()
        await older.value
        #expect(flow.items.map(\.id) == ["approval:ap-1", "review:w-1"], "the old page is not the new list's")
        #expect(flow.nextCursor == "page-3")

        // The new list's own page is.
        await flow.loadMore()
        #expect(flow.items.map(\.id) == ["approval:ap-1", "review:w-1", "question:q-9"])
        #expect(flow.nextCursor == nil)
    }

    @Test("Two readings overlap: the older one's page is dropped, whoever finishes last")
    func staleReading() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval()]
        let flow = makeFlow(world)
        await flow.load()

        // A pull to refresh whose answer is slow, then a newer one that is answered first.
        let slow = Gate()
        let counting = Counter()
        let server = world.server
        let slowFlow = InboxFlow(
            connectionId: "org-acme", store: world.store,
            transportProvider: {
                _ = counting.next()
                return server as any APITransport
            },
            deviceId: { self.deviceId }, signer: world.signer
        )
        world.server.inbox = [question()]
        world.server.holdNextRead = slow
        let older = Task { await slowFlow.load() }
        await until { world.server.reads().count == 2 }
        world.server.inbox = [approval(id: "ap-9"), work()]
        await slowFlow.load()
        #expect(slowFlow.items.map(\.id) == ["approval:ap-9", "review:w-1"])
        await slow.release()
        await older.value
        #expect(slowFlow.items.map(\.id) == ["approval:ap-9", "review:w-1"], "the older reading's page, answered last, is dropped")
    }

    @Test("The next page is asked for by the list as it stands when it was asked, even with the transport slow to come")
    func stalePageSlowTransport() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval()]
        world.server.nextCursor = "page-2"
        world.server.more = [question()]
        let counting = Counter()
        let held = Counter()
        let gate = Gate()
        let server = world.server
        let flow = InboxFlow(
            connectionId: "org-acme", store: world.store,
            transportProvider: {
                // The ask after the first — the next page's — is slow to come.
                if counting.next() == 2 {
                    held.next()
                    await gate.wait()
                }
                return server as any APITransport
            },
            deviceId: { self.deviceId }, signer: world.signer
        )
        await flow.load()
        let older = Task { await flow.loadMore() }
        // …that ask is under way when the list is read anew.
        await until { held.count == 1 }
        #expect(held.count == 1)
        world.server.inbox = [approval(), work()]
        world.server.nextCursor = "page-3"
        world.server.more = [question(id: "question:q-9")]
        await flow.load()
        await gate.release()
        await older.value
        #expect(flow.items.map(\.id) == ["approval:ap-1", "review:w-1"], "the old page is not the new list's")
        #expect(flow.nextCursor == "page-3")
        await flow.loadMore()
        #expect(flow.items.map(\.id) == ["approval:ap-1", "review:w-1", "question:q-9"])
    }

    @Test("An answer whose request is on its way is not sent again by a load that comes meanwhile")
    func notSentTwice() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let gate = Gate()
        world.server.holdNextAnswer = gate
        world.server.inbox = [question(), question(id: "question:q-2")]
        let flow = makeFlow(world)
        await flow.load()
        let items = flow.items

        let answering = Task { await flow.answer(items[0], with: "Staging") }
        await until { answers(world).count == 1 }
        #expect(answers(world).count == 1)
        // The list is read meanwhile: what waits goes first — and that answer is left to its request.
        await flow.load()
        #expect(answers(world).count == 1, "not sent twice")
        await gate.release()
        let taken = await answering.value
        #expect(taken == nil)
        #expect(try offline(world).pendingOutboundActions().isEmpty)
        #expect(flow.items.map(\.id) == ["question:q-2"])
    }

    @Test("A read that finds no line says so, the first time too; an answer that cannot be read is not a line")
    func offlineFirstRead() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.down = true
        let flow = makeFlow(world)
        await flow.load()
        #expect(flow.phase == .failed(.offline))

        world.server.down = false
        world.server.inboxPage = Data("not a page".utf8)
        let other = makeFlow(world)
        await other.load()
        #expect(other.phase == .failed(.unexpected), "the server answered, and not a page")
    }

    @Test("An item whose id holds the queue's mark is told apart from the kind")
    func markedItemId() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [question(id: "question:q|1")]
        let flow = makeFlow(world)
        await flow.load()
        world.server.refusalForAnswers = (503, "api-unavailable")

        await flow.answer(flow.items[0], with: "Staging")
        #expect(flow.items.isEmpty)
        await flow.load()
        #expect(flow.items.isEmpty, "still answered here, mark or no mark")
        world.server.refusalForAnswers = (403, "api-not-yours")
        await flow.flushQueued()
        #expect(flow.lastAnswerProblem?.itemId == "question:q|1", "said for its own item")
    }

    @Test("Another device settles an approval before a stale page arrives", arguments: ["allowed", "denied", "future"])
    func remoteApproval(_ outcome: String) async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        let feed = InboxReceiptsFlow(connectionId: flow.connectionId, store: world.store, transportProvider: { world.server })
        flow.follow(feed)
        let item = InboxTools.approval("ap-1")
        world.server.inbox = [item]
        await flow.load()
        #expect(flow.items == [item])
        world.server.remoteOutcome = outcome
        world.server.nextCursor = "stale"
        world.server.more = [item]
        await flow.load()
        await flow.loadMore()
        let expected: InboxFlow.ApprovalStatus.Result = outcome == "allowed" ? .allowed : outcome == "denied" ? .denied : .unknown
        #expect(flow.approvalStatuses.first?.result == expected)
        #expect(flow.approvalStatuses.first?.by?.name == "Alex")
        #expect(flow.items.isEmpty && flow.cachedItems().isEmpty)
        #expect(world.store.topLevelNeedsYouProjection().first?.needsYouCount == 0)
        #expect(await flow.deny(item, reason: nil) == .notAllowedHere)
        _ = await flow.allowTogether([item])
        #expect(answers(world).isEmpty)
        world.server.status = 401
        world.server.refusal = "access-removed"
        await flow.load()
        #expect(flow.approvalStatuses.isEmpty && feed.receipts.isEmpty)
        #expect(flow.phase == .failed(.accessRemoved))
    }

    @Test("An offline approval is pending until a receipt arrives and never replays over it")
    func queuedRemoteApproval() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        flow.follow(InboxReceiptsFlow(connectionId: flow.connectionId, store: world.store, transportProvider: { world.server }))
        let item = approval()
        world.server.inbox = [item]
        await flow.load()
        world.server.down = true
        await flow.allow(item, scope: .once, prompt: "Allow")
        #expect(flow.approvalStatuses.first?.result == .pending)
        #expect(await flow.deny(item, reason: nil) == .notAllowedHere)
        world.server.down = false
        world.server.remoteOutcome = "denied"
        await flow.load()
        #expect(flow.approvalStatuses.first?.result == .denied)
        #expect(flow.queued == 0 && flow.items.isEmpty)
        #expect(answers(world).count == 1)
    }

    @Test("Relaunching offline cannot queue a conflicting decision for the same approval")
    func queuedApprovalAfterRelaunch() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let item = InboxTools.approval("ap-1")
        await makeFlow(world, online: false).allow(item, scope: .once, prompt: "Allow")
        let reopened = makeFlow(world, online: false)
        #expect(!reopened.isVisible(item))
        #expect(await reopened.deny(item, reason: nil) == .notAllowedHere)
        let batch = await reopened.allowTogether([item])
        #expect(batch.leftOut == [item])
        #expect(try offline(world).pendingOutboundActions().count == 1)
        #expect(answers(world).isEmpty)
    }

    @Test("A receipt arriving during step-up prevents the stale approval POST")
    func remoteDuringProof() async throws {
        let gate = Gate()
        let started = Gate()
        let world = try makeWorld { _ in
            await started.release()
            await gate.wait()
        }
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        let feed = InboxReceiptsFlow(connectionId: flow.connectionId, store: world.store, transportProvider: { world.server })
        flow.follow(feed)
        let item = approval(stepUp: true)
        world.server.inbox = [item]
        await flow.load()
        let submission = Task { await flow.allow(item, scope: .once, prompt: "Allow") }
        await started.wait()
        #expect(flow.answering == item.id)
        world.server.remoteOutcome = "denied"
        await feed.load()
        await gate.release()
        #expect(await submission.value == .notAllowedHere)
        #expect(flow.approvalStatuses.first?.result == .denied)
        #expect(answers(world).isEmpty && flow.queued == 0)
    }

    @Test("A receipt cannot retire an identical item ID in another installation")
    func separateInstallations() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let flow = makeFlow(world)
        let feed = InboxReceiptsFlow(connectionId: "elsewhere", store: world.store, transportProvider: { world.server })
        flow.follow(feed)
        world.server.inbox = [approval()]
        world.server.remoteOutcome = "allowed"
        await flow.load()
        #expect(flow.items == [approval()])
        #expect(flow.approvalStatuses.isEmpty)
    }

    @Test("The device losing access empties the list")
    func accessRemoved() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval()]
        await makeFlow(world).load()
        world.server.status = 401
        world.server.refusal = "access-removed"
        let flow = makeFlow(world)
        await flow.load()
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.items.isEmpty, "what was read is not the person's to see any more")
    }

    @Test("An answer taken — or kept to go — is told with its time and nothing else; one that did not go through is not")
    func answersAreTold() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [question(id: "question:q-1"), question(id: "question:q-2"), question(id: "question:q-3")]
        let flow = makeFlow(world)
        await flow.load()
        let items = flow.items
        let told = Told()
        flow.onAnswered = { at in told.times.append(at) }

        await flow.answer(items[0], with: "Staging")
        #expect(told.times == [Date(timeIntervalSince1970: 1_795_856_400)], "the flow's clock, once")

        // Kept to go under its key: an answer all the same.
        world.server.down = true
        await flow.answer(items[1], with: "Production")
        #expect(told.times.count == 2)
        #expect(flow.queued == 1)

        // Refused for good: not an answer made.
        world.server.down = false
        world.server.refusalForAnswers = (403, "not-allowed")
        await flow.answer(items[2], with: "Neither")
        #expect(flow.lastAnswerProblem?.problem == .refused(code: "not-allowed", message: "refused for the test", status: 403))
        #expect(told.times.count == 2)
    }

    /// What the flow told, and when: for 我 to count loop ① (`INV-2701`).
    private final class Told {
        var times: [Date] = []
    }

    // MARK: - Approvals

    @Test("An approval is allowed once or for the session; what needs a proof carries the device's signature over allow:<scope>")
    func allowing() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval(id: "ap-1"), approval(id: "ap-2", stepUp: true)]
        let flow = makeFlow(world)
        await flow.load()
        let items = flow.items

        await flow.allow(items[0], scope: .session, prompt: "Allow git push")
        let plain = try decode(ApprovalDecision.self, try last(world))
        #expect(plain.decision == .allow)
        #expect(plain.scope == .session)
        #expect(plain.stepUp == nil, "nothing to guard: no proof")
        #expect(try last(world).path == "/api/v1/approvals/ap-1")
        #expect(try last(world).idempotencyKey?.isEmpty == false)
        #expect(flow.lastOutcome?.outcome == .known(.allowed))

        await flow.allow(items[1], scope: .once, prompt: "Allow git push")
        let proven = try decode(ApprovalDecision.self, try last(world))
        let proof = try #require(proven.stepUp)
        #expect(proof.keyId == "iphone-15.stepup")
        #expect(StepUpVerifier.verify(proof, against: try StepUpChallenge.approval(deviceId: deviceId, approvalId: "ap-2", scope: .once), publicKeySpki: try world.provider.publicKeySpki()))
        // The same proof is worth nothing for the other scope, the other approval, or another device.
        #expect(!StepUpVerifier.verify(proof, against: try StepUpChallenge.approval(deviceId: deviceId, approvalId: "ap-2", scope: .session), publicKeySpki: try world.provider.publicKeySpki()))
        #expect(!StepUpVerifier.verify(proof, against: try StepUpChallenge.approval(deviceId: deviceId, approvalId: "ap-1", scope: .once), publicKeySpki: try world.provider.publicKeySpki()))
        #expect(!StepUpVerifier.verify(proof, against: try StepUpChallenge.approval(deviceId: "dev_other", approvalId: "ap-2", scope: .once), publicKeySpki: try world.provider.publicKeySpki()))
        #expect(flow.items.isEmpty, "both answered")
        #expect(world.store.topLevelNeedsYouProjection().first?.needsYouCount == 0)
    }

    @Test("Only what the approval offers is asked for")
    func onlyWhatIsOffered() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval(scopes: [.once])]
        let flow = makeFlow(world)
        await flow.load()

        await flow.allow(flow.items[0], scope: .session, prompt: "Allow")
        #expect(flow.lastAnswerProblem?.problem == .notAllowedHere)
        #expect(flow.items.count == 1)
        #expect(world.server.requests.filter { $0.method == "POST" }.isEmpty)
        // No prompt was shown for what cannot be asked.
    }

    @Test("Refusing an approval carries no proof, and says why")
    func denying() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval(stepUp: true)]
        let flow = makeFlow(world)
        await flow.load()

        await flow.deny(flow.items[0], reason: "Not today")
        let decision = try decode(ApprovalDecision.self, try last(world))
        #expect(decision.decision == .deny)
        #expect(decision.reason == "Not today")
        #expect(decision.stepUp == nil)
        #expect(flow.items.isEmpty)
    }

    @Test("A dismissed prompt sends and keeps nothing, and the item stays")
    func dismissedPrompt() async throws {
        let world = try makeWorld(gate: { _ in throw StepUpError.cancelled })
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval(stepUp: true)]
        let flow = makeFlow(world)
        await flow.load()

        await flow.allow(flow.items[0], scope: .once, prompt: "Allow git push")
        #expect(flow.lastAnswerProblem?.problem == .stepUpCancelled)
        #expect(world.server.requests.filter { $0.method == "POST" }.isEmpty)
        #expect(flow.queued == 0)
        #expect(try offline(world).pendingOutboundActions().isEmpty)
        #expect(flow.items.count == 1)
        #expect(flow.answering == nil)
    }

    @Test("With no key to sign with, what needs a proof is said so; with no device id, sign in again")
    func nothingToSignWith() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval(stepUp: true)]
        let server = world.server
        let keyless = InboxFlow(
            connectionId: "org-acme", store: world.store, transportProvider: { server as any APITransport }, deviceId: { self.deviceId }, signer: nil
        )
        await keyless.load()
        await keyless.allow(keyless.items[0], scope: .once, prompt: "Allow")
        #expect(keyless.lastAnswerProblem?.problem == .stepUpUnavailable)
        #expect(keyless.stepUpKeyId == nil)

        let nameless = InboxFlow(
            connectionId: "org-acme", store: world.store, transportProvider: { server as any APITransport }, deviceId: { nil }, signer: world.signer
        )
        await nameless.load()
        await nameless.allow(nameless.items[0], scope: .once, prompt: "Allow")
        #expect(nameless.lastAnswerProblem?.problem == .notSignedIn)
        #expect(world.server.requests.filter { $0.method == "POST" }.isEmpty)
    }

    // MARK: - Words and drafts

    @Test("A question is answered with its words, trimmed; blank words are refused here")
    func answering() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [question(options: ["Staging", "Production"])]
        let flow = makeFlow(world)
        await flow.load()
        let items = flow.items

        await flow.answer(items[0], with: "  Staging \n")
        let answer = try decode(InboxAnswer.self, try last(world))
        #expect(answer.action == .answer)
        #expect(answer.text == "Staging")
        #expect(answer.stepUp == nil)
        #expect(try last(world).path == "/api/v1/inbox/question%3Aq-1/answer")
        #expect(flow.items.isEmpty)

        world.server.inbox = [question()]
        await flow.load()
        await flow.answer(flow.items[0], with: "   ")
        #expect(flow.lastAnswerProblem?.problem == .wordsMissing)
        #expect(flow.items.count == 1)
    }

    @Test("A draft is sent with a proof over approve, edited with a proof over the words sent instead, refused with a reason")
    func drafts() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [draft(id: "outbox:dr-1"), draft(id: "outbox:dr-2"), draft(id: "outbox:dr-3")]
        let flow = makeFlow(world)
        await flow.load()
        let spki = try world.provider.publicKeySpki()
        let items = flow.items

        await flow.sendDraft(items[0], prompt: "Send the email")
        let sent = try decode(InboxAnswer.self, try last(world))
        #expect(sent.action == .approve)
        #expect(sent.body == nil)
        #expect(StepUpVerifier.verify(try #require(sent.stepUp), against: try StepUpChallenge.draftApproval(deviceId: deviceId, itemId: "outbox:dr-1"), publicKeySpki: spki))

        await flow.sendDraft(items[1], editedTo: " Hello Ada, later ", prompt: "Send the email")
        let edited = try decode(InboxAnswer.self, try last(world))
        #expect(edited.action == .edit)
        #expect(edited.body == "Hello Ada, later")
        #expect(StepUpVerifier.verify(try #require(edited.stepUp), against: try StepUpChallenge.draftEdit(deviceId: deviceId, itemId: "outbox:dr-2", words: "Hello Ada, later"), publicKeySpki: spki))
        #expect(!StepUpVerifier.verify(try #require(edited.stepUp), against: try StepUpChallenge.draftEdit(deviceId: deviceId, itemId: "outbox:dr-2", words: "Hello Ada"), publicKeySpki: spki))

        await flow.rejectDraft(items[2], reason: " Wrong address ")
        let rejected = try decode(InboxAnswer.self, try last(world))
        #expect(rejected.action == .reject)
        #expect(rejected.reason == "Wrong address")
        #expect(rejected.stepUp == nil)
        #expect(flow.items.isEmpty)
    }

    // MARK: - Secrets

    @Test("A secret goes straight to the vault with a proof over its value, and is never queued")
    func secrets() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [secret()]
        let flow = makeFlow(world)
        await flow.load()

        let saved = await flow.saveSecret(flow.items[0], value: " ghp_test1234 ", prompt: "Save the token")
        #expect(saved == nil)
        let answer = try decode(InboxAnswer.self, try last(world))
        #expect(answer.action == .save)
        // As typed, spaces included: a token's spaces may be its own.
        #expect(answer.value == " ghp_test1234 ")
        let spki = try world.provider.publicKeySpki()
        #expect(StepUpVerifier.verify(try #require(answer.stepUp), against: try StepUpChallenge.secret(deviceId: deviceId, itemId: "secret:TOKEN", value: " ghp_test1234 "), publicKeySpki: spki))
        #expect(!StepUpVerifier.verify(try #require(answer.stepUp), against: try StepUpChallenge.secret(deviceId: deviceId, itemId: "secret:TOKEN", value: "ghp_test1234"), publicKeySpki: spki))
        #expect(try offline(world).pendingOutboundActions().isEmpty)
        #expect(flow.items.isEmpty)
        #expect(try last(world).path == "/api/v1/inbox/secret%3ATOKEN/answer")
    }

    @Test("With no line to the server, a secret is not kept anywhere: the person is told, and nothing is queued")
    func secretOffline() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [secret()]
        let flow = makeFlow(world)
        await flow.load()
        world.server.down = true

        let saved = await flow.saveSecret(flow.items[0], value: "ghp_test1234", prompt: "Save the token")
        #expect(saved == .offline)
        #expect(flow.lastAnswerProblem?.problem == .offline)
        #expect(flow.queued == 0)
        #expect(try offline(world).pendingOutboundActions().isEmpty)
        #expect(flow.items.count == 1, "still to be saved")
        // What is written down does not hold it: not the list's own cache, read back as the
        // next launch would read it, nor any file the cache keeps.
        let cached = try JSONEncoder().encode(flow.cachedItems())
        #expect(!String(decoding: cached, as: UTF8.self).contains("ghp_test1234"))
        for file in try FileManager.default.subpathsOfDirectory(atPath: world.root.path) where file.hasSuffix("sqlite") {
            let data = try Data(contentsOf: world.root.appendingPathComponent(file))
            #expect(!String(decoding: data, as: UTF8.self).contains("ghp_test1234"))
        }
    }

    // MARK: - The queue

    @Test("With no line, an answer that is not a secret waits in the queue and goes with the next load under its own key")
    func queuedUntilLater() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval(stepUp: true), question()]
        let flow = makeFlow(world)
        await flow.load()
        let spki = try world.provider.publicKeySpki()

        // The proof is made while the person is there; the answer leaves when the line is back.
        world.server.down = true
        await flow.allow(flow.items[0], scope: .once, prompt: "Allow git push")
        #expect(flow.items.map(\.id) == ["question:q-1"], "answered on this phone")
        #expect(flow.queued == 1)
        let waiting = try #require(try offline(world).pendingOutboundActions().first)
        #expect(waiting.path == "/api/v1/approvals/ap-1")
        let queued = try JSONDecoder().decode(ApprovalDecision.self, from: Data(waiting.payloadJSON.utf8))
        #expect(StepUpVerifier.verify(try #require(queued.stepUp), against: try StepUpChallenge.approval(deviceId: deviceId, approvalId: "ap-1", scope: .once), publicKeySpki: spki))
        #expect(world.store.topLevelNeedsYouProjection().first?.needsYouCount == 1)

        world.server.down = false
        world.server.inbox = [question()]
        await flow.load()
        let sent = try #require(world.server.requests.last { $0.method == "POST" })
        #expect(sent.idempotencyKey == waiting.idempotencyKey, "the key it was made with")
        #expect(try decode(ApprovalDecision.self, sent) == queued)
        #expect(flow.queued == 0)
        #expect(try offline(world).pendingOutboundActions().isEmpty)
        #expect(world.server.requests.last?.method == "GET", "the list is read after what waited went")
    }

    @Test("A refusal keeps the item and drops the answer; a failure on the server's side keeps it waiting")
    func refusals() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [question(), question(id: "question:q-2")]
        let flow = makeFlow(world)
        await flow.load()
        let items = flow.items

        world.server.status = 403
        world.server.refusal = "api-role-needed"
        let refused = await flow.answer(items[0], with: "Staging")
        #expect(refused == .refused(code: "api-role-needed", message: "refused for the test", status: 403), "said to the one who answered")
        #expect(flow.lastAnswerProblem?.problem == refused)
        #expect(flow.items.count == 2, "still to be answered, or handled on the page")
        #expect(flow.queued == 0, "not tried again: the server will not take it")
        #expect(flow.lastOutcome == nil)

        world.server.status = 503
        world.server.refusal = "api-unavailable"
        let kept = await flow.answer(items[1], with: "Staging")
        #expect(kept == nil, "taken, or kept to go: nothing for the person to do")
        #expect(flow.items.map(\.id) == ["question:q-1"], "answered on this phone")
        #expect(flow.queued == 1, "the server may take it later")
    }

    @Test("An answer the server failed to take leaves the list and stays off it while it waits, though the server still lists it")
    func queuedAnswerIsNotRepeated() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [question()]
        world.server.nextCursor = "page-2"
        world.server.more = [question(), question(id: "question:q-2")]
        world.server.refusalForAnswers = (503, "api-unavailable")
        let flow = makeFlow(world)
        await flow.load()
        #expect(flow.nextCursor == "page-2")

        await flow.answer(flow.items[0], with: "Staging")
        let waiting = try #require(try offline(world).pendingOutboundActions().first)
        #expect(waiting.kind == "question_answer|question:q-1", "the item travels with the answer")

        // The list is read again while the server still lists what was answered here.
        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.items.isEmpty, "not to be answered twice")
        #expect(answers(world).count == 2, "tried again on the load, under its own key")
        #expect(answers(world).last?.idempotencyKey == waiting.idempotencyKey)
        #expect(flow.queued == 1)
        await flow.loadMore()
        #expect(flow.items.map(\.id) == ["question:q-2"], "the next page neither")

        // The server takes it at last: the list is the server's again.
        world.server.refusalForAnswers = nil
        world.server.inbox = []
        world.server.more = [question(id: "question:q-3")]
        await flow.load()
        #expect(flow.queued == 0)
        #expect(try offline(world).pendingOutboundActions().isEmpty)
        await flow.loadMore()
        #expect(flow.items.map(\.id) == ["question:q-3"])
    }

    @Test("Transient refusals keep the original decision and key until recovery", arguments: [408, 425, 429, 503])
    func transientReplay(status: Int) async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval(stepUp: false)]
        let flow = makeFlow(world)
        await flow.load()
        world.server.refusalForAnswers = (status, "api-unavailable")
        let problem = await flow.allow(flow.items[0], scope: .once, prompt: "Allow")
        #expect(problem == nil)
        let first = try #require(try offline(world).pendingOutboundActions().first)
        await flow.flushQueued()
        #expect(flow.queued == 1)
        world.server.refusalForAnswers = nil
        world.server.inbox = []
        await flow.load()
        let posts = world.server.requests.filter { $0.method == "POST" }
        #expect(posts.count == 3)
        #expect(posts.allSatisfy { $0.idempotencyKey == first.idempotencyKey && $0.body == Data(first.payloadJSON.utf8) })
        #expect(flow.queued == 0)
        #expect(flow.lastAnswerProblem == nil)
    }

    @Test("A stale foreground task cannot flush a new sign-in, and two refreshes share one send")
    func foregroundRecovery() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let current = try #require(try world.store.currentConnection(byId: "org-acme"))
        let previous = InstallationConnection(
            id: current.id, connId: "previous", kind: .organisation,
            displayName: "Acme", serverOriginOrRelayURL: "https://box.example.net"
        )
        let offlineFlow = makeFlow(world, online: false)
        await offlineFlow.answer(question(), with: "Staging")
        let flow = makeFlow(world)
        await flow.retryWaiting(for: previous)
        #expect(world.server.requests.isEmpty)
        let gate = Gate()
        world.server.holdNextAnswer = gate
        let started = Gate()
        world.server.answerStarted = started
        let retry = Task { await flow.retryWaiting(for: current) }
        await started.wait()
        #expect(world.server.requests.count == 1)
        await flow.flushQueued()
        await gate.release()
        await retry.value
        #expect(world.server.requests.count == 1)
        #expect(try offline(world).pendingOutboundActions().isEmpty)
    }

    @Test("Only a confirmed missing request retires the card and its cached count")
    func confirmedGone() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [question(), question(id: "question:q-2")]
        let flow = makeFlow(world)
        await flow.load()
        let item = flow.items[0]
        world.server.refusalForAnswers = (404, "missing-route")
        _ = await flow.answer(item, with: "Staging")
        #expect(flow.items.count == 2)
        world.server.refusalForAnswers = (404, "api-not-found")
        let problem = await flow.answer(item, with: "Staging")
        #expect(problem != nil)
        #expect(flow.items.map(\.id) == ["question:q-2"])
        #expect(flow.cachedItems().map(\.id) == ["question:q-2"])
        #expect(world.store.topLevelNeedsYouProjection().first?.needsYouCount == 1)
        #expect(flow.queued == 0)
        world.server.inbox = [question(id: "question:q-2")]
        await flow.load()
        #expect(flow.lastAnswerProblem == nil)
    }

    @Test("Being asked to come back later is not a refusal for good: the answer waits and is taken in the end")
    func rateLimited() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [question()]
        world.server.refusalForAnswers = (429, "api-rate-limited")
        let flow = makeFlow(world)
        await flow.load()

        let later = await flow.answer(flow.items[0], with: "Staging")
        #expect(later == nil, "kept to go")
        #expect(flow.queued == 1)
        #expect(try offline(world).pendingOutboundActions().count == 1)
        await flow.flushQueued()
        #expect(flow.queued == 1, "still waiting: the server asked to be asked again later")
        #expect(flow.lastAnswerProblem == nil)

        // Refused for good at last, on a later flush: the answer is dropped, and said for its item.
        world.server.refusalForAnswers = (403, "api-not-yours")
        await flow.flushQueued()
        #expect(flow.queued == 0)
        #expect(try offline(world).pendingOutboundActions().isEmpty)
        #expect(flow.lastAnswerProblem == InboxFlow.AnswerProblem(itemId: "question:q-1", problem: .refused(code: "api-not-yours", message: "refused for the test", status: 403)))
    }

    @Test("A kind this app was not built with is not answered, whatever actions it lists; a secret of one neither")
    func unknownKindWithActions() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let odd = InboxItem(
            id: "new:2", kind: .other("handover"), title: "A handover", detail: "Who takes over?",
            decision: true, actions: [.known(.answer), .known(.save), .known(.dismiss)], stepUpRequired: false,
            secret: InboxSecret(name: "TOKEN", description: "For the handover")
        )
        world.server.inbox = [odd]
        let flow = makeFlow(world)
        await flow.load()

        let answered = await flow.answer(flow.items[0], with: "Yes")
        #expect(answered == .notAllowedHere)
        let saved = await flow.saveSecret(flow.items[0], value: "a value", prompt: "Save the token")
        #expect(saved == .notAllowedHere, "no proof, no prompt: nothing of it is made")
        let dismissed = await flow.dismissSecret(flow.items[0])
        #expect(dismissed == .notAllowedHere)
        #expect(flow.items.count == 1)
        #expect(flow.answering == nil)
        #expect(answers(world).isEmpty)
        #expect(try offline(world).pendingOutboundActions().isEmpty)
    }

    @Test("One answer at a time: one made meanwhile is not sent, and says so")
    func oneAtATime() async throws {
        let gate = Gate()
        let world = try makeWorld(gate: { _ in await gate.wait() })
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval(id: "ap-1", stepUp: true), approval(id: "ap-2")]
        let flow = makeFlow(world)
        await flow.load()
        let items = flow.items

        let first = Task { await flow.allow(items[0], scope: .once, prompt: "Allow git push") }
        await until { flow.answering == items[0].id }
        #expect(flow.answering == items[0].id, "at its prompt")
        let meanwhile = await flow.deny(items[1], reason: "Not today")
        #expect(meanwhile == .busy)
        #expect(flow.lastAnswerProblem == InboxFlow.AnswerProblem(itemId: items[1].id, problem: .busy))
        #expect(answers(world).isEmpty, "the second was not made")

        await gate.release()
        let taken = await first.value
        #expect(taken == nil)
        #expect(flow.answering == nil)
        #expect(answers(world).map(\.path) == ["/api/v1/approvals/ap-1"])
        #expect(flow.items.map(\.id) == ["approval:ap-2"])
    }

    @Test("Only this list's own answers go with it: what another flow keeps waiting stays")
    func onlyItsOwnAnswers() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [question()]
        let flow = makeFlow(world)
        await flow.load()
        try offline(world).enqueueOutboundAction(OutboundActionDraft(
            idempotencyKey: "key-message", clientMessageId: "m-1", kind: "message",
            path: "/api/v1/conversations/c-1/messages", payloadJSON: "{}", enqueuedAtEpochMillis: 1
        ))

        world.server.down = true
        await flow.answer(flow.items[0], with: "Staging")
        #expect(flow.queued == 1, "the message is not this list's to count")
        world.server.down = false
        world.server.refusalForAnswers = (503, "api-unavailable")
        await flow.flushQueued()
        #expect(answers(world).count == 2, "the answer, then once more under its key; the message never")
        #expect(answers(world).allSatisfy { $0.path == "/api/v1/inbox/question%3Aq-1/answer" }, "the message was left for its own flow")
        #expect(answers(world).dropFirst().allSatisfy { $0.idempotencyKey == answers(world).first?.idempotencyKey })
        #expect(Set(try offline(world).pendingOutboundActions().map(\.kind)) == ["message", "question_answer|question:q-1"])
        #expect(flow.queued == 1)
    }

    @Test("A proof the server does not recognise reports stepUpRejected (separate from local biometry change) and drops the queued retry")
    func stepUpRejectedOnTheServer() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [approval(stepUp: true)]
        let flow = makeFlow(world)
        await flow.load()

        world.server.refusalForAnswers = (403, "step-up-invalid")
        let refused = await flow.allow(flow.items[0], scope: .once, prompt: "Allow git push")
        #expect(refused == .stepUpRejected)
        #expect(flow.items.count == 1)
        #expect(flow.queued == 0, "not tried again with a key the server will refuse")
    }

    // MARK: - Work and the unknown

    @Test("Work is decided with the server's words, put off until tomorrow when no time is given")
    func work() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [self.work()]
        let now = Date(timeIntervalSince1970: 1_795_856_400)
        let flow = makeFlow(world, now: now)
        await flow.load()

        await flow.decideWork(flow.items[0], .putOff, note: "After the holiday")
        let decision = try decode(WorkDecision.self, try last(world))
        #expect(decision.decision == .known(.putOff))
        #expect(decision.until == InboxFlow.timestamp(now.addingTimeInterval(24 * 60 * 60)))
        #expect(decision.note == "After the holiday")
        #expect(try last(world).path == "/api/v1/work/w-1/decisions")
        #expect(flow.items.isEmpty)

        world.server.inbox = [self.work()]
        await flow.load()
        await flow.decideWork(flow.items[0], .keepOpen)
        #expect(try decode(WorkDecision.self, try last(world)).until == nil)
    }

    @Test("A kind this app was not built with is listed, and nothing is done with it here")
    func unknownKind() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.inbox = [InboxItem(
            id: "new:1", kind: .other("handover"), title: "A handover", detail: "Someone else takes over",
            decision: true, actions: [], stepUpRequired: false
        )]
        let flow = makeFlow(world)
        await flow.load()
        #expect(flow.items.first?.kind == .other("handover"))
        await flow.answer(flow.items[0], with: "Yes")
        #expect(flow.lastAnswerProblem?.problem == .notAllowedHere)
        #expect(world.server.requests.filter { $0.method == "POST" }.isEmpty)
    }
}
