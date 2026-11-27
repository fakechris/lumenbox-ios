import Foundation
import LumenBoxContract
import LumenBoxTransport

/// Body of `POST /api/v1/approvals/{id}` for a `stepUpRequired` decision (`docs/106 §4.2`,
/// `docs/110 §4.4`): the chosen decision, a scope capped at `once` / `session`, and the hardware
/// proof bound to `(approvalId, decision)`. Field names follow the exported contract models.
public struct StepUpApprovalRequest: Codable, Sendable, Equatable {
    public let decision: String
    public let scope: ApprovalGrantScope
    public let stepUpProof: StepUpProof

    public init(decision: String, scope: ApprovalGrantScope, stepUpProof: StepUpProof) {
        self.decision = decision
        self.scope = scope
        self.stepUpProof = stepUpProof
    }
}

/// Signs a high-risk approval and submits it. The biometric prompt runs *before* anything touches
/// the network, so a dismissed prompt throws `StepUpError.cancelled` and no request is sent.
public struct StepUpApprovalSubmitter: Sendable {
    public var signer: any StepUpSigning
    public var now: @Sendable () -> Int64

    public init(signer: any StepUpSigning, now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }) {
        self.signer = signer
        self.now = now
    }

    public func submit(
        approvalId: String,
        decision: String,
        scope: ApprovalGrantScope,
        transport: any APITransport,
        localizedReason: String
    ) async throws -> TransportResponse {
        let challenge = try StepUpChallenge.make(approvalId: approvalId, decision: decision, now: now)
        let proof = try await signer.sign(challenge, localizedReason: localizedReason)
        let body = try JSONEncoder().encode(StepUpApprovalRequest(decision: decision, scope: scope, stepUpProof: proof))
        return try await transport.send(
            TransportRequest(
                method: "POST",
                path: "/api/v1/approvals/\(approvalId)",
                headers: ["content-type": "application/json"],
                body: body
            )
        )
    }
}
