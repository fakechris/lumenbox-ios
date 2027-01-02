#if DEBUG && targetEnvironment(simulator)
import CryptoKit
import Foundation
import LumenBoxAuth
import LumenBoxContract
import LumenBoxPush
import LumenBoxStorage
import LumenBoxTransport
import UserNotifications
import UIKit

enum CoreUIFixture {
    static let mode = ProcessInfo.processInfo.environment["LUMENBOX_CORE_UI_FIXTURE"]
    static let connection = InstallationConnection(
        id: "core-ui-fixture", connId: "c_core_ui_fixture", kind: .organisation,
        displayName: "Studio Fixture", serverOriginOrRelayURL: "https://studio.invalid"
    )

    @MainActor
    static func model(for mode: String) throws -> AppModel {
        if mode == "markdown" {
            // Exercise marked text without depending on the simulator's installed keyboards.
            _ = NotificationCenter.default.addObserver(forName: UITextView.textDidBeginEditingNotification,
                                                       object: nil, queue: .main) { note in
                guard let field = note.object as? UITextView else { return }
                Task { @MainActor [weak field] in
                    guard let field, field.isFirstResponder else { return }
                    if field.text == "你好" {
                        try await Task.sleep(for: .milliseconds(400))
                        guard field.isFirstResponder else { return }
                        field.selectedRange = NSRange(location: field.text.utf16.count, length: 0)
                        field.setMarkedText("ma", selectedRange: NSRange(location: 2, length: 0))
                        return
                    }
                    for word in ["ni", "nihao", "你好"] {
                        try await Task.sleep(for: .milliseconds(250))
                        guard field.isFirstResponder else { return }
                        field.setMarkedText(word, selectedRange: NSRange(location: word.utf16.count, length: 0))
                    }
                    field.unmarkText()
                }
            }
        }
        let directory = URL.applicationSupportDirectory.appendingPathComponent("CoreUIFixture", isDirectory: true)
        if mode != "switch-restored", FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        let keychain = SystemKeychainStore(servicePrefix: "com.lumenopen.lumenbox.core-ui-fixture")
        let waits = JoinWaitStore(keychain: keychain)
        if mode.hasPrefix("join") {
            waits.save(JoinWait(origin: CoreUISignInServer.origin, name: "Acme Studio", message: "", token: mode, seconds: 2))
        } else if let left = waits.load() {
            waits.clear(left)
        }
        let model = try AppModel(container: directory, keychain: keychain)
        if mode == "switch" {
            try model.store.addConnection(.init(
                id: "personal-mac", connId: "home", kind: .personalMac,
                displayName: "Home Mac", serverOriginOrRelayURL: "wss://home.invalid"
            ))
            model.reload()
            try model.store.addConnection(.init(
                id: "personal-mac-office", connId: "office", kind: .personalMac,
                displayName: "Office Mac", serverOriginOrRelayURL: "wss://office.invalid"
            ))
            try model.store.addConnection(connection)
            try model.store.addConnection(.init(
                id: "org-team", connId: "team", kind: .organisation,
                displayName: "Team", serverOriginOrRelayURL: "https://team.invalid"
            ))
        } else if !["sign-in", "switch-restored", "join", "join-over", "join-declined"].contains(mode) {
            try model.store.addConnection(connection)
        }
        for row in model.store.topLevelNeedsYouProjection() {
            model.coreUITransports[row.installationId] = CoreUITransport()
        }
        if mode == "scan" || mode.hasPrefix("join") {
            model.coreUISignIn = CoreUISignInServer()
            model.coreUITransports[OrganisationInstallation.identity(of: CoreUISignInServer.origin)] = CoreUITransport()
        }
        return model
    }

    /// The page for a personal Mac's code, which takes a Mac to reach any other way.
    @MainActor
    static func scan(
        makeSignIn: @escaping () -> OrganisationSignInFlow, makePairing: @escaping () -> PersonalMacFlow
    ) -> ScanFlow? {
        guard mode == "scan-mac" else { return nil }
        return ScanFlow(
            showing: .confirming(.init(
                target: .personalMac(
                    relay: "relay.example.net",
                    fingerprint: "AE216C2E F5247A37 82C135EF A279A3E4 CDC61094 270F5D2B E58C6204 B7A612C9"
                ),
                name: "Studio Mac"
            )),
            makeSignIn: makeSignIn, makePairing: makePairing
        )
    }

    static func scheduleNotification() async throws {
        let content = UNMutableNotificationContent()
        content.title = "Studio task completed"
        content.body = "Tap to open the completed task."
        content.userInfo = WakeNotificationReference(
            connId: connection.connId, seq: 1, itemId: "studio-task", kind: "work"
        ).objectUserInfo
        try await UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: "core-ui-completed-task", content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 3, repeats: false)
        ))
    }
}

