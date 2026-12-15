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

        #expect(world.server.paths == [
            "POST /api/v1/agents/agent-1/pause", "POST /api/v1/agents/agent-1/pause", "POST /api/v1/agents/agent-1/pause",
        ])
        let bodies = try world.server.requests.map { try JSONDecoder().decode(AgentPauseRequest.self, from: $0.body ?? Data()) }
        #expect(bodies.map(\.reason) == [nil, "Too many changes at once", String(repeating: "x", count: AgentControlFlow.reasonAtMost)])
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
        let gate = Gate()
        // Only the first request is held: were one made beside it, it would be answered, and so end.
        let server = world.server
        server.hold { _ in
            if server.requests.count == 1 { await gate.wait() }
        }
        let flow = flow(world)
        let first = Task { await flow.pause("agent-1", reason: nil) }
        while world.server.requests.isEmpty { await Task.yield() }
        #expect(flow.changing == "agent-1")

        #expect(await flow.pause("agent-2", reason: nil) == .busy)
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

    /// Signs nothing real: keeps what it was asked to sign.
    private final class RecordingSigner: StepUpSigning, @unchecked Sendable {
        let keyId = "iphone-15.stepup"
        private let lock = NSLock()
        private var kept: [StepUpChallenge] = []
        private var said: [String] = []

        var asked: [StepUpChallenge] { lock.withLock { kept } }
        var prompts: [String] { lock.withLock { said } }

        func publicKeySpki() throws -> Data { Data() }

        func sign(_ challenge: StepUpChallenge, localizedReason: String) async throws -> StepUpProof {
            lock.withLock {
                kept.append(challenge)
                said.append(localizedReason)
            }
            return StepUpProof(keyId: keyId, signature: "signed")
        }

        func rotateKey() throws -> Data { Data() }
    }

    /// Holds every request until the test opens it.
    private actor Gate {
        private var held: [CheckedContinuation<Void, Never>] = []
        private var open = false

        func wait() async {
            if open { return }
            await withCheckedContinuation { held.append($0) }
        }

        func release() {
            open = true
            held.forEach { $0.resume() }
            held = []
        }
    }
}
