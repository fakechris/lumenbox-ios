import Foundation
import LumenBoxContract
import LumenBoxStorage

/// Who said a message of the record, as far as the record says (`INV-2995`). A message carries who
/// said it only for another agent (`from`, its name) and for a person in an outside chat (`from`,
/// the chat); a person on the page or on a phone has no `from`, and in an organisation every member
/// with access to the agent writes in the agent's own conversation. So in an organisation a person's
/// words are this phone's only when it sent them (`ConversationFlow.wasSentFromHere`), and whose
/// they are otherwise is not said. What that says to the person is the app's to say
/// (`App/Localization.swift`).
public enum MessageSpeaker: Equatable, Sendable {
    /// The person on this phone: sent from here, or — on a personal installation, which has the one
    /// Owner — the Owner, from wherever they wrote.
    case me
    /// The agent of the conversation.
    case agent
    /// Another agent, by the name `from` gives it.
    case teammate(String)
    /// A person in an outside chat, which `from` names.
    case personIn(String)
    /// A person on the page or on a phone, in an organisation. Which member is not said, so it is
    /// not this phone's unless it was sent from here.
    case member
    /// Nothing anybody said: a turn nobody typed, how a turn ended, what the agent did.
    case unsaid

    /// - Parameter sentFromHere: whether the message is one this phone sent.
    public static func of(
        _ message: Message,
        on installation: InstallationConnection.Kind,
        sentFromHere: Bool
    ) -> MessageSpeaker {
        switch message.kind {
        case .known(.person):
            if let from = message.from, !from.isEmpty { return .personIn(from) }
            return sentFromHere || installation == .personalMac ? .me : .member
        case .known(.agent):
            return .agent
        case .known(.teammate):
            return .teammate(message.from ?? "")
        case .known(.notice), .known(.status), .known(.steps), .known(.card), .known(.question), .other:
            return .unsaid
        }
    }
}
