import Foundation
import Testing

/// The app's words (`App/Localizable.xcstrings`): every sentence the app and its notification
/// extension can show is in the catalog with Simplified Chinese, and the catalog says nothing the
/// app no longer says. The sources are read as text, the way a reviewer would, because the app
/// target is not built by `swift test`.
///
/// A sentence is a string literal handed to a SwiftUI initialiser (`Text("…")`, `Button("…")`, a
/// navigation title, …), one written as `String(localized: "…")` or `L10n.format("…")`, or any
/// other literal with a space in it. One with Swift interpolation in it is refused outright: it
/// would make a different key for every value.
struct LocalizationTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static let uiInitialisers = "(?:Text|Button|Label|TextField|SecureField|ProgressView|LabeledContent|navigationTitle|NavigationLink|ContentUnavailableView|Section|DisclosureGroup|confirmationDialog|Toggle|Link|Menu|Picker)\\(\\s*"
    private static let localized = "(?:String\\(localized:\\s*|L10n\\.format\\(\\s*|title:\\s*|confirm:\\s*|prompt:\\s*)"
    private static let literal = "\"((?:[^\"\\\\]|\\\\.)*)\""

    // MARK: - Reading the sources

    private static func sources() throws -> [(file: String, code: String)] {
        var files: [URL] = []
        for directory in ["App", "Extensions"] {
            let enumerator = try #require(FileManager.default.enumerator(at: root.appendingPathComponent(directory), includingPropertiesForKeys: nil))
            for case let url as URL in enumerator where url.pathExtension == "swift" {
                files.append(url)
            }
        }
        return try files.sorted { $0.path < $1.path }.map { url in
            (url.lastPathComponent, try String(contentsOf: url, encoding: .utf8))
        }
    }

    /// The line without its comment. A `//` inside a string literal (a URL) is not a comment.
    private static func withoutComment(_ line: Substring) -> String {
        var kept = ""
        var inString = false
        var index = line.startIndex
        while index < line.endIndex {
            if inString, line[index] == "\\", line.index(after: index) < line.endIndex {
                kept.append(contentsOf: line[index..<line.index(index, offsetBy: 2)])
                index = line.index(index, offsetBy: 2)
                continue
            }
            if line[index] == "\"" { inString.toggle() }
            if !inString, line[index...].hasPrefix("//") { break }
            kept.append(line[index])
            index = line.index(after: index)
        }
        return kept
    }

    /// What the Swift literal says: the escapes these sources use.
    private static func text(of literal: String) -> String {
        literal.replacingOccurrences(of: "\\\"", with: "\"")
            .replacingOccurrences(of: "\\\\", with: "\\")
            .replacingOccurrences(of: "\\n", with: "\n")
    }

    private static func matches(_ pattern: String, in text: String) throws -> [String] {
        let expression = try #require(try NSRegularExpression(pattern: pattern))
        return expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            Range(match.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    /// Every sentence the sources of one file can show.
    private static func sentences(in code: String, file: String) throws -> Set<String> {
        let lines = code.split(separator: "\n", omittingEmptySubsequences: false).map(withoutComment)
        var keys = Set<String>()
        // Over the whole file: an initialiser's first argument may be on its next line.
        for literal in try matches("(?:" + uiInitialisers + "|" + localized + ")" + self.literal, in: lines.joined(separator: "\n")) {
            keys.insert(text(of: literal))
        }
        for line in lines {
            guard !line.contains("fatalError("), !line.contains("separator: \"") else { continue }
            for literal in try matches(self.literal, in: line) {
                let sentence = text(of: literal)
                #expect(!sentence.contains("\\("), "\(file): interpolated, so not a key: \(sentence)")
                if sentence.contains(" ") { keys.insert(sentence) }
            }
        }
        return keys
    }

    /// An address or a link shown as an example, which is the same in every language.
    private static func isPlaceholder(_ sentence: String) -> Bool {
        !sentence.contains(" ") && sentence == sentence.lowercased()
    }

    // MARK: - The catalog

    private struct Catalog {
        let keys: Set<String>
        /// What each key says in Simplified Chinese.
        let chinese: [String: String]
        /// Keys whose Simplified Chinese is missing or empty.
        let withoutChinese: [String]

        init(json: Any) throws {
            let root = try #require(json as? [String: Any])
            let strings = try #require(root["strings"] as? [String: Any])
            var without: [String] = []
            var chinese: [String: String] = [:]
            for (key, entry) in strings {
                let localizations = (entry as? [String: Any])?["localizations"] as? [String: Any]
                let unit = (localizations?["zh-Hans"] as? [String: Any])?["stringUnit"] as? [String: Any]
                let value = (unit?["value"] as? String) ?? ""
                chinese[key] = value
                if value.isEmpty { without.append(key) }
            }
            keys = Set(strings.keys)
            self.chinese = chinese
            withoutChinese = without.sorted()
        }
    }

    private static func catalog() throws -> Catalog {
        let url = Self.root.appendingPathComponent("App/Localizable.xcstrings")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        return try Catalog(json: json)
    }

    private static func sentences() throws -> (shown: Set<String>, files: Int) {
        var shown = Set<String>()
        let sources = try sources()
        for (file, code) in sources {
            shown.formUnion(try sentences(in: code, file: file))
        }
        return (shown, sources.count)
    }

    // MARK: - Tests

    @Test("Every sentence the app can show is in the catalog, in Simplified Chinese")
    func everySentenceHasChinese() throws {
        let catalog = try Self.catalog()
        let (shown, files) = try Self.sentences()
        try #require(files > 0, "no sources were read")
        let unlisted = shown.filter { !$0.isEmpty && !Self.isPlaceholder($0) && !catalog.keys.contains($0) }.sorted()
        #expect(unlisted.isEmpty, "shown but not in the catalog: \(unlisted)")
        #expect(catalog.withoutChinese.isEmpty, "in the catalog without Simplified Chinese: \(catalog.withoutChinese)")
    }

    @Test("The catalog says nothing the app no longer says")
    func nothingStale() throws {
        let catalog = try Self.catalog()
        let (shown, _) = try Self.sentences()
        let stale = catalog.keys.filter { !shown.contains($0) }.sorted()
        #expect(stale.isEmpty, "in the catalog but nowhere in the app: \(stale)")
    }

    @Test("The scanner's pages say what to do, in both languages, and no page for a code that led nowhere names what it was for")
    func scannerPages() throws {
        let catalog = try Self.catalog()
        let sources = try Self.sources()
        let pages = try #require(sources.first { $0.file == "ScanScreen.swift" }?.code)
        let copy = try #require(sources.first { $0.file == "Localization.swift" }?.code)

        // Both confirmations warn of a code someone else sent, in place of anything to check by eye.
        let warning = "Continue only if you opened this code yourself."
        #expect(pages.components(separatedBy: warning).count == 3, "once for an organisation, once for a Mac")
        #expect(catalog.chinese[warning]?.contains("你自己打开的") == true)
        // The account is named on the button that signs in to it.
        #expect(catalog.chinese["Sign in as %@"]?.contains("%@") == true)
        // Expired, used and not known are told apart, and each ends in the same way on.
        for (sentence, word) in [
            "This code has expired": "过期", "This code was already used": "用过", "This code doesn't work": "用不了",
            "This isn't a LumenBox code": "不是 LumenBox", "Keep scanning": "继续扫码",
        ] {
            #expect(catalog.chinese[sentence]?.contains(word) == true, "\(sentence)")
        }
        let start = try #require(copy.range(of: "extension ScanFlow.Problem {"))
        let end = try #require(copy.range(of: "extension PairingCamera.Event.Unavailable"))
        #expect(!copy[start.upperBound..<end.lowerBound].contains("%@"), "no name is put into these sentences")
    }

    @Test("The small fixes say what they mean in both languages: what removing deletes, the upload limits by kind, a stale sign-in (INV-2666)")
    func smallFixes() throws {
        let catalog = try Self.catalog()
        let sources = try Self.sources()
        let app = try #require(sources.first { $0.file == "LumenBoxApp.swift" }?.code)
        // The list of installations, with what removing one says, is the 我 tab's (`INV-2697`).
        let me = try #require(sources.first { $0.file == "MeScreen.swift" }?.code)
        let copy = try #require(sources.first { $0.file == "Localization.swift" }?.code)
        let screen = try #require(sources.first { $0.file == "ConversationScreen.swift" }?.code)

        // Both confirmations name the installation, and say what goes: the credential, and the
        // encrypted copy this phone keeps. Both reach their screens: the list's dialog by what
        // the installation is, and the Mac's page by name.
        let removals = try Self.matches("\"(This (?:device signs out of|phone forgets) %@\\.[^\"]*)\"", in: copy)
        #expect(removals.count == 2, "\(removals)")
        for sentence in removals {
            #expect(sentence.contains("%@"), "\(sentence)")
            #expect(sentence.contains("credential") && sentence.contains("encrypted copy"), "\(sentence)")
            let chinese = try #require(catalog.chinese[sentence], "not in the catalog: \(sentence)")
            #expect(chinese.contains("%@"), "\(chinese)")
            #expect(chinese.contains("凭据") && chinese.contains("加密"), "\(chinese)")
        }
        #expect(catalog.chinese["Forget %@?"]?.contains("%@") == true, "the dialog's title names the Mac")
        #expect(copy.contains("static func message(for installation: InstallationConnection) -> String"), "the list's dialog chooses by what the installation is")
        #expect(me.contains("Text(removing.map(RemovalCopy.message(for:)) ?? \"\")"), "and says it that way")
        #expect(removals[0].contains("phone forgets") && removals[1].contains("device signs out"), "a Mac's says the Mac stays; an organisation's that nothing is removed from the server")
        #expect(catalog.chinese[removals[0]]?.contains("保持不变") == true)
        #expect(catalog.chinese[removals[1]]?.contains("服务器上的内容不受影响") == true)

        // A callback is the sign-in's own only while the sign-in waits for its browser.
        #expect(!copy.contains("waitsForCallback") && app.contains("signInSheet?.flow.phase.waitsForCallback == true"), "by the flow's phase, not by a sheet's being open")

        // The upload limits are said by kind, with the limit in the person's own units.
        let limits = try Self.matches("\"((?:Images|Voice notes|Files) can be at most %@\\.[^\"]*)\"", in: screen)
        #expect(limits.count == 3, "\(limits)")
        for (sentence, kind) in zip(limits, ["图片", "语音", "文件"]) {
            let chinese = try #require(catalog.chinese[sentence], "not in the catalog: \(sentence)")
            #expect(chinese.hasPrefix(kind) && chinese.contains("%@"), "\(chinese)")
        }
        for sentence in try Self.matches("\"(This kind of file cannot be sent here\\.[^\"]*|The agent's sandbox is not running[^\"]*)\"", in: screen) {
            let chinese = try #require(catalog.chinese[sentence], "not in the catalog: \(sentence)")
            #expect(!chinese.isEmpty, "\(sentence)")
        }

        // A sign-in's callback with no sign-in under way asks to sign in again.
        let stale = try Self.matches("\"(That sign-in is no longer under way\\.[^\"]*)\"", in: app)
        #expect(stale.count == 1, "\(stale)")
        let sentence = try #require(stale.first)
        let asksAgain = try #require(catalog.chinese[sentence])
        #expect(asksAgain.contains("重新登录"), "\(asksAgain)")
        #expect(catalog.chinese["Sign-in request expired"]?.contains("已过期") == true)

        // Reaching for the Mac again has a name.
        #expect(catalog.chinese["Reconnect"] == "重新连接")
    }

    @Test("The camera and Face ID prompts have Simplified Chinese")
    func permissionPrompts() throws {
        let url = Self.root.appendingPathComponent("App/zh-Hans.lproj/InfoPlist.strings")
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String]
        let strings = try #require(plist)
        for key in ["NSCameraUsageDescription", "NSFaceIDUsageDescription"] {
            let value = try #require(strings[key], "\(key) has no Simplified Chinese")
            #expect(!value.isEmpty, "\(key) is empty")
        }
    }
}
