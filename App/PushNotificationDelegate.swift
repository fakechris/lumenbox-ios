import Foundation
import LumenBoxAuth
import LumenBoxContract
import LumenBoxPush
import LumenBoxStorage
import LumenBoxTransport
import Observation
import UIKit
import UserNotifications

/// Weak bridge to the live `AppModel` and `AppLock` created in `LumenBoxApp.init()`, so
/// `PushNotificationDelegate` can run background notification actions (`INV-2699`) without
/// waiting for SwiftUI views to appear.
@MainActor
enum AppRuntime {
    static weak var model: AppModel?
    static weak var appLock: AppLock?
}

/// A tapped banner as it may be carried to the main actor: its notification identifier, what it
/// names, when it was delivered, its title (for naming the item on a failure notice), and — where
/// a button under it was tapped rather than the banner (`INV-2283`, `INV-2699`) — which one.
struct PushNotificationTap: Sendable {
    let identifier: String
    let reference: WakeNotificationReference
    let deliveredAt: Date
    let bannerTitle: String
    /// Nil for a plain tap on the banner: it opens the item, and decides nothing.
    let action: NeedsYouQuickAction?

    init?(_ response: UNNotificationResponse) {
        let content = response.notification.request.content
        guard let reference = WakeNotificationReference(userInfo: content.userInfo) else {
            return nil
        }
        identifier = response.notification.request.identifier
        self.reference = reference
        deliveredAt = response.notification.date
        bannerTitle = content.title
        action = NeedsYouQuickAction(rawValue: response.actionIdentifier)
    }
}

