import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Testing
@testable import LumenBoxAuth

/// `GET /api/v1/devices/self/push/diagnostics`'s answer: two wakes, newest first — one sent, one
/// held by quiet hours.
private let log = """
    {"deviceId":"dev_34d9641d2b83f7fd","pushOn":true,"registered":true,"level":"needs-you","quietNow":false,"quietCatchUp":"none",
     "items":[
       {"at":"2026-11-28T11:00:00Z","seq":17,"kind":"test","outcome":"sent","reason":"已交给推送网关。"},
       {"at":"2026-11-28T10:00:00Z","seq":16,"kind":"work","outcome":"quiet-hours","reason":"没有发：这是工作完成的通知，正在安静时段内；时段结束后也不补发。"}
     ]}
    """

/// What `POST /api/v1/devices/self/push/test` answers for a wake that went.
private let sentTest = """
    {"at":"2026-11-28T12:00:00Z","seq":18,"kind":"test","outcome":"sent","reason":"已交给推送网关。"}
    """

/// Why this device was or was not woken (`PushDiagnosticsFlow`; `INV-2998`): the server's reading
/// of what this device asked for, what became of its recent wakes, and a test wake.
@Suite("Why this device was or was not woken")
@MainActor
struct PushDiagnosticsFlowTests {

    private func flow(_ world: InboxToolsWorld) -> PushDiagnosticsFlow {
        PushDiagnosticsFlow(connectionId: "org-acme", store: world.store, transportProvider: { world.server as any APITransport })
    }

