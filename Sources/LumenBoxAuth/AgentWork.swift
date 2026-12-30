import Foundation
import LumenBoxContract

/// What else a conversation stands on (`INV-2698`), all of it read from the agent's work
/// (`GET /work?agentId=`): what it has not finished, for the bar at the top of the page; the
/// deliverable a file it sent is, for the card that opens it; and the tasks its words name, for
/// the words that open them. The views read this; nothing here touches SwiftUI.
public enum AgentWork {
    /// A state this app was not built with is not one it knows a piece of work ends in: that work
    /// counts as unfinished.
    public static func isFinished(_ state: OpenEnum<WorkState>) -> Bool {
        switch state {
        case .known(.done), .known(.dropped): true
        default: false
        }
    }

    /// What is not finished, in the server's order (most recently changed first).
    public static func unfinished(_ work: [Work]) -> [Work] {
        work.filter { $0.activity.map { $0 != "ended" } ?? !isFinished($0.state) }
    }

    /// Whether a file a card stands for is shown as itself, not as an icon with its name: an image
    /// by its extension, and small enough to draw in the stream. Anything else is a card; an
    /// image over the limit is a card too — it still opens whole (`QuickLook`).
    public static let inlineImageAtMostBytes: Int64 = 5 * 1_024 * 1_024

    public static func showsInline(_ attachment: MessageAttachment) -> Bool {
        guard attachment.unavailable != true else { return false }
        return showsInline(name: attachment.name, sizeBytes: attachment.sizeBytes)
    }

