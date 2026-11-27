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
    public static let fallbackTitle = "LumenBox"
    public static let fallbackBody = "An item needs your attention"

    private let store: InstallationStore
    private let transportForConnection: @Sendable (InstallationConnection) -> APITransport?

    public init(
        store: InstallationStore,
        transportForConnection: @escaping @Sendable (InstallationConnection) -> APITransport?
    ) {
        self.store = store
        self.transportForConnection = transportForConnection
    }

    public func resolve(_ wake: WakePayload) async -> ResolvedBannerContent {
        guard let conn = store.connection(byConnId: wake.connId),
              let transport = transportForConnection(conn) else {
            return ResolvedBannerContent(
                title: Self.fallbackTitle,
                body: Self.fallbackBody,
                usedFallback: true
            )
        }

        do {
            let res = try await transport.send(
                TransportRequest(method: "GET", path: "/api/v1/notifications/\(wake.seq)")
            )
            guard res.statusCode == 200 else {
                return ResolvedBannerContent(
                    title: conn.displayName,
                    body: Self.fallbackBody,
                    usedFallback: true
                )
            }
            let summary = try JSONDecoder().decode(NotificationSummary.self, from: res.body)
            if conn.redactLockScreenNotifications {
                return ResolvedBannerContent(
                    title: conn.displayName,
                    body: Self.fallbackBody,
                    usedFallback: false
                )
            }
            return ResolvedBannerContent(
                title: summary.title,
                body: summary.body,
                usedFallback: false
            )
        } catch {
            return ResolvedBannerContent(
                title: conn.displayName,
                body: Self.fallbackBody,
                usedFallback: true
            )
        }
    }
}
