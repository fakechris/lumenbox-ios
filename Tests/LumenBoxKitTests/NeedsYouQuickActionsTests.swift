import Foundation
import LumenBoxAuth
import LumenBoxContract
import LumenBoxPush
import LumenBoxStorage
import LumenBoxTransport
import Testing

/// The buttons under a "needs you" banner (`INV-2283`, `INV-2699`): which item gets which, that
/// every one asks for the device to be unlocked, that allowing once and refusing run without
/// opening the app while verifying opens it, that sensitive text never enters a notification, that
/// app lock hides banner buttons, and that interruption levels follow quiet hours and urgency.
@Suite("A banner's quick actions", .timeLimit(.minutes(2)))
struct NeedsYouQuickActionsTests {
    @Test("A tool approval that may be allowed and refused offers both; one that may only be allowed, or only refused, offers that alone")
    func anApprovalOffersWhatItOffers() {
        #expect(NeedsYouNotificationCategory.of(kind: .known(.approval), actions: ["allow", "deny"], stepUpRequired: false) == .allowOnceAndDeny)
        #expect(NeedsYouNotificationCategory.of(kind: .known(.approval), actions: ["deny", "allow", "edit"], stepUpRequired: nil) == .allowOnceAndDeny)
        #expect(NeedsYouNotificationCategory.of(kind: .known(.approval), actions: ["allow"], stepUpRequired: false) == .allowOnce)
        #expect(NeedsYouNotificationCategory.of(kind: .known(.approval), actions: ["deny"], stepUpRequired: false) == .deny)
    }

    @Test("A tool approval that needs a proof first offers only to open it and verify: nothing is allowed from the banner")
    func oneNeedingAProofOnlyOpens() {
        #expect(NeedsYouNotificationCategory.of(kind: .known(.approval), actions: ["allow", "deny"], stepUpRequired: true) == .verify)
        #expect(NeedsYouNotificationCategory.of(kind: .known(.approval), actions: nil, stepUpRequired: true) == .verify)
        #expect(NeedsYouNotificationCategory.verify.actions == [.verify])
    }

    @Test("Nothing else is decided from a banner: a draft, a question, a secret, work, a kind the phone does not know, or an approval that offers neither")
    func nothingElseHasButtons() {
        for kind: NotificationSummary.Kind in [.outbox, .question, .secret, .work] {
            #expect(NeedsYouNotificationCategory.of(kind: .known(kind), actions: ["allow", "deny"], stepUpRequired: false) == nil, "\(kind)")
        }
        #expect(NeedsYouNotificationCategory.of(kind: .other("tomorrow"), actions: ["allow", "deny"], stepUpRequired: false) == nil)
        #expect(NeedsYouNotificationCategory.of(kind: .known(.approval), actions: [], stepUpRequired: false) == nil)
        #expect(NeedsYouNotificationCategory.of(kind: .known(.approval), actions: ["edit"], stepUpRequired: nil) == nil)
        #expect(NeedsYouNotificationCategory.of(kind: .known(.approval), actions: nil, stepUpRequired: false) == nil)
    }

    @Test("No button allows for the session or always, every one asks for unlock, and only allow-once and deny run without opening the app")
    func onceOnlyUnlockedAndBackground() {
        #expect(NeedsYouQuickAction.allCases == [.allowOnce, .deny, .verify])
        for action in NeedsYouQuickAction.allCases {
            #expect(action.requiresUnlock, "\(action)")
        }
        #expect(NeedsYouQuickAction.allowOnce.decidesWithoutApp)
        #expect(NeedsYouQuickAction.deny.decidesWithoutApp)
        #expect(!NeedsYouQuickAction.verify.decidesWithoutApp)
        // Every category names actions the system was told of, and none but these.
        let named = Set(NeedsYouNotificationCategory.allCases.flatMap(\.actions))
        #expect(named == Set(NeedsYouQuickAction.allCases))
        for category in NeedsYouNotificationCategory.allCases {
            #expect(!category.actions.isEmpty, "\(category)")
        }
    }

    @Test("Allowed once from the banner: allowed for this one call, as the list stands now")
    func allowedOnce() {
        let item = approval(actions: [.allow, .deny], scopes: [.known(.once)])
        #expect(NeedsYouQuickAction.allowOnce.decision(on: item) == .allowOnce)
        // A server that lets this call be allowed for the session too: the banner still allows once.
        #expect(NeedsYouQuickAction.allowOnce.decision(on: approval(actions: [.allow], scopes: [.known(.session), .known(.once)])) == .allowOnce)
    }

