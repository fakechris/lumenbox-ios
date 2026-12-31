import LumenBoxHealth
import Foundation
import CoreFoundation
import LumenBoxAuth
import LumenBoxStorage
import LumenBoxTransport
import UserNotifications
import LumenBoxContract
import LumenBoxPush
import Dispatch

/// Each wake this extension is called for, written down as it ends (`WakeLedger`, `INV-2701`) —
/// when, for which connection, and whether the notification was read — for the app to say when
/// this phone was last woken. Never a word of the notification.
private let wakes = WakeLedger(
    defaults: UserDefaults(suiteName: "group.com.lumenopen.lumenbox") ?? .standard
)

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
        let reference = WakeNotificationReference(userInfo: request.content.userInfo)
        let journey = reference == nil ? nil : Journeys.shared.begin(.notification)
        let completion = NotificationServiceCompletion(
            handler: contentHandler,
            fallback: fallback,
            onFinished: { isFallback, timedOut in
                Journeys.shared.finish(journey, timedOut ? .timeout : isFallback ? .unavailable : .success)
                if let reference {
                    wakes.note(connId: reference.connId, outcome: isFallback ? .fallback : .read)
                }
            }
        )
        completionLock.withLock { activeCompletion = completion }
        completion.scheduleTimeout()

        // Not one of this app's wakes, when it named none: nothing is written of it either.
        guard let reference else {
            completion.finishFallback()
            return
        }
        // Until the notification is read the banner says only which wake it is for: a fallback
        // names no item, whatever the push itself carried (`INV-2687`).
        fallback.userInfo = WakeNotificationReference(wake: reference.wake).objectUserInfo
        guard let resolver = Self.makeResolver() else {
            completion.finishFallback()
            return
        }

        let resolutionTask = Task {
            let resolved = await resolver.resolve(reference.wake, timeout: .seconds(20))
            completion.finish(completion.content(for: resolved, of: reference), isFallback: resolved.usedFallback)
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
        completion?.finishFallback(timedOut: true)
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
            fallbackBody: String(localized: "An item needs your attention"),
            openToReadBody: String(localized: "Open LumenBox to read it."),
            decidesFromBanner: {
                let defaults = UserDefaults(suiteName: Self.appGroupIdentifier) ?? .standard
                return !AppLock.isEnabled(in: defaults)
            }
        ) { connection in
            switch connection.kind {
            case .personalMac:
                let session = PersonalRelaySession(store: store, keychain: keychain, connectionId: connection.id, lockFileURL: lockFileURL)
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
    /// Told once, with whether the banner shown is the fallback: by the resolver's own word where
    /// one was read — it may fall back on an installation that answers, and a read banner may
    /// bear any title, the fallback's included — and so always for the timeout's, or nothing being
    /// reached.
    private let onFinished: (_ isFallback: Bool, _ timedOut: Bool) -> Void
    private var handler: ((UNNotificationContent) -> Void)?
    private var timeout: DispatchWorkItem?

    init(
        handler: @escaping (UNNotificationContent) -> Void,
        fallback: UNMutableNotificationContent,
        onFinished: @escaping (_ isFallback: Bool, _ timedOut: Bool) -> Void
    ) {
        self.handler = handler
        self.fallback = fallback
        self.onFinished = onFinished
    }

    func scheduleTimeout() {
        let timeout = DispatchWorkItem { [weak self] in self?.finishFallback(timedOut: true) }
        lock.withLock { self.timeout = timeout }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: timeout)
    }

    /// The banner as resolved. What it says about itself is the wake, and the item once the
    /// notification was read — the reference is not among the words redaction hides — and nothing
    /// else (`INV-2687`); a fallback keeps the wake alone.
    func content(for resolved: ResolvedBannerContent, of reference: WakeNotificationReference) -> UNNotificationContent {
        let content = (fallback.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
        content.title = resolved.title
        content.body = resolved.body
        if let itemId = resolved.itemId {
            content.userInfo = reference.naming(itemId: itemId, kind: resolved.kind).objectUserInfo
        }
        // The buttons the item offers now (`NeedsYouNotificationCategory`, `INV-2283`, `INV-2699`),
        // as the app registered them; none where it offers none, under redaction, or under App Lock.
        content.categoryIdentifier = resolved.category?.rawValue ?? ""
        // Ordinary "needs you" items stay active (never time-sensitive); quiet hours are passive;
        // only server-escalated urgent events use time-sensitive (`INV-2699`).
        switch resolved.interruption {
        case .passive: content.interruptionLevel = .passive
        case .active: content.interruptionLevel = .active
        case .timeSensitive: content.interruptionLevel = .timeSensitive
        }
        // That one installation's share of what waits; the app counts every installation while it
        // is open (`INV-2697`).
        if let badge = resolved.badge {
            content.badge = NSNumber(value: badge)
        }
        return content
    }

    func finishFallback(timedOut: Bool = false) {
        finish(fallback, isFallback: true, timedOut: timedOut)
    }

    /// Handing the system its banner, once; `isFallback` says whether it is the fallback, for the
    /// ledger (`WakeLedger`) — said by whoever knows, never read off the title.
    func finish(_ content: UNNotificationContent, isFallback: Bool, timedOut: Bool = false) {
        let completionHandler = lock.withLock { () -> ((UNNotificationContent) -> Void)? in
            guard let completionHandler = self.handler else { return nil }
            self.handler = nil
            timeout?.cancel()
            timeout = nil
            return completionHandler
        }
        guard let completionHandler else { return }
        onFinished(isFallback, timedOut)
        completionHandler(content)
    }
}
