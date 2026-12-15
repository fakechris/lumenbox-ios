import Foundation
import LumenBoxContract
import LumenBoxSecurity
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// Pausing an agent and resuming it (`POST /api/v1/agents/{id}/pause` and `/resume`; `INV-2997`).
/// Both take an Admin. A pause may say why, and the agent is told when it is resumed; it ends the
/// turn in flight, stops its background jobs, and it starts nothing until resumed. Resuming is
/// proven by this device's step-up key — over `resume` and the agent's id — as allowing what
/// touches authority is: an agent is paused for a reason, and nobody resumes it from a phone
/// unlocked by somebody else.
@MainActor
@Observable
public final class AgentControlFlow {
    public typealias Problem = InboxFlow.Problem

    /// The most a reason may hold, as the contract takes it.
    public static let reasonAtMost = 200

    /// The agent a pause or a resume is under way for — from before the person is asked to prove
    /// anything; nothing else is made meanwhile.
    public private(set) var changing: String?
    /// What the server did with the last one that reached it.
    public private(set) var lastAck: AgentPauseAck?
    public private(set) var lastProblem: Problem?

    private let sessionStore: OfflineStoreOfSession
    private let transportProvider: @Sendable () async throws -> any APITransport
    private let deviceId: @Sendable () async -> String?
    /// Signs the resume with the key this device registered at its sign-in; nil when this phone has none.
    private let signer: (any StepUpSigning)?
    private static let json = ["content-type": "application/json", "accept": "application/json"]

    /// - Parameters:
    ///   - transportProvider: the installation's `/api/v1` transport, with its credential.
    ///   - deviceId: this device's credential id there, the first line of the step-up text.
    ///   - signer: the device's step-up key, the one registered at sign-in.
    public init(
        connectionId: String,
        store: InstallationStore,
        transportProvider: @escaping @Sendable () async throws -> any APITransport,
        deviceId: @escaping @Sendable () async -> String?,
        signer: (any StepUpSigning)?
    ) {
        sessionStore = OfflineStoreOfSession(store: store, connectionId: connectionId)
        self.transportProvider = transportProvider
        self.deviceId = deviceId
        self.signer = signer
    }

    /// The key the server is asked for, when a step-up is needed.
    public var stepUpKeyId: String? { signer?.keyId }

    /// Pauses the agent, saying `reason` when there is one.
    /// Returns why it did not go through, or nil once the server took it.
    @discardableResult
    public func pause(_ agentId: String, reason: String?) async -> Problem? {
        let said = InboxFlow.limited(
            (reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines), scalarsAtMost: Self.reasonAtMost
        )
        let body = said.isEmpty ? AgentPauseRequest() : AgentPauseRequest(reason: said)
        if let problem = enter(agentId) { return problem }
        defer { changing = nil }
        return await ask("/api/v1/agents/\(InboxFlow.component(agentId))/pause", said: body)
    }

    /// Resumes the agent, asking the person first.
    /// - Parameter prompt: what the step-up prompt says it is for, in the person's language.
    /// Returns why it did not go through, or nil once the server took it. A dismissed prompt
    /// leaves nothing asked for.
    @discardableResult
    public func resume(_ agentId: String, prompt: String) async -> Problem? {
        // The gate first: no other change is made while the person is asked to prove anything, and
        // one on its way ends the matter here without a prompt.
        if let problem = enter(agentId) { return problem }
        defer { changing = nil }
        // The proof first: nothing is sent without it, so a dismissed prompt sends nothing.
        let proof: StepUpProof
        do {
            proof = try await InboxFlow.sign(with: signer, deviceId: deviceId, prompt: prompt) { deviceId in
                try StepUpChallenge(deviceId: deviceId, itemId: agentId, decision: "resume")
            }
        } catch let problem as Problem {
            lastProblem = problem
            return problem
        } catch {
            // Not a reason this app was built with: said as what it is.
            let problem = Problem.of(error)
            lastProblem = problem
            return problem
        }
        return await ask("/api/v1/agents/\(InboxFlow.component(agentId))/resume", said: AgentResumeRequest(stepUp: proof))
    }

    /// Whether the change may be made now — and, once it may, the gate is the agent's: another
    /// change on its way (`.busy`), or a sign-in that was replaced, for which nothing is asked of
    /// the person (`INV-2994`; `.notAllowedHere`).
    private func enter(_ agentId: String) -> Problem? {
        guard changing == nil else { return .busy }
        guard !sessionStore.isReplaced else { return .notAllowedHere }
        changing = agentId
        lastProblem = nil
        return nil
    }

    /// Sends one change for the agent whose gate this holds, and keeps what the server did.
    private func ask<Said: Encodable>(_ path: String, said: Said) async -> Problem? {
        do {
            let transport = try await transportProvider()
            // The sign-in can be replaced while the transport is got.
            guard !sessionStore.isReplaced else {
                lastProblem = .notAllowedHere
                return .notAllowedHere
            }
            let response = try await transport.send(TransportRequest(
                method: "POST", path: path, headers: Self.json, body: try JSONEncoder().encode(said),
                idempotencyKey: UUID().uuidString.lowercased()
            ))
            if let problem = Problem.check(response) { throw problem }
            lastAck = try JSONDecoder().decode(AgentPauseAck.self, from: response.body)
            return nil
        } catch let problem as Problem {
            lastProblem = problem
            return problem
        } catch {
            // Not reached, or not understood: nothing was done as far as this phone knows.
            let problem = Problem.of(error)
            lastProblem = problem
            return problem
        }
    }
}
