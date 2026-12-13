import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxPush
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// A button tapped under a "needs you" banner, answered without the app (`INV-2699`): on the list as
/// it is read now, never on what was kept from before; under the persisted `Idempotency-Key` it was
/// first given; bounded by a deadline; and never silently when anything goes wrong.
@Suite("A banner's button, answered without the app", .timeLimit(.minutes(2)))
@MainActor
struct NeedsYouActionRunnerTests {
    /// The installation, as the tests script it: what waits, and how it answers the list and an approval.
    private final class Server: APITransport, @unchecked Sendable {
        enum List { case page, notSent, refused(Int, String), held }
        enum Answer { case taken, notSent, refused(Int, String) }

        private let lock = NSLock()
        private var log: [TransportRequest] = []
        private var readStarted = false
        private var readStartedWaiter: CheckedContinuation<Void, Never>?
        private var readHold: CheckedContinuation<Void, Never>?
        private var readReleased = false
        var items: [InboxItem] = []
        var nextCursor: String? = nil
        var listAnswers: List = .page
        var approvalsAreAnswered: Answer = .taken

        var approvals: [TransportRequest] { lock.withLock { log.filter { $0.method == "POST" } } }
        var reads: [TransportRequest] { lock.withLock { log.filter { $0.method == "GET" } } }

        func waitUntilReadStarted() async {
            await withCheckedContinuation { continuation in
                let already = lock.withLock { () -> Bool in
                    if readStarted { return true }
                    readStartedWaiter = continuation
                    return false
                }
                if already { continuation.resume() }
            }
        }

        private func markReadStarted() {
            let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
                readStarted = true
                let w = readStartedWaiter
                readStartedWaiter = nil
                return w
            }
            waiter?.resume()
        }

        func releaseRead() {
            let continuation: CheckedContinuation<Void, Never>? = lock.withLock {
                readReleased = true
                let held = readHold
                readHold = nil
                return held
            }
            continuation?.resume()
        }

        private func waitForReadRelease() async {
            await withCheckedContinuation { continuation in
                let resumeNow = lock.withLock { () -> Bool in
                    if readReleased { return true }
                    readHold = continuation
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }

        func send(_ request: TransportRequest) async throws -> TransportResponse {
            lock.withLock { log.append(request) }
            if request.method == "GET" {
                switch listAnswers {
                case .page:
                    return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(InboxPage(items: items, nextCursor: nextCursor)))
                case .notSent: throw URLError(.notConnectedToInternet)
                case .refused(let status, let code): return try refused(status, code)
                case .held:
                    // Uninterruptible wait: returns a ready page only when the test releases it,
                    // proving cancellation after the deadline stops any follow-on answer/enqueue.
                    markReadStarted()
                    await waitForReadRelease()
                    return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(InboxPage(items: items, nextCursor: nil)))
                }
            }
            switch approvalsAreAnswered {
            case .taken:
                return TransportResponse(
                    statusCode: 200,
                    body: try JSONEncoder().encode(DecisionAck(id: "approval:7", outcome: .known(.allowed), at: "2026-12-13T10:00:00Z"))
                )
            case .notSent: throw URLError(.notConnectedToInternet)
            case .refused(let status, let code): return try refused(status, code)
            }
        }

