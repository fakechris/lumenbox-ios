import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Testing
@testable import LumenBoxAuth

/// Allowing several low-risk approvals at once (`POST /api/v1/inbox/allow`; `INV-2997`): only what
/// may go together is named, each by its id and the fingerprint it was listed with; the server
/// checks each on its own, and what it allowed leaves the list while what it refused stays, with why.
@Suite("Allowing several approvals at once")
@MainActor
struct InboxBatchTests {
    private func flow(_ world: InboxToolsWorld, connection: String = "org-acme") -> InboxFlow {
        InboxFlow(
            connectionId: connection,
            store: world.store,
            transportProvider: { world.server as any APITransport },
            deviceId: { "dev_phone" },
            signer: nil,
            now: { Date(timeIntervalSince1970: 1_795_856_400) }
        )
    }

    private func question() -> InboxItem {
        InboxItem(
            id: "question:q-1", kind: .known(.question), title: "Staging or production?", detail: "Pick one",
            decision: true, actions: [.known(.answer)], stepUpRequired: false, question: InboxQuestion(options: nil)
        )
    }

    @Test("Only an approval that offers allow, needs no step-up, and was listed with its fingerprint goes together with others")
    func eligibility() {
        #expect(InboxBatch.eligible(InboxTools.approval("a-1")))
        #expect(!InboxBatch.eligible(InboxTools.approval("a-2", stepUp: true)))
        #expect(!InboxBatch.eligible(InboxTools.approval("a-3", fingerprint: nil)))
        #expect(!InboxBatch.eligible(InboxTools.approval("a-4", actions: ["deny"])))
        #expect(!InboxBatch.eligible(question()))
        #expect(InboxBatch.mostAtOnce == 50)
    }

    @Test("Each once, in the order given, fifty at a time; what may not go together is not asked for and comes back")
    func grouping() {
        let going = InboxTools.approvals((1...120).map { "a-\($0)" })
        let twice = going[0]
        let held = InboxTools.approval("held", stepUp: true)

        let groups = InboxBatch.groups(of: [twice, held] + going)

        #expect(groups.map(\.count) == [50, 50, 20])
        #expect(groups.flatMap { $0.map(\.id) } == going.map(\.id))
        #expect(InboxBatch.leftOut([twice, held, held]).map(\.id) == ["approval:held"])
    }

