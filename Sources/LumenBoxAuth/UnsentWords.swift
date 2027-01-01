import LumenBoxStorage

/// What the person wrote for an installation and this phone still holds: drafts, messages waiting to
/// be sent or refused, answers waiting to be sent, and what the share sheet put in. It goes with the
/// installation, so leaving one says how many there are. Counted here, as only this phone knows.
@MainActor
public enum UnsentWords {
    public static func count(connectionId: String, store: InstallationStore, drafts: ConversationDrafts) -> Int {
        let written = drafts.count(installation: connectionId)
        guard let offline = try? store.offlineStore(forConnectionId: connectionId) else { return written }
        // A message waiting to be sent is kept twice, under one id: in the queue, and with its files' names.
        let messages = Set((try? offline.pendingOutboundActions().map(\.clientMessageId)) ?? [])
            .union(KeptMessages.all(in: offline).map(\.id))
        let shares = ((try? ShareQueue(store: offline).pending()) ?? []).filter { $0.sentAt == nil }
        return written + messages.count + shares.count
    }
}
