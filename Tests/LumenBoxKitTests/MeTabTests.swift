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

    /// A source as the app's words, one line a statement, without its indentation: what is said is
    /// compared, not how it is spaced.
    private static func folded(_ source: String) -> String {
        source.replacing(/[ \t]*\n[ \t]*/, with: "\n").replacing(/[ \t]+/, with: " ")
    }

    @Test("我 has seven parts, in the order the milestone names them")
    func sevenParts() throws {
        let me = try Self.source("MeScreen.swift")
        for part in ["Accounts", "Notifications", "Troubleshooting", "Appearance", "Security", "Devices"] {
            #expect(me.contains("Text(\"\(part)\")"), "\(part) has its header")
        }
        #expect(me.contains("me.sign-out"), "and the last is leaving the account shown, which says so itself")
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
            "Connection: Same Wi-Fi",
            "Connection: Away from your Wi-Fi",
            "Connected",
            "Not connected",
            "Not connected · Reconnecting…",
            "Not connected · %@ is asleep",
            "Your sign-in has expired. Sign in again.",
            "The server cannot be reached. Check the network.",
        ]
        for sentence in sentences {
            #expect(chinese[sentence]?.isEmpty == false, "\(sentence) is in the catalog, in Chinese")
            #expect(me.contains("\"\(sentence)\""), "\(sentence) is said")
        }
        let network = try #require(chinese["Connection: Same Wi-Fi"])
        #expect(network == "连接方式：同一 Wi-Fi")
        let relay = try #require(chinese["Connection: Away from your Wi-Fi"])
        #expect(relay == "连接方式：不在同一 Wi-Fi")
        let expired = try #require(chinese["Your sign-in has expired. Sign in again."])
        #expect(expired.contains("重新登录"), "it says what to do")
        let away = try #require(chinese["The server cannot be reached. Check the network."])
        #expect(away.contains("检查网络"), "it says what to do")
        // The Mac by its own name, as it is listed: the sentence takes the name, and never says
        // whose Mac it is — the phone is another device.
        let asleep = try #require(chinese["Not connected · %@ is asleep"])
        #expect(chinese["Not connected"] == "未连接")
        #expect(chinese["Not connected · Reconnecting…"]?.hasPrefix("未连接") == true)
        #expect(asleep.hasPrefix("未连接"))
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

    @Test("The lock asks again after the background, and not after Control Center: said in the code, and to the person")
    func lockBoundary() throws {
        let tabs = Self.folded(try Self.source("LumenBoxApp.swift"))
        let leaving = """
            } else if phase == .background {
            appLock.wentToBack()
            }
            """
        #expect(tabs.contains(leaving))
        // Not a leaving: the system's own prompt makes the app `.inactive` itself.
        #expect(!tabs.contains("phase == .inactive"))
        let me = try Self.source("MeScreen.swift")
        #expect(me.contains("each time it comes back from the background, until the device is unlocked."))
        // And in so many words, in the Security section.
        let chinese = try Self.catalog()
        let security = try #require(chinese.values.first { $0.contains("否则只看到遮挡") })
        #expect(security.contains("每次从后台回来时都要先解锁设备"))
        #expect(security.contains("下拉控制中心时只是暂时遮挡"))
    }

    @Test("The one switch and each level are read again as an installation's own page changes them: a change there does not touch the installations")
    func switchReadAgain() throws {
        let me = Self.folded(try Self.source("MeScreen.swift"))
        let readAgain = """
            .onChange(of: pushDelegate.preferencesChanges) { _, _ in
            pushOn = pushDelegate.pushIsOn
            }
            """
        #expect(me.contains(readAgain))
        // Counted once a change from an installation's page has been saved on this phone — or
        // found not saveable — which is before the page that made it can have gone.
        let delegate = Self.folded(try Self.source("PushNotificationDelegate.swift"))
        let update = try #require(delegate.range(of: "func updatePreferences("))
        let counted = """
            ) async throws -> Bool {
            defer { preferencesChanges += 1 }
            """
        #expect(delegate[update.upperBound...].prefix(400).contains(counted))
    }

    @Test("Large is larger than the standard where the phone is left as it is, and each keeps the accessibility sizes")
    func textSizes() throws {
        let order = [
            "xSmall", "small", "medium", "large", "xLarge", "xxLarge", "xxxLarge",
            "accessibility1", "accessibility2", "accessibility3", "accessibility4", "accessibility5",
        ]
        let source = Self.folded(try Self.source("AppSettings.swift"))
        let start = try #require(source.range(of: "var range: ClosedRange<DynamicTypeSize> {"))
        let body = source[start.upperBound...].prefix(1_000)
        let defaultAt = try #require(order.firstIndex(of: "large"), "the system's own default size")
        for (size, floor) in [("standard", "xSmall"), ("large", "xLarge"), ("larger", "xxxLarge")] {
            let line = "case .\(size): .\(floor) ... .accessibility5"
            #expect(body.contains(line), "\(size): \(line)")
            let floorAt = try #require(order.firstIndex(of: floor))
            if size != "standard" {
                #expect(floorAt > defaultAt, "\(size) starts above the system's default, .large")
            }
        }
        #expect(!body.contains(".large ... .accessibility5"), "the default under the default changes nothing")
    }

    @Test("The wake ledger is told by the resolver whether a banner was the fallback, never by its title")
    func wakeOutcome() throws {
        let service = Self.folded(try String(
            contentsOf: Self.root.appendingPathComponent("Extensions/NotificationService/NotificationService.swift"),
            encoding: .utf8
        ))
        let resolved = "completion.finish(completion.content(for: resolved, of: reference), isFallback: resolved.usedFallback)"
        #expect(service.contains(resolved))
        // The timeout's way, and the expiry's: a fallback by construction.
        #expect(service.contains("finish(fallback, isFallback: true, timedOut: timedOut)"))
        #expect(service.contains("onFinished(isFallback, timedOut)"))
        #expect(service.contains("reference == nil ? nil : Journeys.shared.begin(.notification)"))
        #expect(service.contains("Journeys.shared.finish(journey, timedOut ? .timeout : isFallback ? .unavailable : .success)"))
        #expect(!service.contains("content.title == fallback.title"))
    }

    @Test("What was read of an installation is shown for that installation only, and the latest reading is the one kept")
    func factsBelongToAnInstallation() throws {
        let screen = Self.folded(try Self.source("NotificationDeliveryScreen.swift"))
        let shown = "if let reading, reading.installationID == installation?.id {"
        let kept = "guard begun == readingsBegun else { return }"
        #expect(screen.contains(shown))
        #expect(screen.contains(kept))
        #expect(screen.contains("reading = Reading(installationID: installation.id, facts: read)"))
        // Nothing blocked is not everything in order: Focus is never this app's to see.
        #expect(screen.contains("Focus is not this app's to see: check Control Center."))
        #expect(!screen.contains("Everything on this phone is in order."))
        #expect(screen.contains("Every link before it that this app can see passed; nothing after it was reached."))
        // No record kept is not that none came.
        #expect(!screen.contains("case .neverWoken:"))
        let chinese = try Self.catalog()
        #expect(chinese["No push for this installation has reached this phone."] == nil)
        let said = try #require(chinese["No notification for this account is on record: this phone keeps thirty days, five hundred at most. Whether one came before that, this app cannot say."])
        #expect(said.contains("只保留最近三十天"))
        #expect(!chinese.values.contains { $0.contains("还没有到达过") })
    }

    @Test("What an installation is said to have been told is what it took as this phone stands now, under the sign-in it is in; every level of the one switch is saved before any is awaited")
    func toldAsItStands() throws {
        let delegate = Self.folded(try Self.source("PushNotificationDelegate.swift"))
        let asked = "told.toldAt(PushPairing(connection), preferences: preferences(for: connection))"
        let noted = "told.note(PushPairing(connection), took: taken, at: Date())"
        #expect(delegate.contains(asked))
        #expect(delegate.contains(noted))
        #expect(!delegate.contains("toldAt(connId:"))
        // Saved on this phone first, every installation, then told — each told as it takes.
        let setting = try #require(delegate.range(of: "func setPush(_ on: Bool) async {"))
        let body = delegate[setting.upperBound...].prefix(1_400)
        #expect(body.contains("await syncCoordinator.syncAllAfterSaving("))
        #expect(!body.contains("updatePreferences("), "no installation waits for another to be saved")
        let toldAsTaken = "onTaken: { connection, preferences, at in told.note(PushPairing(connection), took: preferences, at: at) }"
        #expect(delegate.components(separatedBy: toldAsTaken).count >= 3, "for every installation, and for the one switch")
        // Changed here: what the installation took before is forgotten first, before anything is
        // awaited — on its page, by the one switch, and when it is told off — so that a telling
        // which fails on the way (and may have been taken all the same) leaves nothing stale for
        // a change back to find.
        let page = "if preferences != self.preferences(for: connection) { told.forget(PushPairing(connection)) }"
        #expect(delegate.contains(page))
        #expect(body.contains("if preferences != standing { self.told.forget(pairing) }"))
        let disabling = try #require(delegate.range(of: "func disablePush(for connection: InstallationConnection) async -> Bool {"))
        #expect(delegate[disabling.upperBound...].prefix(500).contains("told.forget(PushPairing(connection))"))
    }
}
