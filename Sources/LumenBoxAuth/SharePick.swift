import Foundation
import Intents
import LumenBoxContract
import LumenBoxStorage

/// What the share sheet offers to send to, read from what the app last cached of the installation —
/// in the sheet's own process, asking no server (`INV-3048`).
public enum SharePick {
    /// The installation's agents as its roster last read them.
    public static func agents(in store: ConnectionOfflineStore) -> [Agent] {
        (try? store.value([Agent].self, table: "roster", key: "agents")) ?? []
    }

    /// The installation's conversations as its list last read them: those this phone may write in,
    /// as the list has them, what was written last first.
    public static func conversations(in store: ConnectionOfflineStore) -> [Conversation] {
        ((try? store.value([Conversation].self, table: "conversations", key: "list")) ?? []).filter(\.canWrite)
    }

    /// The agents with the one to offer first: by what was written last in any of their
    /// conversations; those never written to keep the roster's order after them.
    public static func suggested(agents: [Agent], conversations: [Conversation]) -> [Agent] {
        var last: [String: String] = [:]
        for conversation in conversations {
            let at = conversation.updatedAt ?? ""
            if (last[conversation.agentId] ?? "") < at { last[conversation.agentId] = at }
        }
        return agents.enumerated()
            .sorted { a, b in
                let (mine, theirs) = (last[a.element.id] ?? "", last[b.element.id] ?? "")
                return mine != theirs ? mine > theirs : a.offset < b.offset
            }
            .map(\.element)
    }
}

/// Tells the system the person sent a share to an agent, as a message to that agent
/// (`INSendMessageIntent`), so that the system may offer that agent in its share sheet next time
/// (`INV-3048`). What the system makes of it is its own: whether the suggestion shows is not
/// this phone's to say.
public enum ShareSuggestions {
    /// The message-to-an-agent intent for a share sent, with no word of the share in it.
    public static func sent(toAgent id: String, named name: String) -> INSendMessageIntent {
        let agent = INPerson(
            personHandle: INPersonHandle(value: id, type: .unknown), nameComponents: nil, displayName: name,
            image: nil, contactIdentifier: nil, customIdentifier: id
        )
        return INSendMessageIntent(
            recipients: [agent], content: nil, speakableGroupName: INSpeakableString(spokenPhrase: name),
            conversationIdentifier: "agent:" + id, serviceName: "LumenBox", sender: nil
        )
    }

    /// Tells the system; whether it takes it is not said here.
    public static func note(_ intent: INSendMessageIntent) {
        INInteraction(intent: intent, response: nil).donate()
    }
}
