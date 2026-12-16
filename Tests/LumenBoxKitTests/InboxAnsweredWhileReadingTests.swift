import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Testing
@testable import LumenBoxAuth

/// A reading of what waits that began before an answer and returned after it (`INV-3148`): the
/// server listed the item when the reading was asked, so the page still names it. What was answered
/// on this phone is not put back — not into the list, not into what is kept for it, not into the count.
@Suite("A reading of the list that began before an answer")
@MainActor
struct InboxAnsweredWhileReadingTests {
    private func flow(_ world: InboxToolsWorld) -> InboxFlow {
        InboxFlow(
            connectionId: "org-acme",
            store: world.store,
            transportProvider: { world.server as any APITransport },
            deviceId: { "dev_phone" },
            signer: nil,
            now: { Date(timeIntervalSince1970: 1_795_856_400) }
        )
    }

    /// One answer of each way there is to answer one item, besides a reply recovered (`retireReply`).
    private enum Single: String, CaseIterable {
        case allow, deny, answer
    }

    /// What the server says to each: the first approval allowed or refused, the question answered.
    private func taken(_ single: Single) -> TransportResponse {
        switch single {
        case .allow: return InboxTools.json(DecisionAck(id: "a-1", outcome: .known(.allowed), at: "2026-12-15T12:00:00Z"))
        case .deny: return InboxTools.json(DecisionAck(id: "a-1", outcome: .known(.denied), at: "2026-12-15T12:00:00Z"))
        case .answer: return InboxTools.json(DecisionAck(id: "question:q-1", outcome: .known(.answered), at: "2026-12-15T12:00:00Z"))
        }
    }

    /// Two approvals and a question, as the server lists them before any is answered.
    private var listed: [InboxItem] {
        InboxTools.approvals(["a-1", "a-2"]) + [InboxItem(
            id: "question:q-1", kind: .known(.question), title: "Staging or production?", detail: "Pick one",
            decision: true, actions: [.known(.answer)], stepUpRequired: false, question: InboxQuestion(options: nil)
        )]
    }

    /// Holds every reading of the list from now on, until released; an answer is answered as it comes.
    private func holdReadings(_ world: InboxToolsWorld) -> InboxToolsGate {
        let gate = InboxToolsGate()
        let server = world.server
        server.hold { request in
            if request.method == "GET" { await gate.wait() }
        }
        return gate
    }

    private func kept(_ world: InboxToolsWorld) throws -> [String] {
        try InboxCache.items(in: world.offline()).map(\.id)
    }

    private func count(_ world: InboxToolsWorld) throws -> Int? {
        try world.store.connection(byId: "org-acme")?.needsYouCount
    }

    @Test("One item answered while a reading is held: the reading does not bring it back — not to the list, not to what is kept, not to the count",
          arguments: Single.allCases)
    private func answeredOnce(_ single: Single) async throws {
        let listed = listed
        let world = try InboxToolsWorld.make { [answer = taken(single), listed] request in
            request.method == "GET" ? InboxTools.page(listed) : answer
        }
        defer { world.remove() }
        let flow = flow(world)
        await flow.load()
        #expect(flow.items.map(\.id) == ["approval:a-1", "approval:a-2", "question:q-1"])

        // The reading asked for before the answer.
        let gate = holdReadings(world)
        let reading = Task { await flow.load() }
        while await gate.waited == 0 { await Task.yield() }

        switch single {
        case .allow: #expect(await flow.allow(flow.items[0], scope: .once, prompt: "Allow git push") == nil)
        case .deny: #expect(await flow.deny(flow.items[0], reason: "Not this one") == nil)
        case .answer: #expect(await flow.answer(flow.items[2], with: "Staging") == nil)
        }
        let left = single == .answer ? ["approval:a-1", "approval:a-2"] : ["approval:a-2", "question:q-1"]
        #expect(flow.items.map(\.id) == left)

        await gate.release()
        await reading.value

        #expect(flow.items.map(\.id) == left)
        #expect(flow.phase == .ready && flow.readOnLatestLoading)
        #expect(try kept(world) == left)
        #expect(try count(world) == 2)
        #expect(world.server.paths.count == 3 && world.server.paths.prefix(2) == ["GET /api/v1/inbox", "GET /api/v1/inbox"])

        // A reading that begins after the answer stands as the server says: this one still lists what
        // was answered, and so it is shown again — it is left out of readings begun before it only.
        await flow.load()
        #expect(flow.items.map(\.id) == ["approval:a-1", "approval:a-2", "question:q-1"])
        #expect(try count(world) == 3)
    }

