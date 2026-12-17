import Foundation
import LumenBoxContract
import LumenBoxPush
import LumenBoxStorage

/// What waits in an installation, as read when a banner was tapped: the list as it stands now, or
/// that it could not be read.
public enum InboxReading: Equatable, Sendable {
    case read([InboxItem])
    case unreadable

    /// The item among what was read; nil when nothing could be read.
    public func item(_ id: String) -> InboxItem? {
        guard case .read(let items) = self else { return nil }
        return items.first { $0.id == id }
    }
}

/// Where a tap on a banner opens (`INV-2687`).
public enum PushNotificationRoute: Equatable, Sendable {
    /// The installation is gone from this phone, or was signed in again since the banner was
    /// delivered: nowhere at all.
    case nowhere
    /// A completed task could not be opened.
    case board(installationId: String)
    /// A completion names a task, independently of what is in the inbox.
    case completedTask(installationId: String, workId: String)
    /// The task's page.
    case task(installationId: String, workId: String)
    /// The conversation whose dock holds the item; it finds and opens it.
    case conversation(installationId: String, conversationId: String, itemId: String)
    /// 「需要你」, finding the item where there is one to find. `gone`: the list was read and the
    /// item is no longer in it — said there, not as a failure.
    case needsYou(installationId: String, itemId: String?, gone: Bool)
}

/// Where a tapped banner goes. Decided at the tap, from what waits now: a banner may sit in
/// Notification Center for hours, and the item it names may be answered, have run out, or gone
/// over to another conversation since. The banner only names the item; the list read now says
/// where that is.
public enum PushNotificationRouting {
    public static func route(
        _ reference: WakeNotificationReference,
        connection: InstallationConnection?,
        deliveredAt: Date,
        sessions: PushSessionLedger,
        conversations: [Conversation],
        inbox: InboxReading
    ) -> PushNotificationRoute {
        // Removed from this phone, or signed out and in again since it was delivered: it is
        // another sign-in's, and opens nothing.
        guard let connection, sessions.isOfCurrentSession(connection, deliveredAt: deliveredAt) else {
            return .nowhere
        }
        if reference.isWork {
            guard let workId = reference.itemId, !workId.isEmpty else {
                return .board(installationId: connection.id)
            }
            return .completedTask(installationId: connection.id, workId: workId)
        }
        // A fallback banner names no item: what waits in the installation it came from is the nearest.
        guard let itemId = reference.itemId else {
            return .needsYou(installationId: connection.id, itemId: nil, gone: false)
        }
        // Not read now: what was last read is what the list shows, and finds the item if it is
        // still there. Not among what was read: it no longer waits, and the list says so.
        guard case .read(let items) = inbox else {
            return .needsYou(installationId: connection.id, itemId: itemId, gone: false)
        }
        guard let item = items.first(where: { $0.id == itemId }) else {
            return .needsYou(installationId: connection.id, itemId: nil, gone: true)
        }
        // The conversation its answer goes into; or the agent's own for an item that is with the
        // agent and about no task — its dock holds every item of the agent's. An item about a task
        // goes to the task's page, where what it asks of the person is answered.
        if let conversation = NeedDock.conversation(for: item, in: conversations),
           item.conversationId != nil || item.workId == nil {
            return .conversation(installationId: connection.id, conversationId: conversation.id, itemId: item.id)
        }
        if let workId = item.workId {
            return .task(installationId: connection.id, workId: workId)
        }
        return .needsYou(installationId: connection.id, itemId: item.id, gone: false)
    }

    public static func completionDestination(installationId: String, work: Work?) -> PushNotificationRoute {
        guard let work else { return .board(installationId: installationId) }
        return .task(installationId: installationId, workId: work.id)
    }
}
