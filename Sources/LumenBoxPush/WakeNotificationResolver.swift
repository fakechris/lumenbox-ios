import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport

public protocol WakeNotificationTransport: APITransport {
    func closeForWakeNotification() async
}

public enum LumenPushToken {
    private static let pattern = try! NSRegularExpression(pattern: #"^LumenPushToken\[[0-9A-Za-z]{22}\]$"#)

    public static func isValid(_ token: String) -> Bool {
        let range = NSRange(token.startIndex..<token.endIndex, in: token)
        return pattern.firstMatch(in: token, range: range) != nil
    }
}

public struct ResolvedBannerContent: Sendable, Equatable {
    /// How strongly the notification interrupts (`INV-2699`): ordinary "needs you" items stay
    /// `.active` (never `.timeSensitive`), quiet-hours items are `.passive`, and only server-escalated
    /// urgent events use `.timeSensitive`.
    public enum Interruption: Equatable, Sendable {
        case passive
        case active
        case timeSensitive
    }

    public let title: String
    public let body: String
    public let usedFallback: Bool
    /// What waits in the installation the push named, when that could be said: that installation's
    /// share of the badge on the app's icon (`NeedsYouBadgeShare`, `INV-2697`). Nil leaves the
    /// badge as it is.
    public let badge: Int?
    /// The item the notification names, and its kind's name, once the notification was read —
    /// under lock-screen redaction too: the words are what the lock screen may not show, and the
    /// reference is not shown (`INV-2687`). Nil on a fallback: it names nothing.
    public let itemId: String?
    public let kind: String?
    /// The buttons the banner has (`NeedsYouNotificationCategory`, `INV-2283`, `INV-2699`): only
    /// when lock-screen redaction is off, the app's own lock is off, and the notification was read.
    public let category: NeedsYouNotificationCategory?
    public let interruption: Interruption

    public init(
        title: String,
        body: String,
        usedFallback: Bool,
        badge: Int? = nil,
        itemId: String? = nil,
        kind: String? = nil,
        category: NeedsYouNotificationCategory? = nil,
        interruption: Interruption = .active
    ) {
        self.title = title
        self.body = body
        self.usedFallback = usedFallback
        self.badge = badge
        self.itemId = itemId
        self.kind = kind
        self.category = category
        self.interruption = interruption
    }
}

/// Wake-Only pull resolver used inside `UNNotificationServiceExtension` (`docs/110 §5`, `INV-2699`):
/// receives `{ connId, seq }` with zero business cleartext, fetches `GET /api/v1/notifications/{seq}`
/// directly from the owner's Mac (`Noise_IK`) or organisation server, honours lock-screen redaction
/// (default on), keeps approval descriptions, draft bodies and secrets out of every notification,
/// omits action buttons when the app's own lock is on, and degrades gracefully to the generic
/// banner when offline.
public struct WakeNotificationResolver: Sendable {
    /// The banner's title when the installation's own name is not at hand: the product's name.
    public static let fallbackTitle = "LumenBox"

    private let store: InstallationStore
    private let transportForConnection: @Sendable (InstallationConnection) async -> (any APITransport)?
    /// What the banner says when nothing better could be fetched or shown: the caller's words, in
    /// the person's language.
    private let fallbackBody: String
    /// Generic body used when an item's body must never enter a notification — approval commands,
    /// draft bodies, and secrets (`INV-2699`).
    private let openToReadBody: String
    /// Whether the banner may offer quick-action buttons: false when the app's own lock is on
    /// (`INV-2699`), so nothing is decided behind it.
    private let decidesFromBanner: @Sendable () -> Bool

