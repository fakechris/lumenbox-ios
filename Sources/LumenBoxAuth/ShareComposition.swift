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
        if let url = record.material.url, !lines.contains(where: { $0.contains(url) }) { lines.append(url) }
        let shared = lines.joined(separator: "\n")
        if record.words.isEmpty { return shared }
        return shared.isEmpty ? record.words : record.words + "\n\n" + shared
    }

    /// The text as records of whole lines, each within what one may hold; a line longer than one
    /// is cut at the limit and goes on in the next. No more than the contract takes.
    static func records(_ text: String, limits: ShareLimits) -> [ForwardedRecord] {
        var records: [ForwardedRecord] = []
        var current = ""
        for line in text.components(separatedBy: "\n") {
            var rest = Substring(line)
            repeat {
                if current.count + (current.isEmpty ? 0 : 1) + rest.count <= limits.recordCharacters {
                    current = current.isEmpty ? String(rest) : current + "\n" + rest
                    rest = ""
                } else if !current.isEmpty {
                    records.append(ForwardedRecord(text: current))
                    current = ""
                } else {
                    let head = rest.prefix(limits.recordCharacters)
                    records.append(ForwardedRecord(text: String(head)))
                    rest = rest.dropFirst(head.count)
                }
            } while !rest.isEmpty && records.count < limits.records
            if records.count >= limits.records { break }
        }
        if !current.isEmpty {
            records.append(ForwardedRecord(text: current))
        }
        return records
    }
}
