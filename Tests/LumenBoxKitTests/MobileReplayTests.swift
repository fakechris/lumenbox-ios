import Foundation
import Testing
import LumenBoxAuth
@testable import LumenBoxContract
import LumenBoxStorage

@Suite(.timeLimit(.minutes(1)))
@MainActor
struct MobileReplayTests {
    private struct Scenario: Decodable {
        let name: String
        let initial: Initial
        let steps: [Step]

        struct Initial: Decodable {
            let messages, inbox: [String]?
            let org, conversation, draft: String?
        }

        struct Step: Decodable {
            let event: String
            let id, text, org: String?
            let ids: [String]?
            let expect: Snapshot
        }
    }

    private struct Snapshot: Codable {
        var messages, texts, inbox, approved: [String]?
        var delivery, draft: String?

        func json() throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            return String(decoding: try encoder.encode(self), as: UTF8.self)
        }
    }

    private func allowed(_ id: String) -> InboxReceipt {
        InboxReceipt(
            id: "receipt-1", itemId: id, kind: "approval", outcome: "allowed", at: "2026-12-01T12:00:00Z",
            by: .init(kind: "person", name: "Alex", you: nil, door: nil, agentId: nil, deviceId: nil),
            agentId: nil, agentName: nil, workId: nil, title: nil, text: nil, files: nil, approval: nil
        )
    }

    @Test(arguments: ["late-page", "send-reconnect", "remote-approval", "switch-org"])
    func replay(_ name: String) async throws {
        let url = try #require(Bundle.module.url(forResource: "mobile-replay", withExtension: "json"))
        let cases = try JSONDecoder().decode([Scenario].self, from: Data(contentsOf: url))
        let scenario = try #require(cases.first { $0.name == name })
        try #require(!scenario.steps.isEmpty)
        let initial = scenario.initial
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        for org in ["A", "B"] {
            try store.addConnection(InstallationConnection(
                id: org, connId: "conn-\(org)", kind: .organisation, displayName: org,
                serverOriginOrRelayURL: "https://box.example.net"
            ))
        }
        let server = ChatServer()
        let conversation = initial.conversation ?? "c-1"
        let chat = ConversationFlow(
            connectionId: "A", conversationId: conversation, canWrite: true,
            store: store, transportProvider: { server }, reconnectDelay: { _ in 0 }
        )
        defer { chat.stop() }
        let inbox = InboxFlow(connectionId: "A", store: store, transportProvider: { server }, deviceId: { nil }, signer: nil)
        let feed = InboxReceiptsFlow(connectionId: "A", store: store, transportProvider: { server })
        let drafts = ConversationDrafts()
        var active = initial.org ?? "A"
        if let ids = initial.messages {
            server.messages[conversation] = ids.map { message($0, $0) }
            if name == "late-page" { server.messageCursor = "older" }
            await chat.start()
            try await waitUntil { !server.opened.isEmpty }
        }
        if let ids = initial.inbox {
            server.inbox = ids.map { inboxItem(String($0.dropFirst("approval:".count))) }
            inbox.follow(feed)
            await inbox.load()
        }
        if let text = initial.draft {
            drafts.keep(.init(text: text), installation: active, conversation: conversation)
        }

        let gate = ChatGate()
        var request: Task<Void, Never>?
        for (index, step) in scenario.steps.enumerated() {
            let label = "\(name) step \(index + 1) (\(step.event))"
            switch step.event {
            case "requestOlder":
                server.older[conversation] = try #require(step.ids).map { message($0, $0) }
                server.holdNextMessagesRead = gate
                request = Task { await chat.loadOlder() }
                try await gate.waitUntilArrived(within: .seconds(5))
            case "live":
                let id = try #require(step.id)
                server.messages[conversation, default: []].append(message(id, id, kind: .person))
                let stream = try #require(server.opened.first)
                await stream.push(sentEvent(id))
                try await waitUntil { chat.messages.contains { $0.id == id } }
            case "sendThenDisconnect":
                let text = try #require(step.text)
                let sending = ChatGate()
                server.holdNextAnswer = sending
                let send = Task { await chat.send(text) }
                try await sending.waitUntilArrived(within: .seconds(5))
                server.down = true
                await sending.release()
                _ = await send.value
            case "reconnect":
                let pending = try #require(chat.pending.first)
                server.nextMessageReceipt = MessageSent(
                    messageId: try #require(step.id), clientMessageId: pending.id,
                    conversationId: conversation, acceptedAt: "2026-12-01T12:00:00Z"
                )
                server.down = false
                let stream = try #require(server.opened.first)
                await stream.end()
                try await waitUntil { server.opened.count == 2 && chat.streamConnected }
                let posts = server.answers("POST", "/api/v1/conversations/\(conversation)/messages")
                #expect(posts.map(\.idempotencyKey) == [pending.id, pending.id], "\(label)")
            case "history":
                server.messages[conversation] = [message(try #require(step.id), try #require(step.text), kind: .person)]
                try await chat.refreshNewest()
            case "requestInbox":
                server.inbox = try #require(step.ids).map { inboxItem(String($0.dropFirst("approval:".count))) }
                server.holdNextInboxRead = gate
                request = Task { await inbox.load() }
                try await gate.waitUntilArrived(within: .seconds(5))
            case "remoteApproved":
                server.receipts = [allowed(try #require(step.id))]
                await feed.load()
            case "requestReceipts":
                let org = try #require(step.org)
                server.receipts = [allowed(try #require(step.id))]
                server.holdNextReceiptsRead = gate
                let source = InboxReceiptsFlow(connectionId: org, store: store, transportProvider: { server })
                request = Task { await source.load() }
                try await gate.waitUntilArrived(within: .seconds(5))
            case "finishOlder", "finishInbox", "finishReceipts":
                let held = try #require(request)
                await gate.release()
                await held.value
                request = nil
            case "switch":
                active = try #require(step.org)
            case "edit":
                drafts.keep(.init(text: try #require(step.text)), installation: active, conversation: conversation)
            default:
                Issue.record("Unexpected event: \(label)")
                return
            }

            let state: Snapshot
            switch name {
            case "late-page":
                state = Snapshot(messages: chat.messages.map(\.id))
            case "send-reconnect":
                let texts = (chat.messages + chat.echoes).map { $0.text ?? "" } + chat.pending.map(\.text)
                let delivery = switch chat.pending.first?.state {
                case nil: "confirmed"
                case .queued: "pending"
                default: "unconfirmed"
                }
                state = Snapshot(texts: texts, delivery: delivery)
            case "remote-approval":
                let approved = inbox.approvalStatuses.filter { $0.result == .allowed }.map(\.item.id)
                state = Snapshot(inbox: inbox.items.map(\.id), approved: approved)
            case "switch-org":
                let visible = InboxReceiptsFlow(connectionId: active, store: store, transportProvider: { server })
                let approved = visible.cached().filter { $0.outcome == "allowed" }.map(\.itemId)
                state = Snapshot(approved: approved, draft: drafts.draft(installation: active, conversation: conversation).text)
            default:
                Issue.record("Unknown scenario: \(name)")
                return
            }
            let actual = try state.json()
            let expected = try step.expect.json()
            #expect(actual == expected, "\(label): expected \(expected), got \(actual)")
        }
        #expect(request == nil)
    }
}
