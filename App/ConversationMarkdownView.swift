import LumenBoxAuth
import LumenBoxContract
import SwiftUI
import UIKit

private struct ReadingText: ViewModifier {
    @ScaledMetric private var leading = 4

    func body(content: Content) -> some View {
        content.font(.body).lineSpacing(leading)
    }
}

extension View {
    func readingText() -> some View { modifier(ReadingText()) }
}

/// The agent's words as blocks (`MarkdownBlockParser`, `INV-2281`): prose with its inline marks,
/// fenced code in a monospaced, lightly highlighted, sideways-scrolled block with a copy button,
/// and pipe tables as native grids.
struct ConversationMarkdownView: View {
    @ScaledMetric private var paragraphGap = 12
    let blocks: [MarkdownBlockParser.Block]
    /// The agent's work: a task the words name by its id is a link to its page (`AgentWork`).
    var work: [Work] = []
    var attachments: [MessageAttachment] = []
    var fileReferences: [MessageFileReference]?
    var earlierDeliveries: [MessageAttachment] = []
    var openFile: (MessageAttachment) -> Void = { _ in }
    @Environment(\.openURL) private var openURL
    @State private var missingFile = false

    var body: some View {
        VStack(alignment: .leading, spacing: paragraphGap) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block, work: work).equatable()
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            if url.scheme == nil {
                if let host = url.host, !host.isEmpty, let web = URL(string: "https:" + url.absoluteString) {
                    openURL(web)
                } else if let file = MarkdownBlockParser.attachment(for: url, in: attachments,
                                                                    references: fileReferences,
                                                                    earlierDeliveries: earlierDeliveries) {
                    openFile(file)
                } else {
                    missingFile = true
                }
                return .handled
            }
            guard !url.isFileURL else { return .discarded }
            openURL(url)
            return .handled
        })
        .alert("Could not open it", isPresented: $missingFile) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This file is no longer available.")
        }
    }
}

private struct MarkdownBlockView: View, Equatable {
    @ScaledMetric private var paragraphGap = 12
    @ScaledMetric private var tightGap = 6
    @ScaledMetric private var mathSize = 17
    @ScaledMetric private var measure = 600
    let block: MarkdownBlockParser.Block
    let work: [Work]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.block == rhs.block && lhs.work == rhs.work
    }

    var body: some View {
        switch block {
        case .prose(let prose):
            paragraphs(prose)
        case .code(let language, let code):
            CodeBlockView(language: language, code: code)
        case .table(let headers, let rows):
            MarkdownTableView(headers: headers, rows: rows, inline: inline)
        }
    }

    private func paragraphs(_ prose: String) -> some View {
        let parts = MarkdownBlockParser.paragraphs(prose)
        return VStack(alignment: .leading, spacing: tightGap) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                switch part {
                case .equation(let latex, let source):
                    if let math = ConversationMath.render(latex, size: mathSize, display: true) {
                        ScrollView(.horizontal) {
                            Image(uiImage: math.image)
                                .accessibilityLabel(Text(verbatim: latex))
                                .accessibilityIdentifier("markdown.equation")
                                .containerRelativeFrame(.horizontal) { width, _ in max(width, math.image.size.width) }
                        }
                    } else {
                        Text(verbatim: source).readingText()
                    }
                case .divider:
                    Divider().padding(.vertical, tightGap)
                case .heading(let level, let text):
                    inline(text)
                        .font(level <= 2 ? .title3.weight(.semibold) : .headline)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.top, index == 0 ? 0 : paragraphGap)
                case .paragraph(let text):
                    inline(text)
                        .readingText()
                        .padding(.top, extraGap(before: index, in: parts))
                case .bullet(let text):
                    HStack(alignment: .firstTextBaseline, spacing: tightGap) {
                        Text(verbatim: "•").accessibilityHidden(true)
                        inline(text).readingText()
                    }
                    .padding(.top, extraGap(before: index, in: parts))
                }
            }
        }
        .frame(maxWidth: measure, alignment: .leading)
        .modifier(MessageSelection())
    }

    private func extraGap(before index: Int, in parts: [MarkdownBlockParser.Prose]) -> CGFloat {
        guard index > 0 else { return 0 }
        switch (parts[index - 1], parts[index]) {
        case (.heading, _), (.bullet, .bullet): return 0
        default: return paragraphGap - tightGap
        }
    }

    private func inline(_ text: String) -> Text {
        let formulas = MarkdownMath.formulas(in: text)
        guard !formulas.isEmpty else { return Text(AgentWork.linking(Self.attributed(text), to: work)) }

        // Parse Markdown once so emphasis and links spanning a formula stay intact.
        let marker = UUID().uuidString
        var masked = text
        for formula in formulas.reversed() { masked.replaceSubrange(formula.range, with: marker) }
        let words = AgentWork.linking(Self.attributed(masked), to: work)
        var remaining = words[words.startIndex...]
        var result = Text(verbatim: "")
        for formula in formulas {
            guard let range = remaining.range(of: marker) else { return Text(verbatim: text) }
            result = result + Text(AttributedString(remaining[..<range.lowerBound]))
            let attributes = remaining[range].runs.first?.attributes ?? AttributeContainer()
            // SwiftUI Text cannot carry a link on an embedded image. Keep a tappable label.
            if attributes.link != nil || attributes.inlinePresentationIntent?.contains(.code) == true {
                result = result + Text(AttributedString(String(text[formula.range]), attributes: attributes))
            } else if let math = ConversationMath.render(formula.latex, size: mathSize, display: formula.display),
               let cgImage = math.image.cgImage {
                let icon = Image(cgImage, scale: math.image.scale, label: Text(verbatim: formula.latex)).renderingMode(.template)
                result = result + Text(icon).baselineOffset(-math.descent)
            } else {
                result = result + Text(AttributedString(String(text[formula.range]), attributes: attributes))
            }
            remaining = remaining[range.upperBound...]
        }
        return result + Text(AttributedString(remaining))
    }

    /// Inline marks only — bold, links, inline code — as the agent wrote them; what cannot be read
    /// is shown as it is.
    private static func attributed(_ prose: String) -> AttributedString {
        var words = MarkdownBlockParser.inline(prose)
        // Some scripts have no italic face in the system font.
        for run in words.runs where run.inlinePresentationIntent?.contains(.emphasized) == true && run.link == nil {
            words[run.range].foregroundColor = Color.secondary
        }
        return words
    }
}

