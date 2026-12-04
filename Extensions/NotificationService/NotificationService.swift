import Foundation
import CoreFoundation
import LumenBoxAuth
import LumenBoxStorage
import LumenBoxTransport
import UserNotifications
import LumenBoxContract
import LumenBoxPush
import Dispatch

public final class NotificationService: UNNotificationServiceExtension {
    private static let appGroupIdentifier = "group.com.lumenopen.lumenbox"
    private let completionLock = NSLock()
    private var activeCompletion: NotificationServiceCompletion?
    private var activeResolutionTask: Task<Void, Never>?

    public override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        let fallback = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        fallback.title = WakeNotificationResolver.fallbackTitle
        fallback.body = String(localized: "An item needs your attention")
        let completion = NotificationServiceCompletion(handler: contentHandler, fallback: fallback)
        completionLock.withLock { activeCompletion = completion }
        completion.scheduleTimeout()

        guard let wake = Self.wakePayload(from: request.content.userInfo),
              let resolver = Self.makeResolver() else {
            completion.finishFallback()
            return
        }

        let resolutionTask = Task {
            let resolved = await resolver.resolve(wake, timeout: .seconds(20))
            completion.finish(completion.content(for: resolved))
        }
        completionLock.withLock { activeResolutionTask = resolutionTask }
    }

    public override func serviceExtensionTimeWillExpire() {
        let (completion, resolutionTask) = completionLock.withLock {
            let values = (activeCompletion, activeResolutionTask)
            activeResolutionTask = nil
            return values
        }
        resolutionTask?.cancel()
        completion?.finishFallback()
    }

    private static func wakePayload(from userInfo: [AnyHashable: Any]) -> WakePayload? {
        guard let connId = userInfo["connId"] as? String,
              !connId.isEmpty,
              let sequence = userInfo["seq"] as? NSNumber,
              CFGetTypeID(sequence) != CFBooleanGetTypeID(),
              let seq = Int(exactly: sequence.int64Value),
              seq >= 0 else { return nil }
        return WakePayload(connId: connId, seq: seq)
    }

    private static func makeResolver() -> WakeNotificationResolver? {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ), let keychainGroup = Bundle.main.object(
            forInfoDictionaryKey: "LumenBoxSharedKeychainAccessGroup"
        ) as? String, !keychainGroup.isEmpty else { return nil }

        let keychain = SystemKeychainStore(accessGroup: keychainGroup)
        guard let store = try? InstallationStore(
            keychain: keychain,
            rootDirectory: container.appendingPathComponent("installations", isDirectory: true)
        ) else { return nil }
        let lockFileURL = container.appendingPathComponent("device-refresh.lock")

        return WakeNotificationResolver(
            store: store,
            fallbackBody: String(localized: "An item needs your attention")
        ) { connection in
            switch connection.kind {
            case .personalMac:
                let session = PersonalRelaySession(store: store, keychain: keychain, lockFileURL: lockFileURL)
                return await withTaskCancellationHandler {
                    do {
                        _ = try await session.connect()
                        guard !Task.isCancelled else {
                            await session.disconnect()
                            return nil
                        }
                        let transport = try await session.transport()
                        guard !Task.isCancelled else {
                            await session.disconnect()
                            return nil
                        }
                        return PersonalWakeTransport(transport: transport, session: session)
                    } catch {
                        await session.disconnect()
                        return nil
                    }
                } onCancel: {
                    Task { await session.disconnect() }
                }
            case .organisation:
                guard let origin = URL(string: connection.serverOriginOrRelayURL), origin.scheme == "https" else {
                    return nil
                }
                let transport = DirectHTTPSTransport(
                    baseURL: origin,
                    connectionId: connection.id,
                    store: store
                )
                let session = DeviceSession(
                    connectionId: connection.id,
                    transport: transport,
                    keychain: keychain,
                    store: store,
                    lockFileURL: lockFileURL,
                    installation: connection
                )
                guard await session.restore() else { return nil }
                return DeviceAuthenticatedTransport(session: session)
            }
        }
    }
}

private struct PersonalWakeTransport: WakeNotificationTransport {
    let transport: any APITransport
    let session: PersonalRelaySession

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        try await withTaskCancellationHandler {
            do {
                let response = try await transport.send(request)
                await closeForWakeNotification()
                return response
            } catch {
                await closeForWakeNotification()
                throw error
            }
        } onCancel: {
            Task { await session.disconnect() }
        }
    }

    func closeForWakeNotification() async {
        await session.disconnect()
    }
}

private final class NotificationServiceCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private let fallback: UNMutableNotificationContent
    private var handler: ((UNNotificationContent) -> Void)?
    private var timeout: DispatchWorkItem?

    init(handler: @escaping (UNNotificationContent) -> Void, fallback: UNMutableNotificationContent) {
        self.handler = handler
        self.fallback = fallback
    }

    func scheduleTimeout() {
        let timeout = DispatchWorkItem { [weak self] in self?.finishFallback() }
        lock.withLock { self.timeout = timeout }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
    }

    func content(for resolved: ResolvedBannerContent) -> UNNotificationContent {
        let content = (fallback.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        content.title = resolved.title
        content.body = resolved.body
        // That one installation's share of what waits; the app counts every installation while it
        // is open (`INV-2697`).
        if let badge = resolved.badge {
            content.badge = NSNumber(value: badge)
        }
        return content
    }

    func finishFallback() {
        finish(fallback)
    }

    func finish(_ content: UNNotificationContent) {
        let completionHandler = lock.withLock { () -> ((UNNotificationContent) -> Void)? in
            guard let completionHandler = self.handler else { return nil }
            self.handler = nil
            timeout?.cancel()
            timeout = nil
            return completionHandler
        }
        completionHandler?(content)
    }
}
