import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Testing
@testable import LumenBoxAuth

/// `GET /api/v1/boxes`'s answer: three boxes as the server lists them.
private let boxesList = """
    {"items":[
      {"id":"box-1","name":"Ada's box","state":"ready","needsYou":3},
      {"id":"box-2","name":"Team","state":"unreachable","handedFrom":{"name":"Grace","at":"2026-12-01T10:00:00Z","signIns":"uncleared"}},
      {"id":"box-3","name":"Old","state":"detached"}
    ]}
    """

/// The boxes this phone's holder holds (`GET /api/v1/boxes`; `INV-2997`): how each stands, how much
/// waits in it, and whether it was handed over from somebody whose sign-ins may still stand.
@Suite("The boxes held")
@MainActor
struct BoxesFlowTests {

    private func flow(_ world: InboxToolsWorld) -> BoxesFlow {
        BoxesFlow(connectionId: "org-acme", store: world.store, transportProvider: { world.server as any APITransport })
    }

    @Test("Each box with how it stands and how much waits in it; a box handed over says from whom and whether that one's sign-ins were cleared")
    func read() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.body(boxesList) }
        defer { world.remove() }

        await flow(world).load()
        let again = flow(world)
        await again.load()

        #expect(world.server.paths == ["GET /api/v1/boxes", "GET /api/v1/boxes"])
        #expect(again.boxes.map(\.name) == ["Ada's box", "Team", "Old"])
        #expect(again.boxes.map(\.state) == ["ready", "unreachable", "detached"])
        #expect(again.boxes[0].needsYou == 3 && again.boxes[2].needsYou == nil)
        #expect(again.boxes[1].handedFrom?.name == "Grace" && again.boxes[1].handedFrom?.signIns == "uncleared")
        #expect(again.boxes[2].handedFrom == nil)
        #expect(again.phase == .ready && again.lastProblem == nil)

        // Kept, to be read again while the installation cannot be reached.
        #expect(flow(world).cached().map(\.id) == ["box-1", "box-2", "box-3"])
    }

    @Test("Refused: said so, and nothing stands as read")
    func refused() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.refused(403, "api-scope-needed") }
        defer { world.remove() }
        let flow = flow(world)
        await flow.load()
        #expect(flow.phase == .failed(.refused(code: "api-scope-needed", message: "Refused", status: 403)))
        #expect(flow.boxes.isEmpty)
    }

    @Test("Nothing to reach: what was kept stands, and why is said")
    func offline() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.body(boxesList) }
        defer { world.remove() }
        let flow = flow(world)
        await flow.load()

        world.server.answer { _ in throw URLError(.notConnectedToInternet) }
        await flow.load()

        #expect(flow.phase == .ready && flow.lastProblem == .offline)
        #expect(flow.boxes.map(\.id) == ["box-1", "box-2", "box-3"])
    }

    @Test("A reading begun later is the one that stands: what the one before it still has to say is dropped")
    func laterReading() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.body(boxesList) }
        defer { world.remove() }
        let gate = InboxToolsGate()
        let server = world.server
        // Only the first reading waits.
        server.hold { _ in
            if server.requests.count == 1 { await gate.wait() }
        }
        let boxes = flow(world)
        let older = Task { await boxes.load() }
        while world.server.requests.isEmpty { await Task.yield() }

        server.answer { _ in InboxTools.body(#"{"items":[{"id":"box-9","name":"New","state":"ready"}]}"#) }
        await boxes.load()
        #expect(boxes.boxes.map(\.id) == ["box-9"])

        await gate.release()
        await older.value

        #expect(boxes.boxes.map(\.id) == ["box-9"])
        #expect(flow(world).cached().map(\.id) == ["box-9"])
    }

    @Test("The sign-in is replaced while the transport is got: nothing is asked for it")
    func replacedOnTheWay() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.body(boxesList) }
        defer { world.remove() }
        let gate = InboxToolsGate()
        let server = world.server
        let reading = BoxesFlow(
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
}
