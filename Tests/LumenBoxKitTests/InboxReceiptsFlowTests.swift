import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Testing
@testable import LumenBoxAuth

/// What became of what waited on the person (`GET /api/v1/inbox/receipts`; `INV-2997`): read
/// forward from where this phone last looked, kept once each, the newest thousand, and brought up
/// to date a page at a time while the server says more follow.
@Suite("What became of what waited")
@MainActor
struct InboxReceiptsFlowTests {
    private func flow(_ world: InboxToolsWorld) -> InboxReceiptsFlow {
        InboxReceiptsFlow(connectionId: "org-acme", store: world.store, transportProvider: { world.server as any APITransport })
    }

    @Test("Read from the beginning, then on from where the last reading ended, until the server has no more; newest first")
    func forward() async throws {
        let world = try InboxToolsWorld.make { request in
            request.path.contains("since=0&") ? InboxTools.receipts(["r-1", "r-2"], durableSeq: 20, hasMore: true) : InboxTools.receipts(["r-3"], durableSeq: 35, hasMore: false)
        }
        defer { world.remove() }
        let reading = flow(world)

        await reading.load()

        #expect(world.server.paths == ["GET /api/v1/inbox/receipts?since=0&limit=100", "GET /api/v1/inbox/receipts?since=20&limit=100"])
        #expect(reading.receipts.map(\.id) == ["r-3", "r-2", "r-1"])
        #expect(reading.receipts.first?.by.you == true)
        #expect(!reading.hasMore && !reading.wasReset && reading.phase == .ready)

        // Kept: the next phone opening, or this one, asks only for what is new.
        let again = flow(world)
        #expect(again.cached().map(\.id) == ["r-3", "r-2", "r-1"])
        world.server.answer { _ in InboxTools.receipts(["r-4"], durableSeq: 40, hasMore: false) }
        await again.load()
        #expect(world.server.paths.last == "GET /api/v1/inbox/receipts?since=35&limit=100")
        #expect(again.receipts.map(\.id) == ["r-4", "r-3", "r-2", "r-1"])
    }

