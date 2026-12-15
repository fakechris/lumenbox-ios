import Foundation
import LumenBoxContract
import LumenBoxSecurity
import LumenBoxStorage
import LumenBoxTransport
import Testing
@testable import LumenBoxAuth

/// Pausing an agent and resuming it (`POST /api/v1/agents/{id}/pause` and `/resume`; `INV-2997`):
/// a pause may say why; a resume carries this device's step-up proof, made before anything is sent.
@Suite("Pausing an agent and resuming it")
@MainActor
struct AgentControlFlowTests {
    private func flow(_ world: InboxToolsWorld, signer: (any StepUpSigning)? = nil) -> AgentControlFlow {
        AgentControlFlow(
            connectionId: "org-acme", store: world.store,
            transportProvider: { world.server as any APITransport }, deviceId: { "dev_phone" }, signer: signer
        )
    }

    private func signer() -> BiometricStepUpSigner {
        BiometricStepUpSigner(provider: InMemoryStepUpKeyProvider(keyId: "iphone-15.stepup"))
    }

    @Test("Paused, with why when there is one, under a key; what the server did is kept")
    func pause() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.ack("paused", paused: true) }
        defer { world.remove() }
        let flow = flow(world)

        #expect(await flow.pause("agent-1", reason: nil) == nil)
        #expect(await flow.pause("agent-1", reason: "  Too many changes at once  ") == nil)
        #expect(await flow.pause("agent-1", reason: String(repeating: "x", count: 260)) == nil)
        // Counted as the contract counts: by Unicode scalars, in whole characters — e with its accent is two.
        #expect(await flow.pause("agent-1", reason: String(repeating: "e\u{301}", count: 150)) == nil)

        #expect(world.server.paths == [
            "POST /api/v1/agents/agent-1/pause", "POST /api/v1/agents/agent-1/pause", "POST /api/v1/agents/agent-1/pause",
            "POST /api/v1/agents/agent-1/pause",
        ])
        let bodies = try world.server.requests.map { try JSONDecoder().decode(AgentPauseRequest.self, from: $0.body ?? Data()) }
        #expect(bodies.map(\.reason) == [
            nil, "Too many changes at once", String(repeating: "x", count: AgentControlFlow.reasonAtMost),
            String(repeating: "e\u{301}", count: 100),
        ])
        #expect(bodies.last?.reason?.unicodeScalars.count == AgentControlFlow.reasonAtMost)
        #expect(world.server.requests.allSatisfy { ($0.idempotencyKey ?? "").count >= 8 })
        #expect(flow.lastAck?.outcome == "paused" && flow.lastAck?.paused == true && flow.lastAck?.pause?.by == "Ada")
        #expect(flow.lastProblem == nil && flow.changing == nil)
    }

    @Test("Resumed with this device's proof over `resume` and the agent's id")
    func resume() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.ack("resumed", paused: false) }
        defer { world.remove() }
        let signer = RecordingSigner()
        let flow = flow(world, signer: signer)

        #expect(await flow.resume("agent-1", prompt: "Resume the agent") == nil)

        #expect(world.server.paths == ["POST /api/v1/agents/agent-1/resume"])
        let sent = try JSONDecoder().decode(AgentResumeRequest.self, from: #require(world.server.requests.first?.body))
        #expect(sent.stepUp?.keyId == "iphone-15.stepup")
        #expect(sent.stepUp?.signature == "signed")
        // What was signed: this device, `resume`, the agent's id, with no words of its own — and the prompt as given.
        #expect(try signer.asked == [StepUpChallenge(deviceId: "dev_phone", itemId: "agent-1", decision: "resume")])
        #expect(signer.prompts == ["Resume the agent"])
        #expect(flow.stepUpKeyId == "iphone-15.stepup")
        #expect(flow.lastAck?.outcome == "resumed" && flow.lastAck?.paused == false)
    }

    @Test("No step-up key on this phone: resuming is not asked for")
    func noKey() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.ack("resumed", paused: false) }
        defer { world.remove() }

        #expect(await flow(world).resume("agent-1", prompt: "Resume the agent") == .stepUpUnavailable)
        #expect(world.server.requests.isEmpty)
    }

    @Test("It takes an Admin: said by the server's code; a proof the server will not take is said as the key's")
    func refused() async throws {
        let world = try InboxToolsWorld.make { request in
            request.path.hasSuffix("/pause") ? InboxTools.refused(403, "api-role-needed") : InboxTools.refused(403, "step-up-invalid")
        }
        defer { world.remove() }
        let flow = flow(world, signer: signer())

        #expect(await flow.pause("agent-1", reason: nil) == .refused(code: "api-role-needed", message: "Refused", status: 403))
        #expect(await flow.resume("agent-1", prompt: "Resume the agent") == .stepUpRejected)
        #expect(flow.lastProblem == .stepUpRejected)
    }

    @Test("Nothing to reach: said so")
    func offline() async throws {
        let world = try InboxToolsWorld.make { _ in throw URLError(.notConnectedToInternet) }
        defer { world.remove() }

        #expect(await flow(world).pause("agent-1", reason: nil) == .offline)
        #expect(await flow(world, signer: signer()).resume("agent-1", prompt: "Resume the agent") == .offline)
    }

    @Test("Another change still on its way: this one is not made")
    func busy() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.ack("paused", paused: true) }
        defer { world.remove() }
        let gate = InboxToolsGate()
        // Only the first request is held: were one made beside it, it would be answered, and so end.
        let server = world.server
        server.hold { _ in
            if server.requests.count == 1 { await gate.wait() }
        }
        let signer = RecordingSigner()
        let flow = flow(world, signer: signer)
        let first = Task { await flow.pause("agent-1", reason: nil) }
        while world.server.requests.isEmpty { await Task.yield() }
        #expect(flow.changing == "agent-1")

        #expect(await flow.pause("agent-2", reason: nil) == .busy)
        // Nor is the person asked to prove anything for a resume, with a change on its way.
        #expect(await flow.resume("agent-2", prompt: "Resume the agent") == .busy)
        #expect(signer.asked.isEmpty)
        #expect(world.server.requests.count == 1)
        await gate.release()
        #expect(await first.value == nil)
        #expect(flow.changing == nil)
    }

    @Test("Once another session of the installation stands, nothing is asked for it, and the person is not asked to prove anything")
    func replacedSession() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.ack("paused", paused: true) }
        defer { world.remove() }
        let signer = RecordingSigner()
        let flow = flow(world, signer: signer)
        let old = try #require(world.store.connection(byId: "org-acme"))
        let anew = InstallationConnection(
            id: old.id, connId: old.connId, kind: old.kind, displayName: old.displayName,
            serverOriginOrRelayURL: old.serverOriginOrRelayURL, installationSessionID: UUID()
        )
        #expect(try world.store.replaceConnectionSession(anew, matchingSessionID: old.installationSessionID))

        #expect(await flow.pause("agent-1", reason: nil) == .notAllowedHere)
        #expect(await flow.resume("agent-1", prompt: "Resume the agent") == .notAllowedHere)
        #expect(signer.asked.isEmpty)
        #expect(world.server.requests.isEmpty)
    }

    @Test("The gate is taken before the person is asked: with a resume being proved, no other change is made")
    func gateBeforeTheProof() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.ack("resumed", paused: false) }
        defer { world.remove() }
        let signer = RecordingSigner()
        let gate = InboxToolsGate()
        signer.gate = gate
        let flow = flow(world, signer: signer)
        let resuming = Task { await flow.resume("agent-1", prompt: "Resume the agent") }
        while await gate.waited == 0 { await Task.yield() }
        #expect(flow.changing == "agent-1")

        #expect(await flow.pause("agent-1", reason: nil) == .busy)
        #expect(await flow.pause("agent-2", reason: nil) == .busy)
        #expect(await flow.resume("agent-2", prompt: "Resume the agent") == .busy)
        #expect(world.server.requests.isEmpty)

        await gate.release()
        #expect(await resuming.value == nil)
        #expect(world.server.paths == ["POST /api/v1/agents/agent-1/resume"])
        #expect(flow.changing == nil)
    }

    @Test("The sign-in is replaced while the transport is got: nothing is asked for it")
    func replacedOnTheWay() async throws {
        let world = try InboxToolsWorld.make { _ in InboxTools.ack("paused", paused: true) }
        defer { world.remove() }
        let gate = InboxToolsGate()
        let server = world.server
        let flow = AgentControlFlow(
            connectionId: "org-acme", store: world.store,
            transportProvider: {
                await gate.wait()
                return server as any APITransport
            },
            deviceId: { "dev_phone" }, signer: nil
        )
        let pausing = Task { await flow.pause("agent-1", reason: nil) }
        while await gate.waited == 0 { await Task.yield() }
        try InboxTools.replaceSession(in: world)
        await gate.release()

        #expect(await pausing.value == .notAllowedHere)
        #expect(world.server.requests.isEmpty)
    }

    /// Signs nothing real: keeps what it was asked to sign — once the gate it is held by opens,
    /// when it is held by one: the person is still being asked meanwhile.
    private final class RecordingSigner: StepUpSigning, @unchecked Sendable {
        let keyId = "iphone-15.stepup"
        var gate: InboxToolsGate?
        private let lock = NSLock()
        private var signings = 0
        private var kept: [StepUpChallenge] = []
        private var said: [String] = []

        var asked: [StepUpChallenge] { lock.withLock { kept } }
        var prompts: [String] { lock.withLock { said } }

        func publicKeySpki() throws -> Data { Data() }

        func sign(_ challenge: StepUpChallenge, localizedReason: String) async throws -> StepUpProof {
            // Only the first is held: a second asked for beside it goes on, and so ends.
            let first = lock.withLock {
                signings += 1
                return signings == 1
            }
            if first, let gate { await gate.wait() }
            lock.withLock {
                kept.append(challenge)
                said.append(localizedReason)
            }
            return StepUpProof(keyId: keyId, signature: "signed")
        }

        func rotateKey() throws -> Data { Data() }
    }
}
