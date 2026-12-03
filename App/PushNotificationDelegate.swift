import Foundation
import LumenBoxAuth
import LumenBoxContract
import LumenBoxPush
import LumenBoxStorage
import LumenBoxTransport
import Observation
import UIKit
import UserNotifications

@MainActor
@Observable
final class PushNotificationDelegate: NSObject, UIApplicationDelegate {
    private let gateway: PushGatewayClient
    private var syncCoordinator: DevicePushSyncCoordinator?
    private var coordinatorStore: InstallationStore?
    private var connections: [InstallationConnection] = []
    private var transports: [String: any APITransport] = [:]
    var cleanupWarningConnection: String?

    override init() {
        let keychain = SystemKeychainStore()
        gateway = PushGatewayClient(keychain: keychain)
        super.init()
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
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
}
