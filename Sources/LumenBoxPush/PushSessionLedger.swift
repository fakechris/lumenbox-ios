import Foundation
import LumenBoxStorage

/// Which sign-in of each installation a banner was delivered under, as far as this phone can
/// tell (`INV-2687`). A banner may sit in Notification Center for hours; by the time it is tapped
/// the installation may have been signed out and in again — another person, on a shared phone —
/// and what was delivered to the one before must open nothing under the one after. The banner's
/// `connId` does not say which: for an organisation it is the same at every sign-in. So the app
/// keeps, per connection, the sign-in it last saw and when that one began.
public struct PushSessionLedger: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        public let sessionID: UUID?
        /// When this sign-in began, as far as this phone can tell. Nil for one that was under way
        /// before the phone kept count: of when it began, nothing can be said.
        public let since: Date?
    }

    /// How much earlier than the moment a new sign-in was noticed a banner may have been
    /// delivered and still be taken as its own: the notice follows the sign-in by a moment.
    public static let noticeSlack: TimeInterval = 5

    /// By `connId`, the key a banner names its installation by.
    public private(set) var entries: [String: Entry] = [:]

    public init() {}

    /// The installations as they stand now, told as the app sees them change. A connection met
    /// for the first time has a sign-in that began before this count. One met under another
    /// sign-in than last time — signed out and in again — has one that began now; a banner
    /// delivered before it is of the one before.
    public mutating func note(_ connections: [InstallationConnection], now: Date) {
        for connection in connections {
            if let known = entries[connection.connId], known.sessionID == connection.installationSessionID {
                continue
            }
            entries[connection.connId] = Entry(
                sessionID: connection.installationSessionID,
                since: entries[connection.connId] == nil ? nil : now.addingTimeInterval(-Self.noticeSlack)
            )
        }
    }

    /// Whether a banner delivered at `deliveredAt` belongs to the sign-in `connection` is in now.
    /// False only where it can be said: delivered before the current sign-in began. Of a sign-in
    /// whose beginning is not known nothing is said, and it is taken as the same.
    public func isOfCurrentSession(_ connection: InstallationConnection, deliveredAt: Date) -> Bool {
        guard let entry = entries[connection.connId],
              entry.sessionID == connection.installationSessionID,
              let since = entry.since else { return true }
        return deliveredAt >= since
    }
}
