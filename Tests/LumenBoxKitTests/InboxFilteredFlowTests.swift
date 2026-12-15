import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Testing
@testable import LumenBoxAuth

/// The list of what waits read with a filter (`GET /api/v1/inbox` with `agentId`, `kind`, `decision`
/// and `q`; `INV-2997`): to look through, page by page under the same filter, and nothing of it kept.
@Suite("The list of what waits, read with a filter")
@MainActor
struct InboxFilteredFlowTests {
    private func flow(_ world: InboxToolsWorld) -> InboxFilteredFlow {
        InboxFilteredFlow(connectionId: "org-acme", store: world.store, transportProvider: { world.server as any APITransport })
    }

    @Test("Nothing asked for is the list itself; an agent, a kind, what is only to read and words are its parameters")
    func asked() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.page([]) }
        defer { world.remove() }
        let flow = flow(world)

        await flow.load(.none)
        await flow.load(InboxFilter(agentId: "agent 1", kind: "question", onlyToRead: true, words: "  staging or production?  "))

        #expect(world.server.paths == [
            "GET /api/v1/inbox?include=information&limit=100",
            "GET /api/v1/inbox?include=information&agentId=agent%201&kind=question&decision=false&q=staging%20or%20production%3F&limit=100",
        ])
        #expect(flow.filter == InboxFilter(agentId: "agent 1", kind: "question", onlyToRead: true, words: "  staging or production?  "))
        #expect(flow.phase == .ready)
        #expect(InboxFilter(words: " \n ").isEmpty)
        #expect(InboxFilter(agentId: "", kind: "").isEmpty)
        #expect(InboxFilter(words: String(repeating: "字", count: 250)).sought.count == 200)
        #expect(InboxFilter.none.isEmpty)
    }

    @Test("What was read is shown; the page behind is read under the same filter, with what was shown kept")
    func pages() async throws {
        let world = try InboxToolsWorld.make { request in
            request.path.contains("cursor=")
                ? InboxTools.page(InboxTools.approvals(["a-1", "a-3"]), nextCursor: nil)
                : InboxTools.page(InboxTools.approvals(["a-1", "a-2"]), nextCursor: "c-1")
        }
        defer { world.remove() }
        let flow = flow(world)

        await flow.load(InboxFilter(agentId: "agent-1"))
        #expect(flow.phase == .ready)
        #expect(flow.items.map(\.id) == ["approval:a-1", "approval:a-2"])
        #expect(flow.nextCursor == "c-1")

        await flow.loadMore()

        #expect(world.server.paths == [
            "GET /api/v1/inbox?include=information&agentId=agent-1&limit=100",
            "GET /api/v1/inbox?include=information&agentId=agent-1&limit=100&cursor=c-1",
        ])
        #expect(flow.items.map(\.id) == ["approval:a-1", "approval:a-2", "approval:a-3"])
        #expect(flow.nextCursor == nil)

        // Nothing behind the last page: nothing is asked.
        await flow.loadMore()
        #expect(world.server.requests.count == 2)
    }

    @Test("The list read again under another filter replaces what stood, and drops the page of the one before")
    func readAgain() async throws {
        let world = try InboxToolsWorld.make { request in
            request.path.contains("agent-1") ? InboxTools.page(InboxTools.approvals(["a-1"])) : InboxTools.page(InboxTools.approvals(["b-1"]))
        }
        defer { world.remove() }
        let flow = flow(world)

        await flow.load(InboxFilter(agentId: "agent-1"))
        await flow.load(InboxFilter(agentId: "agent-2"))

        #expect(flow.items.map(\.id) == ["approval:b-1"])
        #expect(flow.filter.agentId == "agent-2")
    }

    @Test("A cursor the server does not know is said: the reading failed, why, and what was shown still stands")
    func badCursor() async throws {
        let world = try InboxToolsWorld.make { request in
            request.path.contains("cursor=") ? InboxTools.refused(400, "api-cursor-invalid") : InboxTools.page(InboxTools.approvals(["a-1"]), nextCursor: "old")
        }
        defer { world.remove() }
        let flow = flow(world)
        await flow.load(.none)

        await flow.loadMore()

        #expect(flow.phase == .failed(.refused(code: "api-cursor-invalid", message: "Refused", status: 400)))
        #expect(flow.items.map(\.id) == ["approval:a-1"])

        // The page that did not come through is asked for again, with what was shown kept.
        world.server.answer { request in
            request.path.contains("cursor=")
                ? InboxTools.page(InboxTools.approvals(["a-3"]), nextCursor: nil)
                : InboxTools.page([])
        }
        await flow.loadMore()

        #expect(world.server.requests.count == 3)
        #expect(flow.phase == .ready)
        #expect(flow.items.map(\.id) == ["approval:a-1", "approval:a-3"])
    }

    @Test("Nothing to reach is said so; a reading gone with its screen is dropped")
    func offline() async throws {
        let world = try InboxToolsWorld.make { _ in throw URLError(.notConnectedToInternet) }
        defer { world.remove() }
        let flow = flow(world)

        await flow.load(.none)

        #expect(flow.phase == .failed(.offline))
        flow.cancel()
        #expect(flow.items.isEmpty)
    }

    @Test("Once another session of the installation stands, nothing is asked for it: neither the list nor the page behind it")
    func replacedSession() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.page(InboxTools.approvals(["a-1"]), nextCursor: "c-1") }
        defer { world.remove() }
        // Its transport is got only once the gate counts: not even that is asked of a replaced sign-in.
        let gate = InboxToolsGate()
        await gate.release()
        let server = world.server
        let flow = InboxFilteredFlow(
            connectionId: "org-acme", store: world.store,
            transportProvider: {
                await gate.wait()
                return server as any APITransport
            }
        )
        await flow.load(.none)
        let got = await gate.waited
        #expect(flow.nextCursor == "c-1" && world.server.requests.count == 1 && got == 1)
        let old = try #require(world.store.connection(byId: "org-acme"))
        let anew = InstallationConnection(
            id: old.id, connId: old.connId, kind: old.kind, displayName: old.displayName,
            serverOriginOrRelayURL: old.serverOriginOrRelayURL, installationSessionID: UUID()
        )
        #expect(try world.store.replaceConnectionSession(anew, matchingSessionID: old.installationSessionID))

        await flow.loadMore()
        #expect(flow.phase == .failed(.notAllowedHere))
        await flow.load(.none)

        #expect(flow.phase == .failed(.notAllowedHere))
        let after = await gate.waited
        #expect(world.server.requests.count == 1 && after == got)
    }

    @Test("The sign-in is replaced while the transport is got: nothing is asked for it")
    func replacedOnTheWay() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.page([]) }
        defer { world.remove() }
        let gate = InboxToolsGate()
        let server = world.server
        let flow = InboxFilteredFlow(
            connectionId: "org-acme", store: world.store,
            transportProvider: {
                await gate.wait()
                return server as any APITransport
            }
        )
        let reading = Task { await flow.load(.none) }
        while await gate.waited == 0 { await Task.yield() }
        try InboxTools.replaceSession(in: world)
        await gate.release()
        await reading.value

        #expect(world.server.requests.isEmpty)
        #expect(flow.phase == .failed(.notAllowedHere))
    }

    @Test("One page behind at a time: a second call while the first is on its way asks for nothing")
    func onePageAtATime() async throws {
        let world = try InboxToolsWorld.make { request in
            request.path.contains("cursor=")
                ? InboxTools.page(InboxTools.approvals(["a-3"]), nextCursor: nil)
                : InboxTools.page(InboxTools.approvals(["a-1"]), nextCursor: "c-1")
        }
        defer { world.remove() }
        let flow = flow(world)
        await flow.load(.none)
        let gate = InboxToolsGate()
        let server = world.server
        // Only the page behind is held: a second one asked for beside it would be answered, and so end.
        server.hold { _ in
            if server.requests.count == 2 { await gate.wait() }
        }
        let first = Task { await flow.loadMore() }
        while world.server.requests.count < 2 { await Task.yield() }

        await flow.loadMore()
        await gate.release()
        await first.value

        #expect(world.server.requests.count == 2)
        #expect(flow.items.map(\.id) == ["approval:a-1", "approval:a-3"])
    }

    @Test("A first page that did not come through: the cursor of the list before is not kept")
    func failedFirstPage() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.page(InboxTools.approvals(["a-1"]), nextCursor: "c-1") }
        defer { world.remove() }
        let flow = flow(world)
        await flow.load(.none)
        #expect(flow.nextCursor == "c-1")

        world.server.answer { _ in throw URLError(.notConnectedToInternet) }
        await flow.load(InboxFilter(agentId: "agent-9"))
        #expect(flow.phase == .failed(.offline) && flow.nextCursor == nil)

        await flow.loadMore()

        #expect(world.server.requests.count == 2)
    }
}