/// A fenced block: its language, its lines monospaced and highlighted, copied in one press.
struct CodeBlockView: View {
    let language: String?
    let code: String
    @State private var copied = false
    @State private var copiedTask: Task<Void, Never>?

    private var highlighted: AttributedString { CodeHighlighter.highlight(code, language: language) }

    private var copyTitle: String { copied ? String(localized: "Copied") : String(localized: "Copy") }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if let language, !["text", "plaintext", "txt"].contains(language.lowercased()) {
                    Text(language.uppercased())
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    UIPasteboard.general.string = code
                    ChatHaptics.tap()
                    copied = true
                    copiedTask?.cancel()
                    copiedTask = Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        guard !Task.isCancelled else { return }
                        copied = false
                    }
                } label: {
                    Label(copyTitle, systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(copied ? String(localized: "Copied") : String(localized: "Copy code"))
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(highlighted)
                    .font(.system(.callout, design: .monospaced))
                    .modifier(MessageSelection())
                    .padding([.horizontal, .bottom], 10)
                    .padding(.top, 3)
            }
        }
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }
}

/// A pipe table as a grid that scrolls sideways when it is wide.
struct MarkdownTableView: View {
    let headers: [String]
    let rows: [[String]]
    let inline: (String) -> Text
    @ScaledMetric(relativeTo: .footnote) private var cellWidth = 98

    var body: some View {
        ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 10) {
                row(headers).fontWeight(.semibold)
                Divider()
                ForEach(Array(rows.enumerated()), id: \.offset) { _, cells in
                    row(cells)
                }
            }
            .font(.footnote)
            .modifier(MessageSelection())
            .padding(8)
        }
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 8))
    }

    private func row(_ cells: [String]) -> some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                inline(cell)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: cellWidth, alignment: .leading)
            }
        }
    }
}

/// A light, dependency-free highlight for fenced code (`INV-2281`): comments, strings, keywords of
/// the block's language, and numbers, each with a colour; everything else keeps its own.
///
/// The code is walked once for its comments and strings, so a `//` inside a URL, a `#` inside a
/// string, or a quote inside a comment is taken for what it is; keywords and numbers are matched
/// over what is left. The cost is in proportion to the code's length.
enum CodeHighlighter {
    private static let commentColor = Color.secondary.opacity(0.85)
    private static let stringColor = Color.red.opacity(0.75)
    private static let numberColor = Color.blue.opacity(0.8)
    private static let keywordColor = Color.purple.opacity(0.85)

    /// How a language writes what is not code: its line comment, whether it has block comments,
    /// its string quotes, and whether its keywords are words in any case.
    private struct Dialect: Sendable {
        let lineComment: [UInt16]
        let blockComment: Bool
        let backtickStrings: Bool
        let caseInsensitiveKeywords: Bool

