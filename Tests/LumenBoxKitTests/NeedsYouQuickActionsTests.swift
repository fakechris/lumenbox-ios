import Foundation
import LumenBoxAuth
import LumenBoxContract
import LumenBoxPush
import LumenBoxStorage
import LumenBoxTransport
import Testing

/// The buttons under a "needs you" banner (`INV-2283`): which item gets which, that every one
/// asks for the device to be unlocked, that none allows for longer than this one call, and what
/// a tapped one does against the list as it stands when the app opens.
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

    @Test("No button allows for the session or always, and every one asks for the device to be unlocked first")
    func onceOnlyAndUnlocked() {
        #expect(NeedsYouQuickAction.allCases == [.allowOnce, .deny, .verify])
        for action in NeedsYouQuickAction.allCases {
            #expect(action.requiresUnlock, "\(action)")
        }
        // Every category names actions the system was told of, and none but these.
        let named = Set(NeedsYouNotificationCategory.allCases.flatMap(\.actions))
        #expect(named == Set(NeedsYouQuickAction.allCases))
        for category in NeedsYouNotificationCategory.allCases {
            #expect(!category.actions.isEmpty, "\(category)")
        }
    }

    @Test("Allowed once from the banner: allowed for this one call, as the list stands when the app opens")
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

    @Test("The banner carries its buttons when it was read, and none when its words are hidden on the lock screen or it fell back")
    func theBannerSaysItsButtons() async throws {
        let made = try store()
        defer { try? FileManager.default.removeItem(at: made.root) }
        let answering = QuickActionTransport { request in
            TransportResponse(statusCode: 200, body: try Self.summary(request.path.hasSuffix("/9")))
        }
        let resolver = WakeNotificationResolver(store: made.store, fallbackBody: "An item needs your attention") { _ in answering }

        let read = await resolver.resolve(WakePayload(connId: "c_org", seq: 7))
        #expect(read.category == .allowOnceAndDeny)
        #expect(!read.usedFallback)

        // One that needs a proof first: opened and verified, never allowed from the banner.
        let proving = await resolver.resolve(WakePayload(connId: "c_org", seq: 9))
        #expect(proving.category == .verify)

        // The words are hidden on the lock screen: what was not read is not allowed either.
        let hidden = await resolver.resolve(WakePayload(connId: "c_private", seq: 7))
        #expect(hidden.itemId == "approval:7")
        #expect(hidden.category == nil)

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

    @MainActor
    @Test("A button's decision waits behind the app's own lock, goes once the person is recognised, and is dropped when the prompt is dismissed, the app leaves the front, or the lock is turned on")
    func behindTheAppLock() async throws {
        let name = "quick-actions-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let prompt = Prompt()
        let lock = AppLock(defaults: defaults) { _ in try await prompt.answer() }
        #expect(lock.waiting(since: lock.coverings) == .go, "the lock off: nothing to wait for")

        lock.setEnabled(true)
        #expect(lock.waiting(since: 0) == .drop, "turned on since the tap: it is not decided when the person first unlocks")
        let tapped = lock.coverings
        #expect(lock.waiting(since: tapped) == .waits, "covered: it waits")
        let dismissed = Task { await lock.unlock(reason: "Unlock") }
        #expect(lock.waiting(since: tapped) == .waits, "asking: still covered")
        await dismissed.value
        #expect(lock.waiting(since: tapped) == .drop, "the prompt was dismissed: the tap is dropped, not kept for a later unlock")

        // Unlocked after all: the tap from before the dismissal is dropped still; one made now goes.
        let asking = Task { await lock.unlock(reason: "Unlock") }
        await prompt.waitUntilHeld()
        #expect(lock.waiting(since: tapped) == .drop, "asking again is not the covering that was tapped under")
        await prompt.letGo()
        await asking.value
        #expect(lock.state == .open)
        #expect(lock.waiting(since: tapped) == .drop)
        #expect(lock.waiting(since: lock.coverings) == .go, "open: decided now")

        // Tapped while it was open, then the app left the front: dropped on coming back, not
        // decided at the next unlock.
        let open = lock.coverings
        #expect(lock.waiting(since: open) == .go)
        lock.wentToBack()
        #expect(lock.waiting(since: open) == .drop, "the app left the front: a tap from before is not decided on coming back")
        #expect(lock.waiting(since: tapped) == .drop)
        lock.setEnabled(false)
        #expect(lock.waiting(since: open) == .go, "turned off meanwhile: nothing waits")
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

    private static func summary(_ stepUp: Bool) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "seq": stepUp ? 9 : 7,
            "itemId": stepUp ? "approval:9" : "approval:7",
            "kind": "approval",
            "title": "Allow the shell?",
            "body": "rm -rf build",
            "at": "2026-12-13T10:00:00Z",
            "actions": ["allow", "deny"],
            "stepUpRequired": stepUp
        ])
    }

    private func store() throws -> (root: URL, store: InstallationStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        try store.addConnection(InstallationConnection(
            id: "org", connId: "c_org", kind: .organisation, displayName: "Org", serverOriginOrRelayURL: "https://org.example"
        ))
        try store.addConnection(InstallationConnection(
            id: "private", connId: "c_private", kind: .organisation, displayName: "Private org",
            serverOriginOrRelayURL: "https://private.example", redactLockScreenNotifications: true
        ))
        return (root, store)
    }
}

private struct Refused: Error {}

/// The system's prompt: dismissed the first time, and held the second until let go.
private actor Prompt {
    private var dismissed = false
    private var held = false
    private var hold: CheckedContinuation<Void, Never>?
    private var arrivals: [CheckedContinuation<Void, Never>] = []

    func answer() async throws {
        if !dismissed {
            dismissed = true
            throw Refused()
        }
        await withCheckedContinuation { continuation in
            hold = continuation
            held = true
            arrivals.forEach { $0.resume() }
            arrivals = []
        }
    }

    /// Returns once the second prompt is held.
    func waitUntilHeld() async {
        if held { return }
        await withCheckedContinuation { arrivals.append($0) }
    }

    func letGo() {
        hold?.resume()
        hold = nil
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
