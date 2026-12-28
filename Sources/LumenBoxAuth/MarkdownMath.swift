import Foundation

public enum MarkdownMath {
    public struct Formula: Sendable {
        public let range: Range<String.Index>
        public let latex: String
        public let display: Bool
    }

    // Consume code spans, link destinations and escapes before interpreting delimiters.
    // Single dollars must hug the contents and cannot close immediately before a digit.
    private static let tokens = try! NSRegularExpression(pattern: #"""
    (?x)
    (?<!\x60)(\x60++)(?!\x60)[\s\S]*?(?<!\x60)\1(?!\x60)
    | \]\((?:[^()\\\n]|\\.| \((?:[^()\\\n]|\\.)*+\))*+\)
    | \\\[ ((?:[^\\]|\\[^\[\]])++) \\\]
    | \$\$ ([\s\S]*?) \$\$
    | \\\( ((?:[^\\\n]|\\[^()\n])++) \\\)
    | (?<!\$)\$(?![\s$]|\d+(?:[.,]\d+)?(?:[，。]|\s+[a-zA-Z\p{Han}])) ((?:\\.|[^\n$\x60\\])++) (?<!\s)\$(?![\d$])
    | \\.
    """#)

    public static func formulas(in text: String) -> [Formula] {
        guard text.utf8.count <= 65536 else { return [] }
        guard text.contains("$") || text.contains(#"\("#) || text.contains(#"\["#) else { return [] }
        var result: [Formula] = []
        tokens.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { match, _, stop in
            guard let match, let range = Range(match.range, in: text) else { return }
            for group in 2...5 {
                guard let body = Range(match.range(at: group), in: text) else { continue }
                let latex = text[body].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !latex.isEmpty else { return }
                result.append(Formula(range: range, latex: latex, display: group <= 3))
                if result.count == 64 { stop.pointee = true }
            }
        }
        return result
    }
}
