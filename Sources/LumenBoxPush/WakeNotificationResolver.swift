import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport

public enum LumenPushToken {
    private static let pattern = try! NSRegularExpression(pattern: #"^LumenPushToken\[[0-9A-Za-z]{22}\]$"#)

    public static func isValid(_ token: String) -> Bool {
        let range = NSRange(token.startIndex..<token.endIndex, in: token)
        return pattern.firstMatch(in: token, range: range) != nil
    }
}

public struct ResolvedBannerContent: Sendable, Equatable {
    public let title: String
    public let body: String
    public let usedFallback: Bool

    public init(title: String, body: String, usedFallback: Bool) {
        self.title = title
        self.body = body
        self.usedFallback = usedFallback
    }
}

/// Wake-Only pull resolver used inside `UNNotificationServiceExtension` (`docs/110 §5`):
/// receives `{ connId, seq }` with zero business cleartext, fetches `GET /api/v1/notifications/{seq}`
/// directly from the owner's Mac (`Noise_IK`) or organisation server, honours lock-screen redaction,
/// and degrades gracefully to the generic banner when offline.
public struct WakeNotificationResolver: Sendable {
    /// The banner's title when the installation's own name is not at hand: the product's name.
    public static let fallbackTitle = "LumenBox"

    private let store: InstallationStore
    private let transportForConnection: @Sendable (InstallationConnection) async -> (any APITransport)?
    /// What the banner says when nothing better could be fetched or shown: the caller's words, in
    /// the person's language.
    private let fallbackBody: String

    /// - Parameter fallbackBody: the banner's body when nothing better can be said; the app's words.
    public init(
        store: InstallationStore,
        fallbackBody: String,
        transportForConnection: @escaping @Sendable (InstallationConnection) async -> (any APITransport)?
    ) {
        self.store = store
        self.fallbackBody = fallbackBody
        self.transportForConnection = transportForConnection
    }

    public func resolve(_ wake: WakePayload, timeout: Duration? = nil) async -> ResolvedBannerContent {
        guard let timeout else { return await resolveWithoutTimeout(wake) }
        let fallback = fallbackContent
        return await WakeResolutionRace().run(
            timeout: timeout,
            fallback: fallback
        ) { await self.resolveWithoutTimeout(wake) }
    }

    private func resolveWithoutTimeout(_ wake: WakePayload) async -> ResolvedBannerContent {
        guard store.reloadConnectionsFromDisk(),
              let conn = store.connection(byConnId: wake.connId),
              !pushIsDisabled(for: conn) else {
            return ResolvedBannerContent(
                title: Self.fallbackTitle,
                body: fallbackBody,
                usedFallback: true
            )
        }
        guard let transport = await transportForConnection(conn),
              latestConnection(for: conn, wake: wake) != nil else { return fallbackContent }

        do {
            let res = try await transport.send(
                TransportRequest(method: "GET", path: "/api/v1/notifications/\(wake.seq)")
            )
            guard let currentConnection = latestConnection(for: conn, wake: wake) else { return fallbackContent }
            guard res.statusCode == 200 else {
                return ResolvedBannerContent(
                    title: currentConnection.displayName,
                    body: fallbackBody,
                    usedFallback: true
                )
            }
            let summary = try JSONDecoder().decode(NotificationSummary.self, from: res.body)
            if currentConnection.redactLockScreenNotifications {
                return ResolvedBannerContent(
                    title: currentConnection.displayName,
                    body: fallbackBody,
                    usedFallback: false
                )
            }
            return ResolvedBannerContent(
                title: summary.title,
                body: summary.body,
                usedFallback: false
            )
        } catch {
            guard let currentConnection = latestConnection(for: conn, wake: wake) else { return fallbackContent }
            return ResolvedBannerContent(
                title: currentConnection.displayName,
                body: fallbackBody,
                usedFallback: true
            )
        }
    }

    private var fallbackContent: ResolvedBannerContent {
        ResolvedBannerContent(title: Self.fallbackTitle, body: fallbackBody, usedFallback: true)
    }

    private func pushIsDisabled(for connection: InstallationConnection) -> Bool {
        guard let offline = try? store.offlineStore(forConnectionId: connection.id) else { return true }
        do {
            guard let preferences = try offline.value(
                ConnectionPushPreferences.self,
                table: "pushPreferences",
                key: "self"
            ) else { return false }
            return preferences.level == .off
        } catch {
            return true
        }
    }

    private func latestConnection(
        for original: InstallationConnection,
        wake: WakePayload
    ) -> InstallationConnection? {
        guard store.reloadConnectionsFromDisk(),
              let current = store.connection(byId: original.id),
              current.connId == wake.connId,
              current.installationSessionID == original.installationSessionID,
              current.kind == original.kind,
              current.serverOriginOrRelayURL == original.serverOriginOrRelayURL,
              !pushIsDisabled(for: current) else { return nil }
        return current
    }
}

private final class WakeResolutionRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ResolvedBannerContent, Never>?
    private var operationTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?

    func run(
        timeout: Duration,
        fallback: ResolvedBannerContent,
        operation: @escaping @Sendable () async -> ResolvedBannerContent
    ) async -> ResolvedBannerContent {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock { self.continuation = continuation }
                guard !Task.isCancelled else {
                    finish(fallback)
                    return
                }
                let operationTask = Task { self.finish(await operation()) }
                let timeoutTask = Task {
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    self.finish(fallback)
                }
                let alreadyFinished = lock.withLock { () -> Bool in
                    guard self.continuation != nil else { return true }
                    self.operationTask = operationTask
                    self.timeoutTask = timeoutTask
                    return false
                }
                if alreadyFinished {
                    operationTask.cancel()
                    timeoutTask.cancel()
                }
            }
        } onCancel: {
            self.finish(fallback)
        }
    }

    private func finish(_ content: ResolvedBannerContent) {
        let completion = lock.withLock {
            () -> (CheckedContinuation<ResolvedBannerContent, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
            guard let continuation else { return (nil, nil, nil) }
            self.continuation = nil
            let operationTask = self.operationTask
            let timeoutTask = self.timeoutTask
            self.operationTask = nil
            self.timeoutTask = nil
            return (continuation, operationTask, timeoutTask)
        }
        completion.1?.cancel()
        completion.2?.cancel()
        completion.0?.resume(returning: content)
    }
}