    public static func showsInline(name: String, sizeBytes: Int64?) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        guard ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif"].contains(ext) else { return false }
        return sizeBytes.map { (0...inlineImageAtMostBytes).contains($0) } ?? false
    }

    /// A task named in the words, and where.
    public struct Mention: Equatable, Sendable {
        public let work: Work
        public let range: Range<String.Index>
    }

    /// Whether a character can be in an id as this reads them. A dot is not: it ends sentences.
    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "-" || character == "_" || character == "~"
    }

    /// The tasks named in `text`, each by its id as a whole word, in the order they stand there.
    /// An id is not looked for inside a longer word (`t1` is not in `t12`); an id that reads as a
    /// word of a language — letters alone, and short — is not looked for at all, whatever work
    /// carries it.
    public static func mentions(in text: String, of work: [Work]) -> [Mention] {
        var byId: [String: Work] = [:]
        for card in work where !readsAsAWord(card.id) {
            byId[card.id] = card
        }
        var found: [Mention] = []
        var index = text.startIndex
        while index < text.endIndex {
            var end = index
            while end < text.endIndex, isNameCharacter(text[end]) { end = text.index(after: end) }
            if end > index, let card = byId[String(text[index..<end])] {
                found.append(Mention(work: card, range: index..<end))
            }
            index = end > index ? end : text.index(after: index)
        }
        return found
    }

    /// Where a tap on a task named in the words goes: the scheme is this app's own, and the
    /// conversation's view takes it (`openURL`) — it is never handed to the system.
    public static func address(of workId: String) -> URL? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        guard let named = workId.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "task:///work/" + named)
    }

    /// Whether an address is this app's own for a task — one `address(of:)` made, or one an agent
    /// wrote in its words: either way it is never handed to the system. A scheme reads the same
    /// in any case it is written in (RFC 3986 §3.1), and is compared so.
    public static func isTaskAddress(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "task"
    }

    /// The id an address of `address(of:)` names, when it is one.
    public static func workId(at url: URL) -> String? {
        guard isTaskAddress(url) else { return nil }
        let prefix = "/work/"
        guard url.path.hasPrefix(prefix) else { return nil }
        let id = String(url.path.dropFirst(prefix.count))
        return id.isEmpty ? nil : id
    }

    /// Whether one record of a piece of work says a later moment than another: by `updatedAt`,
    /// as the server writes them. A record whose time cannot be read is not later than one whose
    /// can; where neither can, the same text is the same moment and different text is later.
    public static func isLater(_ record: Work, than other: Work) -> Bool {
        if let written = APITime.parse(record.updatedAt) {
            guard let kept = APITime.parse(other.updatedAt) else { return true }
            return written > kept
        }
        // This record's time cannot be read: it is not later than one whose can.
        guard APITime.parse(other.updatedAt) == nil else { return false }
        return record.updatedAt != other.updatedAt
    }

    /// A direct read wins a timestamp tie on status. Don't fill cleared wait fields from the old list.
    public static func refreshed(_ current: Work, with read: Work) -> Work {
        guard read.id == current.id, !isLater(current, than: read) else { return current }
        if current.state != read.state || current.waitsOnMe != read.waitsOnMe ||
            current.displayState != read.displayState || current.activity != read.activity { return read }
        return reconciled(read, with: current)
    }

    /// The record a work page shows, of the one it was opened with and one the board holds: the
    /// one that says the later moment (`isLater`). At the same moment neither is a change, and
    /// what one knows and the other does not is more of the same record — a list may leave what
    /// was handed over out (`deliverables` is optional), which another reading has — so each is
    /// filled in from the other, the opened one's word kept where both have one.
    public static func reconciled(_ opened: Work, with fetched: Work) -> Work {
        if isLater(fetched, than: opened) { return fetched }
        if isLater(opened, than: fetched) { return opened }
        let own = opened.deliverables ?? []
        let theirs = fetched.deliverables ?? []
        let handed = own + theirs.filter { extra in !own.contains { $0.id == extra.id } }
        return Work(
            id: opened.id,
            title: opened.title,
            state: opened.state,
            topLevelId: opened.topLevelId,
            parentId: opened.parentId ?? fetched.parentId,
            agentId: opened.agentId ?? fetched.agentId,
            agentName: opened.agentName ?? fetched.agentName,
            conversationId: opened.conversationId ?? fetched.conversationId,
            waitsOnMe: opened.waitsOnMe,
            waitKind: opened.waitKind ?? fetched.waitKind,
            displayState: opened.displayState ?? fetched.displayState,
            activity: opened.activity ?? fetched.activity,
            stage: opened.stage ?? fetched.stage,
            needsPerson: opened.needsPerson ?? fetched.needsPerson,
            waitReason: opened.waitReason ?? fetched.waitReason,
            waitEndsWhen: opened.waitEndsWhen ?? fetched.waitEndsWhen,
            settled: opened.settled ?? fetched.settled,
            settledAt: opened.settledAt ?? fetched.settledAt,
            summary: opened.summary ?? fetched.summary,
            description: opened.description ?? fetched.description,
            deliverableIds: opened.deliverableIds + fetched.deliverableIds.filter { !opened.deliverableIds.contains($0) },
            deliverables: opened.deliverables == nil && fetched.deliverables == nil ? nil : handed,
            due: opened.due ?? fetched.due,
            createdAt: opened.createdAt,
            updatedAt: opened.updatedAt
        )
    }

    /// The words with every task they name a link to it. Code is left as it is written, and a link
    /// the agent wrote goes where it wrote; the rest is the server's to have made plain
    /// (`MarkdownBlockParser` has no raw HTML). The words themselves are not changed.
    public static func linking(_ words: AttributedString, to work: [Work]) -> AttributedString {
        let mentions = mentions(in: String(words.characters), of: work)
        guard !mentions.isEmpty else { return words }
        var linked = words
        for mention in mentions {
            guard let range = Range(mention.range, in: linked),
                  let address = address(of: mention.work.id),
                  !linked[range].runs.contains(where: { $0.inlinePresentationIntent?.contains(.code) == true || $0.link != nil })
            else { continue }
            linked[range].link = address
        }
        return linked
    }

    /// Letters alone, and shorter than a word of a language is long.
    private static func readsAsAWord(_ id: String) -> Bool {
        id.count < 8 && id.allSatisfy(\.isLetter)
    }
}
