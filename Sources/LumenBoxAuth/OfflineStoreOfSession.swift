import Foundation
import LumenBoxStorage

/// A connection's encrypted store, as what was made under one session of its installation sees it
/// (`INV-2994`).
///
/// A conversation, the list, the inbox, the board, the roster — each keeps, for as long as it
/// lives, the session current when it was made. Once another is current, because the person signed
/// in again or someone else did on this phone, what was made under the old one is given nothing of
/// the installation's: its writes reach neither the new session's queue nor its cache, and it
/// reads neither. What the person wrote there is said back to them, to send from what the new
/// session opens. A list hands its own down to the conversations it opens, so they are replaced
/// with it.
struct OfflineStoreOfSession {
    let kind: InstallationConnection.Kind?
    private let store: InstallationStore
    private let connectionId: String
    private let sessionID: UUID?

    /// Under the session that stands now.
    init(store: InstallationStore, connectionId: String) {
        self.store = store
        self.connectionId = connectionId
        let connection = store.connection(byId: connectionId)
        kind = connection?.kind
        sessionID = connection?.installationSessionID
    }

    /// The connection's store, while this session is the one that stands.
    func offline() throws -> ConnectionOfflineStore? {
        try store.offlineStore(forConnectionId: connectionId, underSession: sessionID)
    }

    /// Whether another session of the installation stands now, and this is of one that was — or
    /// the installation is no longer listed at all.
    var isReplaced: Bool {
        guard let current = store.connection(byId: connectionId) else { return true }
        return current.installationSessionID != sessionID
    }
}
