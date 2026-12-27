import Foundation

extension CardSurface {
    public static func string(_ value: Any?) -> String {
        if let string = value as? String { return string }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            return number.stringValue
        }
        return ""
    }

    func evaluate(_ call: String, _ args: Object, scope: String) -> Any? {
        let value = args["value"]
        let text = Self.string(value)
        let values = args["values"] as? [Bool] ?? []
        func number(_ key: String) -> Double? { Double(Self.string(args[key])).flatMap { $0.isFinite ? $0 : nil } }
        switch call {
        case "required": return !(value is NSNull || value == nil || (value as? String)?.isEmpty == true || (value as? [Any])?.isEmpty == true)
        case "length", "numeric":
            guard let n = call == "length" ? Double(text.count) : number("value") else { return false }
            return n >= (number("min") ?? -.infinity) && n <= (number("max") ?? .infinity)
        case "regex":
            guard let pattern = args["pattern"] as? String, pattern.count <= 256,
                  text.count <= 4096, let expression = try? Regex(pattern) else { return false }
            return text.firstMatch(of: expression) != nil
        case "email": return text.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#, options: .regularExpression) != nil
        case "and": return values.allSatisfy { $0 }
        case "or": return values.contains(true)
        case "not": return !(value as? Bool ?? false)
        case "equals": return (args["a"] as? NSObject) == (args["b"] as? NSObject)
        case "not_equals": return (args["a"] as? NSObject) != (args["b"] as? NSObject)
        case "formatString": return interpolate(text, scope: scope)
        case "formatDate":
            guard let date = ISO8601DateFormatter().date(from: text) ?? ISO8601DateFormatter().date(from: text + "T00:00:00Z") else { return text }
            let formatter = DateFormatter()
            formatter.dateFormat = args["format"] as? String ?? "yyyy-MM-dd"
            return formatter.string(from: date)
        case "pluralize":
            let key = number("value") == 1 ? "one" : "other"
            return args[key] ?? args["other"]
        case "formatCurrency", "formatNumber":
            guard let n = number("value") else { return nil }
            let formatter = NumberFormatter()
            formatter.numberStyle = call == "formatCurrency" ? .currency : .decimal
            if let code = args["currency"] as? String { formatter.currencyCode = code }
            formatter.usesGroupingSeparator = args["grouping"] as? Bool ?? true
            if let decimals = number("decimals") {
                let count = Int(min(16, max(0, decimals)))
                formatter.minimumFractionDigits = count
                formatter.maximumFractionDigits = count
            }
            return formatter.string(from: NSNumber(value: n))
        default:
            guard let a = number("a"), let b = number("b") else { return nil }
            let result: Double
            switch call {
            case "greater_than": return a > b
            case "less_than": return a < b
            case "add": result = a + b
            case "subtract": result = a - b
            case "multiply": result = a * b
            case "divide" where b != 0: result = a / b
            default: return nil
            }
            return result.isFinite ? result : nil
        }
    }

    // Parse only the expression in the drawing, never interpret text supplied by a field.
    private func interpolate(_ template: String, scope: String) -> String {
        var rest = template[...]
        func expression(_ depth: Int) -> Any? {
            guard depth < 16, let delimiter = rest.firstIndex(where: { $0 == "}" || $0 == "(" }) else { return nil }
            let name = String(rest[..<delimiter])
            let function = rest[delimiter] == "("
            rest = rest[rest.index(after: delimiter)...]
            if !function { return read(name.hasPrefix("/") ? name : scope + "/" + name) }
            var args: Object = [:]
            while let colon = rest.firstIndex(of: ":") {
                let key = rest[..<colon].trimmingCharacters(in: .whitespaces)
                rest = rest[rest.index(after: colon)...].drop(while: { $0.isWhitespace })
                if rest.hasPrefix("${") {
                    rest = rest.dropFirst(2)
                    args[key] = expression(depth + 1)
                } else if let end = rest.firstIndex(where: { $0 == "," || $0 == ")" }) {
                    args[key] = rest[..<end].trimmingCharacters(in: CharacterSet(charactersIn: " '\""))
                    rest = rest[end...]
                } else { return nil }
                if rest.hasPrefix(")}") {
                    rest = rest.dropFirst(2)
                    guard name != "formatString" else { return nil }
                    return evaluate(name, args, scope: scope)
                }
                guard rest.first == "," else { return nil }
                rest = rest.dropFirst()
            }
            return nil
        }
        var output = ""
        while let start = rest.range(of: "${") {
            output += rest[..<start.lowerBound]
            rest = rest[start.upperBound...]
            output += Self.string(expression(0))
            if output.utf8.count > 65536 { return "" }
        }
        return output + rest
    }
}
