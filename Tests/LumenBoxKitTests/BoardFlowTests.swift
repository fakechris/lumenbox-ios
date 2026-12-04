import CryptoKit
import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxStorage
@testable import LumenBoxTransport

/// The board and the work of an installation on the phone (`INV-2247`), over a scripted `/api/v1`:
/// read and cached, a card read on demand, and a deliverable's bytes fetched through its link and
/// checked against its digest. And a card the agent drew, as far as a phone reads it.
@Suite("The board, the work and the deliverables", .timeLimit(.minutes(2)))
@MainActor
struct BoardFlowTests {
    private struct World {
        let server: ChatServer
        let store: InstallationStore
        let root: URL
    }

    private func makeWorld() throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        try store.addConnection(InstallationConnection(
            id: "org-acme", connId: "conn-acme", kind: .organisation,
            displayName: "Acme", serverOriginOrRelayURL: "https://box.example.net"
        ))
        return World(server: ChatServer(), store: store, root: root)
    }

    private func makeFlow(_ world: World) -> BoardFlow {
        let server = world.server
        return BoardFlow(connectionId: "org-acme", store: world.store, transportProvider: { server as any APITransport })
    }

    @Test("The board and the newest work are read and written down; the next page of work on demand")
    func reading() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let handover = DeliverableRef(id: "d-1", name: "notes.md", sizeBytes: 10, at: "2026-12-01T11:00:00Z")
        world.server.board = Board(columns: [
            BoardColumn(id: .known(.doing), title: "In progress", total: 2, cards: [work("w-1", title: "Release notes", deliverables: [handover])]),
            BoardColumn(id: .known(.open), title: "Ready", total: 1, cards: [work("w-2", title: "Write the post", state: .open)]),
        ])
        world.server.work = world.server.board?.columns.flatMap(\.cards) ?? []
        world.server.workCursor = "page-2"
        let flow = makeFlow(world)

        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.board?.columns.map(\.title) == ["In progress", "Ready"])
        #expect(flow.work.map(\.id) == ["w-1", "w-2"])
        #expect(flow.nextCursor == "page-2")
        #expect(flow.cachedBoard()?.columns.count == 2)
        #expect(flow.cachedWork().map(\.id) == ["w-1", "w-2"])
        #expect(world.server.reads("/api/v1/board").map(\.path) == ["/api/v1/board?limit=200"])
        #expect(world.server.reads("/api/v1/work").map(\.path) == ["/api/v1/work?limit=100"])

        world.server.work = [work("w-3", title: "Third", state: .review)]
        await flow.loadMore()
        #expect(flow.work.map(\.id) == ["w-1", "w-2", "w-3"])
        #expect(flow.nextCursor == nil)
        #expect(world.server.requests.last?.path == "/api/v1/work?limit=100&cursor=page-2")
    }

    @Test("With nothing to reach, what was last read shows; with nothing read, the reason; the device losing access empties it")
    func offlineAndRemoved() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.board = Board(columns: [])
        await makeFlow(world).load()

        world.server.down = true
        let away = makeFlow(world)
        await away.load()
        #expect(away.phase == .ready, "the board from the cache")
        #expect(away.lastProblem == .offline)

        let other = try makeWorld()
        defer { try? FileManager.default.removeItem(at: other.root) }
        other.server.down = true
        let fresh = makeFlow(other)
        await fresh.load()
        #expect(fresh.phase == .failed(.offline))

        world.server.down = false
        world.server.status = 401
        world.server.refusal = "access-removed"
        await away.load()
        #expect(away.phase == .failed(.accessRemoved))
        #expect(away.board == nil, "what was read is not the person's to see any more")

        // DeviceSessionError.accessRemoved also clears the visible board instead of falling back to .offline.
        world.server.status = 200
        world.server.board = Board(columns: [BoardColumn(id: .known(.doing), title: "In progress", total: 1, cards: [work("w-1", title: "Live")])])
        await away.load()
        #expect(away.board != nil)
        world.server.nextSendError = DeviceSessionError.accessRemoved
        await away.load()
        #expect(away.phase == .failed(.accessRemoved))
        #expect(away.board == nil)
    }

    @Test("A fresh board still shows when the work-list request fails transiently")
    func boardSurvivesWorkFailure() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.board = Board(columns: [
            BoardColumn(id: .known(.doing), title: "In progress", total: 1, cards: [work("w-1", title: "Release notes")]),
        ])
        world.server.workStatus = (503, "api-unavailable")
        let flow = makeFlow(world)

        await flow.load()
        #expect(flow.phase == .ready)
        #expect(flow.board?.columns.count == 1)
        #expect(flow.lastProblem == .refused(code: "api-unavailable", message: "refused for the test", status: 503))
    }

    @Test("A card is had from the list, or read and cached; one that is gone is said so")
    func readingOne() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        world.server.work = [work("w-1", title: "Known")]
        let flow = makeFlow(world)
        await flow.load()

        let known = await flow.card("w-1")
        #expect(known?.title == "Known")
        #expect(world.server.reads("/api/v1/work/").isEmpty, "no need to ask")
        world.server.work.append(work("w-9", title: "Read on demand"))
        let read = await flow.card("w-9")
        #expect(read?.title == "Read on demand")
        #expect(world.server.requests.last?.path == "/api/v1/work/w-9")
        #expect(flow.work.map(\.id) == ["w-1", "w-9"], "kept with the rest")
        #expect(flow.cachedWork().map(\.id) == ["w-1", "w-9"], "persisted for offline relaunch")

        let missing = await flow.card("w-missing")
        #expect(missing == nil)
        #expect(flow.lastProblem == .refused(code: "api-not-found", message: "refused for the test", status: 404))
    }

    @Test("A deliverable's record is read, then its bytes through its link, checked against the digest")
    func deliverables() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let bytes = Data("# Notes\n\nWritten on the Mac.\n".utf8)
        let link = "/api/v1/deliverables/d-1/content?link=s3cret"
        let record = deliverable("d-1", bytes: bytes, link: link)
        world.server.deliverables["d-1"] = record
        world.server.content[link] = bytes
        let flow = makeFlow(world)

        #expect(try await flow.deliverable("d-1") == record)
        let file = try await flow.file(of: record)
        #expect(file.id == "d-1")
        #expect(file.name == "notes.md")
        #expect(file.mimeType == "text/markdown")
        #expect(file.data == bytes)
        #expect(world.server.requests.last?.path == link, "the link as the record gave it")
        #expect(world.server.requests.last?.method == "GET")

        // Read again — the same record, as a link read anew gives it — the bytes are not asked for
        // again (`INV-2698`: an image drawn inline comes round again as the stream scrolls).
        let again = deliverable("d-1", bytes: bytes, link: "/api/v1/deliverables/d-1/content?link=renewed")
        #expect(try await flow.file(of: again).data == bytes)
        #expect(world.server.reads("/api/v1/deliverables/d-1/content").count == 1)

        // Bytes that are not what the record says are not shown.
        let other = deliverable("d-2", name: "other.md", bytes: Data("something else".utf8), link: "/api/v1/deliverables/d-2/content?link=x")
        world.server.content["/api/v1/deliverables/d-2/content?link=x"] = bytes
        do {
            _ = try await flow.file(of: other)
            Issue.record("The digest was expected to be checked")
        } catch let problem as InstallationProblem {
            #expect(problem == .unexpected)
        }

        // A link that stopped working.
        let expired = deliverable("d-3", name: "gone.md", bytes: bytes, link: "/api/v1/deliverables/d-3/content?link=old")
        do {
            _ = try await flow.file(of: expired)
            Issue.record("The refusal was expected")
        } catch let problem as InstallationProblem {
            #expect(problem == .refused(code: "api-not-found", message: "refused for the test", status: 404))
        }
    }

    @Test("A card the agent drew (A2UI v0.9 updateComponents envelopes) is read as far as its text and its buttons; scalar context never crashes")
    func cardMessages() {
        let a2ui = """
        [
          {"createSurface": {"surfaceId": "s-1", "catalogId": "v0.9"}},
          {"updateComponents": {"surfaceId": "s-1", "components": [
            {"id": "root", "component": "Column", "children": ["title", "pick"]},
            {"id": "title", "component": "Text", "text": "Which cover?", "variant": "h3"},
            {"id": "body", "component": "Text", "text": "Pick one; the rest is set."},
            {"id": "pick", "component": "Button", "child": "pick-label", "action": {"event": {"name": "pick", "context": {"choice": "blue"}}}},
            {"id": "plain", "component": "Button", "text": "Skip", "action": {"event": {"name": "skip"}}},
            {"id": "pick-label", "component": "Text", "text": "Blue"},
            {"id": "later", "component": "Slider", "value": 3}
          ]}},
          {"updateDataModel": {"surfaceId": "s-1", "path": "/", "value": {}}}
        ]
        """
        let card = CardMessages(a2ui: a2ui)
        #expect(card.texts == [CardMessages.Text(text: "Which cover?", heading: true), CardMessages.Text(text: "Pick one; the rest is set.", heading: false)])
        #expect(card.buttons == [
            CardMessages.Button(label: "Blue", action: "pick", contextJson: "{\"choice\":\"blue\"}"),
            CardMessages.Button(label: "Skip", action: "skip", contextJson: nil),
        ])

        // A button whose label is missing says its action; a scalar event.context is ignored safely
        // instead of crashing JSONSerialization; a button with no event is no button.
        let odd = CardMessages(a2ui: #"[{"updateComponents":{"surfaceId":"s-2","components":[{"id":"b","component":"Button","child":"gone","action":{"event":{"name":"go","context":"scalar"}}},{"id":"c","component":"Button","text":"Nothing"}]}}]"#)
        #expect(odd.buttons == [CardMessages.Button(label: "go", action: "go", contextJson: nil)])

        // deleteSurface clears earlier components before a replacement updateComponents.
        let replaced = CardMessages(a2ui: #"[{"updateComponents":{"surfaceId":"s-3","components":[{"id":"old","component":"Text","text":"Old"}]}},{"deleteSurface":{"surfaceId":"s-3"}},{"updateComponents":{"surfaceId":"s-3","components":[{"id":"new","component":"Text","text":"Fresh"}]}}]"#)
        #expect(replaced.texts == [CardMessages.Text(text: "Fresh", heading: false)])

        // Not a card this app can read: nothing in it, and nothing thrown.
        #expect(CardMessages(a2ui: "{not json").texts.isEmpty)
        #expect(CardMessages(a2ui: "{not json").buttons.isEmpty)
        #expect(CardMessages(a2ui: "").texts.isEmpty)
    }

    @Test("Access removal during card() invalidates an in-flight /work load so cleared work cannot be restored")
    func cardAccessRemovedDiscardsInFlightWorkLoad() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let w = work("w-1", title: "Ship it")
        world.server.board = Board(columns: [BoardColumn(id: .known(.open), title: "Open", total: 1, cards: [w])])
        world.server.work = [w]
        let gate = ChatGate()
        world.server.holdNextWorkRead = gate

        let flow = makeFlow(world)
        let loading = Task { await flow.load() }
        await gate.waitUntilArrived()
        #expect(flow.board != nil)

        world.server.nextSendError = DeviceSessionError.accessRemoved
        let card = await flow.card("w-missing")
        #expect(card == nil)
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.board == nil)
        #expect(flow.work.isEmpty)

        await gate.release()
        await loading.value
        #expect(flow.phase == .failed(.accessRemoved))
        #expect(flow.board == nil)
        #expect(flow.work.isEmpty, "the stale /work response must not restore cleared work")
    }

    @Test("Transient 5xx/429 DeviceSessionError remains retryable (not final 403)")
    func transientDeviceSessionRefreshFailureIsNonFinal() {
        let unavailable = InstallationProblem.of(DeviceSessionError.temporarilyUnavailable(status: 503, code: "api-internal", message: "try later"))
        #expect(unavailable == .refused(code: "api-internal", message: "try later", status: 503))
        #expect(!InstallationProblem.isFinal(unavailable))

        let rateLimited = InstallationProblem.of(DeviceSessionError.temporarilyUnavailable(status: 429, code: "api-rate-limited", message: ""))
        #expect(rateLimited == .refused(code: "api-rate-limited", message: "", status: 429))
        #expect(!InstallationProblem.isFinal(rateLimited))
    }
}