    @Test("Refused from the banner: refused as the list stands, where no proof came to be asked for since")
    func refused() {
        #expect(NeedsYouQuickAction.deny.decision(on: approval(actions: [.allow, .deny], scopes: [.known(.once)])) == .deny)
        #expect(NeedsYouQuickAction.deny.decision(on: approval(actions: [.deny], scopes: [])) == .deny)
        // Refusing needs no proof in the app; from a banner an item that came to need one is only
        // opened, as it is for allowing.
        #expect(NeedsYouQuickAction.deny.decision(on: approval(actions: [.deny], scopes: [], stepUpRequired: true)) == .open)
    }

    @Test("Gone from the list, no longer offering it, or needing a proof since: the item is opened and nothing is decided")
    func openedNotDecided() {
        #expect(NeedsYouQuickAction.allowOnce.decision(on: nil) == .open)
        #expect(NeedsYouQuickAction.deny.decision(on: nil) == .open)
        #expect(NeedsYouQuickAction.allowOnce.decision(on: approval(actions: [.deny], scopes: [.known(.once)])) == .open)
        #expect(NeedsYouQuickAction.allowOnce.decision(on: approval(actions: [.allow], scopes: [.known(.once)], stepUpRequired: true)) == .open)
        #expect(NeedsYouQuickAction.allowOnce.decision(on: approval(actions: [.allow], scopes: [.known(.session)])) == .open)
        #expect(NeedsYouQuickAction.allowOnce.decision(on: approval(actions: [.allow], scopes: [])) == .open)
        #expect(NeedsYouQuickAction.deny.decision(on: approval(actions: [.allow], scopes: [.known(.once)])) == .open)
        // Another kind of item, whatever it says it allows: decided in the app, by its own screen.
        #expect(NeedsYouQuickAction.allowOnce.decision(on: approval(kind: .outbox, actions: [.allow], scopes: [.known(.once)])) == .open)
        // One that came to need a proof: the banner offers to open it, and opening is all it does.
        #expect(NeedsYouQuickAction.verify.decision(on: approval(actions: [.allow, .deny], scopes: [.known(.once)])) == .open)
        #expect(NeedsYouQuickAction.verify.decision(on: nil) == .open)
    }

    @Test("The banner carries its buttons when redaction is off and app lock is off, and none when redacted (default), locked, or fallen back")
    func theBannerSaysItsButtons() async throws {
        let made = try store()
        defer { try? FileManager.default.removeItem(at: made.root) }
        let answering = QuickActionTransport { request in
            TransportResponse(statusCode: 200, body: try Self.summary(stepUp: request.path.hasSuffix("/9")))
        }
        let resolver = WakeNotificationResolver(
            store: made.store,
            fallbackBody: "An item needs your attention",
            openToReadBody: "Open LumenBox to read it."
        ) { _ in answering }

        let read = await resolver.resolve(WakePayload(connId: "c_org", seq: 7))
        #expect(read.category == .allowOnceAndDeny)
        #expect(!read.usedFallback)
        #expect(read.interruption == .active, "ordinary needs-you is active, never time-sensitive")

        // One that needs a proof first: opened and verified, never allowed from the banner.
        let proving = await resolver.resolve(WakePayload(connId: "c_org", seq: 9))
        #expect(proving.category == .verify)

        // Default redaction is on: words hidden on the lock screen, no buttons.
        let hidden = await resolver.resolve(WakePayload(connId: "c_private", seq: 7))
        #expect(hidden.title == "Private org")
        #expect(hidden.body == "An item needs your attention")
        #expect(hidden.itemId == "approval:7")
        #expect(hidden.category == nil)

        // App lock on: no buttons even when lock-screen redaction is off.
        let lockedResolver = WakeNotificationResolver(
            store: made.store,
            fallbackBody: "An item needs your attention",
            openToReadBody: "Open LumenBox to read it.",
            decidesFromBanner: { false }
        ) { _ in answering }
        let locked = await lockedResolver.resolve(WakePayload(connId: "c_org", seq: 7))
        #expect(locked.category == nil)
        #expect(!locked.usedFallback)

        // Nothing was read: a fallback carries no buttons.
        let silent = QuickActionTransport { _ in throw URLError(.notConnectedToInternet) }
        let falling = WakeNotificationResolver(store: made.store, fallbackBody: "An item needs your attention") { _ in silent }
        let fell = await falling.resolve(WakePayload(connId: "c_org", seq: 7))
        #expect(fell.usedFallback)
        #expect(fell.category == nil)

        // Nothing to reach the installation with: a fallback all the same.
        let unreachable = WakeNotificationResolver(store: made.store, fallbackBody: "An item needs your attention") { _ in nil }
        let went = await unreachable.resolve(WakePayload(connId: "c_org", seq: 7))
        #expect(went.usedFallback)
        #expect(went.category == nil)
    }

