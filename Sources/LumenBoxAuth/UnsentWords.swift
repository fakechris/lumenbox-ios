import LumenBoxStorage

/// What the person wrote for an installation and this phone still holds: drafts, questions for
/// side chats, messages waiting to be sent or refused, answers waiting to be sent, and what the share sheet put in. It goes with the
/// installation, so leaving one says how many there are. Counted here, as only this phone knows.
@MainActor
public enum UnsentWords {
    public static func count(connectionId: String, store: InstallationStore, drafts: ConversationDrafts) -> Int {
        let written = drafts.count(installation: connectionId)
        guard let offline = try? store.offlineStore(forConnectionId: connectionId) else { return written }
        // A message waiting to be sent is in the queue, and one refused for good is only kept. One that is
        // kept, not refused and not in the queue was sent, and is let go of when its conversation opens.
        let messages = Set((try? offline.pendingOutboundActions().map(\.clientMessageId)) ?? [])
            .union(KeptMessages.all(in: offline).filter { $0.message.refusal != nil }.map(\.id))
        let shares = ((try? ShareQueue(store: offline).pending()) ?? []).filter { $0.sentAt == nil }
        return written + messages.count + shares.count
    }
}