    @Test("How the server reads what this device asked for, and what became of its recent wakes, each with the server's reason")
    func read() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.body(log) }
        defer { world.remove() }
        let flow = flow(world)
        await flow.load()

        #expect(world.server.paths == ["GET /api/v1/devices/self/push/diagnostics"])
        let read = try #require(flow.diagnostics)
        #expect(read.pushOn && read.registered && read.level == "needs-you" && read.quietNow == false)
        #expect(read.items.map(\.outcome) == ["sent", "quiet-hours"])
        #expect(read.items.map(\.seq) == [17, 16])
        #expect(read.items[1].reason.hasPrefix("没有发"))
        #expect(flow.phase == .ready && flow.lastProblem == nil)
    }

    @Test("Refused: said so, and nothing stands as read")
    func refused() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.refused(403, "device-credential-needed") }
        defer { world.remove() }
        let flow = flow(world)
        await flow.load()
        #expect(flow.phase == .failed(.refused(code: "device-credential-needed", message: "Refused", status: 403)))
        #expect(flow.diagnostics == nil)
    }

    @Test("Nothing to reach: what was read stands, and why is said")
    func offline() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.body(log) }
        defer { world.remove() }
        let flow = flow(world)
        await flow.load()

        world.server.answer { _ in throw URLError(.notConnectedToInternet) }
        await flow.load()

        #expect(flow.phase == .ready && flow.lastProblem == .offline)
        #expect(flow.diagnostics?.items.count == 2)
    }

    @Test("A reading begun later is the one that stands: what the one before it still has to say is dropped")
    func laterReading() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.body(log) }
        defer { world.remove() }
        let gate = InboxToolsGate()
        let server = world.server
        // Only the first reading waits.
        server.hold { _ in
            if server.requests.count == 1 { await gate.wait() }
        }
        let flow = flow(world)
        let older = Task { await flow.load() }
        while world.server.requests.isEmpty { await Task.yield() }

        server.answer { _ in InboxTools.body(#"{"deviceId":"dev_1","pushOn":false,"registered":false,"items":[]}"#) }
        await flow.load()
        #expect(flow.diagnostics?.pushOn == false && flow.diagnostics?.items.isEmpty == true)

        await gate.release()
        await older.value

        #expect(flow.diagnostics?.pushOn == false)
        #expect(flow.diagnostics?.items.isEmpty == true)
    }

    @Test("The sign-in is replaced while the transport is got: nothing is asked for it")
    func replacedOnTheWay() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.body(log) }
        defer { world.remove() }
        let gate = InboxToolsGate()
        let server = world.server
        let reading = PushDiagnosticsFlow(
            connectionId: "org-acme", store: world.store,
            transportProvider: {
                await gate.wait()
                return server as any APITransport
            }
        )
        let loading = Task { await reading.load() }
        while await gate.waited == 0 { await Task.yield() }
        try InboxTools.replaceSession(in: world)
        await gate.release()
        await loading.value

        #expect(world.server.requests.isEmpty)
        #expect(reading.phase == .failed(.notAllowedHere))
    }

    @Test("Of a replaced sign-in nothing is asked: neither the log nor a test wake")
    func replacedBeforeAsking() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.body(log) }
        defer { world.remove() }
        let flow = flow(world)
        // The flow knows the sign-in it was made under; that one is replaced.
        try InboxTools.replaceSession(in: world)
        await flow.load()
        #expect(await flow.testWake() == nil)

        #expect(world.server.requests.isEmpty)
        #expect(flow.phase == .failed(.notAllowedHere))
        #expect(flow.testProblem == .notAllowedHere && flow.lastTest == nil)
    }

    @Test("A test wake goes the way any wake goes, says what became of it, and is the newest entry of the log after")
    func testWake() async throws {
        let world = try InboxToolsWorld.make { request in
            request.method == "GET" ? InboxTools.body(log) : InboxTools.body(sentTest)
        }
        defer { world.remove() }
        let flow = flow(world)
        await flow.testWake()

        #expect(world.server.paths == ["POST /api/v1/devices/self/push/test", "GET /api/v1/devices/self/push/diagnostics"])
        // One press is one wake: the request carries a key of its own.
        #expect(world.server.requests.first?.idempotencyKey?.isEmpty == false)
        #expect(flow.lastTest?.outcome == "sent" && flow.lastTest?.kind == "test")
        #expect(flow.testProblem == nil && flow.testing == false)
        #expect(flow.phase == .ready)
    }

    @Test("A test wake the server refuses: said and kept as the last try, and the log is not read again")
    func testRefused() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.refused(429, "api-rate-limited") }
        defer { world.remove() }
        let flow = flow(world)
        #expect(await flow.testWake() == nil)

        #expect(world.server.paths == ["POST /api/v1/devices/self/push/test"])
        #expect(flow.testProblem == .refused(code: "api-rate-limited", message: "Refused", status: 429))
        #expect(flow.lastTest == nil && flow.testing == false)
    }

    @Test("One test wake at a time: a second ask while one is under way asks nothing")
    func oneAtATime() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.body(sentTest) }
        defer { world.remove() }
        let gate = InboxToolsGate()
        let server = world.server
        // Only the first wake waits.
        server.hold { _ in
            if server.requests.count == 1 { await gate.wait() }
        }
        let flow = flow(world)
        let first = Task { await flow.testWake() }
        while await gate.waited == 0 { await Task.yield() }

        // One press is one wake: the second ask is refused as busy and sends nothing.
        #expect(await flow.testWake() == nil)
        #expect(flow.testProblem == .busy)

        await gate.release()
        #expect(await first.value?.outcome == "sent")
        #expect(world.server.paths == ["POST /api/v1/devices/self/push/test", "GET /api/v1/devices/self/push/diagnostics"])
        // The wake went through: the refusal of the ask under the way is not left standing.
        #expect(flow.testProblem == nil)
    }

    @Test("What this app was not built with comes as it came: a wake of an outcome added later, with a field added later")
    func addedLater() async throws {
        let added = #"{"at":"2026-11-28T10:00:00Z","seq":9007199254740001,"kind":"added-later","outcome":"added-later","reason":"已交给推送网关。","#
            + #""fieldAddedLater":{"note":"A field this version of the document does not have."}}"#
        let world = try InboxToolsWorld.make { _ in InboxTools.body(added) }
        defer { world.remove() }
        let flow = flow(world)
        let wake = await flow.testWake()
        #expect(wake?.outcome == "added-later" && wake?.seq == 9_007_199_254_740_001)
        #expect(flow.testProblem == nil)
    }
}