/// An organisation's server as a phone meets it before signing in: what it is, what its code is, and
/// the sign-in with that code. A code named `short` works for eight seconds.
struct CoreUISignInServer: APITransport {
    static let origin = URL(string: "https://studio.example.test")!
    private static let installation = #"{"mode":"organisation","id":"studio","name":"Acme Studio"}"#
    private static let opened = Date.now

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        let body = request.body.map { String(decoding: $0, as: UTF8.self) } ?? ""
        switch (request.method, request.path) {
        case ("GET", "/api/v1/meta"):
            return answer(#"{"api":"1.36","server":"1.0.0","installation":\#(Self.installation),"capabilities":["describePairingCode"],"preview":[]}"#)
        case ("GET", "/api/v1/auth/providers"):
            return answer(#"{"items":[{"id":"dt","type":"dingtalk","displayName":"Acme DingTalk"}]}"#)
        case ("POST", "/api/v1/auth/pair/describe") where body.contains("used"):
            return answer(#"{"status":"used"}"#)
        case ("POST", "/api/v1/auth/pair/describe"):
            let seconds = body.contains("short") ? 8 : 110
            return answer(#"{"status":"ready","installation":\#(Self.installation),"account":{"name":"Lin Xia"},"expiresInSeconds":\#(seconds),"expiresAt":"2027-01-01T00:02:00Z"}"#)
        // Lets the person in, or turns them down, a few seconds after the app opened.
        case ("POST", "/api/v1/auth/join/check") where body.contains("join-beside") || (!body.contains("join-approved") && Date.now.timeIntervalSince(Self.opened) < 9):
            return answer(#"{"status":"asked_to_join","message":"Asked.","wait":{"token":"w","checkAgainInSeconds":2}}"#)
        case ("POST", "/api/v1/auth/join/check") where body.contains("join-over"):
            return TransportResponse(statusCode: 400, headers: [:], body: Data(#"{"code":"join-wait-over","error":"Over.","requestId":"r"}"#.utf8))
        case ("POST", "/api/v1/auth/join/check") where body.contains("join-declined"):
            return TransportResponse(statusCode: 400, headers: [:], body: Data(#"{"code":"join-declined","error":"Declined.","requestId":"r"}"#.utf8))
        case ("POST", "/api/v1/auth/pair"), ("POST", "/api/v1/auth/join/check"):
            return answer(#"{"status":"authenticated","tokens":{"deviceId":"studio-device","tokenType":"Bearer","accessToken":"fixture-access","expiresInSeconds":900,"accessTokenExpiresAt":"2099-01-01T00:00:00Z","refreshToken":"fixture-refresh","refreshTokenExpiresAt":"2099-01-31T00:00:00Z","scopes":["chat:read"]},"me":{"id":"p_lin","name":"Lin Xia","role":"driver","credential":{"id":"c","kind":"device","label":"iPhone","scopes":["chat:read"],"createdAt":"2027-01-01T00:00:00Z","expiresAt":"2099-01-01T00:00:00Z"}}}"#)
        default:
            return TransportResponse(statusCode: 404, headers: [:], body: Data(#"{"code":"api-not-found","error":"Not found.","requestId":"r"}"#.utf8))
        }
    }

    private func answer(_ json: String) -> TransportResponse {
        TransportResponse(statusCode: 200, headers: ["content-type": "application/json"], body: Data(json.utf8))
    }
}

actor CoreUITransport: StreamingTransport {
    private static let root = "/api/v1"
    private static let chat = "/api/v1/conversations/studio-chat"
    private static let attachment = "/api/v1/attachments/studio-attachment"
    private static let attachmentContent = attachment + "/content?link=fixture"
    private static let deliverableContent = "/api/v1/deliverables/studio-deliverable/content?link=fixture"
    private static let timestamp = "2026-12-17T12:00:00Z"
    private static let report = """
    ## 三、主要方案

    | 名称 | 说明 | 评价 |
    | --- | --- | --- |
    | **Aurora** | 支持中文和 English 混排 | 适合需要快速浏览资料的团队。 |
    | **示例 Cloudberry Exchange** | 长文本表格中的换行和阅读体验 | 可用，详见[官网](https://example.org/) |

    ---

    **检查范围：**源码分别固定在 Noop 和 Noob。

    结论不变：**Noop 更强调多角色团队。**本次只做了静态核查。

    [下载《Noop 与 Noob 对比研究》](/home/box/work/chats/fork/demo/outbox/对比研究.md)

    *以上仅为测试资料。*
    """
    private static let isReport = ["report", "report-long", "received"].contains(CoreUIFixture.mode ?? "")
    private static let screenshot: Data = {
        let canvas = CGRect(x: 0, y: 0, width: 320, height: 144)
        return UIGraphicsImageRenderer(size: canvas.size).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(canvas)
            ("Noop  /  Noob" as NSString).draw(at: CGPoint(x: 26, y: 54),
                                               withAttributes: [.font: UIFont.boldSystemFont(ofSize: 32), .foregroundColor: UIColor.white])
        }
    }()
    private static let attachmentName = isReport ? "对比研究.md" : "Session notes.txt"
    private static let attachmentType = isReport ? "text/markdown" : "text/plain"
    private static let attachmentBytes: Data = {
        guard isReport else { return Data("These are the message attachment bytes.".utf8) }
        let section = report.components(separatedBy: "[下载")[0]
        let body = CoreUIFixture.mode == "report-long"
            ? String(repeating: section, count: 8) + "报告结束"
            : section
        return Data(("# 示例报告\n\n" + body).utf8)
    }()
    private static let deliverableBytes = Data("Studio delivery is ready for review.".utf8)

    private var typingStream: CoreUIEventStream?
    private let replay = AnswerReplay()
    private var cardReceipts = Set<String>()
    private var exportCount = 0
    private var exportAnswer: String {
        guard CoreUIFixture.mode == "export-long" else { return "Ready for Sam." }
        return (1...9).map { index in
            "第\(index) 项 · Project review\n请确认交付日期、负责人和下一步安排。Check the release notes before sharing."
        }.joined(separator: "\n\n") + "\n\n已完成 · End of report"
    }
    private var sideMessages: [Message] = []
    private var opener: Message?
    private var received: Message?
    private var answered = false
    private var reportReads = 0
    private var otherDeviceDecided = false
    private var showsApproval: Bool { ["switch", "switch-restored", "approval", "remote", "markdown", "turns", "turns-zh", "turns-en"].contains(CoreUIFixture.mode ?? "") }
    private var enabled = true
    private var held = true

    private var hold: String {
        held ? #"{"at":"2026-12-17T12:00:00Z","by":"host","code":"failures","reason":"Three runs failed."}"# : "null"
    }

    private var routine: String {
        #"{"id":"digest@studio","name":"Weekly digest","kind":"schedule","schedule":"0 9 * * 1","described":"Mondays at 9","enabled":\#(enabled),"hold":\#(hold),"mode":"auto","running":false,"lastRunAt":"2026-12-17T12:00:00Z","failures":0}"#
    }

    private let conversation = Conversation(
        id: "studio-chat", agentId: "studio-agent", agentName: "Studio Assistant",
        kind: .known(.main), title: "Studio conversation", running: false, canWrite: true
    )

    private var cards: [Message] {
        [
            Message(id: "card-metrics", conversationId: conversation.id, kind: .known(.card),
                    card: MessageCard(surfaceId: "metrics", title: "Build health", a2ui: #"""
                    [
                    {"version":"v0.9","createSurface":{"surfaceId":"metrics","catalogId":"https://lumenbox.dev/a2ui/catalog.json"}},
                    {"version":"v0.9","updateComponents":{"surfaceId":"metrics","components":[
                        {"id":"root","component":"Column","children":["summary","trend","jobs"]},
                        {"id":"summary","component":"Row","children":["stat","status"]},
                        {"id":"stat","component":"Stat","label":"Passed","value":"18","unit":"/20"},
                        {"id":"status","component":"Badge","text":"On track","tone":"ok"},
                        {"id":"trend","component":"Chart","title":"Duration","kind":"line","unit":"s","points":{"path":"/points"}},
                        {"id":"jobs","component":"Progress","value":90,"label":"Verifying builds"}]}},
                    {"version":"v0.9","updateDataModel":{"surfaceId":"metrics","path":"/","value":{"points":[{"label":"Mon","value":12},{"label":"Tue","value":8},{"label":"Wed","value":10}]}}}
                    ]
                    """#)),
            Message(id: "card-release", conversationId: conversation.id, kind: .known(.card),
                    card: MessageCard(surfaceId: "release", title: "Release review", a2ui: #"""
                    [
                    {"version":"v0.9","createSurface":{"surfaceId":"release","catalogId":"https://lumenbox.dev/a2ui/catalog.json"}},
                    {"version":"v0.9","updateComponents":{"surfaceId":"release","components":[
                        {"id":"root","component":"Column","children":["builds","owner","notify","send"]},
                        {"id":"builds","component":"Table","columns":[{"key":"name","label":"Build"},{"key":"tests","label":"Tests","kind":"number"}],"rows":{"path":"/rows"},"rowKey":"id","selectable":true,"value":{"path":"/picked"}},
                        {"id":"owner","component":"TextField","label":"Owner","value":{"path":"/form/owner"}},
                        {"id":"notify","component":"CheckBox","label":"Notify team","value":{"path":"/notify"}},
                        {"id":"send","component":"Button","child":"caption","action":{"event":{"name":"submit","context":{"owner":{"path":"/form/owner"},"notify":{"path":"/notify"},"builds":{"path":"/picked"},"batch":7}}}},
                        {"id":"caption","component":"Text","text":"Send review"}]}},
                    {"version":"v0.9","updateDataModel":{"surfaceId":"release","path":"/","value":{"rows":[{"id":"a","name":"Alpha","tests":18},
                        {"id":"b","name":"Beta","tests":20}],"picked":[],"form":{"owner":""},"notify":false}}}
                    ]
                    """#)),
            Message(id: "card-decision", conversationId: conversation.id, kind: .known(.card),
                    card: MessageCard(surfaceId: "decision", title: "Next step", a2ui: #"""
                    [
                    {"version":"v0.9","createSurface":{"surfaceId":"decision","catalogId":"https://lumenbox.dev/a2ui/catalog.json"}},
                    {"version":"v0.9","updateComponents":{"surfaceId":"decision","components":[
                        {"id":"root","component":"Approve","title":"Publish notes?","detail":"Release 7","onApprove":{"event":{"name":"publish","context":{"batch":7}}},"approveLabel":"Publish","rejectLabel":"Hold","onReject":{"event":{"name":"reject"}}}]}}
                    ]
                    """#))
        ]
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        let path = request.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? request.path
        switch (request.method, path) {
        case ("GET", Self.root + "/meta") where CoreUIFixture.mode?.hasPrefix("sidechat") == true:
            return raw(#"{"capabilities":["startSidechat"]}"#)
        case ("POST", Self.chat + "/sidechats"):
            let start = try input(StartSidechat.self, request)
            guard start.sidePoint == String(repeating: "a", count: 32),
                  start.clientMessageId == request.idempotencyKey, sideMessages.isEmpty else {
                return TransportResponse(statusCode: 404)
            }
            sideMessages = [
                Message(id: "question", conversationId: "side", kind: .known(.person), text: start.text, sentIds: ["first"]),
                Message(id: "reply", conversationId: "side", kind: .known(.agent), text: "Plan A takes two days.")
            ]
            return try json(MessageSent(messageId: "first", clientMessageId: start.clientMessageId,
                                        conversationId: "side", acceptedAt: Self.timestamp))
        case ("GET", Self.root + "/conversations/side/messages"):
            return try json(MessagePage(items: sideMessages))
        case ("POST", Self.root + "/conversations/side/messages"):
            let follow = try input(SendMessage.self, request)
            sideMessages.append(Message(id: "follow", conversationId: "side", kind: .known(.person),
                                        text: follow.text, sentIds: ["second"]))
            sideMessages.append(Message(id: "answer", conversationId: "side", kind: .known(.agent), text: "Monday."))
            return try json(MessageSent(messageId: "second", clientMessageId: follow.clientMessageId,
                                        conversationId: "side", acceptedAt: Self.timestamp))
        case ("GET", Self.root + "/templates"):
            return raw(#"{"items":[{"kind":"expert","id":"reporter","name":"Reporter","skills":[],"connectors":[],"routines":[]}]}"#)
        case ("GET", Self.root + "/skills"):
            guard request.path == Self.root + "/skills?agentId=studio-agent" else { return TransportResponse(statusCode: 404) }
            return raw(#"{"items":[{"slug":"digest","name":"Digest","description":"Write a digest","useText":"Use the Digest skill."}]}"#)
        case ("GET", Self.root + "/routines"):
            return raw(#"{"items":[\#(routine)]}"#)
        case ("GET", Self.root + "/routines/digest%40studio/runs"):
            return raw(#"{"routineId":"digest@studio","hold":\#(hold),"items":[{"startedAt":"2026-12-17T12:00:00Z","outcome":"failed","reason":"Missing report"}],"failures":0,"doneMeans":"A run ended."}"#)
        case ("PATCH", Self.root + "/routines/digest%40studio"):
            enabled = try input(RoutineUpdate.self, request).enabled
            if enabled { held = false }
            return raw(routine)
        case ("GET", Self.root + "/agents"):
            return try json(AgentPage(items: [
                Agent(id: "studio-agent", name: "Studio Assistant", boxId: "studio-box",
                      boxName: "Studio", teams: [], status: .known(.idle), isHome: true)
            ]))
        case ("GET", Self.root + "/boxes"):
            return raw(#"{"items":[]}"#)
        case ("GET", Self.root + "/me"):
            return try json(Me(
                id: "studio-person", name: "Studio Member", role: .known(CoreUIFixture.mode == "viewer" ? .viewer : .driver), homeAgentId: "studio-agent",
                credential: Credential(id: "studio-device", kind: .known(.device), label: "Simulator",
                                       scopes: ["chat:write", "agents:read", "work:decide"], createdAt: Self.timestamp, expiresAt: Self.timestamp)
            ))
        case ("GET", Self.root + "/conversations"):
            return try json(ConversationPage(items: opener == nil && !showsApproval && !["report", "report-long", "received", "math", "history", "export", "export-long", "cards", "cards-hold", "sidechat", "sidechat-long", "blocked", "answer-replay"].contains(CoreUIFixture.mode ?? "") ? [] : [conversation]))
        case ("POST", Self.root + "/conversations"):
            let value = try input(StartConversation.self, request)
            guard value.agentId == conversation.agentId, !value.text.isEmpty,
                  value.clientMessageId == request.idempotencyKey else { return TransportResponse(statusCode: 400) }
            opener = Message(
                id: "studio-opening", conversationId: conversation.id, kind: .known(.person),
                text: value.text, sentIds: ["studio-opening"]
            )
            return raw(
                #"{"conversation":\#(try string(conversation)),"sent":\#(try string(MessageSent(messageId: "studio-opening", clientMessageId: value.clientMessageId, conversationId: conversation.id, acceptedAt: Self.timestamp)))}"#,
                status: 201
            )
        case ("POST", Self.chat + "/stop"):
            await typingStream?.stop()
            return TransportResponse(statusCode: 204)
        case ("GET", Self.chat):
            return try json(conversation)
        case ("POST", Self.chat + "/messages") where CoreUIFixture.mode == "delivery":
            let value = try input(SendMessage.self, request)
            guard received == nil else {
                return raw(#"{"code":"fork-read-only","error":"Read-only conversation","requestId":"fixture"}"#, status: 403)
            }
            let key = "message\nstudio-person\n\(conversation.id)\n\(value.clientMessageId)"
            let sent = "v1-" + digest(Data(key.utf8)).prefix(40)
            received = Message(id: "record", conversationId: conversation.id, kind: .known(.person),
                               text: value.text, sentIds: [sent])
            throw URLError(.networkConnectionLost)
        case ("POST", Self.chat + "/message-export"):
            let body = try input([String: [String]].self, request)
            guard body == ["messageIds": ["m_question", "m_answer"]] else {
                return TransportResponse(statusCode: 400)
            }
            exportCount += 1
            let answer = exportCount == 2 ? "Updated" : exportAnswer
            return try raw(#"{"items":[{"id":"m_question","kind":"person","text":"Send to [hidden]?"},{"id":"m_answer","kind":"agent","text":\#(string(answer))}]}"#)
        case ("POST", Self.chat + "/card-actions"):
            let action = try input(CardAction.self, request)
            let hold = CoreUIFixture.mode == "cards-hold"
            let valid: Bool
            switch (action.surfaceId, action.action) {
            case ("release", "submit") where !hold:
                valid = action.contextJson == #"{"batch":7,"builds":["b"],"notify":true,"owner":"Mina"}"#
            case ("decision", "publish") where !hold:
                valid = action.contextJson == #"{"batch":7}"#
            case ("decision", "reject") where hold:
                valid = action.contextJson == nil
            default: valid = false
            }
            guard valid, action.clientMessageId == request.idempotencyKey,
                  cardReceipts.insert(action.surfaceId).inserted else { return TransportResponse(statusCode: 400) }
            return raw("{}")
        case ("POST", Self.chat + "/messages") where CoreUIFixture.mode == "markdown":
            let value = try input(SendMessage.self, request)
            return try json(MessageSent(messageId: "while-running", clientMessageId: value.clientMessageId,
                                        conversationId: conversation.id, acceptedAt: Self.timestamp))
        case ("POST", Self.chat + "/messages") where CoreUIFixture.mode == "sidechat-long":
            let value = try input(SendMessage.self, request)
            received = Message(id: "continued", conversationId: conversation.id, kind: .known(.person),
                               text: value.text, sentIds: ["main-send"])
            return try json(MessageSent(messageId: "main-send", clientMessageId: value.clientMessageId,
                                        conversationId: conversation.id, acceptedAt: Self.timestamp))
        case ("GET", Self.chat + "/messages") where CoreUIFixture.mode == "sidechat-long":
            let chat = conversation.id
            var items = (1...32).map { number in
                Message(id: "note-\(number)", conversationId: chat, kind: .known(.agent), text: "Project note \(number)")
            }
            items.insert(Message(id: "middle", conversationId: chat, kind: .known(.person),
                                 text: "Which plan should we use?"), at: 16)
            items.insert(Message(id: "a", conversationId: chat, kind: .known(.agent), text: "Plan A",
                                 sidePoint: String(repeating: "a", count: 32)), at: 17)
            if !sideMessages.isEmpty {
                items.append(Message(id: "update", conversationId: chat, kind: .known(.agent),
                                     text: "The main schedule changed."))
            }
            if let received {
                items.append(received)
                items.append(Message(id: "confirmed", conversationId: chat, kind: .known(.agent),
                                     text: "Schedule confirmed."))
            }
            return try json(MessagePage(items: items))
        case ("GET", Self.chat + "/messages") where CoreUIFixture.mode?.hasPrefix("sidechat") == true:
            let links = sideMessages.isEmpty ? "[]" : #"[{"conversationId":"side","title":"How long?"}]"#
            return raw(#"""
            {"items":[
              {"id":"a","conversationId":"studio-chat","kind":"agent","text":"Plan A","sidePoint":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","sidechats":\#(links)},
              {"id":"b","conversationId":"studio-chat","kind":"agent","text":"Plan B","sidePoint":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
              {"id":"c","conversationId":"studio-chat","kind":"agent","text":"Plan C","sidePoint":"cccccccccccccccccccccccccccccccc"}
            ]}
            """#)
        case ("GET", Self.chat + "/messages") where CoreUIFixture.mode == "answer-replay":
            let saved = await replay.saved
            return try json(MessagePage(items: [
                Message(id: "request", conversationId: conversation.id, kind: .known(.person), text: "请整理发布说明和周报。"),
                Message(id: "report", conversationId: conversation.id, kind: .known(.agent), text: "周报还缺一份数据，需要等周五的统计吗？")
            ] + saved))
        case ("GET", Self.chat + "/messages") where CoreUIFixture.mode == "received":
            return raw(#"""
            {"items":[
              {"id":"ask","conversationId":"studio-chat","kind":"person","text":"这张截图的出处是什么？","files":["截图.png"],
               "attachments":[{"id":"in_picture","name":"截图.png","mimeType":"image/png","sizeBytes":\#(Self.screenshot.count)}]},
              {"id":"continued","conversationId":"studio-chat","kind":"notice","label":"continued from a handoff the host wrote"},
              {"id":"receipt","conversationId":"studio-chat","kind":"notice","label":"System context","text":"已核对截图"},
              {"id":"report","conversationId":"studio-chat","kind":"agent",
               "text":"核对步骤：\n\n```text\n识别截图\n核对来源\n```\n\n[下载《Noop 与 Noob 对比研究》](/home/box/work/research/noop-noob/对比研究.md)",
               "fileReferences":[{"href":"/home/box/work/research/noop-noob/%E5%AF%B9%E6%AF%94%E7%A0%94%E7%A9%B6.md","name":"对比研究.md","deliverableId":"studio-deliverable"}]}
            ]}
            """#)
        case ("GET", Self.root + "/attachments/in_picture"):
            return raw(#"{"id":"in_picture","conversationId":"studio-chat","name":"截图.png","mimeType":"image/png","sizeBytes":\#(Self.screenshot.count),"sha256":"\#(digest(Self.screenshot))","url":"/api/v1/attachments/in_picture/content?link=fixture","urlExpiresAt":"\#(Self.timestamp)"}"#)
        case ("GET", Self.root + "/attachments/in_picture/content") where !request.requiresCredential:
            return TransportResponse(statusCode: 200, body: Self.screenshot)
        case ("GET", Self.chat + "/messages") where CoreUIFixture.mode == "blocked":
            return try json(MessagePage(items: [
                Message(id: "request", conversationId: conversation.id, kind: .known(.person), text: "请整理发布说明和周报。"),
                Message(id: "report", conversationId: conversation.id, kind: .known(.agent), text: "周报还缺一份数据，需要等周五的统计吗？")
            ]))
        case ("GET", Self.chat + "/messages"):
            if CoreUIFixture.mode?.hasPrefix("cards") == true { return try json(MessagePage(items: cards)) }
            if CoreUIFixture.mode?.hasPrefix("export") == true {
                return try json(MessagePage(items: [
                    Message(id: "m_question", conversationId: conversation.id, kind: .known(.person),
                            text: "Send to the studio?"),
                    Message(id: "m_answer", conversationId: conversation.id, kind: .known(.agent),
                            text: exportAnswer)
                ]))
            }
            if CoreUIFixture.mode == "history" {
                let older = request.path.contains("cursor=older")
                let items = (older ? 1...2 : 3...14).flatMap { number in
                    [Message(id: "ask-\(number)", conversationId: conversation.id, kind: .known(.person),
                             at: String(format: "2026-12-17T12:%02d:00Z", number),
                             text: "Can you check the notes?"),
                     Message(id: "reply-\(number)", conversationId: conversation.id, kind: .known(.agent),
                             text: "Review number \(number)")]
                }
                return try json(MessagePage(items: items, nextCursor: older ? nil : "older"))
            }
            if CoreUIFixture.mode == "remote" { otherDeviceDecided = true }
            if let received { return try json(MessagePage(items: [received])) }
            let attachment = try JSONDecoder().decode(MessageAttachment.self, from: Data(
                #"{"id":"studio-attachment","name":"\#(Self.attachmentName)","mimeType":"\#(Self.attachmentType)"}"#.utf8
            ))
            if CoreUIFixture.mode == "math" {
                let text = #"""
                用公式表示：
                \[
                p=\arg\min_{k\in\{0,\ldots,9\}}
                \left(\sum_{j=1}^{54} W_{k,j}\phi_j(X)\right)
                \]
                其中：
                - \(X\)：输入图片；
                - \(\phi(X)\)：从图片计算出来的 54 个特征；
                - $W$：由字符串生成的 $10\times54$ 权重矩阵；
                - $p$：最终预测的数字。
                """#
                return try json(MessagePage(items: [
                    Message(id: "math", conversationId: conversation.id, kind: .known(.agent), text: text)
                ]))
            }
            if Self.isReport {
                if CoreUIFixture.mode == "report" {
                    let copy = try JSONDecoder().decode(MessageAttachment.self, from: Data(
                        #"{"id":"studio-attachment","name":"对比研究.md","unavailable":true,"deliverableId":"studio-deliverable"}"#.utf8
                    ))
                    return try json(MessagePage(items: [
                        Message(id: "request", conversationId: conversation.id, kind: .known(.person), text: "请整理对比研究。"),
                        Message(id: "delivery", conversationId: conversation.id, kind: .known(.agent), attachments: [copy]),
                        Message(id: "report", conversationId: conversation.id, kind: .known(.agent), text: Self.report)
                    ]))
                }
                return try json(MessagePage(items: [
                    Message(id: "report", conversationId: conversation.id, kind: .known(.agent),
                            text: Self.report, attachments: [attachment])
                ]))
            }
            if CoreUIFixture.mode?.hasPrefix("turns") == true || CoreUIFixture.mode == "markdown" {
                let draft = switch CoreUIFixture.mode {
                case "turns-zh": "会议纪要已经整理好了，附件中列出了各项决定的负责人、交付日期和仍需确认的两个问题。请在发布前核对。"
                case "turns-en": "The meeting notes are ready. The attachment lists the owners, deadlines and two questions to confirm before publishing the final version."
                default: "Draft ready."
                }
                let chat = conversation.id
                return try json(MessagePage(items: [
                    Message(id: "first", conversationId: chat, kind: .known(.person), text: "Draft the notes"),
                    Message(id: "read", conversationId: chat, kind: .known(.steps), steps: ["Reading notes"]),
                    Message(id: "draft", conversationId: chat, kind: .known(.agent), text: draft, attachments: [attachment]),
                    Message(id: "check", conversationId: chat, kind: .known(.steps), steps: ["Checking links"]),
                    Message(id: "failure", conversationId: chat, kind: .known(.status), text: "Upload failed"),
                    Message(id: "second", conversationId: chat, kind: .known(.person), text: "Try again"),
                    Message(id: "retry", conversationId: chat, kind: .known(.steps), steps: ["Retrying upload"]),
                    Message(id: "reply", conversationId: chat, kind: .known(.agent), text: "Uploaded."),
                    Message(id: "verify", conversationId: chat, kind: .known(.steps), steps: ["Verifying upload"]),
                ]))
            }
            guard let opener else { return try json(MessagePage(items: [])) }
            return try json(MessagePage(items: [
                Message(id: "studio-notes", conversationId: conversation.id, kind: .known(.agent),
                        text: "Here are the session notes.", attachments: [attachment]),
                opener
            ]))
        case ("POST", Self.chat + "/read"):
            return TransportResponse(statusCode: 204)
        case ("GET", Self.root + "/changes"):
            return try json(Changes(items: [], durableSeq: 0, hasMore: false, reset: false))
        case ("GET", Self.attachment):
            return raw(#"{"id":"studio-attachment","conversationId":"studio-chat","name":"\#(Self.attachmentName)","mimeType":"\#(Self.attachmentType)","sizeBytes":\#(Self.attachmentBytes.count),"sha256":"\#(digest(Self.attachmentBytes))","url":"\#(Self.attachmentContent)","urlExpiresAt":"\#(Self.timestamp)"}"#)
        case ("GET", Self.attachment + "/content") where request.path == Self.attachmentContent && !request.requiresCredential:
            return TransportResponse(statusCode: 200, body: Self.attachmentBytes)
        case ("GET", Self.root + "/inbox") where CoreUIFixture.mode == "blocked":
            return raw(reportReads > 1 ? #"{"items":[]}"# : #"{"items":[{"id":"studio-question","kind":"question","title":"确认周报日期","detail":"需要等周五的统计吗？","decision":true,"actions":["answer"],"stepUpRequired":false,"question":{"options":["需要","不用"]}}]}"#)
        case ("GET", Self.root + "/inbox"):
            if ["turns", "markdown", "switch"].contains(CoreUIFixture.mode ?? ""), answered { return raw(#"{"items":[]}"#) }
            if ["turns-zh", "turns-en"].contains(CoreUIFixture.mode ?? "") { return raw(#"{"items":[]}"#) }
            if showsApproval {
                // This replica keeps serving the old page after the other phone decides.
                return raw(#"{"items":[{"id":"approval:publish","kind":"approval","agentId":"studio-agent","agentName":"Studio Assistant","conversationId":"studio-chat","title":"Publish release notes","detail":"Publish to the public site","decision":true,"actions":["allow","deny"],"stepUpRequired":false,"approval":{"id":"publish","description":"Publish to the public site","tier":"reach","scopes":["once"],"requestedAt":"\#(Self.timestamp)"}}]}"#)
            }
            return raw(answered ? #"{"items":[]}"# : #"{"items":[{"id":"studio-question","kind":"question","title":"Choose a review day","detail":"Which day works for the studio?","decision":true,"actions":["answer"],"stepUpRequired":false,"question":{"options":["Friday","Monday"]}}]}"#)
        case ("POST", Self.root + "/approvals/publish") where ["turns", "markdown", "switch"].contains(CoreUIFixture.mode ?? ""):
            guard try input(ApprovalDecision.self, request).decision == .allow else {
                return TransportResponse(statusCode: 400)
            }
            answered = true
            return try json(DecisionAck(id: "approval:publish", outcome: .known(.allowed), at: Self.timestamp))
        case ("POST", Self.root + "/inbox/studio-question/answer"):
            let value = try input(InboxAnswer.self, request)
            guard value.action == .answer, value.text == "Friday" else {
                return TransportResponse(statusCode: 400)
            }
            answered = true
            return try json(DecisionAck(id: "studio-question", outcome: .known(.answered), at: Self.timestamp))
        case ("GET", Self.root + "/inbox/receipts"):
            if otherDeviceDecided {
                return raw(#"{"items":[{"id":"remote","itemId":"approval:publish","kind":"approval","outcome":"denied","at":"\#(Self.timestamp)","by":{"kind":"person","name":"Alex","deviceId":"another-phone"}}],"durableSeq":1,"hasMore":false,"reset":false}"#)
            }
            let items = answered ? #"{"id":"studio-receipt","itemId":"studio-question","kind":"question","outcome":"answered","at":"\#(Self.timestamp)","by":{"kind":"person","you":true},"title":"Choose a review day","text":"Friday"}"# : ""
            return raw(#"{"items":[\#(items)],"durableSeq":\#(answered ? 1 : 0),"hasMore":false,"reset":false}"#)
        case ("GET", Self.root + "/board"):
            return try json(Board(columns: [
                BoardColumn(id: work.state, title: "Studio", total: 1, cards: [work])
            ]))
        case ("GET", Self.root + "/work/report") where CoreUIFixture.mode == "blocked":
            reportReads += 1
            let done = reportReads > 1
            return try json(Work(id: "report", title: "准备周报", state: done ? .known(.done) : .known(.blocked),
                                 topLevelId: "report", agentId: "studio-agent", waitsOnMe: !done,
                                 waitKind: done ? nil : .known(.question), displayState: done ? "done" : "answer",
                                 activity: done ? "ended" : "blocked", deliverableIds: [],
                                 createdAt: Self.timestamp, updatedAt: Self.timestamp))
        case ("GET", Self.root + "/work/report/history"):
            return try json(WorkChangePage(items: []))
        case ("GET", Self.root + "/work"):
            if CoreUIFixture.mode == "blocked" {
                if reportReads > 1 {
                    return raw(#"""
                    {"items":[{"id":"studio-task","title":"整理发布说明","state":"open","topLevelId":"studio-task","agentId":"studio-agent",
                    "displayState":"stuck","activity":"blocked","waitsOnMe":false,"deliverableIds":[],"createdAt":"\#(Self.timestamp)","updatedAt":"\#(Self.timestamp)"}],
                    "counts":{"running":0,"queued":0,"waiting":0,"blocked":1,"ended":1,"unknown":0,"waitsOnMe":0}}
                    """#)
                }
                let counts = request.path.contains("includeCounts=true")
                    ? #","counts":{"running":0,"queued":0,"waiting":0,"blocked":2,"ended":0,"unknown":0,"waitsOnMe":1}"# : ""
                return raw(#"""
                {"items":[
                  {"id":"studio-task","title":"整理发布说明","state":"open","topLevelId":"studio-task","agentId":"studio-agent",
                   "displayState":"stuck","activity":"blocked","waitsOnMe":false,"deliverableIds":[],"createdAt":"\#(Self.timestamp)","updatedAt":"\#(Self.timestamp)"},
                  {"id":"report","title":"准备周报","state":"blocked","topLevelId":"report","agentId":"studio-agent",
                   "displayState":"answer","activity":"blocked","waitsOnMe":true,"waitKind":"question","deliverableIds":[],"createdAt":"\#(Self.timestamp)","updatedAt":"\#(Self.timestamp)"}
                ]\#(counts)}
                """#)
            }
            return try json(WorkPage(items: [work]))
        case ("GET", Self.root + "/work/studio-task"):
            return try json(work)
        case ("GET", Self.root + "/work/studio-task/history"):
            return try json(WorkChangePage(items: []))
        case ("GET", Self.root + "/deliverables/studio-deliverable"):
            let bytes = Self.isReport ? Self.attachmentBytes : Self.deliverableBytes
            return try json(Deliverable(
                id: "studio-deliverable", workId: "studio-task", name: Self.isReport ? Self.attachmentName : "Release brief.txt",
                mimeType: Self.isReport ? Self.attachmentType : "text/plain", sizeBytes: Int64(bytes.count),
                sha256: digest(bytes), at: Self.timestamp, url: Self.deliverableContent,
                urlExpiresAt: Self.timestamp
            ))
        case ("GET", Self.root + "/deliverables/studio-deliverable/content") where request.path == Self.deliverableContent:
            return TransportResponse(statusCode: 200, body: Self.isReport ? Self.attachmentBytes : Self.deliverableBytes)
        default:
            return TransportResponse(statusCode: 404)
        }
    }

    func openEvents(_ request: TransportRequest) async throws -> any ServerEventStream {
        switch request.path {
        case Self.root + "/conversations/side/stream":
            return CoreUIEventStream([])
        case Self.chat + "/stream":
            if CoreUIFixture.mode == "answer-replay" { return replay }
            if CoreUIFixture.mode?.hasPrefix("turns") == true { return CoreUIEventStream([]) }
            if ["report", "report-long", "received", "math", "delivery", "export", "export-long", "cards", "cards-hold", "sidechat", "sidechat-long", "blocked"].contains(CoreUIFixture.mode ?? "") { return CoreUIEventStream([]) }
            if CoreUIFixture.mode == "markdown" {
                let rows = (1...60).map { "| 文件\($0) | 完成 | \($0) |" }.joined(separator: "\n")
                let code = (1...60).map { "let item\($0) = \"内容\"" }.joined(separator: "\n")
                let markdown = "| 文件 | 状态 | 数量 |\n| --- | --- | --- |\n\(rows)\n\n```swift\n\(code)\n```\n\n"
                func text(_ delta: String) throws -> ServerEvent {
                    ServerEvent(name: "text", data: try string(
                        ConversationEvent(kind: .known(.text), text: StreamText(delta: delta, turnId: "studio-turn"))
                    ))
                }
                let stream = try CoreUIEventStream([text(markdown)], repeating: text("好"), onStop: [
                    text("\n\n本轮已停止"),
                    ServerEvent(name: "turn", data: #"{"kind":"turn","turn":{"state":"stopped","turnId":"studio-turn"}}"#)
                ])
                typingStream = stream
                return stream
            }
            let history = CoreUIFixture.mode == "history"
            let words = history ? Array(repeating: "Checking… ", count: 45) : ["I’m checking ", "the studio notes."]
            let events = try words.map { delta in
                ServerEvent(name: "text", data: try string(
                    ConversationEvent(kind: .known(.text), text: StreamText(delta: delta, turnId: "studio-turn"))
                ))
            }
            return CoreUIEventStream(events, paced: history)
        case Self.root + "/events":
            return CoreUIEventStream([])
        default:
            throw StreamRefusal(status: 404, body: "")
        }
    }

    private var work: Work {
        if CoreUIFixture.mode == "scheduled" {
            return Work(
                id: "studio-task", title: "Publish the release brief", state: .known(.blocked), topLevelId: "studio-task",
                waitsOnMe: false, waitReason: "scheduled", waitEndsWhen: "date-arrives",
                deliverableIds: [], createdAt: Self.timestamp, updatedAt: Self.timestamp
            )
        }
        return completedWork
    }

    private let completedWork = Work(
        id: "studio-task", title: "Publish the release brief", state: .known(.done), topLevelId: "studio-task",
        agentId: "studio-agent", agentName: "Studio Assistant", waitsOnMe: false,
        summary: "Studio delivery is ready for review.", deliverableIds: ["studio-deliverable"],
        deliverables: [DeliverableRef(id: "studio-deliverable", name: "Release brief.txt",
                                      sizeBytes: Int64(deliverableBytes.count), at: timestamp)],
        createdAt: timestamp, updatedAt: timestamp
    )

    private func json<Value: Encodable>(_ value: Value) throws -> TransportResponse {
        TransportResponse(statusCode: 200, body: try JSONEncoder().encode(value))
    }

    private func raw(_ value: String, status: Int = 200) -> TransportResponse {
        TransportResponse(statusCode: status, body: Data(value.utf8))
    }

    private func string<Value: Encodable>(_ value: Value) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    private func input<Value: Decodable>(_ type: Value.Type, _ request: TransportRequest) throws -> Value {
        try JSONDecoder().decode(type, from: request.body ?? Data())
    }

    private func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

private actor AnswerReplay: ServerEventStream {
    private var remaining = (1...20).map { index in
        "## 第\(index)节 部署说明\n\n" + String(repeating: "流式回答需要保持阅读位置，完整显示每一段。", count: 10)
            + " [企业版部署文档](https://example.org/" + String(repeating: "abcdef", count: 19)
            + ")\n\n|项目|状态|\n|---|---|\n|配置|完成|\n\n"
    }.joined()
    private var text = ""
    private var closed = false
    private var ended = false
    private var pausedForDrag = false
    private var tools = ["Research", "Compare"]
    private(set) var saved: [Message] = []

    func next() async throws -> ServerEvent? {
        if closed { return nil }
        if !tools.isEmpty {
            let step = StreamStep(phrase: tools.removeFirst(), state: .known(.started))
            return try event("step", ConversationEvent(kind: .known(.step), step: step))
        }
        if text.count >= 5000 && saved.isEmpty { return try save() }
        if !remaining.isEmpty {
            // Give XCTest a stable hit target even when its polling interval exceeds a section.
            if !pausedForDrag, text.contains("## 第8节 部署说明\n\n流式回答需要保持阅读位置") {
                pausedForDrag = true
                try await Task.sleep(for: .seconds(2))
                guard !closed else { return nil }
            }
            try await Task.sleep(for: .milliseconds(36))
            guard !closed else { return nil }
            let delta = String(remaining.prefix(32))
            remaining.removeFirst(delta.count)
            text += delta
            return try event("text", ConversationEvent(kind: .known(.text), text: StreamText(delta: delta)))
        }
        if !ended {
            try await Task.sleep(for: .milliseconds(600))
            guard !closed else { return nil }
            ended = true
            return try event("turn", ConversationEvent(kind: .known(.turn), turn: StreamTurn(state: .known(.ended))))
        }
        if saved.first?.text != text {
            try await Task.sleep(for: .milliseconds(600))
            guard !closed else { return nil }
            return try save()
        }
        while !closed { try await Task.sleep(for: .seconds(1)) }
        return nil
    }

    private func save() throws -> ServerEvent {
        saved = [Message(id: "answer", conversationId: "studio-chat", kind: .known(.agent),
                         text: text, steps: ["Research", "Compare"])]
        return try event("message", ConversationEvent(kind: .known(.message), message: StreamMessage(id: "answer")))
    }

    private func event(_ name: String, _ value: ConversationEvent) throws -> ServerEvent {
        ServerEvent(name: name, data: String(decoding: try JSONEncoder().encode(value), as: UTF8.self))
    }

    func close() { closed = true }
}

private actor CoreUIEventStream: ServerEventStream {
    private var events: [ServerEvent]
    private var closed = false

    private var repeating: ServerEvent?
    private let onStop: [ServerEvent]

    private let paced: Bool

    init(_ events: [ServerEvent], paced: Bool = false, repeating: ServerEvent? = nil, onStop: [ServerEvent] = []) {
        self.paced = paced
        self.events = events
        self.repeating = repeating
        self.onStop = onStop
    }

    func stop() {
        guard repeating != nil else { return }
        repeating = nil
        events += onStop
    }

    func next() async throws -> ServerEvent? {
        guard !closed else { return nil }
        if events.isEmpty, repeating != nil {
            try await Task.sleep(for: .milliseconds(40))
            guard !closed else { return nil }
            if let repeating { return repeating }
        }
        if !events.isEmpty {
            if paced { try await Task.sleep(for: .seconds(1)) }
            guard !closed else { return nil }
            return events.removeFirst()
        }
        while !closed {
            try await Task.sleep(for: .seconds(1))
        }
        return nil
    }

    func close() {
        closed = true
    }
}
#endif
