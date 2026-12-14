import Foundation
import LumenBoxContract
import LumenBoxStorage

/// What one item of a share is, once the sheet read it (`ShareReader`).
public enum SharedItem: Sendable, Equatable {
    case text(String)
    /// A page: its address, and the title the other app gave with it if it did.
    case link(url: String, title: String?)
    /// A file as it waits in the share's directory.
    case file(ShareFile)
}

/// What one share may hold: the contract's limits, and what the server takes of an upload
/// (`UploadPolicy`).
public struct ShareLimits: Sendable, Equatable {
    /// What one message may carry (`StartConversation.attachmentIds`, `SendMessage.attachmentIds`).
    public var attachments = 10
    public var imageBytes = UploadPolicy.imageLimit
    public var fileBytes = UploadPolicy.otherLimit
    /// `StartConversation.text`, `SendMessage.text`.
    public var messageCharacters = 20_000
    /// `ForwardedRecord.text`.
    public var recordCharacters = 4_000
    public var records = 50
    /// `ForwardedContext` records together.
    public var contextCharacters = 20_000
    public var titleCharacters = 500
    public var urlCharacters = 2_000
    public var sourceAppCharacters = 200
    /// What an upload may be called.
    public var nameCharacters = 120

    public init() {}
}

/// What goes of a share: the person's words, the other app's, the files kept, and what was left out.
public struct SharePlan: Sendable, Equatable {
    public var words: String
    public var material: ShareMaterial
    public var files: [ShareFile]
    public var notices: [ShareNotice]

    /// Whether anything would go.
    public var isEmpty: Bool {
        words.isEmpty && material.isEmpty && files.isEmpty
    }
}

/// What becomes of what the other app handed over, decided before anything is kept (`INV-3048`):
/// which is the page's title, its address and the text; which files go and which are left out, one
/// at a time, so the rest still goes; and where the words are cut to what the contract takes.
public enum ShareIntake {
    public static func plan(
        _ items: [SharedItem],
        sourceApp: String?,
        note: String,
        for target: ShareTarget,
        limits: ShareLimits = ShareLimits()
    ) -> SharePlan {
        var notices: [ShareNotice] = []

        let addresses = items.reduce(into: [String]()) { into, item in
            if case .link(let url, _) = item, let url = trimmed(url) { into.append(url) }
        }
        let titles = items.reduce(into: [String]()) { into, item in
            if case .link(_, let title) = item, let title = trimmed(title ?? "") { into.append(title) }
        }
        var lines = items.reduce(into: [String]()) { into, item in
            if case .text(let text) = item { into += text.components(separatedBy: "\n") }
        }
        // A second address is no page of its own: it goes as a line of the text, as the first does
        // when the other app handed it over as one too.
        lines += addresses.dropFirst()
        let address = addresses.first
        if let address {
            lines.removeAll { trimmed($0) == address }
        }
        // The same line, said as text and again as the title, is said once: as the title.
        if let title = titles.first, lines.map({ trimmed($0) ?? "" }) == [title] { lines = [] }
        var title = titles.first ?? ""
        var text = trimmed(lines.joined(separator: "\n")) ?? ""
        if title.isEmpty, address != nil, !text.contains("\n"), !text.isEmpty, !looksLikeAddress(text) {
            // A title with the address under it, handed over as one text.
            title = text
            text = ""
        }

        var cuts: [ShareNotice] = []
        var words = trimmed(note) ?? ""
        var source = trimmed(sourceApp ?? "") ?? ""
        source = limited(source, limits.sourceAppCharacters, .cutApp, noted: &cuts)
        title = limited(title, limits.titleCharacters, .cutTitle, noted: &cuts)
        var url = address ?? ""
        url = limited(url, limits.urlCharacters, .cutAddress, noted: &cuts)
        let room: Int
        switch target {
        case .agent:
            words = limited(words, limits.messageCharacters, .cutWords, noted: &cuts)
            room = limits.contextCharacters
        case .conversation:
            // One text for the words and the material together, and no more than one message: the
            // page — the title and the address — is written whole, the text gets what it leaves,
            // and the words give way only where they and the page would not fit. A blank line
            // between the words and the rest, and a line each.
            let hasTitle = !title.isEmpty, hasText = !text.isEmpty, hasAddress = !url.isEmpty
            let lines = (hasTitle ? 1 : 0) + (hasText ? 1 : 0) + (hasAddress ? 1 : 0)
            let besides = lines == 0 ? 0 : 2 + lines - 1 + (hasTitle ? title.count : 0) + (hasAddress ? url.count : 0)
            words = limited(words, max(0, limits.messageCharacters - besides), .cutWords, noted: &cuts)
            room = hasText ? max(0, limits.messageCharacters - words.count - besides) : 0
        }
        text = limited(text, room, .cutText, noted: &cuts)

        var files: [ShareFile] = []
        for item in items {
            guard case .file(let file) = item else { continue }
            let name = fileName(file.name)
            guard files.count < limits.attachments else {
                notices.append(.tooMany(item: name))
                continue
            }
            guard file.byteCount > 0 else {
                notices.append(.empty(item: name))
                continue
            }
            let image = file.mimeType.lowercased().hasPrefix("image/")
            if file.byteCount > (image ? limits.imageBytes : limits.fileBytes) {
                notices.append(image ? .tooLargeImage(item: name) : .tooLarge(item: name))
                continue
            }
            files.append(ShareFile(name: name, mimeType: file.mimeType, byteCount: file.byteCount, slot: file.slot))
        }

        return SharePlan(
            words: words,
            material: ShareMaterial(
                sourceApp: source.nilIfEmpty, title: title.nilIfEmpty, url: url.nilIfEmpty, text: text.nilIfEmpty
            ),
            files: files,
            notices: cuts + notices
        )
    }

    /// What an upload is called: what the other app called it, with what a name may not hold taken
    /// out, else a word of this app's own.
    public static func fileName(_ raw: String, limit: Int = 120) -> String {
        let taken = String(raw.map { character in
            character == "/" || character == "\\" || character.isNewline
                || character.unicodeScalars.allSatisfy { CharacterSet.controlCharacters.contains($0) }
                ? "_" : character
        })
        let cleaned = trimmed(taken) ?? ""
        let named = cleaned.contains { $0.isLetter || $0.isNumber } ? cleaned : "attachment"
        return String(named.prefix(limit))
    }

    // MARK: - Inside

    /// Whether these words are an address rather than anything said.
    private static func looksLikeAddress(_ words: String) -> Bool {
        let lower = words.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("file://")
    }

    private static func trimmed(_ string: String) -> String? {
        let cut = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return cut.isEmpty ? nil : cut
    }

    /// The words to their limit; when the end was taken, it is said.
    private static func limited(_ string: String, _ limit: Int, _ notice: ShareNotice, noted cuts: inout [ShareNotice]) -> String {
        guard string.count > limit else { return string }
        cuts.append(notice)
        return String(string.prefix(limit))
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
