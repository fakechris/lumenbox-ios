import Foundation
import LumenBoxContract

/// What a person was writing in a conversation, and what they had attached to it, kept while they
/// are elsewhere and brought back when they return (`INV-2666`). By installation and conversation,
/// so one is never shown in another. Kept in memory only: words not sent are not written down, and
/// an upload is the server's, which lets it go after a day.
@MainActor
public final class ConversationDrafts {
    public struct Draft: Equatable, Sendable {
        public var text = ""
        public var attachments: [Upload] = []

        public init(text: String = "", attachments: [Upload] = []) {
            self.text = text
            self.attachments = attachments
        }

        /// Words that are only whitespace are none.
        public var isEmpty: Bool {
            text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty
        }
    }

    private struct Place: Hashable {
        let installation: String
        let conversation: String
    }

    private var kept: [Place: Draft] = [:]

    public init() {}

    public var count: Int { kept.count }

    /// What is kept for a conversation of an installation: nothing, when nothing is.
    public func draft(installation: String, conversation: String) -> Draft {
        kept[Place(installation: installation, conversation: conversation)] ?? Draft()
    }

    /// Keeps it for that conversation. An empty one is let go of, so sending clears it.
    public func keep(_ draft: Draft, installation: String, conversation: String) {
        let place = Place(installation: installation, conversation: conversation)
        kept[place] = draft.isEmpty ? nil : draft
    }

    /// Lets go of every conversation's draft of an installation — for when it is signed out of or
    /// forgotten — and says how many there were.
    @discardableResult
    public func forget(installation: String) -> Int {
        let places = kept.keys.filter { $0.installation == installation }
        for place in places { kept[place] = nil }
        return places.count
    }
}