/// The app's: registering for pushes and keeping them in step with the installations
/// (`INV-2249`), and — as the notification center's own delegate — saying how a push arrives
/// while the app is in front, and where a tap on one opens (`INV-2687`).
@MainActor
@Observable
final class PushNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    private static let sessionsKey = "push.sessions"

    private let gateway: PushGatewayClient
    private var syncCoordinator: DevicePushSyncCoordinator?
    private var coordinatorStore: InstallationStore?
    private var connections: [InstallationConnection] = []
    private var transports: [String: any APITransport] = [:]
    /// When each installation last took this phone's push, and what it took — and what each had
    /// before every installation was turned off together (`INV-2701`): this app's own.
    private let told: PushToldLedger
    private let master: PushMasterSwitch
    /// Counted each time an installation's preferences were changed from its own page
    /// (`INV-2701`): 我 reads the one switch and each level again, for such a change does not
    /// touch `connections`.
    private(set) var preferencesChanges = 0
    /// The wakes the extension was called for, and the taps and answers of loop ① (`INV-2701`): in
    /// the App Group's defaults, the one place the extension and the app both write.
    @ObservationIgnored private let wakes: WakeLedger
    @ObservationIgnored private let loop: LoopLedger
    var cleanupWarningConnection: String?
    /// The sign-in each installation was last seen in, and when it began (`PushSessionLedger`),
    /// kept between launches: a banner tapped at the next launch still finds the count.
    @ObservationIgnored private(set) var sessions: PushSessionLedger
    /// Where the tabs open a tapped banner, once they stand (`MainTabsView`). A tap that came
    /// first — one that launched the app — waits in `pendingTap` until they do.
    @ObservationIgnored var openNotification: (@MainActor (PushNotificationTap) async -> Void)? {
        didSet { openPendingTap() }
    }
    @ObservationIgnored private var pendingTap: PushNotificationTap?
    /// Fallback `AppModel` created only if iOS wakes this delegate in the background before
    /// `LumenBoxApp.init()` has populated `AppRuntime.model`.
    @ObservationIgnored private var backgroundModel: AppModel?

    override init() {
        let keychain = SystemKeychainStore()
        gateway = PushGatewayClient(keychain: keychain)
        sessions = UserDefaults.standard.data(forKey: Self.sessionsKey)
            .flatMap { try? JSONDecoder().decode(PushSessionLedger.self, from: $0) }
            ?? PushSessionLedger()
        told = PushToldLedger(defaults: .standard)
        master = PushMasterSwitch(defaults: .standard)
        let group = UserDefaults(suiteName: AppModel.groupIdentifier) ?? .standard
        wakes = WakeLedger(defaults: group)
        loop = LoopLedger(defaults: group)
        super.init()
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        if !LaunchHealth.shared.recovering { startNotifications() }
        return true
    }

    func startNotifications() {
        // A push while the app is in front, and a tap on one, are answered from here — set before
        // anything is delivered, a tap that launched the app included.
        UNUserNotificationCenter.current().delegate = self
        // What a "needs you" banner may offer under the thumb (`INV-2283`), told to the system
        // before the first of them arrives: a banner names one of these, never a button of its own.
        UNUserNotificationCenter.current().setNotificationCategories(NeedsYouQuickActionButtons.categories)
        Task { @MainActor in
            do {
                let authorized = try await UNUserNotificationCenter.current().requestAuthorization(
                    options: [.alert, .sound, .badge]
                )
                if authorized {
                    #if DEBUG && targetEnvironment(simulator)
                    if CoreUIFixture.mode == "notification" { try await CoreUIFixture.scheduleNotification() }
                    #endif
                    #if !targetEnvironment(simulator)
                    if !isPushFixture { UIApplication.shared.registerForRemoteNotifications() }
                    #endif
                }
            } catch {
                return
            }
        }
        if !isPushFixture {
            Task { @MainActor [weak self] in await self?.registerCachedTokenAndSync() }
        }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard !isPushFixture else { return }
            guard (try? await gateway.registerNativeToken(deviceToken)) != nil else { return }
            await syncConnections()
        }
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        guard !LaunchHealth.shared.recovering, !isPushFixture else { return }
        Task { @MainActor [weak self] in await self?.registerCachedTokenAndSync() }
    }

    func updateConnections(
        _ connections: [InstallationConnection],
        store: InstallationStore,
        transports: [String: any APITransport]
    ) async {
        noteSessions(connections)
        if coordinatorStore !== store {
            syncCoordinator = DevicePushSyncCoordinator(store: store, gatewayClient: gateway)
            coordinatorStore = store
        }
        self.connections = connections
        self.transports = transports
        // Under the sign-in each is in now: an organisation signed in again since is not handed
        // what was kept for the one before (`PushPairing`).
        let pairings = connections.map(PushPairing.init)
        master.forgetting(but: pairings)
        told.forgetting(but: pairings)
        await syncConnections()
    }

    func updatePreferences(
        for connection: InstallationConnection,
        preferences: ConnectionPushPreferences,
        preservingLevel: Bool = false
    ) async throws -> Bool {
        defer { preferencesChanges += 1 }
        guard let syncCoordinator else { return false }
        // Changed here: what the installation took before is not what stands now, and is
        // forgotten before anything is awaited — so that only a sync succeeding from here on
        // says it was told (`PushToldLedger`). One that fails on the way may have been taken all
        // the same, and a change back to what it took before must not find the old taking still
        // standing.
        if preferences != self.preferences(for: connection) { told.forget(PushPairing(connection)) }
        guard let transport = transports[connection.id] else {
            _ = try syncCoordinator.savePreferencesLocal(for: connection, preferences: preferences, preservingLevel: preservingLevel)
            return false
        }
        guard let taken = try await syncCoordinator.syncConnectionPushReported(
            connection: connection,
            transport: transport,
            preferencesOverride: preferences,
            preservingLevel: preservingLevel
        ) else { return false }
        told.note(PushPairing(connection), took: taken, at: Date())
        return true
    }

    func preferences(for connection: InstallationConnection) -> ConnectionPushPreferences {
        syncCoordinator?.readPreferences(for: connection) ?? ConnectionPushPreferences()
    }

    func disablePush(for connection: InstallationConnection) async -> Bool {
        guard let syncCoordinator else { return false }
        // Told off from here: what it took before stands no longer, whatever comes of the telling.
        told.forget(PushPairing(connection))
        guard let transport = transports[connection.id] else {
            try? syncCoordinator.savePreferencesLocal(
                for: connection,
                preferences: ConnectionPushPreferences(level: .off)
            )
            return false
        }
        let disabled = await PushOperationDeadline.run(timeout: .seconds(3), fallback: false) {
            (try? await syncCoordinator.disableConnectionPush(connection: connection, transport: transport)) == true
        }
        // Told off: the installation took the removal, which is what stands here now.
        if disabled { told.note(PushPairing(connection), took: ConnectionPushPreferences(level: .off), at: Date()) }
        return disabled
    }

    @discardableResult
    func prepareForRemoval(_ connection: InstallationConnection) async -> Bool {
        cleanupWarningConnection = nil
        await clearNotifications(connectionID: connection.connId)
        let disabled = await disablePush(for: connection)
        if !disabled { cleanupWarningConnection = connection.displayName }
        return disabled
    }

    func clearNotifications(connectionID: String) async {
        let selection = await Self.notificationReferences(connectionID: connectionID)
        let center = UNUserNotificationCenter.current()
        center.removeDeliveredNotifications(withIdentifiers: selection.deliveredIdentifiers)
        center.removePendingNotificationRequests(withIdentifiers: selection.pendingIdentifiers)
    }

    /// Read off the main actor: the system's notification objects are not `Sendable`, so only the
    /// identifiers cross back, each with the connection it names.
    private nonisolated static func notificationReferences(
        connectionID: String
    ) async -> PushNotificationCleanupSelection {
        let center = UNUserNotificationCenter.current()
        let delivered = await center.deliveredNotifications()
        let pending = await center.pendingNotificationRequests()
        return PushNotificationCleanupSelection(
            connectionID: connectionID,
            delivered: delivered.map {
                PushNotificationReference(
                    identifier: $0.request.identifier,
                    connectionID: $0.request.content.userInfo["connId"] as? String
                )
            },
            pending: pending.map {
                PushNotificationReference(
                    identifier: $0.identifier,
                    connectionID: $0.content.userInfo["connId"] as? String
                )
            }
        )
    }

    private func registerCachedTokenAndSync() async {
        #if DEBUG && targetEnvironment(simulator)
        if CoreUIFixture.mode != nil { return }
        #endif
        guard !isPushFixture else { return }
        _ = try? await gateway.retryCachedRegistration()
        await syncConnections()
    }

    /// Tells each of `connections` — every one by default — what stands on this phone, and puts
    /// down when each took it, as each does.
    private func syncConnections(_ connections: [InstallationConnection]? = nil) async {
        guard let syncCoordinator else { return }
        let connections = connections ?? self.connections
        let transports = self.transports
        let told = self.told
        await syncCoordinator.syncAllReported(
            connections,
            transportForConnection: { transports[$0.id] },
            onTaken: { connection, preferences, at in told.note(PushPairing(connection), took: preferences, at: at) }
        )
    }

    // MARK: - 我: notifications (`INV-2701`)

    /// A token from the push gateway is held: this phone is registered for pushes.
    var hasPushToken: Bool {
        gateway.cachedCapabilityToken() != nil
    }

    /// On while an installation on this phone is told to wake it.
    var pushIsOn: Bool {
        PushMasterSwitch.isOn(levels: connections.map { preferences(for: $0).level })
    }

    /// When an installation last took this phone's push as it stands on this phone, under its
    /// present sign-in; nil while a change made here was not yet taken there.
    func toldAt(_ connection: InstallationConnection) -> Date? {
        told.toldAt(PushPairing(connection), preferences: preferences(for: connection))
    }

    /// The wakes the extension was called for, the last thirty days, oldest first.
    var wakeRecords: [WakeRecord] {
        wakes.records()
    }

    /// A banner was tapped, or something waiting was answered (`InboxFlow.onAnswered`): counted
    /// for loop ① by the time alone (`LoopLedger`).
    func noteLoop(_ kind: LoopEvent.Kind, at date: Date = Date()) {
        loop.note(kind, at: date)
    }

    /// Asks the installation to take this phone's push as it stands (`INV-2701`): what "tell it
    /// again" does, when it was not told, or was told in the pairing before.
    func tellAgain(_ connection: InstallationConnection) async {
        _ = try? await updatePreferences(for: connection, preferences: preferences(for: connection))
    }

    func loopStatistics(now: Date = Date()) -> LoopStatistics {
        LoopStatistics.make(wakes: wakes.records(), events: loop.events(), now: now)
    }

    /// Every installation at once (`PushMasterSwitch`): off remembers each one's level on the way
    /// and turns everything off; on gives them back. Every level is saved on this phone first —
    /// all of them, before anything is awaited — and then each installation is told; what cannot
    /// reach its installation is kept here for it, as it is from its own page. Only the level is
    /// the switch's: each one's quiet hours stay its own.
    func setPush(_ on: Bool) async {
        guard let syncCoordinator else { return }
        let connections = self.connections
        let current = Dictionary(connections.map { (PushPairing($0), $0) }, uniquingKeysWith: { first, _ in first })
        let levels = on
            ? master.turningOn(pairings: Array(current.keys))
            : master.turningOff(Dictionary(
                current.map { ($0.key, preferences(for: $0.value).level) },
                uniquingKeysWith: { first, _ in first }
            ))
        let wanted = current.compactMap { pairing, connection in
            levels[pairing].map { level in
                let standing = self.preferences(for: connection)
                let preferences = ConnectionPushPreferences(level: level, quietHours: standing.quietHours)
                // Each one whose level changes is told something else from here: what it took
                // before is forgotten first, as in `updatePreferences`.
                if preferences != standing { self.told.forget(pairing) }
                return (connection, preferences)
            }
        }
        let transports = self.transports
        let told = self.told
        await syncCoordinator.syncAllAfterSaving(
            wanted,
            transportForConnection: { transports[$0.id] },
            onTaken: { connection, preferences, at in told.note(PushPairing(connection), took: preferences, at: at) }
        )
    }

    private var isPushFixture: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains(PushNotificationFixture.launchArgument)
        #else
        false
        #endif
    }

    // MARK: - Tapped banners (`INV-2687`)

    /// The installations as they stand now. One seen under another sign-in than last time was
    /// signed out and in again: that sign-in began now, and a banner delivered before it is the
    /// one before's, and opens nothing.
    func noteSessions(_ connections: [InstallationConnection], now: Date = Date()) {
        guard !isPushFixture else { return }
        #if DEBUG && targetEnvironment(simulator)
        if CoreUIFixture.mode != nil {
            sessions.note(connections, now: now)
            return
        }
        #endif
        var noted = sessions
        noted.note(connections, now: now)
        guard noted != sessions, let data = try? JSONEncoder().encode(noted) else { return }
        sessions = noted
        UserDefaults.standard.set(data, forKey: Self.sessionsKey)
    }

    private func opened(_ tap: PushNotificationTap) async {
        // Loop ① begins with the tap (`LoopLedger`): an answer that follows is timed from here.
        loop.note(.tap)
        guard let openNotification else {
            pendingTap = tap
            return
        }
        await openNotification(tap)
    }

    private func openPendingTap() {
        guard let openNotification, let tap = pendingTap else { return }
        pendingTap = nil
        Task { await openNotification(tap) }
    }

    /// Executes a non-foreground banner button (`.allowOnce` / `.deny`) without opening the app
    /// (`INV-2699`): re-reads `/inbox`, verifies the item and its actions now, submits with the
    /// persisted `Idempotency-Key`, and replaces the banner on any failure or status change so
    /// nothing fails silently.
    private func answerInBackground(_ tap: PushNotificationTap, action: NeedsYouQuickAction) async {
        guard let itemId = tap.reference.itemId else {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [tap.identifier])
            return
        }
        let model: AppModel
        if let live = AppRuntime.model {
            backgroundModel = nil
            model = live
        } else if let existing = backgroundModel {
            model = existing
        } else if let created = try? AppModel() {
            backgroundModel = created
            model = created
        } else {
            let notice = NeedsYouActionNotice.make(
                outcome: .unreadable(.unexpected),
                action: action,
                installationName: WakeNotificationResolver.fallbackTitle,
                bannerTitle: tap.bannerTitle,
                reference: tap.reference,
                copy: .localized
            )
            await Self.postNotice(identifier: tap.identifier, notice: notice)
            return
        }

        guard model.store.reloadConnectionsFromDisk() else {
            let notice = NeedsYouActionNotice.make(
                outcome: .unreadable(.unexpected),
                action: action,
                installationName: WakeNotificationResolver.fallbackTitle,
                bannerTitle: tap.bannerTitle,
                reference: tap.reference,
                copy: .localized
            )
            await Self.postNotice(identifier: tap.identifier, notice: notice)
            return
        }
        guard let connection = model.store.connection(byConnId: tap.reference.connId) else {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [tap.identifier])
            return
        }
        if model.answered == nil {
            model.answered = { [weak self] at in self?.noteLoop(.answer, at: at) }
        }
        loop.note(.tap)
        let appLocked = AppRuntime.appLock?.enabled ?? AppLock.isEnabled(in: .standard)
        let inbox = model.inbox(for: connection)
        let outcome = await NeedsYouActionRunner.run(
            action,
            itemId: itemId,
            connection: connection,
            deliveredAt: tap.deliveredAt,
            sessions: sessions,
            appLocked: appLocked,
            timeout: NeedsYouActionRunner.defaultTimeout,
            inbox: inbox,
            prepare: {
                switch connection.kind {
                case .personalMac:
                    if (try? await model.personal(connection.id).transport()) == nil {
                        _ = try? await model.personal(connection.id).session.connect()
                    }
                case .organisation:
                    _ = await model.session(for: connection).restore()
                }
            }
        ) { item in
            switch action {
            case .deny: await inbox.deny(item, reason: nil)
            case .allowOnce, .verify: await inbox.allow(item, scope: .once, prompt: String(localized: "Allow this action"))
            }
        }

        if let notice = NeedsYouActionNotice.make(
            outcome: outcome,
            action: action,
            installationName: connection.displayName,
            bannerTitle: tap.bannerTitle,
            reference: tap.reference,
            appLocked: appLocked,
            copy: .localized
        ) {
            await Self.postNotice(identifier: tap.identifier, notice: notice)
        } else {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [tap.identifier])
            if outcome != .notThisSignIn {
                if model.installations.isEmpty {
                    let total = model.store.topLevelNeedsYouProjection().reduce(0) { $0 + $1.needsYouCount }
                    try? await UNUserNotificationCenter.current().setBadgeCount(total)
                } else {
                    await model.syncBadge()
                }
            }
        }
    }

    private nonisolated static func postNotice(identifier: String, notice: NeedsYouActionNotice?) async {
        guard let notice else { return }
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default
        content.categoryIdentifier = notice.category?.rawValue ?? ""
        content.userInfo = notice.reference.objectUserInfo
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// Arrived while the app is in front: a banner all the same, and in Notification Center —
    /// not swallowed.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    /// A banner was tapped, or a button under it (`INV-2283`, `INV-2699`): allowing once and
    /// refusing run here in the background while keeping the system awake until they finish;
    /// tapping the banner itself or "Open and verify" brings the app to the item.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier
                || NeedsYouQuickAction(rawValue: response.actionIdentifier) != nil,
              let tap = PushNotificationTap(response) else {
            return
        }
        if let action = tap.action, action.decidesWithoutApp {
            await answerInBackground(tap, action: action)
            return
        }
        Task { @MainActor [weak self] in await self?.opened(tap) }
    }
}