        /// The shape most languages share, and what an unknown language is read as.
        static let c = Dialect(lineComment: [CodeHighlighter.slash, CodeHighlighter.slash], blockComment: true, backtickStrings: false, caseInsensitiveKeywords: false)
        /// `#`, as Python, the shells, YAML and TOML write it.
        static let hash = Dialect(lineComment: [CodeHighlighter.hash], blockComment: false, backtickStrings: false, caseInsensitiveKeywords: false)
        /// Backtick strings, as TypeScript and JavaScript write them.
        static let web = Dialect(lineComment: [CodeHighlighter.slash, CodeHighlighter.slash], blockComment: true, backtickStrings: true, caseInsensitiveKeywords: false)
        /// `--`, as SQL writes it, with keywords in any case.
        static let sql = Dialect(lineComment: [CodeHighlighter.dash, CodeHighlighter.dash], blockComment: false, backtickStrings: false, caseInsensitiveKeywords: true)
    }

    private static let dialects: [String: Dialect] = [
        "python": .hash, "py": .hash,
        "sh": .hash, "bash": .hash, "zsh": .hash, "shell": .hash,
        "yaml": .hash, "yml": .hash, "toml": .hash,
        "sql": .sql,
        "ts": .web, "typescript": .web, "js": .web, "javascript": .web,
    ]

    private static let keywords: [String: [String]] = [
        "swift": ["let", "var", "func", "return", "if", "else", "guard", "case", "switch", "for", "in", "while", "class", "struct", "enum", "protocol", "extension", "import", "try", "catch", "throw", "throws", "async", "await", "public", "private", "static", "self", "init"],
        "kotlin": ["fun", "val", "var", "return", "if", "else", "when", "for", "in", "while", "class", "object", "interface", "import", "try", "catch", "throw", "suspend", "override", "private", "public", "this"],
        "ts": ["const", "let", "var", "function", "return", "if", "else", "for", "of", "in", "while", "class", "import", "export", "from", "try", "catch", "throw", "async", "await", "new", "this", "type", "interface"],
        "typescript": ["const", "let", "var", "function", "return", "if", "else", "for", "of", "in", "while", "class", "import", "export", "from", "try", "catch", "throw", "async", "await", "new", "this", "type", "interface"],
        "js": ["const", "let", "var", "function", "return", "if", "else", "for", "of", "in", "while", "class", "import", "export", "from", "try", "catch", "throw", "async", "await", "new", "this"],
        "javascript": ["const", "let", "var", "function", "return", "if", "else", "for", "of", "in", "while", "class", "import", "export", "from", "try", "catch", "throw", "async", "await", "new", "this"],
        "python": ["def", "class", "return", "if", "elif", "else", "for", "in", "while", "import", "from", "try", "except", "raise", "with", "as", "lambda", "None", "True", "False", "async", "await"],
        "py": ["def", "class", "return", "if", "elif", "else", "for", "in", "while", "import", "from", "try", "except", "raise", "with", "as", "lambda", "None", "True", "False", "async", "await"],
        "go": ["func", "return", "if", "else", "for", "range", "switch", "case", "type", "struct", "interface", "import", "package", "go", "defer", "chan", "select", "var", "const", "nil"],
        "rust": ["fn", "let", "mut", "return", "if", "else", "match", "for", "in", "while", "loop", "struct", "enum", "impl", "trait", "use", "pub", "mod", "async", "await", "self", "Self"],
        "sh": ["if", "then", "else", "fi", "for", "do", "done", "while", "case", "esac", "function", "return", "export", "local", "echo"],
        "bash": ["if", "then", "else", "fi", "for", "do", "done", "while", "case", "esac", "function", "return", "export", "local", "echo"],
        "zsh": ["if", "then", "else", "fi", "for", "do", "done", "while", "case", "esac", "function", "return", "export", "local", "echo"],
        "sql": ["select", "from", "where", "insert", "into", "values", "update", "set", "delete", "create", "table", "index", "drop", "alter", "join", "on", "group", "by", "order", "limit", "and", "or", "not", "null"],
        "json": ["true", "false", "null"],
        "yaml": ["true", "false", "null", "yes", "no"],
    ]

    private static let commonKeywords: [String] = [
        "let", "var", "func", "function", "return", "if", "else", "for", "in", "while", "class", "struct", "import", "export", "from", "try", "catch", "throw", "async", "await", "const", "def", "public", "private", "static", "self", "this", "nil", "null", "true", "false",
    ]

    private static let quote = unit("\"")
    private static let apostrophe = unit("'")
    private static let backtick = unit("`")
    private static let backslash = unit("\\")
    private static let newline = unit("\n")
    private static let slash = unit("/")
    private static let star = unit("*")
    private static let dash = unit("-")
    private static let hash = unit("#")
    /// A space, a tab, or the end of a line: what stands before a `#` that begins a comment.
    private static let blank: Set<UInt16> = [0x20, 0x09, 0x0A]

