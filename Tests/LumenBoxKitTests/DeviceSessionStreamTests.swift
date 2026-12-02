import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxTransport

/// The fake server, opening streams as the test scripts them.
private final class StreamableFake: StreamingTransport, @unchecked Sendable {
    let base: FakeOrganisationServer
    private let lock = NSLock()
    private var script: [Result<any ServerEventStream, StreamRefusal>] = []
    private var opened: [TransportRequest] = []

    init(_ base: FakeOrganisationServer, streams: [Result<any ServerEventStream, StreamRefusal>]) {
        self.base = base
        script = streams
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        try await base.send(request)
    }

    func openEvents(_ request: TransportRequest) async throws -> any ServerEventStream {
        let next = lock.withLock {
            opened.append(request)
            return script.isEmpty ? nil : script.removeFirst()
        }
        guard let next else { return ScriptedStream() }
        switch next {
        case .success(let stream): return stream
        case .failure(let refusal): throw refusal
        }
    }

    var requests: [TransportRequest] {
        lock.withLock { opened }
    }
}

private func refused(_ status: Int, _ code: String) -> StreamRefusal {
    StreamRefusal(status: status, body: "{\"code\":\"\(code)\",\"error\":\"refused for the test\",\"requestId\":\"r-1\"}")
}

/// A stream asked for through a device session (`DeviceSession.openEvents`, `INV-2247`): under
/// the same rules as a request — the access token as a Bearer, one the server says stopped
/// replaced once and the stream opened again, and `401 access-removed` ending the installation.
@Suite("A stream through a device session", .timeLimit(.minutes(2)))
struct DeviceSessionStreamTests {
    private func expectStillSignedIn(_ session: DeviceSession) async {
        guard case .signedIn(let deviceId, _) = await session.state else {
            Issue.record("The session was expected to go on")
            return
        }
        #expect(deviceId == "dev_1")
    }

    private func events(_ transport: StreamableFake, through session: DeviceSession) async throws -> any ServerEventStream {
        try await session.openEvents(TransportRequest(method: "GET", path: "/api/v1/events", headers: ["accept": "text/event-stream"]))
    }

    @Test("The stream is asked for with the access token as a Bearer, and opened as it was")
    func bearer() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let transport = StreamableFake(world.server, streams: [])
        let session = world.session(transport: transport)
        let signedIn = try await world.signIn(through: session)
        let tokens = try #require(signedIn.authenticated?.tokens)

        let stream = try await events(transport, through: session)
        let opened = try #require(transport.requests.first)
        #expect(opened.path == "/api/v1/events")
        #expect(opened.headers["accept"] == "text/event-stream")
        #expect(opened.headers["Authorization"] == "Bearer \(tokens.accessToken)")
        #expect(stream is ScriptedStream)
        #expect(world.server.calls("POST", "/api/v1/auth/refresh").isEmpty)
    }

    @Test("A stream refused for a dead access token is opened again once, after a refresh, with the new token")
    func refreshed() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let kept = ScriptedStream()
        let transport = StreamableFake(world.server, streams: [.failure(refused(401, "api-credential-expired")), .success(kept)])
        let session = world.session(transport: transport)
        _ = try await world.signIn(through: session)

        let stream = try await events(transport, through: session)
        #expect((stream as? ScriptedStream) === kept, "the second, not a third")
        let opened = transport.requests
        #expect(opened.count == 2)
        let bearers = opened.map { $0.headers["Authorization"] }
        #expect(bearers.allSatisfy { $0?.hasPrefix("Bearer lbxd_") == true })
        #expect(bearers[0] != bearers[1], "the second with the token the refresh brought")
        #expect(world.server.calls("POST", "/api/v1/auth/refresh").count == 1)
        await expectStillSignedIn(session)
    }

    @Test("A stream refused again after the refresh is the refusal, thrown as it is; no second refresh")
    func refusedAfterRefresh() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let transport = StreamableFake(world.server, streams: [.failure(refused(401, "api-credential-expired")), .failure(refused(401, "api-credential-invalid"))])
        let session = world.session(transport: transport)
        _ = try await world.signIn(through: session)

        do {
            _ = try await events(transport, through: session)
            Issue.record("The refusal was expected")
        } catch let refusal as StreamRefusal {
            #expect(refusal == refused(401, "api-credential-invalid"))
        }
        #expect(transport.requests.count == 2)
        #expect(world.server.calls("POST", "/api/v1/auth/refresh").count == 1)
    }

    @Test("A stream refused for another reason is thrown as it is, without a refresh")
    func refusedOtherwise() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let transport = StreamableFake(world.server, streams: [.failure(refused(429, "api-rate-limited")), .failure(refused(403, "api-forbidden"))])
        let session = world.session(transport: transport)
        _ = try await world.signIn(through: session)

        for status in [429, 403] {
            do {
                _ = try await events(transport, through: session)
                Issue.record("The refusal was expected")
            } catch let refusal as StreamRefusal {
                #expect(refusal.status == status)
            }
        }
        #expect(transport.requests.count == 2)
        #expect(world.server.calls("POST", "/api/v1/auth/refresh").isEmpty)
        await expectStillSignedIn(session)
    }

    @Test("A stream refused `access-removed` ends the installation, wiping it, before it reports")
    func accessRemoved() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let transport = StreamableFake(world.server, streams: [.failure(refused(401, "access-removed"))])
        let session = world.session(transport: transport)
        _ = try await world.signIn(through: session)
        _ = try world.cacheSomething()

        do {
            _ = try await events(transport, through: session)
            Issue.record("The refusal was expected")
        } catch let envelope as ApiErrorEnvelope {
            #expect(envelope.code == "access-removed")
        }
        #expect(transport.requests.count == 1)
        #expect(world.entries(of: world.namespace).isEmpty)
        #expect(world.store.connection(byId: "org-acme") == nil)
        #expect(await nextEvent(of: session) == .ended(reason: .accessRemoved, wipeComplete: true))
    }
}