    @Test("Approval descriptions, draft bodies and secrets never enter notifications even when lock-screen redaction is off")
    func sensitiveContentNeverEntersNotifications() async throws {
        let made = try store()
        defer { try? FileManager.default.removeItem(at: made.root) }
        let transport = QuickActionTransport { request in
            let body: Data
            if request.path.hasSuffix("/1") {
                body = try Self.summary(kind: "approval", title: "Iris wants to run shell", body: "rm -rf ~/private-key", actions: ["allow", "deny"])
            } else if request.path.hasSuffix("/2") {
                body = try Self.summary(kind: "outbox", title: "Approve Iris's email to Bob", body: "Confidential salary offer: 500k", actions: ["approve", "edit", "reject"])
            } else if request.path.hasSuffix("/3") {
                body = try Self.summary(kind: "secret", title: "Give Iris the secret STRIPE_LIVE_KEY", body: "Production Stripe secret key", actions: ["save", "dismiss"])
            } else {
                body = try Self.summary(kind: "question", title: "Which date works?", body: "Iris is waiting", actions: ["answer"])
            }
            return TransportResponse(statusCode: 200, body: body)
        }
        let resolver = WakeNotificationResolver(
            store: made.store,
            fallbackBody: "An item needs your attention",
            openToReadBody: "Open LumenBox to read it."
        ) { _ in transport }

        let approvalBanner = await resolver.resolve(WakePayload(connId: "c_org", seq: 1))
        #expect(approvalBanner.title == "Iris wants to run shell")
        #expect(approvalBanner.body == "Open LumenBox to read it.")
        #expect(!approvalBanner.body.contains("private-key"))
        #expect(approvalBanner.category == .allowOnceAndDeny)

        let outboxBanner = await resolver.resolve(WakePayload(connId: "c_org", seq: 2))
        #expect(outboxBanner.title == "Approve Iris's email to Bob")
        #expect(outboxBanner.body == "Open LumenBox to read it.")
        #expect(!outboxBanner.body.contains("500k"))
        #expect(outboxBanner.category == nil)

        let secretBanner = await resolver.resolve(WakePayload(connId: "c_org", seq: 3))
        #expect(secretBanner.title == "Org")
        #expect(secretBanner.body == "Open LumenBox to read it.")
        #expect(!secretBanner.title.contains("STRIPE"))
        #expect(!secretBanner.body.contains("Stripe"))
        #expect(secretBanner.category == nil)

        let questionBanner = await resolver.resolve(WakePayload(connId: "c_org", seq: 4))
        #expect(questionBanner.title == "Which date works?")
        #expect(questionBanner.body == "Iris is waiting")
        #expect(questionBanner.category == nil)
    }

    @Test("Interruption levels: quiet hours are passive, ordinary items are active, and only urgent events are time-sensitive")
    func interruptionLevels() async throws {
        let made = try store()
        defer { try? FileManager.default.removeItem(at: made.root) }
        let transport = QuickActionTransport { request in
            let body: Data
            if request.path.hasSuffix("/10") {
                body = try Self.summary(kind: "approval", title: "Quiet approval", body: "cmd", silent: true, urgent: false)
            } else if request.path.hasSuffix("/11") {
                body = try Self.summary(kind: "exception", title: "Urgent event", body: "Dismiss it", silent: true, urgent: true)
            } else {
                body = try Self.summary(kind: "approval", title: "Ordinary", body: "cmd")
            }
            return TransportResponse(statusCode: 200, body: body)
        }
        let resolver = WakeNotificationResolver(store: made.store, fallbackBody: "An item needs your attention") { _ in transport }

        #expect((await resolver.resolve(WakePayload(connId: "c_org", seq: 10))).interruption == .passive)
        #expect((await resolver.resolve(WakePayload(connId: "c_private", seq: 10))).interruption == .passive, "redacted banner keeps quiet-hours passive level")
        #expect((await resolver.resolve(WakePayload(connId: "c_org", seq: 11))).interruption == .timeSensitive)
        #expect((await resolver.resolve(WakePayload(connId: "c_private", seq: 11))).interruption == .timeSensitive)
        #expect((await resolver.resolve(WakePayload(connId: "c_org", seq: 12))).interruption == .active)
    }