    /// A character's one UTF-16 unit, to compare the code's units against.
    private static func unit(_ character: Character) -> UInt16 {
        String(character).utf16.first ?? 0
    }

    /// The code with comments, strings, keywords, and numbers coloured; what cannot be matched is
    /// shown as it is.
    static func highlight(_ code: String, language: String?) -> AttributedString {
        let name = language?.lowercased()
        let dialect: Dialect = name.flatMap { dialects[$0] } ?? .c
        let units = Array(code.utf16)
        var attributed = AttributedString(code)
        // Which units are coloured already, by UTF-16 offset.
        var taken = [Bool](repeating: false, count: units.count)
        for literal in literals(in: units, dialect: dialect) {
            stamp(literal.range, in: code, with: literal.color, taken: &taken, into: &attributed)
        }
        let words = (name.flatMap { keywords[$0] } ?? commonKeywords)
            .map { NSRegularExpression.escapedPattern(for: $0) }
            .sorted { $0.count > $1.count }
            .joined(separator: "|")
        let options: NSRegularExpression.Options = dialect.caseInsensitiveKeywords ? [.caseInsensitive] : []
        let patterns = [
            ("\\b\\d+(?:\\.\\d+)?\\b", numberColor),
            ("\\b(?:" + words + ")\\b", keywordColor),
        ]
        for (pattern, color) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { continue }
            for match in regex.matches(in: code, range: NSRange(location: 0, length: units.count)) {
                // What a comment or a string took is not recoloured: a keyword inside keeps theirs.
                if !isTaken(match.range, in: taken) {
                    stamp(match.range, in: code, with: color, taken: &taken, into: &attributed)
                }
            }
        }
        return attributed
    }

    /// The comments and the strings, in order, by walking the units once.
    private static func literals(in units: [UInt16], dialect: Dialect) -> [(range: NSRange, color: Color)] {
        var found: [(range: NSRange, color: Color)] = []
        var index = 0
        while index < units.count {
            let unit = units[index]
            if starts(units, at: index, with: dialect.lineComment), dialect.lineComment != [hash] || standsAlone(units, at: index) {
                // A line comment, to the end of its line.
                var end = index
                while end < units.count, units[end] != newline { end += 1 }
                found.append((NSRange(location: index, length: end - index), commentColor))
                index = end
            } else if dialect.blockComment, starts(units, at: index, with: [slash, star]) {
                var end = index + 2
                while end < units.count, !starts(units, at: end, with: [star, slash]) { end += 1 }
                end = min(end + 2, units.count)
                found.append((NSRange(location: index, length: end - index), commentColor))
                index = end
            } else if unit == quote || unit == apostrophe || (dialect.backtickStrings && unit == backtick) {
                let end = stringEnd(units, from: index, quote: unit)
                found.append((NSRange(location: index, length: end - index), stringColor))
                index = end
            } else {
                index += 1
            }
        }
        return found
    }

    private static func starts(_ units: [UInt16], at index: Int, with marker: [UInt16]) -> Bool {
        index + marker.count <= units.count && Array(units[index..<index + marker.count]) == marker
    }

    /// Where a string that opens at `start` ends: at its closing quote, or where its line ends.
    private static func stringEnd(_ units: [UInt16], from start: Int, quote: UInt16) -> Int {
        var index = start + 1
        while index < units.count, units[index] != quote, units[index] != newline {
            // An escaped character: the unit after a backslash is part of the string, whatever it is.
            index += units[index] == backslash ? 2 : 1
        }
        if index < units.count, units[index] == quote { index += 1 }
        return min(index, units.count)
    }

    /// Whether a `#` stands on its own — at the line's start or after a space — so that `$#` and
    /// `${#name}` in a shell script are not taken for comments.
    private static func standsAlone(_ units: [UInt16], at index: Int) -> Bool {
        index == 0 || blank.contains(units[index - 1])
    }

    private static func isTaken(_ range: NSRange, in taken: [Bool]) -> Bool {
        guard range.location != NSNotFound, range.location >= 0 else { return true }
        let end = min(NSMaxRange(range), taken.count)
        guard range.location < end else { return false }
        return taken[range.location..<end].contains(true)
    }

    /// Colours a range of the code and marks its units as taken; a range that does not fall on
    /// whole characters (one cut through an emoji, say) is left as it is.
    private static func stamp(_ range: NSRange, in code: String, with color: Color, taken: inout [Bool], into attributed: inout AttributedString) {
        guard range.location != NSNotFound, range.location >= 0, range.length > 0, NSMaxRange(range) <= taken.count,
              let bounds = Range(range, in: code), let attributedBounds = Range(bounds, in: attributed) else { return }
        for index in range.location..<NSMaxRange(range) { taken[index] = true }
        attributed[attributedBounds].foregroundColor = color
    }
}
