import Foundation

/// One message's drawing. Only its own surface can contribute components, data or events.
public struct CardSurface {
    public typealias Object = [String: Any]
    public struct Node {
        public let properties: Object
        public let scope: String
        public let children: [Node]
        public var kind: String { properties["component"] as? String ?? "" }
        public var id: String { properties["id"] as? String ?? "" }
        public var valuePath: String? {
            guard let path = (properties["value"] as? Object)?["path"] as? String else { return nil }
            return CardSurface.absolute(path, in: scope)
        }
    }

    private var components: [String: Object] = [:]
    private var order: [String] = []
    private var model: Any = Object()
    private var originals: [String: Any] = [:]
    private var edits: [String: Any] = [:]
    private var local: [String: Any] = [:]

    public init(surfaceId: String, a2ui: String) {
        guard let messages = try? JSONSerialization.jsonObject(with: Data(a2ui.utf8)) as? [Object] else { return }
        for message in messages {
            func payload(_ key: String) -> Object? {
                guard let body = message[key] as? Object,
                      body["surfaceId"] == nil || body["surfaceId"] as? String == surfaceId else { return nil }
                return body
            }
            if payload("deleteSurface") != nil || payload("createSurface") != nil {
                components.removeAll()
                order.removeAll()
                model = Object()
            }
            if let list = payload("updateComponents")?["components"] as? [Object] {
                for item in list {
                    guard let id = item["id"] as? String else { continue }
                    if components[id] == nil { order.append(id) }
                    components[id] = item
                }
            }
            if let update = payload("updateDataModel") {
                write(update["value"], at: update["path"] as? String ?? "/")
            }
        }
    }

    public mutating func refresh(surfaceId: String, a2ui: String) {
        var next = Self(surfaceId: surfaceId, a2ui: a2ui)
        // An unrelated agent update should not erase a partially filled form.
        for (path, value) in edits where (next.read(path) as? NSObject) == (originals[path] as? NSObject) {
            next.edit(value, at: path)
        }
        self = next
    }


    private static func absolute(_ path: String, in scope: String) -> String {
        path.hasPrefix("/") ? path : scope + "/" + path
    }

    private func keys(_ path: String) -> [String] {
        path.split(separator: "/").map {
            $0.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
        }
    }

    public func read(_ path: String) -> Any? {
        var cursor = model
        for key in keys(path) {
            if let array = cursor as? [Any], let i = Int(key), array.indices.contains(i) {
                cursor = array[i]
            } else if let value = (cursor as? Object)?[key] {
                cursor = value
            } else { return nil }
        }
        return cursor
    }

    private mutating func write(_ value: Any?, at path: String) {
        func replacing(_ current: Any?, _ parts: ArraySlice<String>) -> Any? {
            guard let key = parts.first else { return value }
            if var array = current as? [Any] {
                guard let i = Int(key), i >= 0, i <= array.count else { return current }
                let child = replacing(i < array.count ? array[i] : nil, parts.dropFirst())
                if i == array.count {
                    if let child { array.append(child) }
                } else if let child { array[i] = child } else { array.remove(at: i) }
                return array
            }
            var dict = current as? Object ?? [:]
            dict[key] = replacing(dict[key], parts.dropFirst())
            return dict
        }
        let parts = keys(path)
        guard parts.count <= 64 else { return }
        model = replacing(model, parts[...]) ?? Object()
    }

    private mutating func edit(_ value: Any, at path: String) {
        if edits[path] == nil { originals[path] = read(path) }
        edits[path] = value
        write(value, at: path)
    }

    public mutating func set(_ value: Any, for node: Node) {
        if let path = node.valuePath { edit(value, at: path) }
        else { local[node.scope + "/" + node.id] = value }
    }

    public func value(_ key: String, of node: Node) -> Any? {
        if key == "value", let edited = local[node.scope + "/" + node.id] { return edited }
        return resolve(node.properties[key], scope: node.scope)
    }

    public func invalid(_ node: Node) -> Bool {
        let rules = value("checks", of: node) as? [Object] ?? []
        return rules.contains { $0["condition"] as? Bool != true }
    }

    public func event(_ key: String, of node: Node) -> CardMessages.Button? {
        guard let action = node.properties[key] as? Object, let event = action["event"] as? Object,
              let name = event["name"] as? String, !name.isEmpty else { return nil }
        let context = (event["context"] as? Object)?.compactMapValues { resolve($0, scope: node.scope) }
        let data = context.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
        return CardMessages.Button(label: name, action: name, contextJson: data.map { String(decoding: $0, as: UTF8.self) })
    }

    /// Bound both depth and total expansion (cycles, repeated children and list templates).
    public var roots: [Node] {
        var remaining = 512
        func childIDs(_ item: Object) -> [String] {
            if let template = item["children"] as? Object, let id = template["componentId"] as? String { return [id] }
            return item["children"] as? [String] ?? (item["tabs"] as? [Object])?.compactMap { $0["child"] as? String }
                ?? ["child", "trigger", "content"].compactMap { item[$0] as? String }
        }
        func build(_ id: String, scope: String, ancestors: Set<String>) -> Node? {
            guard remaining > 0, ancestors.count < 32, !ancestors.contains(id), let item = components[id] else { return nil }
            remaining -= 1
            let visited = ancestors.union([id])
            var children: [Node] = []
            func add(_ child: String, _ base: String) {
                if let node = build(child, scope: base, ancestors: visited) { children.append(node) }
            }
            if let template = item["children"] as? Object, let child = template["componentId"] as? String,
               let path = template["path"] as? String {
                let base = Self.absolute(path, in: scope)
                if let rows = read(base) as? [Any] {
                    for i in rows.indices.prefix(remaining) { add(child, base + "/" + String(i)) }
                }
            } else {
                for child in childIDs(item).prefix(remaining) { add(child, scope) }
            }
            return Node(properties: item, scope: scope, children: children)
        }
        // Older cards may have several unparented components instead of a root.
        let referenced = Set(components.values.flatMap(childIDs))
        let ids = components["root"] == nil ? order.filter { !referenced.contains($0) } : ["root"]
        return ids.prefix(remaining).compactMap { build($0, scope: "", ancestors: []) }
    }

    func resolve(_ raw: Any?, scope: String) -> Any? {
        if let list = raw as? [Any] { return list.map { resolve($0, scope: scope) ?? NSNull() } }
        guard let object = raw as? Object else { return raw }
        if object.count == 1, let path = object["path"] as? String {
            return read(Self.absolute(path, in: scope))
        }
        if let call = object["call"] as? String, let args = object["args"] as? Object {
            return evaluate(call, args.compactMapValues { resolve($0, scope: scope) }, scope: scope)
        }
        return object.compactMapValues { resolve($0, scope: scope) }
    }
}
