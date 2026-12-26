import Foundation
import LumenBoxContract

public struct ComposerTrigger: Equatable, Sendable {
    public enum Kind: Sendable { case mention, skill }
    public let kind: Kind
    public let query: String
    private let prefix: String

    public init?(_ text: String) {
        let trimmed = text.drop(while: { $0.isWhitespace })
        if trimmed.first == "/", !trimmed.contains(where: { $0.isWhitespace }) {
            kind = .skill
            query = String(trimmed.dropFirst())
            prefix = String(text[..<trimmed.startIndex])
        } else if let at = text.lastIndex(of: "@") {
            let before = text[..<at]
            if let previous = before.last, !previous.isWhitespace, !"([（，,".contains(previous) { return nil }
            let tail = text[text.index(after: at)...]
            guard !tail.contains(where: { $0.isWhitespace }) else { return nil }
            kind = .mention
            query = String(tail)
            prefix = String(before)
        } else {
            return nil
        }
    }

    public func matches(_ fields: String?...) -> Bool {
        query.isEmpty || fields.contains { $0?.localizedCaseInsensitiveContains(query) == true }
    }

    public func mentioning(_ name: String) -> String {
        prefix + "@" + name.replacingOccurrences(of: " ", with: "_") + " "
    }

    public func using(_ skill: Skill) -> String {
        prefix + skill.useText
    }
}

/// Only a prompt can start a conversation. The v1 installation shelf also contains
/// agent and crew configurations, which must never become messages.
public struct StarterPrompt: Sendable, Equatable {
    public let title: String
    public let promptTemplate: String

    public init(title: String, promptTemplate: String) {
        self.title = title
        self.promptTemplate = promptTemplate
    }

    public static func options(from data: Data, for agentId: String) throws -> [StarterPrompt] {
        struct Entry: Decodable {
            let title: String?
            let promptTemplate: String?
            let recommendedAgentId: String?
        }
        struct Page: Decodable { let items: [Entry] }
        return try JSONDecoder().decode(Page.self, from: data).items.compactMap { entry in
            guard let title = entry.title, !title.isEmpty, let prompt = entry.promptTemplate,
                  !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  entry.recommendedAgentId == nil || entry.recommendedAgentId == agentId else { return nil }
            return StarterPrompt(title: title, promptTemplate: prompt)
        }
    }
}
