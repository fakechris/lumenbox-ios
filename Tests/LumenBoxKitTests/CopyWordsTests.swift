import Foundation
import Testing

/// What the app calls a thing in Chinese (`INV-2702`): one concept, one word, as `docs/glossary.md`
/// keeps it in the main repository and as the Mac's pages read. The words are read from both
/// catalogs; what each screen does with them is not run here.
struct CopyWordsTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static let catalogs = ["App/Localizable.xcstrings", "App/PushPreferences.xcstrings"]

    /// Every Chinese sentence of both catalogs: the catalog, its key (or id), and the sentence.
    private static func chinese() throws -> [(catalog: String, key: String, words: String)] {
        var every: [(String, String, String)] = []
        for catalog in catalogs {
            let data = try Data(contentsOf: root.appendingPathComponent(catalog))
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let strings = try #require(json["strings"] as? [String: Any])
            for (key, entry) in strings {
                let localizations = (entry as? [String: Any])?["localizations"] as? [String: Any]
                let han = localizations?["zh-Hans"] as? [String: Any]
                if let words = (han?["stringUnit"] as? [String: Any])?["value"] as? String {
                    every.append((catalog, key, words))
                }
            }
        }
        return every
    }

    @Test("No retired word is in the Chinese: an agent is 智能体, a sandbox is 沙盒, and the phone is never 本机")
    func retiredWords() throws {
        // `docs/glossary.md`, its table of retired synonyms, and what M8 names for the phone
        // (`INV-2702`): 待决 and 「去 Mac 处理」 were this app's own.
        let retired = [
            "机器人", "电脑", "盒子", "沙箱", "箱子", "工作机", "小队", "宿主", "一道门",
            "subagent", "Subagent", "agent", "Agent", "你的 Mac", "本机", "待决", "去 Mac 处理",
        ]
        let every = try Self.chinese()
        #expect(every.count > 400, "both catalogs were read")
        for (catalog, key, words) in every {
            for word in retired where words.contains(word) {
                Issue.record("\(catalog) «\(key)» says «\(word)»: \(words)")
            }
        }
    }

    @Test("A word with one right use is used only there: 成员 is a person, 批准 is the Mac's group title or an Admin's yes")
    func oneRightUse() throws {
        // The word, and every sentence it may be in — each with why it is right.
        let allowed = [
            "成员": [],
            "批准": ["等你批准", "等待管理员批准", "管理员已批准", "批准后这里会自动登录", "已经批准的话"],
        ]
        for (word, sentences) in allowed {
            let saying = try Self.chinese().filter { $0.words.contains(word) }
            for (catalog, key, words) in saying where !sentences.contains(where: words.contains) {
                Issue.record("\(catalog) «\(key)» says «\(word)» where it is not the one right use: \(words)")
            }
            for sentence in sentences {
                #expect(saying.contains { $0.words.contains(sentence) }, "«\(sentence)» is still said, with «\(word)»")
            }
        }
    }

    @Test("Every concept is called by the word the Mac's page uses, where the phone shows it")
    func theWords() throws {
        let every = try Self.chinese()
        // The English as the key (or the id) and the Chinese it must read as — the Mac's own
        // (`ui.app.*`, `ui.next.group.*`, `ui.next.card.allow.session`; `docs/glossary.md`).
        let words = [
            "Allow once": "允许一次",
            "Allow for this session": "这次会话内都允许",
            "Refuse": "拒绝",
            "Needs you": "需要你",
            "Waiting for your answer": "等你回答",
            "Waiting for your approval": "等你批准",
            "Ready for your review": "待验收",
            "Stuck": "卡住了",
            "Other things to handle": "其他需要处理的",
            "Tasks": "任务",
            "Agent": "智能体",
            "Account": "账号",
            "pref_needs_you": "仅需要你的",
            "pref_complete": "需要你的 + 任务完成",
        ]
        for (key, word) in words {
            let said = every.filter { $0.key == key }.map(\.words)
            #expect(said.contains(word), "«\(key)» reads «\(word)»; it reads \(said)")
        }
        #expect(every.contains { $0.words.contains("沙盒") }, "a sandbox is 沙盒")
        // A conversation is 对话 all through: 会话 is a session, the scope of an allowance.
        for (catalog, key, words) in every where words.contains("会话") && !words.contains("会话内") {
            Issue.record("\(catalog) «\(key)» says 会话 for what is not a session: \(words)")
        }
    }

    @Test("Nothing tells the person to go and handle it on the Mac")
    func noWayOutToTheMac() throws {
        let wayOut = ["on the Mac, or in the browser", "Mac 或浏览器", "Mac 上或浏览器里"]
        for (catalog, key, words) in try Self.chinese() {
            for phrase in wayOut where key.contains(phrase) || words.contains(phrase) {
                Issue.record("\(catalog) «\(key)» still sends the person elsewhere: \(words)")
            }
        }
        let files = try FileManager.default.contentsOfDirectory(at: Self.root.appendingPathComponent("App"), includingPropertiesForKeys: nil)
        for file in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            for phrase in wayOut where source.contains(phrase) {
                Issue.record("\(file.lastPathComponent) still says «\(phrase)»")
            }
        }
        // What is said instead: what went wrong, and that nothing changed.
        let words = try Self.chinese()
        let said = words.filter { $0.words.contains("这里做不了") }
        #expect(said.count == 1 && said[0].words.contains("什么都没有改动"))
    }

    @Test("The English keeps the Mac's words too: no bot, buddy, worker, expert, specialist or room")
    func englishWords() throws {
        let retired = #/\b(bots?|buddies|buddy|workers?|experts?|specialists?|rooms?|crews?|ready-made|subagents?)\b/#
        let box = #/\b(box|boxes)\b/#
        for (catalog, key, _) in try Self.chinese() where catalog.hasSuffix("Localizable.xcstrings") {
            #expect(try retired.firstMatch(in: key) == nil, "«\(key)»")
            // A sandbox is a sandbox to a person; `box` stays in a product name and an address.
            if try box.firstMatch(in: key) != nil {
                let kept = key.contains("box.example.com")
                #expect(kept, "«\(key)» says box for what a person reads as sandbox")
            }
        }
    }
}
