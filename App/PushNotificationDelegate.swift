import Foundation
import LumenBoxAuth
import LumenBoxContract
import LumenBoxPush
import LumenBoxStorage
import LumenBoxTransport
import Observation
import UIKit
import UserNotifications

/// A tapped banner as it may be carried to the main actor: what it names, and when it was
/// delivered. The system's own objects stay where they were read.
struct PushNotificationTap: Sendable {
    let reference: WakeNotificationReference
    let deliveredAt: Date

    init?(_ response: UNNotificationResponse) {
        guard let reference = WakeNotificationReference(userInfo: response.notification.request.content.userInfo) else {
            return nil
        }
        self.reference = reference
        deliveredAt = response.notification.date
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

    override init() {
        let keychain = SystemKeychainStore()
        gateway = PushGatewayClient(keychain: keychain)
        sessions = UserDefaults.standard.data(forKey: Self.sessionsKey)
            .flatMap { try? JSONDecoder().decode(PushSessionLedger.self, from: $0) }
            ?? PushSessionLedger()
        super.init()
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // A push while the app is in front, and a tap on one, are answered from here — set before
        // anything is delivered, a tap that launched the app included.
        UNUserNotificationCenter.current().delegate = self
        Task { @MainActor in
            do {
                let authorized = try await UNUserNotificationCenter.current().requestAuthorization(
                    options: [.alert, .sound, .badge]
                )
                if authorized {
                    #if !targetEnvironment(simulator)
                    if !isPushFixture { application.registerForRemoteNotifications() }
                    #endif
                }
            } catch {
                return
            }
        }
        if !isPushFixture {
            Task { @MainActor [weak self] in await self?.registerCachedTokenAndSync() }
        }
        return true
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
        guard !isPushFixture else { return }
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
        await syncConnections()
    }

    func updatePreferences(
        for connection: InstallationConnection,
        preferences: ConnectionPushPreferences
    ) async throws -> Bool {
        guard let syncCoordinator else { return false }
        guard let transport = transports[connection.id] else {
            _ = try syncCoordinator.savePreferencesLocal(for: connection, preferences: preferences)
            return false
        }
        return try await syncCoordinator.syncConnectionPush(
            connection: connection,
            transport: transport,
            preferencesOverride: preferences
        )
    }

    func preferences(for connection: InstallationConnection) -> ConnectionPushPreferences {
        syncCoordinator?.readPreferences(for: connection) ?? ConnectionPushPreferences()
    }

    func disablePush(for connection: InstallationConnection) async -> Bool {
        guard let syncCoordinator else { return false }
        guard let transport = transports[connection.id] else {
            try? syncCoordinator.savePreferencesLocal(
                for: connection,
                preferences: ConnectionPushPreferences(level: .off)
            )
            return false
        }
        return await PushOperationDeadline.run(timeout: .seconds(3), fallback: false) {
            (try? await syncCoordinator.disableConnectionPush(connection: connection, transport: transport)) == true
        }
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
        guard !isPushFixture else { return }
        _ = try? await gateway.retryCachedRegistration()
        await syncConnections()
    }

    private func syncConnections() async {
        guard let syncCoordinator else { return }
        let connections = self.connections
        let transports = self.transports
        _ = await syncCoordinator.syncAllConnections(connections) { connection in
            transports[connection.id]
        }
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
        var noted = sessions
        noted.note(connections, now: now)
        guard noted != sessions, let data = try? JSONEncoder().encode(noted) else { return }
        sessions = noted
        UserDefaults.standard.set(data, forKey: Self.sessionsKey)
    }

    private func opened(_ tap: PushNotificationTap) async {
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

    /// A banner was tapped. Swiping one away on the lock screen is not a tap, and a notification
    /// that names no wake is not one of this app's: neither opens anything.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let tap = PushNotificationTap(response) else {
            completionHandler()
            return
        }
        Task { @MainActor [weak self] in await self?.opened(tap) }
        completionHandler()
    }
}