    @Test("Each is named by its id and the fingerprint it was listed with, for this call, under one key")
    func request() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.allAllowed(["approval:a-1", "approval:a-2", "approval:a-3"]) }
        defer { world.remove() }
        let flow = flow(world)
        var answered = 0
        flow.onAnswered = { _ in answered += 1 }

        let report = await flow.allowTogether(InboxTools.approvals(["a-1", "a-2", "a-3"]))

        // Nothing of the list was read here: answered all the same, and no list written over.
        #expect(answered == 3 && flow.items.isEmpty)
        #expect(world.server.paths == ["POST /api/v1/inbox/allow"])
        let sent = try #require(world.server.requests.first)
        let body = try JSONDecoder().decode(InboxAllowRequest.self, from: #require(sent.body))
        #expect(body.items.map(\.id) == ["approval:a-1", "approval:a-2", "approval:a-3"])
        #expect(body.items.map(\.fingerprint) == ["fp-a-1", "fp-a-2", "fp-a-3"])
        #expect(body.items.allSatisfy { $0.scope == nil })
        #expect((sent.idempotencyKey ?? "").count >= 8)
        #expect(report.allowed == body.items.map(\.id))
        #expect(report.refused.isEmpty && report.leftOut.isEmpty && report.problem == nil)
        #expect(flow.answering == nil && !flow.answeringTogether)
    }

    @Test("What was allowed leaves the list and is counted as answered; what was refused stays with why")
    func together() async throws {
        let world = try InboxToolsWorld.make { request in
            request.method == "GET"
                ? InboxTools.page(InboxTools.approvals(["a-1", "a-2", "a-3", "a-4"]))
                : InboxTools.allowed([
                    ("approval:a-1", "allowed", nil), ("approval:a-2", "refused", "changed"),
                    ("approval:a-3", "allowed", nil), ("approval:a-4", "refused", "step-up-required"),
                ])
        }
        defer { world.remove() }
        let flow = flow(world)
        var answered = 0
        flow.onAnswered = { _ in answered += 1 }
        await flow.load()
        #expect(flow.items.count == 4)

        let report = await flow.allowTogether(flow.items)

        #expect(report.allowed == ["approval:a-1", "approval:a-3"])
        #expect(report.refused.map(\.reason) == [.changed, .stepUpRequired])
        #expect(report.refused.map(\.reason.wire) == ["changed", "step-up-required"])
        #expect(flow.items.map(\.id) == ["approval:a-2", "approval:a-4"])
        #expect(answered == 2)
        #expect(flow.cachedItems().map(\.id) == ["approval:a-2", "approval:a-4"])
        #expect(world.store.topLevelNeedsYouProjection().first?.needsYouCount == 2)
        #expect(try world.offline().pendingOutboundActions().isEmpty)
    }

    @Test("More than fifty go in more than one request, each under its own key")
    func fiftyAtATime() async throws {
        let world = try InboxToolsWorld.make { _ in TransportResponse(statusCode: 200, body: Data("{\"results\":[],\"at\":\"2026-12-15T12:00:00Z\"}".utf8)) }
        defer { world.remove() }
        let flow = flow(world)

        _ = await flow.allowTogether(InboxTools.approvals((1...60).map { "a-\($0)" }))

        #expect(world.server.paths.count == 2)
        let counts = try world.server.requests.map { try JSONDecoder().decode(InboxAllowRequest.self, from: $0.body ?? Data()).items.count }
        #expect(counts == [50, 10])
        #expect(world.server.requests[0].idempotencyKey != world.server.requests[1].idempotencyKey)
    }

    @Test("A reason this app was not built with is still a refusal")
    func unknownRefusal() async throws {
        let world = try InboxToolsWorld.make { _ in
            InboxTools.allowed([("approval:a-1", "refused", "from-the-future"), ("approval:a-2", "refused", nil)])
        }
        defer { world.remove() }
        let report = await flow(world).allowTogether(InboxTools.approvals(["a-1", "a-2"]))
        #expect(report.refused.map(\.reason) == [.other, .other])
        #expect(report.happened)
    }

    @Test("The whole request refused: nothing was done, everything waits as it did, and nothing is queued")
    func refusedWhole() async throws {
        let world = try InboxToolsWorld.make { request in
            request.method == "GET" ? InboxTools.page(InboxTools.approvals(["a-1", "a-2"])) : InboxTools.refused(403, "api-role-needed")
        }
        defer { world.remove() }
        let flow = flow(world)
        await flow.load()

        let report = await flow.allowTogether(flow.items)

        #expect(report.problem == .refused(code: "api-role-needed", message: "Refused", status: 403))
        #expect(report.allowed.isEmpty && report.refused.isEmpty)
        #expect(flow.items.map(\.id) == ["approval:a-1", "approval:a-2"])
        #expect(try world.offline().pendingOutboundActions().isEmpty)
    }

    @Test("Nothing to reach: said so, and everything waits")
    func offline() async throws {
        let world = try InboxToolsWorld.make { _ in throw URLError(.notConnectedToInternet) }
        defer { world.remove() }

        let report = await flow(world).allowTogether(InboxTools.approvals(["a-1"]))

        #expect(report.problem == .offline)
        #expect(world.server.requests.count == 1)
    }

    @Test("What is not allowed together is not asked for, and comes back")
    func notTogether() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.allAllowed(["approval:a-1"]) }
        defer { world.remove() }

        let report = await flow(world).allowTogether([InboxTools.approval("a-1"), InboxTools.approval("held", stepUp: true), question()])

        #expect(report.allowed == ["approval:a-1"])
        #expect(report.leftOut.map(\.id) == ["approval:held", "question:q-1"])
        #expect(try JSONDecoder().decode(InboxAllowRequest.self, from: #require(world.server.requests.first?.body)).items.count == 1)
    }

    @Test("Another answer still on its way: this one is not made")
    func busy() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.allAllowed(["approval:a-1"]) }
        defer { world.remove() }
        let gate = InboxToolsGate()
        // Only the first request is held: were one made beside it, it would be answered, and so end.
        let server = world.server
        server.hold { _ in
            if server.requests.count == 1 { await gate.wait() }
        }
        let flow = flow(world)
        let first = Task { await flow.allowTogether(InboxTools.approvals(["a-1"])) }
        while world.server.requests.isEmpty { await Task.yield() }
        #expect(flow.answeringTogether && flow.answering == "approval:a-1")

        let second = await flow.allowTogether(InboxTools.approvals(["a-2"]))

        #expect(second.problem == .busy)
        #expect(world.server.requests.count == 1)
        await gate.release()
        #expect(await first.value.allowed == ["approval:a-1"])
        #expect(!flow.answeringTogether)
    }

    @Test("Once another session of the installation stands, nothing is asked for it")
    func replacedSession() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.allAllowed(["approval:a-1"]) }
        defer { world.remove() }
        // The flow was made under the session that stood then; its transport is got only once the
        // gate counts.
        let gate = InboxToolsGate()
        await gate.release()
        let server = world.server
        let flow = InboxFlow(
            connectionId: "org-acme",
            store: world.store,
            transportProvider: {
                await gate.wait()
                return server as any APITransport
            },
            deviceId: { "dev_phone" },
            signer: nil,
            now: { Date(timeIntervalSince1970: 1_795_856_400) }
        )
        let old = try #require(world.store.connection(byId: "org-acme"))
        let anew = InstallationConnection(
            id: old.id, connId: old.connId, kind: old.kind, displayName: old.displayName,
            serverOriginOrRelayURL: old.serverOriginOrRelayURL, installationSessionID: UUID()
        )
        #expect(try world.store.replaceConnectionSession(anew, matchingSessionID: old.installationSessionID))

        let report = await flow.allowTogether(InboxTools.approvals(["a-1"]))

        #expect(report.problem == .notAllowedHere)
        // Not even its transport is asked for.
        let got = await gate.waited
        #expect(world.server.requests.isEmpty && got == 0)
    }

    @Test("A batch is one installation's: another installation's list and count are not touched")
    func oneInstallation() async throws {
        let world = try InboxToolsWorld.make(connections: ["org-a", "org-b"]) { _ in TransportResponse(statusCode: 500, body: Data()) }
        defer { world.remove() }
        let a = flow(world, connection: "org-a")
        let b = flow(world, connection: "org-b")
        // The server tells the two installations apart by the credential the transport holds; here, by which asked.
        world.server.answer { request in
            request.method == "GET"
                ? InboxTools.page(InboxTools.approvals(["a-1", "shared"]))
                : InboxTools.allAllowed(["approval:a-1", "approval:shared"])
        }
        await a.load()
        world.server.answer { _ in InboxTools.page(InboxTools.approvals(["b-1", "shared"])) }
        await b.load()
        #expect(a.items.map(\.id) == ["approval:a-1", "approval:shared"])
        #expect(b.items.map(\.id) == ["approval:b-1", "approval:shared"])

        world.server.answer { _ in InboxTools.allAllowed(["approval:a-1", "approval:shared"]) }
        let report = await a.allowTogether(a.items)

        #expect(report.allowed == ["approval:a-1", "approval:shared"])
        #expect(a.items.isEmpty)
        // The other installation's list stands whole, its count with it: an item of its own, of the same name as one of the batch, is not the batch's.
        #expect(b.items.map(\.id) == ["approval:b-1", "approval:shared"])
        #expect(world.server.paths.filter { $0.hasPrefix("POST") }.count == 1)
        #expect(world.store.topLevelNeedsYouProjection().first { $0.installationId == "org-a" }?.needsYouCount == 0)
        #expect(world.store.topLevelNeedsYouProjection().first { $0.installationId == "org-b" }?.needsYouCount == 2)
    }

    @Test("An answer kept to go before is not the last one's story once a batch went through")
    func lastWaits() async throws {
        let world = try InboxToolsWorld.make { request in
            request.method == "GET"
                ? InboxTools.page(InboxTools.approvals(["a-1", "a-2"]))
                : InboxTools.allAllowed(["approval:a-1", "approval:a-2", "approval:a-3"])
        }
        defer { world.remove() }
        let flow = flow(world)
        await flow.load()

        // One on its own, not sent: kept to go, and said to wait.
        world.server.answer { _ in throw URLError(.notConnectedToInternet) }
        let first = try #require(flow.items.first)
        #expect(await flow.allow(first, scope: .once, prompt: "Allow this action") == nil)
        #expect(flow.lastAnswerWaits && flow.queued == 1)

        // Several together, taken: nothing of them waits; what waited before still does.
        world.server.answer { _ in InboxTools.allAllowed(["approval:a-2", "approval:a-3"]) }
        let report = await flow.allowTogether(flow.items + InboxTools.approvals(["a-3"]))

        #expect(report.allowed == ["approval:a-2", "approval:a-3"] && report.problem == nil)
        #expect(flow.lastAnswerWaits == false && flow.queued == 1)
    }

    @Test("The sign-in is replaced while the transport of a batch is got: nothing is asked for it")
    func replacedOnTheWay() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.allAllowed(["approval:a-1"]) }
        defer { world.remove() }
        let gate = InboxToolsGate()
        let server = world.server
        let flow = InboxFlow(
            connectionId: "org-acme",
            store: world.store,
            transportProvider: {
                await gate.wait()
                return server as any APITransport
            },
            deviceId: { "dev_phone" },
            signer: nil,
            now: { Date(timeIntervalSince1970: 1_795_856_400) }
        )
        let allowing = Task { await flow.allowTogether(InboxTools.approvals(["a-1"])) }
        while await gate.waited == 0 { await Task.yield() }
        try InboxTools.replaceSession(in: world)
        await gate.release()

        #expect(await allowing.value.problem == .notAllowedHere)
        #expect(world.server.requests.isEmpty)
    }
}
