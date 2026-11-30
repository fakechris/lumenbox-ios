import Foundation
import LumenBoxContract

/// The last `Needs you` list of an installation, kept in its encrypted cache (`docs/110 §2`): read
/// while the Mac sleeps or is away, in place of what cannot be fetched (`docs/110 §3.3`).
public enum InboxCache {
    private static let table = "inbox"
    private static let key = "items"

    public static func write(_ items: [InboxItem], to store: ConnectionOfflineStore) throws {
        try store.put(items, table: table, key: key)
    }

    /// What was last written, oldest first; nothing when none was.
    public static func items(in store: ConnectionOfflineStore) throws -> [InboxItem] {
        try store.value([InboxItem].self, table: table, key: key) ?? []
    }
}
