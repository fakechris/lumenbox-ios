import Foundation
import LumenBoxAuth
import LumenBoxContract
import LumenBoxPush
import LumenBoxStorage
import LumenBoxTransport
import Testing

/// A tapped banner (`INV-2687`): what a banner carries about itself, under which sign-in it was
/// delivered, what the resolver names on it, and where the tap goes.
@Suite("A tapped banner", .timeLimit(.minutes(2)))
struct PushNotificationRoutingTests {
    private static let hour: TimeInterval = 3_600

    // MARK: - What the extension writes, and the app reads

    @Test func aBannerCarriesTheWakeAndTheItemAndNothingElse() {
        let reference = WakeNotificationReference(connId: "c_org", seq: 7, itemId: "question:7", kind: "question")

        #expect(reference.userInfo == [
            "connId": .string("c_org"),
            "seq": .number(7),
            "itemId": .string("question:7"),
            "kind": .string("question"),
        ])

        let carried = reference.objectUserInfo
        #expect(carried.keys.map(\.description).sorted() == ["connId", "itemId", "kind", "seq"])
        #expect(carried.keys.allSatisfy { $0.base is String })
        #expect(carried["connId"] as? String == "c_org")
        #expect((carried["seq"] as? NSNumber)?.intValue == 7)
        #expect(carried["itemId"] as? String == "question:7")
        #expect(carried["kind"] as? String == "question")
        // What the extension writes is what the app reads back.
        #expect(WakeNotificationReference(userInfo: carried) == reference)
    }

    @Test func aFallbackBannerCarriesTheWakeAlone() {
        let reference = WakeNotificationReference(wake: WakePayload(connId: "c_org", seq: 7))

        #expect(reference.userInfo == ["connId": .string("c_org"), "seq": .number(7)])
        #expect(reference.objectUserInfo.keys.map(\.description).sorted() == ["connId", "seq"])
        #expect(WakeNotificationReference(userInfo: reference.objectUserInfo) == reference)
    }

    @Test func thePushItselfNamesNoItem() {
        // A push that carried an item of its own is still only a wake until the notification is read.
        let carried = WakeNotificationReference(
            connId: "c_org", seq: 7, itemId: "question:7", kind: "question"
        ).naming(itemId: "approval:9", kind: "approval")

        #expect(carried == WakeNotificationReference(connId: "c_org", seq: 7, itemId: "approval:9", kind: "approval"))
        #expect(carried.wake == WakePayload(connId: "c_org", seq: 7))
    }

    @Test func aBannerNamingNoWakeIsNoBannerOfThisApp() {
        let banners: [(String, [AnyHashable: Any])] = [
            ("nothing", [:]),
            ("no connection", ["seq": 3]),
            ("an empty connection", ["connId": "", "seq": 3]),
            ("no position", ["connId": "c_org"]),
            ("a position in words", ["connId": "c_org", "seq": "3"]),
            ("a position that is a boolean", ["connId": "c_org", "seq": true]),
            ("a position below zero", ["connId": "c_org", "seq": -1]),
            ("a position between numbers", ["connId": "c_org", "seq": 1.5]),
        ]
        for (what, userInfo) in banners {
            #expect(WakeNotificationReference(userInfo: userInfo) == nil, "\(what)")
        }
    }

    @Test func anItemNamedByNothingIsNotNamed() {
        let empty = WakeNotificationReference(userInfo: ["connId": "c_org", "seq": 3, "itemId": "", "kind": ""])
        #expect(empty?.itemId == nil)
        #expect(empty?.kind == nil)

        let numbered = WakeNotificationReference(userInfo: ["connId": "c_org", "seq": 3, "itemId": 7, "kind": 9])
        #expect(numbered?.itemId == nil)
        #expect(numbered?.kind == nil)
    }

    @Test func aWorkEndingIsKnownByItsKind() {
        #expect(WakeNotificationReference(connId: "c", seq: 1, itemId: "work:9", kind: "work").isWork)
        #expect(!WakeNotificationReference(connId: "c", seq: 1, itemId: "work:9", kind: "review").isWork)
        #expect(!WakeNotificationReference(connId: "c", seq: 1, itemId: "work:9").isWork)
    }

    // MARK: - Which sign-in a banner was delivered under

    @Test func aSignInFirstSeenBeganBeforeTheCount() {
        var ledger = PushSessionLedger()
        let connection = Self.connection()
        let now = Date(timeIntervalSince1970: 1_000)

        ledger.note([connection], now: now)

        #expect(ledger.isOfCurrentSession(connection, deliveredAt: now.addingTimeInterval(-Self.hour)))
        #expect(ledger.isOfCurrentSession(connection, deliveredAt: now.addingTimeInterval(Self.hour)))
    }

    @Test func aBannerFromBeforeASignInAgainIsOfTheSignInBefore() {
        var ledger = PushSessionLedger()
        let before = Self.connection()
        let again = Self.connection()
        let firstSeen = Date(timeIntervalSince1970: 1_000)
        let signedInAgain = firstSeen.addingTimeInterval(2 * Self.hour)

        ledger.note([before], now: firstSeen)
        ledger.note([again], now: signedInAgain)

        // Delivered while the one before was signed in: it opens nothing under the one now.
        #expect(!ledger.isOfCurrentSession(again, deliveredAt: signedInAgain.addingTimeInterval(-60)))
        #expect(ledger.isOfCurrentSession(again, deliveredAt: signedInAgain.addingTimeInterval(60)))
        // The notice follows the sign-in by a moment: a banner from inside that moment is its own.
        #expect(ledger.isOfCurrentSession(again, deliveredAt: signedInAgain.addingTimeInterval(-PushSessionLedger.noticeSlack)))
        #expect(!ledger.isOfCurrentSession(again, deliveredAt: signedInAgain.addingTimeInterval(-PushSessionLedger.noticeSlack - 1)))
    }

    @Test func beingSeenAgainUnderTheSameSignInMovesNothing() {
        var ledger = PushSessionLedger()
        let connection = Self.connection()
        let firstSeen = Date(timeIntervalSince1970: 1_000)

        ledger.note([connection], now: firstSeen)
        ledger.note([connection], now: firstSeen.addingTimeInterval(90))

        #expect(ledger.isOfCurrentSession(connection, deliveredAt: firstSeen.addingTimeInterval(-Self.hour)))
    }

    @Test func aConnectionRemovedAndSignedInToAgainIsCountedFromItsReturn() {
        var ledger = PushSessionLedger()
        let before = Self.connection()
        let again = Self.connection()
        let firstSeen = Date(timeIntervalSince1970: 1_000)
        let returned = firstSeen.addingTimeInterval(3 * Self.hour)

        ledger.note([before], now: firstSeen)
        ledger.note([], now: firstSeen.addingTimeInterval(Self.hour))
        ledger.note([again], now: returned)

        #expect(!ledger.isOfCurrentSession(again, deliveredAt: firstSeen.addingTimeInterval(Self.hour)))
        #expect(ledger.isOfCurrentSession(again, deliveredAt: returned.addingTimeInterval(1)))
    }

    @Test func ofASignInNotYetNotedNothingIsSaid() {
        var ledger = PushSessionLedger()
        let before = Self.connection()
        let again = Self.connection()
        let seen = Date(timeIntervalSince1970: 1_000)

        ledger.note([before], now: seen)

        // Signed in again while the app was not looking — the tap came first.
        #expect(ledger.isOfCurrentSession(again, deliveredAt: seen.addingTimeInterval(-Self.hour)))
    }

    @Test func eachConnectionIsCountedOnItsOwn() {
        var ledger = PushSessionLedger()
        let org = Self.connection(id: "org", connId: "c_org")
        let mac = Self.connection(id: "mac", connId: "c_mac")
        let macAgain = Self.connection(id: "mac", connId: "c_mac")
        let seen = Date(timeIntervalSince1970: 1_000)

        ledger.note([org, mac], now: seen)
        ledger.note([org, macAgain], now: seen.addingTimeInterval(Self.hour))

        // The organisation was not signed in again: its banners of before are still its own.
        #expect(ledger.isOfCurrentSession(org, deliveredAt: seen.addingTimeInterval(-Self.hour)))
        #expect(!ledger.isOfCurrentSession(macAgain, deliveredAt: seen.addingTimeInterval(-Self.hour)))
    }

    @Test func theCountSurvivesALaunch() throws {
        var ledger = PushSessionLedger()
        let before = Self.connection()
        let again = Self.connection()
        let signedInAgain = Date(timeIntervalSince1970: 1_000)
        ledger.note([before], now: signedInAgain.addingTimeInterval(-Self.hour))
        ledger.note([again], now: signedInAgain)

        let restored = try JSONDecoder().decode(PushSessionLedger.self, from: JSONEncoder().encode(ledger))

        #expect(restored == ledger)
        #expect(!restored.isOfCurrentSession(again, deliveredAt: signedInAgain.addingTimeInterval(-60)))
    }

    // MARK: - Where the tap goes

    @Test func aBannerOfAnInstallationRemovedOpensNothing() {
        var tap = Tap(reference: Self.naming("question:1"), connection: nil, inbox: .read([Self.item()]))

        #expect(tap.route() == .nowhere)
        // The list read now still holds the item: it was delivered under a sign-in that is gone.
        tap.connection = Self.connection()
        #expect(tap.route() != .nowhere)
    }

    @Test func aBannerDeliveredBeforeASignInAgainOpensNothing() {
        let before = Self.connection()
        let again = Self.connection()
        var sessions = PushSessionLedger()
        let signedInAgain = Date(timeIntervalSince1970: 10_000)
        sessions.note([before], now: signedInAgain.addingTimeInterval(-Self.hour))
        sessions.note([again], now: signedInAgain)
        var tap = Tap(
            reference: Self.naming("item-1"),
            connection: again,
            deliveredAt: signedInAgain.addingTimeInterval(-60),
            sessions: sessions,
            inbox: .read([Self.item()])
        )

        #expect(tap.route() == .nowhere)

        tap.deliveredAt = signedInAgain.addingTimeInterval(60)
        #expect(tap.route() == .needsYou(installationId: "org", itemId: "item-1", gone: false))
    }

    @Test func aWorkEndingFindsItsTaskInsteadOfAnInboxItem() {
        let work = WakeNotificationReference(connId: "c_org", seq: 3, itemId: "work:9", kind: "work")

        // Whatever the inbox says: `itemId` is the work's, not an inbox item's.
        var tap = Tap(reference: work, connection: Self.connection(), inbox: .unreadable)
        #expect(tap.route() == .completedTask(installationId: "org", workId: "work:9"))
        tap.inbox = .read([])
        #expect(tap.route() == .completedTask(installationId: "org", workId: "work:9"))
    }

    @Test func aCompletionOpensTheTaskWhenFoundAndTheBoardOtherwise() {
        let work = Work(
            id: "work:9", title: "Done", state: .known(.done), topLevelId: "work:9",
            waitsOnMe: false, deliverableIds: [],
            createdAt: "2026-12-01T12:00:00Z", updatedAt: "2026-12-01T12:00:00Z"
        )
        #expect(PushNotificationRouting.completionDestination(installationId: "org", work: work)
            == .task(installationId: "org", workId: "work:9"))
        #expect(PushNotificationRouting.completionDestination(installationId: "org", work: nil)
            == .board(installationId: "org"))
        let unknown = WakeNotificationReference(connId: "c_org", seq: 3, kind: "work")
        #expect(Tap(reference: unknown, connection: Self.connection()).route() == .board(installationId: "org"))
    }

    @Test func aFallbackBannerOpensWhatWaitsInItsInstallation() {
        let tap = Tap(reference: WakeNotificationReference(wake: WakePayload(connId: "c_org", seq: 3)), connection: Self.connection())

        #expect(tap.route() == .needsYou(installationId: "org", itemId: nil, gone: false))
    }

    @Test func anInboxThatCouldNotBeReadOpensWhatWaitsFindingTheItem() {
        let tap = Tap(reference: Self.naming("item-1"), connection: Self.connection(), inbox: .unreadable)

        #expect(tap.route() == .needsYou(installationId: "org", itemId: "item-1", gone: false))
    }

    @Test func anItemNoLongerWaitingIsSaidToBeGone() {
        var tap = Tap(reference: Self.naming("item-1"), connection: Self.connection(), inbox: .read([Self.item(id: "item-2")]))

        #expect(tap.route() == .needsYou(installationId: "org", itemId: nil, gone: true))

        // Nothing waits at all.
        tap.inbox = .read([])
        #expect(tap.route() == .needsYou(installationId: "org", itemId: nil, gone: true))
    }

    @Test func everyKindGoesByWhatTheItemIs() {
        let kinds: [OpenEnum<InboxItem.Kind>] = [
            .known(.approval), .known(.outbox), .known(.question), .known(.secret),
            .known(.closeProposal), .known(.review), .known(.reauthorize), .known(.flagged),
            .known(.nudged), .known(.paused), .known(.routinePaused), .known(.exception),
            .known(.undeliverable), .known(.unanswered), .known(.verification), .known(.orgKnowledge),
            .other("new-kind"),
        ]
        #expect(kinds.count == 17)
        let main = Self.conversation("main-1", agent: "a-1", kind: .main)
        let named = Self.conversation("conv-1", agent: "a-1", kind: .other)
        for kind in kinds {
            // The conversation its answer goes into.
            var tap = Tap(
                reference: Self.naming("item-1", kind: kind.rawValue),
                connection: Self.connection(),
                conversations: [main, named],
                inbox: .read([Self.item(kind, conversationId: "conv-1")])
            )
            #expect(tap.route() == .conversation(installationId: "org", conversationId: "conv-1", itemId: "item-1"), "\(kind)")

            // Only the agent: the agent's own conversation.
            tap.inbox = .read([Self.item(kind, agentId: "a-1")])
            #expect(tap.route() == .conversation(installationId: "org", conversationId: "main-1", itemId: "item-1"), "\(kind)")

            // Only the task.
            tap.inbox = .read([Self.item(kind, workId: "w-1")])
            #expect(tap.route() == .task(installationId: "org", workId: "w-1"), "\(kind)")

            // Neither: what waits, finding it.
            tap.inbox = .read([Self.item(kind)])
            #expect(tap.route() == .needsYou(installationId: "org", itemId: "item-1", gone: false), "\(kind)")
        }
    }

    @Test func anItemAboutATaskGoesToTheTask() {
        // With its agent as well: what it asks of the person is answered on the task's page.
        let tap = Tap(
            reference: Self.naming("item-1"),
            connection: Self.connection(),
            conversations: [Self.conversation("main-1", agent: "a-1", kind: .main)],
            inbox: .read([Self.item(agentId: "a-1", workId: "w-1")])
        )

        #expect(tap.route() == .task(installationId: "org", workId: "w-1"))
    }

    @Test func anAgentsItemGoesToTheAgentsMainConversationNeverAChats() {
        let chat = Self.conversation("chat-1", agent: "a-1", kind: .chat)
        let other = Self.conversation("thread-1", agent: "a-1", kind: .other)
        let main = Self.conversation("main-1", agent: "a-1", kind: .main)
        var tap = Tap(
            reference: Self.naming("item-1"),
            connection: Self.connection(),
            conversations: [chat, other],
            inbox: .read([Self.item(agentId: "a-1")])
        )

        // The agent has no conversation of its own on this phone: the item is the list's.
        #expect(tap.route() == .needsYou(installationId: "org", itemId: "item-1", gone: false))

        tap.conversations = [chat, other, main]
        #expect(tap.route() == .conversation(installationId: "org", conversationId: "main-1", itemId: "item-1"))
    }

    @Test func aConversationThisPhoneDoesNotHaveIsGoneByTheRest() {
        let main = Self.conversation("main-1", agent: "a-1", kind: .main)
        var tap = Tap(
            reference: Self.naming("item-1"),
            connection: Self.connection(),
            conversations: [main],
            inbox: .read([Self.item(agentId: "a-1", conversationId: "elsewhere")])
        )

        // The item is with an agent whose dock can hold it.
        #expect(tap.route() == .conversation(installationId: "org", conversationId: "main-1", itemId: "item-1"))

        // About a task.
        tap.inbox = .read([Self.item(workId: "w-1", conversationId: "elsewhere")])
        #expect(tap.route() == .task(installationId: "org", workId: "w-1"))

        // With neither on this phone: what waits, finding it.
        tap.inbox = .read([Self.item(conversationId: "elsewhere")])
        #expect(tap.route() == .needsYou(installationId: "org", itemId: "item-1", gone: false))
    }

    // MARK: - What the resolver names on a banner

    @Test(arguments: [
        OpenEnum<NotificationSummary.Kind>.known(.approval),
        .known(.work),
        .other("new-kind"),
    ])
    func aResolvedBannerNamesItsItem(kind: OpenEnum<NotificationSummary.Kind>) async throws {
        let (store, connection) = try Self.store()
        let summary = NotificationSummary(
            seq: 42, itemId: "approval:42", kind: kind, title: "Needs you", body: "A line", at: "2026-11-28T10:00:00Z"
        )
        let resolver = Self.resolver(store) { _ in
            RoutingTestTransport { _ in TransportResponse(statusCode: 200, body: try JSONEncoder().encode(summary)) }
        }

        let banner = await resolver.resolve(WakePayload(connId: connection.connId, seq: 42))

        #expect(banner.itemId == "approval:42")
        #expect(banner.kind == kind.rawValue)
        #expect(banner.title == "Needs you")
        #expect(!banner.usedFallback)
    }

    @Test func aRedactedBannerHidesTheWordsAndKeepsTheReference() async throws {
        let (store, connection) = try Self.store(redacted: true)
        let summary = NotificationSummary(
            seq: 42, itemId: "secret:42", kind: .known(.secret), title: "Private words", body: "Hidden", at: "2026-11-28T10:00:00Z"
        )
        let resolver = Self.resolver(store) { _ in
            RoutingTestTransport { _ in TransportResponse(statusCode: 200, body: try JSONEncoder().encode(summary)) }
        }

        let banner = await resolver.resolve(WakePayload(connId: connection.connId, seq: 42))

        #expect(banner.title == connection.displayName)
        #expect(banner.body == "An item needs your attention")
        #expect(!banner.usedFallback)
        // The lock screen may not show the words; the reference is not one of them.
        #expect(banner.itemId == "secret:42")
        #expect(banner.kind == "secret")
    }

    @Test func everyWayABannerFallsBackNamesNoItem() async throws {
        let (store, connection) = try Self.store()
        let summary = NotificationSummary(
            seq: 42, itemId: "question:42", kind: .known(.question), title: "Needs you", body: "A line", at: "2026-11-28T10:00:00Z"
        )
        for way in Fallback.allCases {
            let transport: (any APITransport)? = switch way {
            case .installationNotOnThisPhone, .nothingToReachWith:
                RoutingTestTransport { _ in TransportResponse(statusCode: 200, body: try JSONEncoder().encode(summary)) }
            case .requestDidNotGoThrough:
                RoutingTestTransport { _ in throw URLError(.cannotConnectToHost) }
            case .serverDidNotAnswer:
                RoutingTestTransport { _ in TransportResponse(statusCode: 503) }
            case .answerUnreadable:
                RoutingTestTransport { _ in TransportResponse(statusCode: 200, body: Data("not a notification".utf8)) }
            }
            let resolver = Self.resolver(store) { _ in way == .nothingToReachWith ? nil : transport }
            let connId = way == .installationNotOnThisPhone ? "c_nobody" : connection.connId

            let banner = await resolver.resolve(WakePayload(connId: connId, seq: 42))

            #expect(banner.usedFallback, "\(way)")
            #expect(banner.itemId == nil, "\(way)")
            #expect(banner.kind == nil, "\(way)")
        }
    }

    // MARK: -

    private struct Tap {
        let reference: WakeNotificationReference
        var connection: InstallationConnection?
        var deliveredAt = Date(timeIntervalSince1970: 10_000)
        var sessions = PushSessionLedger()
        var conversations: [Conversation] = []
        var inbox: InboxReading = .read([])

        func route() -> PushNotificationRoute {
            PushNotificationRouting.route(
                reference,
                connection: connection,
                deliveredAt: deliveredAt,
                sessions: sessions,
                conversations: conversations,
                inbox: inbox
            )
        }
    }

    private static func naming(_ itemId: String, kind: String = "question") -> WakeNotificationReference {
        WakeNotificationReference(connId: "c_org", seq: 3, itemId: itemId, kind: kind)
    }

    private static func connection(id: String = "org", connId: String = "c_org") -> InstallationConnection {
        InstallationConnection(
            id: id,
            connId: connId,
            kind: .organisation,
            displayName: "Org",
            serverOriginOrRelayURL: "https://org.example"
        )
    }

    private static func item(
        _ kind: OpenEnum<InboxItem.Kind> = .known(.question),
        id: String = "item-1",
        agentId: String? = nil,
        workId: String? = nil,
        conversationId: String? = nil
    ) -> InboxItem {
        InboxItem(
            id: id,
            kind: kind,
            title: "Title",
            detail: "Detail",
            decision: true,
            actions: [],
            stepUpRequired: false,
            agentId: agentId,
            workId: workId,
            conversationId: conversationId
        )
    }

    private static func conversation(_ id: String, agent: String, kind: Conversation.Kind) -> Conversation {
        Conversation(id: id, agentId: agent, agentName: agent, kind: .known(kind), title: agent, running: false, canWrite: true)
    }

    private static func store(redacted: Bool = false) throws -> (InstallationStore, InstallationConnection) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        let connection = InstallationConnection(
            id: "org",
            connId: "c_org",
            kind: .organisation,
            displayName: "Private org",
            serverOriginOrRelayURL: "https://org.example",
            redactLockScreenNotifications: redacted
        )
        try store.addConnection(connection)
        return (store, connection)
    }

    private static func resolver(
        _ store: InstallationStore,
        transportForConnection: @escaping @Sendable (InstallationConnection) async -> (any APITransport)?
    ) -> WakeNotificationResolver {
        WakeNotificationResolver(store: store, fallbackBody: "An item needs your attention", transportForConnection: transportForConnection)
    }
}

private enum Fallback: CaseIterable {
    case installationNotOnThisPhone, nothingToReachWith, requestDidNotGoThrough, serverDidNotAnswer, answerUnreadable
}

private final class RoutingTestTransport: WakeNotificationTransport, @unchecked Sendable {
    private let response: @Sendable (TransportRequest) async throws -> TransportResponse

    init(_ response: @escaping @Sendable (TransportRequest) async throws -> TransportResponse) {
        self.response = response
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        try await response(request)
    }

    func closeForWakeNotification() async {}
}