        private func refused(_ status: Int, _ code: String) throws -> TransportResponse {
            TransportResponse(statusCode: status, body: try JSONSerialization.data(withJSONObject: [
                "code": code, "error": "refused for the test", "requestId": "r-1"
            ]))
        }
    }

    private struct World {
        let server: Server
        let store: InstallationStore
        let root: URL
        let connection: InstallationConnection
        let flow: InboxFlow
    }

    private let delivered = Date(timeIntervalSince1970: 1_794_000_000)

    private static let testCopy = NeedsYouActionCopy(
        noLongerWaits: "This one no longer needs you.",
        needsVerifying: "This now needs verifying.",
        unlockToConfirm: "Unlock LumenBox to confirm.",
        allowCannotReach: { "Could not allow: cannot reach \($0)" },
        denyCannotReach: { "Could not refuse: cannot reach \($0)" },
        allowKeptToGo: { "Could not allow: \($0) unreachable, kept to send" },
        denyKeptToGo: { "Could not refuse: \($0) unreachable, kept to send" },
        allowSignInAgain: "Could not allow: sign in again",
        denySignInAgain: "Could not refuse: sign in again",
        allowExpired: "Could not allow: this one expired",
        denyExpired: "Could not refuse: this one expired",
        allowFailed: "Could not allow: open LumenBox to try again",
        denyFailed: "Could not refuse: open LumenBox to try again",
        openToHandle: "Open LumenBox to handle it."
    )

    @Test("Allowed once without the app: the list is read first, then the approval is answered once under a key, and the dock receipt is recorded")
    func allowedOnce() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.items = [approval()]

        #expect(await run(.allowOnce, in: world) == .allowed)
        #expect(world.server.reads.map(\.path) == ["/api/v1/inbox"], "read before anything is answered")
        #expect(world.server.approvals.count == 1)
        #expect(world.server.approvals.first?.idempotencyKey?.isEmpty == false, "under a key, so a repeat is not taken twice")
        #expect(world.flow.items.isEmpty, "and it no longer waits here")
        #expect(world.flow.lastBannerReceipt?.item.id == "approval:7")
        #expect(world.flow.lastBannerReceipt?.answer == .allowed(.once))
        #expect(world.flow.lastBannerReceipt?.yetToGo == false)
    }

    @Test("Refused without the app, recording the dock receipt")
    func refused() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.items = [approval()]

        #expect(await run(.deny, in: world) == .refused)
        #expect(world.server.approvals.count == 1)
        #expect(world.flow.items.isEmpty)
        #expect(world.flow.lastBannerReceipt?.answer == .refused)
    }

    @Test("Answered, or run out, since the banner arrived: nothing is answered, and it is said that it no longer waits")
    func noLongerWaits() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.items = []

        #expect(await run(.allowOnce, in: world) == .noLongerWaits)
        #expect(world.server.approvals.isEmpty, "nothing is sent for an item that is gone")
    }

    @Test("Item absent from page 1 while another page remains unread: reported unreadable, never falsely gone")
    func incompletePaginationIsUnreadableNotGone() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.items = []
        world.server.nextCursor = "page-2"

        #expect(await run(.allowOnce, in: world) == .unreadable(.offline))
        #expect(world.server.approvals.isEmpty)
        #expect(world.flow.lastAnswerProblem == InboxFlow.AnswerProblem(itemId: "approval:7", problem: .offline))
    }

    @Test("No longer offering it, or come to need a proof (locally or from the server): nothing is answered, and the item is left for the app")
    func leftForTheApp() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.items = [approval(actions: [.deny])]
        #expect(await run(.allowOnce, in: world) == .needsTheApp)

        world.server.items = [approval(stepUp: true)]
        #expect(await run(.allowOnce, in: world) == .needsTheApp)
        #expect(await run(.deny, in: world) == .needsTheApp)

        world.server.items = [approval(actions: [.allow])]
        #expect(await run(.deny, in: world) == .needsTheApp)
        #expect(world.server.approvals.isEmpty)

        // Server upgraded the item to step-up between GET /inbox and POST /approvals.
        world.server.items = [approval()]
        world.server.approvalsAreAnswered = .refused(403, "step-up-required")
        #expect(await run(.allowOnce, in: world) == .needsTheApp)
    }

    @Test("App lock on: nothing is asked of the server or prepared in the background; left for the app")
    func appLockedDecidesNothing() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.items = [approval()]
        var prepared = false

        let outcome = await run(.allowOnce, in: world, appLocked: true, prepare: { prepared = true })
        #expect(outcome == .needsTheApp)
        #expect(!prepared, "prepare does not even run behind App Lock")
        #expect(world.server.reads.isEmpty)
        #expect(world.server.approvals.isEmpty)
    }

    @Test("Cannot be reached: nothing is decided — not on a list kept from before — and the problem is recorded for the dock card")
    func unreachableDecidesNothing() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.items = [approval()]
        await world.flow.load()
        #expect(world.flow.items.count == 1, "read once, while it could be reached")

        world.server.listAnswers = .notSent
        #expect(await run(.allowOnce, in: world) == .unreadable(.offline))
        #expect(world.server.approvals.isEmpty, "what was kept from before decides nothing")
        #expect(world.flow.readOnLatestLoading == false)
        #expect(world.flow.lastReadProblem == .offline)
        #expect(world.flow.lastAnswerProblem == InboxFlow.AnswerProblem(itemId: "approval:7", problem: .offline))
    }

    @Test("Refused the list: nothing is decided, and the refusal is recorded for the dock card")
    func refusedDecidesNothing() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.items = [approval()]
        world.server.listAnswers = .refused(401, "access-removed")

        let outcome = await run(.allowOnce, in: world)
        #expect(outcome == .unreadable(.accessRemoved))
        #expect(world.server.approvals.isEmpty)
        #expect(world.flow.lastAnswerProblem == InboxFlow.AnswerProblem(itemId: "approval:7", problem: .accessRemoved))
    }

    @Test("Exceeding the background deadline ends in a visible timeout failure and never enqueues a decision if the read completes late")
    func timeoutIsVisibleFailure() async throws {
        // 1. Real deadline expiry records the offline problem and returns .timedOut.
        let expiring = try makeWorld()
        defer {
            expiring.server.releaseRead()
            try? FileManager.default.removeItem(at: expiring.root)
        }
        expiring.server.items = [approval()]
        expiring.server.listAnswers = .held
        let timedOut = await run(.allowOnce, in: expiring, timeout: .milliseconds(30))
        #expect(timedOut == .timedOut)
        #expect(!timedOut.goesUnsaid)
        #expect(expiring.flow.lastAnswerProblem == InboxFlow.AnswerProblem(itemId: "approval:7", problem: .offline))

        // 2. Deterministically cancel while GET /inbox is in flight, then release GET /inbox to
        // return a ready page: the cancelled operation must not proceed to answer or enqueue.
        let world = try makeWorld()
        defer {
            world.server.releaseRead()
            try? FileManager.default.removeItem(at: world.root)
        }
        world.server.items = [approval()]
        world.server.listAnswers = .held
        world.server.approvalsAreAnswered = .notSent

        let running = Task { @MainActor in
            await run(.allowOnce, in: world, timeout: .seconds(10))
        }
        await world.server.waitUntilReadStarted()
        running.cancel()
        let outcome = await running.value
        #expect(outcome == .timedOut)
        #expect(world.server.reads.count == 1, "GET /inbox was in flight when cancelled")
        #expect(world.flow.lastAnswerProblem == InboxFlow.AnswerProblem(itemId: "approval:7", problem: .offline))

        world.server.releaseRead()
        for _ in 0..<20 {
            await Task.yield()
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(world.server.approvals.isEmpty, "a timed-out action must not post after deadline")
        #expect(world.flow.queued == 0, "a timed-out action must not enqueue a decision after deadline")
    }

    @Test("A cancelled InboxFlow.allow call never enqueues a decision into the outbound queue")
    func cancelledAllowNeverEnqueues() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let item = approval()
        world.server.items = [item]
        world.server.approvalsAreAnswered = .notSent
        await world.flow.load()

        let task = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await world.flow.allow(item, scope: .once, prompt: "Allow this action")
        }
        let problem = await task.value
        #expect(problem == .offline)
        #expect(world.server.approvals.isEmpty)
        #expect(world.flow.queued == 0)
    }

    @Test("A successful fresh reload clears a recovered read failure, while preserving an answer refusal on the same item")
    func reloadClearsRecoveredReadFailureOnly() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.items = [approval()]
        world.server.listAnswers = .notSent
        #expect(await run(.allowOnce, in: world) == .unreadable(.offline))
        #expect(world.flow.lastAnswerProblem == InboxFlow.AnswerProblem(itemId: "approval:7", problem: .offline))

        // Tapping "Try again" reloads cleanly: the stale read error clears even though the item remains.
        world.server.listAnswers = .page
        await world.flow.load()
        #expect(world.flow.items.count == 1)
        #expect(world.flow.lastAnswerProblem == nil)

        // By contrast, a real server refusal on the item stays visible across a reload while the item remains.
        world.server.approvalsAreAnswered = .refused(409, "conflict")
        let refused = await run(.allowOnce, in: world)
        guard case .refusedByServer = refused else {
            Issue.record("expected refusedByServer, got \(refused)")
            return
        }
        #expect(world.flow.lastAnswerProblem != nil)
        await world.flow.load()
        #expect(world.flow.lastAnswerProblem != nil, "server refusal stays visible until answered again or item leaves")
    }

    @Test("Signed in again since the banner was delivered: nothing is asked of the installation at all")
    func anotherSignIn() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.items = [approval()]
        var sessions = PushSessionLedger()
        sessions.note([world.connection], now: delivered)
        let signedInAgain = InstallationConnection(
            id: world.connection.id, connId: world.connection.connId, kind: .organisation,
            displayName: "Acme", serverOriginOrRelayURL: "https://box.example.net"
        )
        sessions.note([signedInAgain], now: delivered.addingTimeInterval(3_600))

        #expect(await run(.allowOnce, in: world, connection: signedInAgain, sessions: sessions) == .notThisSignIn)
        #expect(world.server.reads.isEmpty, "not even the list")
    }

    @Test("Not sent: allowed once and kept to go, and what goes later goes under the same persisted key")
    func keptToGoUnderItsKey() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.items = [approval()]
        world.server.approvalsAreAnswered = .notSent

        #expect(await run(.allowOnce, in: world) == .keptToGo)
        #expect(world.flow.lastAnswerWaits)
        #expect(world.flow.queued == 1)
        #expect(world.flow.lastBannerReceipt?.item.id == "approval:7")
        #expect(world.flow.lastBannerReceipt?.yetToGo == true, "pending receipt says not sent yet")
        let first = try #require(world.server.approvals.first?.idempotencyKey)

        // The installation is reached again: the same answer goes again, under the same key.
        world.server.approvalsAreAnswered = .taken
        await world.flow.flushQueued()
        let keys = world.server.approvals.map(\.idempotencyKey)
        #expect(keys == [first, first], "a repeat under one key is not taken twice")
        #expect(world.flow.queued == 0)
    }

    @Test("Refused by the installation: the refusal is the outcome, and nothing is kept to go")
    func refusedByTheInstallation() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.items = [approval()]
        world.server.approvalsAreAnswered = .refused(409, "conflict")

        let outcome = await run(.allowOnce, in: world)
        guard case .refusedByServer(let problem) = outcome else {
            Issue.record("the refusal is the outcome, not \(outcome)")
            return
        }
        #expect(InstallationProblem.isFinal(problem))
        #expect(world.flow.queued == 0)
        #expect(world.flow.lastAnswerWaits == false)
    }

    @Test("What goes unsaid: only an answer that was taken, or a banner of another sign-in's")
    func whatGoesUnsaid() {
        #expect(NeedsYouActionOutcome.allowed.goesUnsaid)
        #expect(NeedsYouActionOutcome.refused.goesUnsaid)
        #expect(NeedsYouActionOutcome.notThisSignIn.goesUnsaid)
        #expect(!NeedsYouActionOutcome.keptToGo.goesUnsaid, "kept to go is not taken: it is said")
        #expect(!NeedsYouActionOutcome.noLongerWaits.goesUnsaid)
        #expect(!NeedsYouActionOutcome.needsTheApp.goesUnsaid)
        #expect(!NeedsYouActionOutcome.timedOut.goesUnsaid)
        #expect(!NeedsYouActionOutcome.unreadable(.offline).goesUnsaid)
        #expect(!NeedsYouActionOutcome.refusedByServer(.refused(code: "conflict", message: "", status: 409)).goesUnsaid)
    }

    @Test("Replacement failure notices say what failed and why, carry no buttons, and route back to the item's conversation dock")
    func replacementNoticesAndRouting() throws {
        let ref = WakeNotificationReference(connId: "conn-acme", seq: 7, itemId: "approval:7", kind: "approval")
        func make(
            _ outcome: NeedsYouActionOutcome,
            action: NeedsYouQuickAction = .allowOnce,
            bannerTitle: String = "Allow Iris to run shell",
            appLocked: Bool = false
        ) -> NeedsYouActionNotice? {
            NeedsYouActionNotice.make(
                outcome: outcome, action: action, installationName: "Studio Mac",
                bannerTitle: bannerTitle, reference: ref, appLocked: appLocked, copy: Self.testCopy
            )
        }

        // Silent outcomes never post a replacement notification.
        #expect(make(.allowed) == nil)
        #expect(make(.refused, action: .deny) == nil)
        #expect(make(.notThisSignIn) == nil)

        // Gone / changed / locked.
        let gone = try #require(make(.noLongerWaits))
        #expect(gone.title == "This one no longer needs you.")
        #expect(gone.body == "Allow Iris to run shell")
        #expect(gone.category == nil)

        #expect(make(.needsTheApp)?.title == "This now needs verifying.")
        #expect(make(.needsTheApp, appLocked: true)?.title == "Unlock LumenBox to confirm.")

        // Offline / timeout / queued.
        #expect(make(.unreadable(.offline))?.title == "Could not allow: cannot reach Studio Mac")
        #expect(make(.unreadable(.offline), action: .deny)?.title == "Could not refuse: cannot reach Studio Mac")
        #expect(make(.timedOut)?.title == "Could not allow: cannot reach Studio Mac")
        #expect(make(.timedOut, action: .deny)?.title == "Could not refuse: cannot reach Studio Mac")
        #expect(make(.keptToGo)?.title == "Could not allow: Studio Mac unreachable, kept to send")
        #expect(make(.keptToGo, action: .deny)?.title == "Could not refuse: Studio Mac unreachable, kept to send")

        // Auth / expired / other server refusal.
        #expect(make(.unreadable(.notSignedIn))?.title == "Could not allow: sign in again")
        #expect(make(.unreadable(.accessRemoved))?.title == "Could not allow: sign in again")
        #expect(make(.unreadable(.refused(code: "api-credential-expired", message: "", status: 401)))?.title == "Could not allow: sign in again")
        #expect(make(.unreadable(.notSignedIn), action: .deny)?.title == "Could not refuse: sign in again")
        #expect(make(.refusedByServer(.refused(code: "api-not-found", message: "", status: 404)))?.title == "Could not allow: this one expired")
        #expect(make(.refusedByServer(.refused(code: "gone", message: "", status: 410)), action: .deny)?.title == "Could not refuse: this one expired")
        #expect(make(.refusedByServer(.refused(code: "conflict", message: "", status: 409)))?.title == "Could not allow: open LumenBox to try again")
        #expect(make(.refusedByServer(.refused(code: "conflict", message: "", status: 409)), action: .deny)?.title == "Could not refuse: open LumenBox to try again")

        // Fallback body when the original banner had no item-specific title.
        #expect(make(.timedOut, bannerTitle: "")?.body == "Open LumenBox to handle it.")
        #expect(make(.timedOut, bannerTitle: WakeNotificationResolver.fallbackTitle)?.body == "Open LumenBox to handle it.")

        // Tapping the failure notice routes straight to the conversation's dock card for this item.
        let offlineNotice = try #require(make(.unreadable(.offline)))
        let connection = InstallationConnection(
            id: "org-acme", connId: "conn-acme", kind: .organisation,
            displayName: "Studio Mac", serverOriginOrRelayURL: "https://box.example.net"
        )
        let conversation = Conversation(
            id: "conv-iris", agentId: "iris", agentName: "Iris",
            kind: .known(.main), title: "Iris", running: false, canWrite: true
        )
        let destination = PushNotificationRouting.route(
            offlineNotice.reference,
            connection: connection,
            deliveredAt: delivered,
            sessions: PushSessionLedger(),
            conversations: [conversation],
            inbox: .read([approval(agentId: "iris")])
        )
        #expect(destination == .conversation(installationId: "org-acme", conversationId: "conv-iris", itemId: "approval:7"))
    }

    // MARK: - What the tests are made of

    private func run(
        _ action: NeedsYouQuickAction,
        in world: World,
        connection: InstallationConnection? = nil,
        sessions: PushSessionLedger = PushSessionLedger(),
        appLocked: Bool = false,
        timeout: Duration? = nil,
        prepare: (@MainActor () async -> Void)? = nil
    ) async -> NeedsYouActionOutcome {
        await NeedsYouActionRunner.run(
            action, itemId: "approval:7", connection: connection ?? world.connection, deliveredAt: delivered,
            sessions: sessions, appLocked: appLocked, timeout: timeout, inbox: world.flow,
            prepare: prepare
        ) { item in
            switch action {
            case .deny: await world.flow.deny(item, reason: nil)
            case .allowOnce, .verify: await world.flow.allow(item, scope: .once, prompt: "Allow this action")
            }
        }
    }

    private func approval(
        actions: [InboxAction] = [.allow, .deny],
        stepUp: Bool = false,
        agentId: String? = "iris"
    ) -> InboxItem {
        InboxItem(
            id: "approval:7",
            kind: .known(.approval),
            title: "Allow the shell?",
            detail: "rm -rf build",
            decision: true,
            actions: actions.map { .known($0) },
            stepUpRequired: stepUp,
            agentId: agentId,
            approval: InboxApproval(
                id: "approval:7", description: "rm -rf build", scopes: [.known(.once)], requestedAt: "2026-12-13T10:00:00Z"
            )
        )
    }

    private func makeWorld() throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        let connection = InstallationConnection(
            id: "org-acme", connId: "conn-acme", kind: .organisation,
            displayName: "Acme", serverOriginOrRelayURL: "https://box.example.net"
        )
        try store.addConnection(connection)
        let server = Server()
        let flow = InboxFlow(
            connectionId: "org-acme", store: store, transportProvider: { server as any APITransport },
            deviceId: { "dev_phone" }, signer: nil
        )
        return World(server: server, store: store, root: root, connection: connection, flow: flow)
    }
}
