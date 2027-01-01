import Foundation
import LumenBoxContract

/// A question being written for a side chat, and the request it was last sent as: the same words
/// sent again are the same request.
public struct SidechatDraft: Equatable, Sendable {
    public var text: String
    private var attempted: StartSidechat?

    public init(text: String = "") { self.text = text }

    /// Words that are only whitespace are none.
    public var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    public mutating func request(at point: String) -> StartSidechat {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let attempted, attempted.sidePoint == point, attempted.text == words { return attempted }
        let value = StartSidechat(sidePoint: point, text: words)
        attempted = value
        return value
    }
}

/// The questions written at one message: the one shown, and those set aside for it.
public struct SidechatDrafts: Equatable, Sendable {
    public var current = SidechatDraft()
    public private(set) var saved: [SidechatDraft] = []

    public init() {}

    /// How many hold words.
    public var count: Int { ([current] + saved).filter { !$0.isEmpty }.count }

    public mutating func recover(_ question: String) {
        guard !question.isEmpty, current.text != question else { return }
        if !current.text.isEmpty { saved.insert(current, at: 0) }
        current = SidechatDraft(text: question)
    }

    public mutating func advance(keepingCurrent: Bool = false) {
        if keepingCurrent && !current.text.isEmpty { saved.append(current) }
        current = saved.isEmpty ? SidechatDraft() : saved.removeFirst()
    }
}
