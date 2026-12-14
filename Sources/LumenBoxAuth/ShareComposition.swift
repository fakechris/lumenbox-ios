import Foundation
import LumenBoxContract
import LumenBoxStorage

/// Where what was shared goes in what is sent (`INV-3048`). To an agent's own conversation the
/// other app's words are the contract's `forwardedContext`, which the server puts before the
/// person's and marks as material and never as an instruction; to a conversation the person picked
/// there is no such field, so it is all one text, the person's words first.
public enum ShareComposition {
    /// What opens an agent's conversation, or is its message: the person's words, the files, and
    /// what was shared put before them. Nothing for a conversation the person picked.
    ///
    /// - Parameter words: other words than the record's, where an opening needs some and the
    ///   person wrote none.
    public static func opening(
        _ record: ShareRecord,
        attachmentIds: [String]? = nil,
        words: String? = nil,
        limits: ShareLimits = ShareLimits()
    ) -> StartConversation? {
        guard case .agent(let agentId, _) = record.target else { return nil }
        return StartConversation(
            clientMessageId: record.clientMessageId,
            agentId: agentId,
            text: words ?? record.words,
            attachmentIds: attachmentIds,
            forwardedContext: forwarded(record.material, limits: limits)
        )
    }

    /// The contract's `forwardedContext`: where it came from, the page, and the text as records —
    /// one for each stretch of whole lines that fits one, oldest first.
    public static func forwarded(_ material: ShareMaterial, limits: ShareLimits = ShareLimits()) -> ForwardedContext? {
        guard !material.isEmpty else { return nil }
        return ForwardedContext(
            sourceApp: material.sourceApp,
            title: material.title,
            url: material.url,
            records: material.text.map { records($0, limits: limits) }
        )
    }

    /// The one text a conversation the person picked gets.
    public static func message(_ record: ShareRecord) -> String {
        var lines: [String] = []
        let text = record.material.text ?? ""
        if let title = record.material.title, !text.contains(title) { lines.append(title) }
        if !text.isEmpty { lines.append(text) }
        if let url = record.material.url, !lines.contains(where: { says(url, in: $0) }) { lines.append(url) }
        let shared = lines.joined(separator: "\n")
        if record.words.isEmpty { return shared }
        return shared.isEmpty ? record.words : record.words + "\n\n" + shared
    }

    /// The text as records of whole lines, each within what one may hold; a line longer than one
    /// is cut at the limit and goes on in the next. An empty line is kept with the line after it,
    /// at the edge of a record too. No more than the contract takes.
    static func records(_ text: String, limits: ShareLimits) -> [ForwardedRecord] {
        var records: [ForwardedRecord] = []
        var lines: [String] = []
        func taken() -> Int {
            lines.reduce(0) { $0 + $1.count } + max(0, lines.count - 1)
        }
        func flush() {
            if !lines.isEmpty {
                records.append(ForwardedRecord(text: lines.joined(separator: "\n")))
                lines = []
            }
        }
        line: for line in text.components(separatedBy: "\n") {
            var rest = Substring(line)
            while true {
                if taken() + (lines.isEmpty ? 0 : 1) + rest.count <= limits.recordCharacters {
                    lines.append(String(rest))
                    break
                } else if !lines.isEmpty {
                    flush()
                } else {
                    let head = rest.prefix(limits.recordCharacters)
                    records.append(ForwardedRecord(text: String(head)))
                    rest = rest.dropFirst(head.count)
                }
                if records.count >= limits.records { break line }
            }
        }
        flush()
        return records
    }

    /// Whether `text` says `address` as an address of its own, and not only the start of a longer
    /// one. An address ends where the writing round it shows it does: `https://example.net/a` is
    /// said by `See https://example.net/a.`, by `(https://example.net/a)` and by
    /// `看https://example.net/a这个`, and is not said by `https://example.net/a.html` nor by
    /// `https://example.net/a2`. A letter or a digit written right before it makes it the tail of
    /// another address, which is not saying it either.
    static func says(_ address: String, in text: String) -> Bool {
        var from = text.startIndex
        while let found = text.range(of: address, range: from..<text.endIndex) {
            let before = found.lowerBound > text.startIndex ? text[text.index(before: found.lowerBound)] : nil
            if !(before.map(isLetterOrDigit) ?? false), !goesOn(text, after: found.upperBound, opened: found.lowerBound) {
                return true
            }
            from = found.upperBound
        }
        return false
    }

    /// The marks an address may be made of after its letters and digits.
    private static let addressMarks: Set<Character> = ["_", "-", "~", "/", "?", "&", "=", "#", "%", "@", "+", "(", "[", "{"]
    /// The sentence's own marks, which may also be the start of more of an address.
    private static let sentenceMarks: Set<Character> = [",", ".", ";", ":", "!", "?"]

    private static func isLetterOrDigit(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber)
    }

    /// Whether what is written from `after` goes on being part of the address that began at `opened`.
    private static func goesOn(_ text: String, after: String.Index, opened: String.Index) -> Bool {
        guard after < text.endIndex else { return false }
        let written = text[after]
        if sentenceMarks.contains(written) {
            let next = text.index(after: after)
            guard next < text.endIndex else { return false }
            return isLetterOrDigit(text[next]) || addressMarks.contains(text[next])
        }
        if written == ")" {
            // The address's own closing, when it opened one; else the sentence's.
            let soFar = text[opened..<after]
            return soFar.filter { $0 == "(" }.count >= soFar.filter { $0 == ")" }.count + 1
        }
        return isLetterOrDigit(written) || addressMarks.contains(written)
    }
}