    /// - Parameters:
    ///   - fallbackBody: the banner's body when nothing better can be said; the app's words.
    ///   - openToReadBody: body shown when sensitive text (`approval`, `outbox`, `secret`) is
    ///     withheld from the banner; defaults to `fallbackBody`.
    ///   - decidesFromBanner: whether quick-action buttons may be attached (false under App Lock).
    public init(
        store: InstallationStore,
        fallbackBody: String,
        openToReadBody: String? = nil,
        decidesFromBanner: @escaping @Sendable () -> Bool = { true },
        transportForConnection: @escaping @Sendable (InstallationConnection) async -> (any APITransport)?
    ) {
        self.store = store
        self.fallbackBody = fallbackBody
        self.openToReadBody = openToReadBody ?? fallbackBody
        self.decidesFromBanner = decidesFromBanner
        self.transportForConnection = transportForConnection
    }

    public func resolve(_ wake: WakePayload, timeout: Duration? = nil) async -> ResolvedBannerContent {
        guard let timeout else { return await resolveWithoutTimeout(wake) }
        let fallback = fallbackContent
        return await PushOperationDeadline.run(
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
        guard let transport = await transportForConnection(conn) else { return fallbackContent }
        guard !Task.isCancelled, latestConnection(for: conn, wake: wake) != nil else {
            await close(transport)
            return fallbackContent
        }

        let response: TransportResponse
        do {
            response = try await withTaskCancellationHandler {
                try await transport.send(
                    TransportRequest(method: "GET", path: "/api/v1/notifications/\(wake.seq)")
                )
            } onCancel: {
                if let closable = transport as? any WakeNotificationTransport {
                    Task { await closable.closeForWakeNotification() }
                }
            }
        } catch {
            await close(transport)
            guard let currentConnection = latestConnection(for: conn, wake: wake) else { return fallbackContent }
            return ResolvedBannerContent(
                title: currentConnection.displayName,
                body: fallbackBody,
                usedFallback: true
            )
        }
        await close(transport)
        do {
            guard let currentConnection = latestConnection(for: conn, wake: wake) else { return fallbackContent }
            guard response.statusCode == 200 else {
                return ResolvedBannerContent(
                    title: currentConnection.displayName,
                    body: fallbackBody,
                    usedFallback: true
                )
            }
            let summary = try JSONDecoder().decode(NotificationSummary.self, from: response.body)
            // The badge counts what this phone knows of the installation named, and the item if it
            // is one still to be counted. What the lock screen may not show does not change that.
            let badge = NeedsYouBadgeShare.of(
                currentConnection,
                in: store,
                arrived: summary.kind == .known(.work) ? nil : summary.itemId
            )
            let interruption: ResolvedBannerContent.Interruption =
                summary.urgent == true ? .timeSensitive
                : (summary.silent == true ? .passive : .active)
            if currentConnection.redactLockScreenNotifications {
                return ResolvedBannerContent(
                    title: currentConnection.displayName,
                    body: fallbackBody,
                    usedFallback: false,
                    // Its words hidden on the lock screen: no button decides what was not read.
                    badge: badge,
                    itemId: summary.itemId,
                    kind: summary.kind.rawValue,
                    interruption: interruption
                )
            }
            // Never in any notification, even with lock-screen redaction off (`INV-2699`):
            // - secret: neither the secret's name (title) nor its description (body)
            // - approval: body carries `approval.description` (commands, paths, arguments)
            // - outbox: body carries `draft.body` (the unsent draft text)
            let title: String
            let body: String
            switch summary.kind {
            case .known(.secret):
                title = currentConnection.displayName
                body = openToReadBody
            case .known(.approval), .known(.outbox):
                title = summary.title
                body = openToReadBody
            default:
                title = summary.title
                body = summary.body
            }
            let category = decidesFromBanner()
                ? NeedsYouNotificationCategory.of(
                    kind: summary.kind, actions: summary.actions, stepUpRequired: summary.stepUpRequired
                )
                : nil
            return ResolvedBannerContent(
                title: title,
                body: body,
                usedFallback: false,
                badge: badge,
                itemId: summary.itemId,
                kind: summary.kind.rawValue,
                category: category,
                interruption: interruption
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

    private func close(_ transport: any APITransport) async {
        guard let closable = transport as? any WakeNotificationTransport else { return }
        await closable.closeForWakeNotification()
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
