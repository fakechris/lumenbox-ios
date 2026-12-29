import Foundation
import LumenBoxContract
import LumenBoxTransport

public struct MessageExport: Sendable {
    public enum Failure: Error { case invalid, changed, denied, tooLarge }

    struct Selection: Codable { let messageIds: [String] }
    struct Page: Codable {
        struct Row: Codable {
            let id, kind, text: String
        }
        let items: [Row]
    }

    public struct Item: Decodable, Sendable {
        public enum Kind: String, Decodable, Sendable { case person, agent }
        public let id: String
        public let kind: Kind
        public fileprivate(set) var text: String

        fileprivate mutating func mask(_ phrase: String) {
            text = text.replacingOccurrences(of: phrase, with: "•••", options: .caseInsensitive)
        }
    }

    public static let limit = 50
    public static let maxBytes = 64_000
    private let original: [Item]
    private let selection: [String]
    public private(set) var items: [Item]

    public static func choices(from messages: [Message]) -> [Message] {
        ConversationTimeline.build(from: messages).compactMap { row in
            guard case .message(let message) = row,
                  message.id.hasPrefix("m_"), message.id.count > 2,
                  message.kind == .known(.person) || message.kind == .known(.agent),
                  message.aside != true,
                  message.text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            else { return nil }
            return message
        }
    }

    public mutating func mask(_ phrase: String) {
        guard !phrase.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        for index in items.indices { items[index].mask(phrase) }
    }

    static func load(_ ids: [String], path: String, over transport: any APITransport) async throws -> Self {
        guard (1...limit).contains(ids.count), Set(ids).count == ids.count,
              ids.allSatisfy({ $0.hasPrefix("m_") && $0.count > 2 }) else { throw Failure.invalid }

        let response = try await transport.send(TransportRequest(
            method: "POST", path: path + "/message-export",
            headers: ["content-type": "application/json", "cache-control": "no-cache, no-store"],
            body: try JSONEncoder().encode(Selection(messageIds: ids))
        ))
        if [401, 403].contains(response.statusCode) { throw Failure.denied }
        guard response.statusCode == 200 else { throw Failure.invalid }
        let items = try JSONDecoder().decode(Page.self, from: response.body).items.map { row in
            guard let kind = Item.Kind(rawValue: row.kind) else { throw Failure.invalid }
            return Item(id: row.id, kind: kind, text: row.text)
        }
        guard items.count == ids.count, Set(items.map(\.id)) == Set(ids),
              items.allSatisfy({ !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { throw Failure.invalid }
        guard items.reduce(0, { $0 + $1.text.utf8.count }) <= maxBytes else { throw Failure.tooLarge }
        var visible = items
        for index in visible.indices where visible[index].kind == .agent {
            let answer = ConversationTimeline.splitThinking(from: visible[index].text).visibleText
            guard !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.invalid }
            visible[index].text = answer
        }
        return Self(original: items, selection: ids, items: visible)
    }

    func verify(path: String, over transport: any APITransport) async throws {
        let fresh = try await Self.load(selection, path: path, over: transport)
        guard zip(original, fresh.original).allSatisfy({ a, b in
            a.id.utf8.elementsEqual(b.id.utf8) && a.kind == b.kind && a.text.utf8.elementsEqual(b.text.utf8)
        }) else { throw Failure.changed }
    }
}
