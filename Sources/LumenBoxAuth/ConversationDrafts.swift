import Foundation
import LumenBoxContract
import Observation

/// What a person was writing in a conversation, and what they had attached to it, kept while they
/// are elsewhere and brought back when they return (`INV-2666`). By installation and conversation,
/// so one is never shown in another. Kept in memory only: words not sent are not written down, and
/// an upload is the server's, which lets it go after a day. The questions being written for side chats
/// are kept with the conversation they start from.
///
/// An installation gone from the phone takes its drafts with it, whatever way it went — signed
/// out of, forgotten, removed from the Mac, its access removed — and nothing is kept for it
/// afterwards: an upload that lands late writes nothing for an installation that no longer stands.
/// A screen shows the side-chat questions straight from here, so two screens of one conversation never
/// hold two versions; a message draft is the screen's own while it is open.
@MainActor
@Observable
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

    /// What was written for side chats in one conversation: by the message each starts from, and a
    /// question whose message is gone, until another is chosen for it.
    private struct Side {
        var questions: [String: SidechatDrafts] = [:]
        var recovered = ""

        var count: Int { questions.values.reduce(SidechatDraft(text: recovered).isEmpty ? 0 : 1) { $0 + $1.count } }
    }

    @ObservationIgnored private var kept: [Place: Draft] = [:]
    private var side: [Place: Side] = [:]
    /// Installations that were let go of, and for which nothing is kept until they stand again.
    @ObservationIgnored private var forgotten: Set<String> = []
    /// The installations that stood, as the list last had them: whoever is gone from it at the next
    /// reading is let go of, with drafts or without — a late upload must not make one.
    @ObservationIgnored private var standing: Set<String>?

    public init() {}

    public var count: Int { kept.count + side.values.reduce(0) { $0 + $1.count } }

    /// How much was written for one installation: each conversation's draft, and each question for a side chat.
    public func count(installation: String) -> Int {
        kept.keys.filter { $0.installation == installation }.count
            + side.reduce(0) { $0 + ($1.key.installation == installation ? $1.value.count : 0) }
    }

    /// What is kept for a conversation of an installation: nothing, when nothing is — or when the
    /// installation was let go of.
    public func draft(installation: String, conversation: String) -> Draft {
        guard !forgotten.contains(installation) else { return Draft() }
        return kept[Place(installation: installation, conversation: conversation)] ?? Draft()
    }

    /// Keeps it for that conversation. An empty one is let go of, so sending clears it. For an
    /// installation let go of, nothing is kept.
    public func keep(_ draft: Draft, installation: String, conversation: String) {
        guard !forgotten.contains(installation) else { return }
        kept[Place(installation: installation, conversation: conversation)] = draft.isEmpty ? nil : draft
    }

    /// Adds an upload to what is kept for that conversation — for one that lands after the person
    /// left, whose words are kept as they stand and not as the composer that sent it held them.
    /// Already there, it is not added twice; for an installation let go of, nothing is.
    public func attach(_ upload: Upload, installation: String, conversation: String) {
        guard !forgotten.contains(installation) else { return }
        let place = Place(installation: installation, conversation: conversation)
        var draft = kept[place] ?? Draft()
        guard !draft.attachments.contains(where: { $0.id == upload.id }) else { return }
        draft.attachments.append(upload)
        kept[place] = draft
    }

    /// The questions written for a side chat at one message of a conversation.
    public func sidechat(installation: String, conversation: String, message: String) -> SidechatDrafts {
        side[Place(installation: installation, conversation: conversation)]?.questions[message] ?? SidechatDrafts()
    }

    public func keep(_ questions: SidechatDrafts, installation: String, conversation: String, message: String) {
        change(installation: installation, conversation: conversation) {
            // A space typed first is no question yet, and the field that shows it still needs it back.
            $0.questions[message] = questions.current.text.isEmpty && questions.count == 0 ? nil : questions
        }
    }

    /// A side-chat question whose message is gone, waiting for the person to choose another.
    public func recoveredQuestion(installation: String, conversation: String) -> String {
        side[Place(installation: installation, conversation: conversation)]?.recovered ?? ""
    }

    public func keepRecovered(_ question: String, installation: String, conversation: String) {
        change(installation: installation, conversation: conversation) { $0.recovered = question }
    }

    private func change(installation: String, conversation: String, _ make: (inout Side) -> Void) {
        guard !forgotten.contains(installation) else { return }
        let place = Place(installation: installation, conversation: conversation)
        var now = side[place] ?? Side()
        make(&now)
        side[place] = now.questions.isEmpty && now.recovered.isEmpty ? nil : now
    }

    /// Lets go of every conversation's draft of an installation — for when it is signed out of or
    /// forgotten — and says how many there were.
    @discardableResult
    public func forget(installation: String) -> Int {
        forgotten.insert(installation)
        return drop(installation: installation)
    }

    /// Keeps only the drafts of installations that stand, as the list of them has it: whoever is
    /// gone from it is let go of, drafts or no drafts, whatever way it went — and one back in it
    /// is kept for again. Says how many drafts went.
    @discardableResult
    public func keepOnly(_ installations: [String]) -> Int {
        let now = Set(installations)
        if let before = standing {
            forgotten.formUnion(before.subtracting(now))
        }
        standing = now
        forgotten.subtract(now)
        let gone = Set((Array(kept.keys) + Array(side.keys)).map(\.installation)).subtracting(now)
        forgotten.formUnion(gone)
        return gone.reduce(0) { $0 + drop(installation: $1) }
    }

    private func drop(installation: String) -> Int {
        let gone = count(installation: installation)
        kept = kept.filter { $0.key.installation != installation }
        side = side.filter { $0.key.installation != installation }
        return gone
    }
}

public extension ConversationDrafts {
    /// What the composer holds once a message refused for good is put back into it.
    struct PutBack: Equatable, Sendable {
        public let draft: ConversationDrafts.Draft
        /// The files the server has let go of since, by name: an upload is the server's for a day.
        public let filesGone: [String]
    }

    /// Puts a message's words and files back into what the composer holds (`INV-2993`). What was
    /// written since stays first, as it stands: the words go after it, on a line of their own, and
    /// a file already held is not taken twice. A file the server has let go of is not put back — it
    /// would be refused again — and is said by name, for the person to choose it again.
    static func puttingBack(_ message: ConversationFlow.Pending, into draft: Draft, now: Date) -> PutBack {
        var text = draft.text
        if !message.text.isEmpty {
            text += text.isEmpty ? message.text : "\n" + message.text
        }
        var files = draft.attachments
        let held = Set(files.map(\.id))
        var gone: [String] = []
        for file in message.attachments where !held.contains(file.id) {
            // A time that cannot be read is no word that it is over: the file is kept.
            if let expiry = APITime.parse(file.expiresAt), expiry <= now {
                gone.append(file.name)
            } else {
                files.append(file)
            }
        }
        return PutBack(draft: Draft(text: text, attachments: files), filesGone: gone)
    }
}
