import Foundation
import LumenBoxContract
import LumenBoxStorage

/// The badge's share of one installation (`INV-2697`): what waits there as this phone's own
/// encrypted copy last knew it, and the item a push just named when that copy does not hold it yet.
///
/// While the app is open it counts every installation and sets the badge itself. A push names one
/// installation (`{ connId, seq }`) and runs where nothing else can be asked, so it can only say
/// that one's share: the other installations' are not in it until the app is opened again. That is
/// the discount the issue registers, not an oversight.
public enum NeedsYouBadgeShare {
    /// - Parameters:
    ///   - arrived: the inbox item the push names, when it names one. A notification about ended
    ///     work names a card of work, which is not something waiting.
    /// - Returns: nil when this phone's copy of what waits there cannot be read: that is not known
    ///   to be nothing, and the badge is left as it is.
    public static func of(_ connection: InstallationConnection, in store: InstallationStore, arrived item: String? = nil) -> Int? {
        guard let waiting = waitingItems(of: connection, in: store) else { return nil }
        let named = item.map { id in waiting.contains { $0.id == id } ? 0 : 1 } ?? 0
        return waiting.count + named
    }

    /// What this phone's copy holds — nothing, when nothing was ever read there; nil when the copy
    /// cannot be read, which is not the same thing.
    private static func waitingItems(of connection: InstallationConnection, in store: InstallationStore) -> [InboxItem]? {
        guard let offline = try? store.offlineStore(forConnectionId: connection.id) else { return nil }
        return try? InboxCache.items(in: offline)
    }
}
