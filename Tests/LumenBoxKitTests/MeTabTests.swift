import Foundation
import Testing

/// The 我 tab as its sources say it (`INV-2701`): its seven parts, where the push preferences live
/// now, the sentence each way of standing has, and the words the app must not say. The screens
/// themselves are not run here (`App/` is outside the package tests): what each part decides is
/// read in the libraries' own suites.
struct MeTabTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func source(_ file: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent("App/\(file)"), encoding: .utf8)
    }

    /// Every sentence with its Simplified Chinese, by the sentence.
    private static func catalog() throws -> [String: String] {
        let data = try Data(contentsOf: root.appendingPathComponent("App/Localizable.xcstrings"))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(json["strings"] as? [String: Any])
        var chinese: [String: String] = [:]
        for (key, entry) in strings {
            let unit = ((entry as? [String: Any])?["localizations"] as? [String: Any])?["zh-Hans"] as? [String: Any]
            chinese[key] = (unit?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        return chinese
    }

    @Test("我 has seven parts, in the order the milestone names them")
    func sevenParts() throws {
        let me = try Self.source("MeScreen.swift")
        for part in ["Installations", "Notifications", "Troubleshooting", "Appearance", "Security", "Devices", "Account"] {
            #expect(me.contains("Text(\"\(part)\")"), "\(part) has its header")
        }
        // The list is made of them in that order: each part's line in the body comes after the
        // one before it.
        let body = try #require(me.range(of: "var body: some View {"))
        let end = try #require(me.range(of: "private func refresh() async"))
        let list = String(me[body.upperBound..<end.lowerBound])
        let lines = [
            "\n            installations",
            "\n            notifications",
            "\n            troubleshooting",
            "\n            appearance",
            "\n            security",
            "\n                Text(\"Devices\")",
            "\n            account",
        ]
        var after = list.startIndex
        for line in lines {
            let at = try #require(list.range(of: line), "\(line.trimmingCharacters(in: .whitespacesAndNewlines)) is in the list")
            #expect(at.lowerBound >= after, "\(line.trimmingCharacters(in: .whitespacesAndNewlines)) comes after the part before it")
            after = at.upperBound
        }
    }

    @Test("The push preferences are reached from 通知, and are the screen they were")
    func pushPreferences() throws {
        let me = try Self.source("MeScreen.swift")
        #expect(me.contains("PushPreferencesScreen(connection: installation, store: model.store, pushDelegate: pushDelegate)"))
        // What it did before it still does: each change saved and told the installation, and the
        // lock screen's redaction kept on this phone.
        let screen = try Self.source("PushPreferencesScreen.swift")
        #expect(screen.contains("pushDelegate.updatePreferences(for: connection, preferences: preferences)"))
        #expect(screen.contains("try store.setLockScreenRedaction(enabled, forConnectionId: connection.id)"))
        #expect(screen.contains("String(localized: \"pref_level\", table: \"PushPreferences\")"))
        #expect(screen.contains("String(localized: \"pref_redact\", table: \"PushPreferences\")"))
    }

    @Test("Every way of standing has its sentence, saying what to do; the Mac by its own name")
    func standingSentences() throws {
        let chinese = try Self.catalog()
        let me = try Self.source("MeScreen.swift")
        let sentences = [
            "Connected · on its network",
            "Connected · through the relay",
            "Connected",
            "Reaching it again…",
            "%@ is asleep",
            "Your sign-in has expired. Sign in again.",
            "The server cannot be reached. Check the network.",
        ]
        for sentence in sentences {
            #expect(chinese[sentence]?.isEmpty == false, "\(sentence) is in the catalog, in Chinese")
            #expect(me.contains("\"\(sentence)\""), "\(sentence) is said")
        }
        let network = try #require(chinese["Connected · on its network"])
        #expect(network.contains("局域网直连"))
        let relay = try #require(chinese["Connected · through the relay"])
        #expect(relay.contains("经中继"))
        let expired = try #require(chinese["Your sign-in has expired. Sign in again."])
        #expect(expired.contains("重新登录"), "it says what to do")
        let away = try #require(chinese["The server cannot be reached. Check the network."])
        #expect(away.contains("检查网络"), "it says what to do")
        // The Mac by its own name, as it is listed: the sentence takes the name, and never says
        // whose Mac it is — the phone is another device.
        let asleep = try #require(chinese["%@ is asleep"])
        #expect(asleep.contains("%@"))
        #expect(!asleep.contains("你的"))
        let seen = try #require(chinese["last seen %@"])
        #expect(seen.contains("上次在线"))
        // Each has its way of doing it, from the row.
        #expect(me.contains("Button(\"Reconnect\", action: reconnect)"))
        #expect(me.contains("Button(\"Sign in again\", action: signInAgain)"))
        #expect(me.contains("Button(\"Try again\", action: retry)"))
        #expect(me.contains("signInAgain(installation.serverOriginOrRelayURL)"))
    }

    @Test("Nothing the app can say calls the Mac a computer, your Mac or this machine, or says a connection failed")
    func forbiddenWords() throws {
        let chinese = try Self.catalog()
        for word in ["连接失败", "电脑", "你的 Mac", "本机"] {
            let said = chinese.filter { $0.value.contains(word) }.keys.sorted()
            #expect(said.isEmpty, "\(word): \(said)")
        }
    }

    @Test("The extension writes each wake down, the app counts the loop from the taps and the answers, and the bundle is made in one place")
    func ledgers() throws {
        let service = try String(
            contentsOf: Self.root.appendingPathComponent("Extensions/NotificationService/NotificationService.swift"),
            encoding: .utf8
        )
        #expect(service.contains("wakes.note(connId: reference.connId, outcome:"))
        let delegate = try Self.source("PushNotificationDelegate.swift")
        #expect(delegate.contains("loop.note(.tap)"))
        let tabs = try Self.source("LumenBoxApp.swift")
        #expect(tabs.contains("model.answered = { pushDelegate.noteLoop(.answer, at: $0) }"))
        // Only the bundle's own fields reach the file: nothing of a view's is written beside them.
        let me = try Self.source("MeScreen.swift")
        #expect(me.contains("try DiagnosticsBundle.make(input)"))
        #expect(me.contains("DiagnosticsBundle.name(for: made)"))
    }

    @Test("The app's own lock is asked for from the front, and covers the app whenever it is not there")
    func lock() throws {
        let tabs = try Self.source("LumenBoxApp.swift")
        #expect(tabs.contains("await appLock.cameToFront(reason: AppLock.reason)"))
        #expect(tabs.contains("appLock.wentToBack()"))
        #expect(tabs.contains(".background(AppLockWindowKeeper(appLock: appLock))"))
        // With no screen lock there is nothing to recognise the person by: the switch refuses.
        let me = try Self.source("MeScreen.swift")
        #expect(me.contains("if on, !AppLock.deviceCanBeUnlocked() {"))
    }
}