    @Test("Allowed together while a reading is held: the same — what was allowed does not come back with the page")
    func allowedTogether() async throws {
        let world = try InboxToolsWorld.make { request in
            request.method == "GET" ? InboxTools.page(InboxTools.approvals(["a-1", "a-2"])) : InboxTools.allAllowed(["approval:a-1"])
        }
        defer { world.remove() }
        let flow = flow(world)
        await flow.load()
        #expect(flow.items.map(\.id) == ["approval:a-1", "approval:a-2"])

        let gate = holdReadings(world)
        let reading = Task { await flow.load() }
        while await gate.waited == 0 { await Task.yield() }

        let report = await flow.allowTogether([flow.items[0]])
        #expect(report.allowed == ["approval:a-1"] && report.problem == nil)
        #expect(flow.items.map(\.id) == ["approval:a-2"])

        await gate.release()
        await reading.value

        #expect(flow.items.map(\.id) == ["approval:a-2"])
        #expect(try kept(world) == ["approval:a-2"])
        #expect(try count(world) == 1)
        #expect(world.server.paths == ["GET /api/v1/inbox", "GET /api/v1/inbox", "POST /api/v1/inbox/allow"])
    }

    @Test("An approval allowed together that stood in no list read here: a reading on its way does not make it stand")
    func allowedTogetherUnlisted() async throws {
        let world = try InboxToolsWorld.make { request in
            request.method == "GET" ? InboxTools.page(InboxTools.approvals(["a-1", "a-2"])) : InboxTools.allAllowed(["approval:a-1"])
        }
        defer { world.remove() }
        let flow = flow(world)
        #expect(flow.items.isEmpty)

        // The first reading of all is the one on its way; nothing stands while it is asked for.
        let gate = holdReadings(world)
        let reading = Task { await flow.load() }
        while await gate.waited == 0 { await Task.yield() }

        let report = await flow.allowTogether(InboxTools.approvals(["a-1"]))
        #expect(report.allowed == ["approval:a-1"] && report.problem == nil)

        await gate.release()
        await reading.value

        #expect(flow.items.map(\.id) == ["approval:a-2"])
        #expect(try kept(world) == ["approval:a-2"])
        #expect(try count(world) == 1)
    }

    @Test("Kept to go, then refused for good by a flush on its own while a reading is held: the item waits again, and its refusal is still said")
    func refusedForGoodByAFlush() async throws {
        let world = try InboxToolsWorld.make { request in
            request.method == "GET" ? InboxTools.page(InboxTools.approvals(["a-1", "a-2"])) : InboxTools.refused(503, "api-internal")
        }
        defer { world.remove() }
        let flow = flow(world)
        await flow.load()
        let item = flow.items[0]
        let gate = holdReadings(world)
        let reading = Task { await flow.load() }
        while await gate.waited == 0 { await Task.yield() }

        // Not sent now: kept to go.
        #expect(await flow.allow(item, scope: .once, prompt: "Allow git push") == nil)
        #expect(flow.lastAnswerWaits && flow.queued == 1)
        #expect(flow.items.map(\.id) == ["approval:a-2"])

        // A flush on its own: refused for good, so the answer is dropped and the refusal is said.
        world.server.answer { request in
            request.method == "GET" ? InboxTools.page(InboxTools.approvals(["a-1", "a-2"])) : InboxTools.refused(403, "api-scope-needed")
        }
        await flow.flushQueued()
        #expect(flow.queued == 0)
        #expect(flow.lastAnswerProblem?.itemId == "approval:a-1")

        await gate.release()
        await reading.value

        // The item waits as before, and why its answer did not go through is still shown.
        #expect(flow.items.map(\.id) == ["approval:a-1", "approval:a-2"])
        #expect(flow.lastAnswerProblem?.itemId == "approval:a-1")
        #expect(try kept(world) == ["approval:a-1", "approval:a-2"])
        #expect(try count(world) == 2)
    }

    @Test("Kept to go, then taken by the flush a later reading begins with: that reading does not bring it back either")
    func takenByTheFlushOfALaterReading() async throws {
        let world = try InboxToolsWorld.make { request in
            // The answer does not go through the first time.
            request.method == "GET" ? InboxTools.page(InboxTools.approvals(["a-1", "a-2"])) : InboxTools.refused(503, "api-internal")
        }
        defer { world.remove() }
        let flow = flow(world)
        await flow.load()
        let item = flow.items[0]
        #expect(await flow.allow(item, scope: .once, prompt: "Allow git push") == nil)
        #expect(flow.lastAnswerWaits && flow.queued == 1)
        #expect(flow.items.map(\.id) == ["approval:a-2"])

        // From now on the server takes it.
        world.server.answer { [answer = taken(.allow)] request in
            request.method == "GET" ? InboxTools.page(InboxTools.approvals(["a-1", "a-2"])) : answer
        }
        let gate = holdReadings(world)
        let reading = Task { await flow.load() }
        while await gate.waited == 0 { await Task.yield() }
        // The reading's flush has sent the answer by the time the list is asked for.
        #expect(world.server.paths == ["GET /api/v1/inbox", "POST /api/v1/approvals/a-1", "POST /api/v1/approvals/a-1", "GET /api/v1/inbox"])

        await gate.release()
        await reading.value

        #expect(flow.items.map(\.id) == ["approval:a-2"])
        #expect(flow.queued == 0)
        #expect(try kept(world) == ["approval:a-2"])
        #expect(try count(world) == 1)
    }
}
