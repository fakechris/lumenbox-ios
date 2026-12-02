import Foundation

/// A card the agent drew (`MessageCard.a2ui`: A2UI v0.9 messages, a JSON array in a string). Only
/// what a phone does with a card is read (`INV-2247`): components carried in `updateComponents`
/// messages (with `deleteSurface` clearing prior state), flattened to their text in the order it
/// was drawn and their buttons — each the words on it and the event it sends
/// (`POST …/card-actions`). The words on a button are its own, not text beside it. A layout, a
/// style or a component this app was not built with is passed over, not failed on; a card that
/// cannot be read has neither, and shows its title.
public struct CardMessages: Equatable, Sendable {
    public struct Text: Equatable, Sendable {
        public let text: String
        /// Drawn as a heading.
        public let heading: Bool
    }

    public struct Button: Equatable, Sendable {
        /// The words on it.
        public let label: String
        /// The event's name.
        public let action: String
        /// The event's context, as a JSON object string when valid.
        public let contextJson: String?
    }

    public let texts: [Text]
    public let buttons: [Button]

    public init(a2ui: String) {
        var texts: [Text] = []
        var buttons: [Button] = []
        if let data = a2ui.data(using: .utf8),
           let messages = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            let components = Self.collectComponents(from: messages)
            let byId = Dictionary(
                components.compactMap { component in (component["id"] as? String).map { ($0, component) } },
                uniquingKeysWith: { _, latest in latest }
            )
            let onButtons = Set(
                components
                    .filter { ($0["component"] as? String) == "Button" }
                    .compactMap { $0["child"] as? String }
            )
            for component in components {
                switch component["component"] as? String {
                case "Text":
                    // The words on a button are shown on it.
                    if let id = component["id"] as? String, onButtons.contains(id) { continue }
                    if let text = component["text"] as? String, !text.isEmpty {
                        texts.append(Text(text: text, heading: (component["variant"] as? String)?.hasPrefix("h") == true))
                    }
                case "Button":
                    guard let event = (component["action"] as? [String: Any])?["event"] as? [String: Any],
                          let action = event["name"] as? String else { continue }
                    let own = (component["child"] as? String).flatMap { byId[$0]?["text"] as? String }
                    let label = own ?? component["text"] as? String ?? action
                    let contextJson = Self.encodeContext(event["context"])
                    buttons.append(Button(label: label, action: action, contextJson: contextJson))
                default:
                    break
                }
            }
        }
        self.texts = texts
        self.buttons = buttons
    }

    /// Collects components in document order from A2UI v0.9 `updateComponents` message envelopes,
    /// resetting earlier components if `deleteSurface` appears and replacing repeated ids in place.
    private static func collectComponents(from messages: [[String: Any]]) -> [[String: Any]] {
        var ordered: [[String: Any]] = []
        var indexById: [String: Int] = [:]
        for message in messages {
            if message["deleteSurface"] != nil {
                ordered.removeAll()
                indexById.removeAll()
                continue
            }
            guard let update = message["updateComponents"] as? [String: Any],
                  let list = update["components"] as? [[String: Any]] else {
                continue
            }
            for component in list {
                if let id = component["id"] as? String {
                    if let existing = indexById[id] {
                        ordered[existing] = component
                    } else {
                        indexById[id] = ordered.count
                        ordered.append(component)
                    }
                } else {
                    ordered.append(component)
                }
            }
        }
        return ordered
    }

    /// Encodes a button event's `context` dictionary to JSON, guarding against non-object scalars
    /// that would otherwise raise an uncatchable `NSInvalidArgumentException` in `JSONSerialization`.
    private static func encodeContext(_ raw: Any?) -> String? {
        guard let object = raw as? [String: Any],
              JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }
}