    @Test("Listed again is kept once")
    func once() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.receipts(["r-1", "r-1", "r-2"], durableSeq: 5, hasMore: false) }
        defer { world.remove() }
        let reading = flow(world)
        await reading.load()
        #expect(reading.receipts.map(\.id) == ["r-2", "r-1"])
    }

    @Test("The server let go of what came before its answer: what was kept of that goes with it")
    func reset() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.receipts(["r-1", "r-2"], durableSeq: 20, hasMore: false) }
        defer { world.remove() }
        let reading = flow(world)
        await reading.load()
        #expect(reading.receipts.count == 2 && !reading.wasReset)

        world.server.answer { _ in InboxTools.receipts(["r-9"], durableSeq: 21, hasMore: false, reset: true) }
        await reading.load()

        #expect(reading.receipts.map(\.id) == ["r-9"])
        #expect(reading.wasReset)
        #expect(flow(world).cached().map(\.id) == ["r-9"])
    }

    @Test("The newest thousand are kept; what is older is the server's to read again")
    func bounded() async throws {
        let world = try InboxToolsWorld.make { _ in
            InboxTools.receipts((1...1_005).map { "r-\($0)" }, durableSeq: 1_005, hasMore: false)
        }
        defer { world.remove() }
        let reading = flow(world)
        await reading.load()
        #expect(reading.receipts.count == InboxReceiptsFlow.keptAtMost)
        #expect(reading.receipts.first?.id == "r-1005" && reading.receipts.last?.id == "r-6")
    }

    @Test("A server that always has another page does not keep the phone reading: ten pages, then it says more follow")
    func pagesAtOnce() async throws {
        let world = try InboxToolsWorld.make { request in
            let since = Int(request.path.components(separatedBy: "since=")[1].components(separatedBy: "&")[0]) ?? 0
            return InboxTools.receipts(["r-\(since)"], durableSeq: Int64(since + 1), hasMore: true)
        }
        defer { world.remove() }
        let reading = flow(world)

        await reading.load()

        #expect(world.server.requests.count == InboxReceiptsFlow.pagesAtOnce)
        #expect(reading.hasMore && reading.phase == .ready)

        await reading.loadMore()

        #expect(world.server.requests.count == InboxReceiptsFlow.pagesAtOnce + 1)
    }

    @Test("Nothing to reach: said so — with nothing kept it is a failure, with something kept the list stands")
    func offline() async throws {
        let world = try InboxToolsWorld.make { _ in throw URLError(.notConnectedToInternet) }
        defer { world.remove() }
        let reading = flow(world)

        await reading.load()
        #expect(reading.phase == .failed(.offline))
        #expect(reading.lastProblem == .offline && reading.receipts.isEmpty)

        world.server.answer { _ in InboxTools.receipts(["r-1"], durableSeq: 1, hasMore: false) }
        await reading.load()
        #expect(reading.receipts.map(\.id) == ["r-1"])
        world.server.answer { _ in throw URLError(.notConnectedToInternet) }
        await reading.load()
        #expect(reading.phase == .ready && reading.lastProblem == .offline)
        #expect(reading.receipts.map(\.id) == ["r-1"])
    }

    @Test("Once another session of the installation stands, nothing is asked or kept for it")
    func replacedSession() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.receipts(["r-1"], durableSeq: 1, hasMore: false) }
        defer { world.remove() }
        let reading = flow(world)
        let old = try #require(world.store.connection(byId: "org-acme"))
        let anew = InstallationConnection(
            id: old.id, connId: old.connId, kind: old.kind, displayName: old.displayName,
            serverOriginOrRelayURL: old.serverOriginOrRelayURL, installationSessionID: UUID()
        )
        #expect(try world.store.replaceConnectionSession(anew, matchingSessionID: old.installationSessionID))

        await reading.load()

        #expect(reading.phase == .failed(.notAllowedHere))
        #expect(world.server.requests.isEmpty)
    }

    @Test("A page that did not come through ends the reading: it is not asked for again and again, and what went wrong is not said once a page comes through")
    func failureEndsIt() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.receipts(["r-1"], durableSeq: 1, hasMore: true) }
        defer { world.remove() }
        let reading = flow(world)
        await reading.load()
        #expect(world.server.requests.count == InboxReceiptsFlow.pagesAtOnce && reading.hasMore)

        world.server.answer { _ in throw URLError(.notConnectedToInternet) }
        await reading.load()

        #expect(world.server.requests.count == InboxReceiptsFlow.pagesAtOnce + 1)
        #expect(reading.phase == .ready && reading.lastProblem == .offline && reading.hasMore)

        world.server.answer { _ in InboxTools.receipts(["r-2"], durableSeq: 2, hasMore: false) }
        await reading.loadMore()

        #expect(world.server.requests.count == InboxReceiptsFlow.pagesAtOnce + 2)
        #expect(reading.lastProblem == nil && !reading.hasMore)
        #expect(reading.receipts.map(\.id) == ["r-2", "r-1"])
    }

    @Test("One reading at a time: a second while the first is on its way asks for nothing")
    func oneAtATime() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.receipts(["r-1"], durableSeq: 1, hasMore: false) }
        defer { world.remove() }
        let gate = InboxToolsGate()
        let server = world.server
        // Only the first reading waits: a second beside it would be answered, and so end.
        server.hold { _ in
            if server.requests.count == 1 { await gate.wait() }
        }
        let reading = flow(world)
        let first = Task { await reading.load() }
        while world.server.requests.isEmpty { await Task.yield() }

        await reading.load()
        await reading.loadMore()
        await gate.release()
        await first.value

        #expect(world.server.requests.count == 1)
        #expect(reading.receipts.map(\.id) == ["r-1"])
    }

    @Test("The sign-in is replaced while the transport is got: nothing is asked or kept for it")
    func replacedOnTheWay() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.receipts(["r-1"], durableSeq: 1, hasMore: false) }
        defer { world.remove() }
        let gate = InboxToolsGate()
        let server = world.server
        let reading = InboxReceiptsFlow(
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
        #expect(flow(world).cached().isEmpty)
    }
}