    @MainActor
    @Test("AppLock mirrors its enabled state to the App Group defaults so the notification extension hides buttons while locked")
    func appLockMirrorsToAppGroup() throws {
        let appSuiteName = "app-lock-app-\(UUID().uuidString)"
        let groupSuiteName = "app-lock-group-\(UUID().uuidString)"
        let appDefaults = try #require(UserDefaults(suiteName: appSuiteName))
        let groupDefaults = try #require(UserDefaults(suiteName: groupSuiteName))
        defer {
            appDefaults.removePersistentDomain(forName: appSuiteName)
            groupDefaults.removePersistentDomain(forName: groupSuiteName)
        }

        // Existing enabled setting migrates to the App Group mirror on init.
        appDefaults.set(true, forKey: AppLock.defaultsKey)
        let lock = AppLock(defaults: appDefaults, mirror: groupDefaults) { _ in }
        #expect(lock.enabled)
        #expect(AppLock.isEnabled(in: groupDefaults))

        lock.setEnabled(false)
        #expect(!AppLock.isEnabled(in: groupDefaults))

        lock.setEnabled(true)
        #expect(AppLock.isEnabled(in: groupDefaults))
    }

    // MARK: - What the tests are made of

    private func approval(
        kind: InboxItem.Kind = .approval,
        actions: [InboxAction],
        scopes: [OpenEnum<ApprovalGrantScope>],
        stepUpRequired: Bool = false
    ) -> InboxItem {
        InboxItem(
            id: "approval:7",
            kind: .known(kind),
            title: "Allow the shell?",
            detail: "rm -rf build",
            decision: true,
            actions: actions.map { .known($0) },
            stepUpRequired: stepUpRequired,
            approval: InboxApproval(id: "approval:7", description: "rm -rf build", scopes: scopes, requestedAt: "2026-12-13T10:00:00Z")
        )
    }

    private static func summary(
        kind: String = "approval",
        title: String = "Allow the shell?",
        body: String = "rm -rf build",
        actions: [String] = ["allow", "deny"],
        stepUp: Bool = false,
        silent: Bool? = nil,
        urgent: Bool? = nil
    ) throws -> Data {
        var json: [String: Any] = [
            "seq": stepUp ? 9 : 7,
            "itemId": stepUp ? "approval:9" : "\(kind):7",
            "kind": kind,
            "title": title,
            "body": body,
            "at": "2026-12-13T10:00:00Z",
            "actions": actions,
            "stepUpRequired": stepUp
        ]
        if let silent { json["silent"] = silent }
        if let urgent { json["urgent"] = urgent }
        return try JSONSerialization.data(withJSONObject: json)
    }

    private func store() throws -> (root: URL, store: InstallationStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        try store.addConnection(InstallationConnection(
            id: "org", connId: "c_org", kind: .organisation, displayName: "Org",
            serverOriginOrRelayURL: "https://org.example", redactLockScreenNotifications: false
        ))
        // Default `redactLockScreenNotifications` is `true` (INV-2699).
        try store.addConnection(InstallationConnection(
            id: "private", connId: "c_private", kind: .organisation, displayName: "Private org",
            serverOriginOrRelayURL: "https://private.example"
        ))
        return (root, store)
    }
}

private final class QuickActionTransport: WakeNotificationTransport, @unchecked Sendable {
    private let answer: @Sendable (TransportRequest) async throws -> TransportResponse

    init(_ answer: @escaping @Sendable (TransportRequest) async throws -> TransportResponse) {
        self.answer = answer
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        try await answer(request)
    }

    func closeForWakeNotification() async {}
}
