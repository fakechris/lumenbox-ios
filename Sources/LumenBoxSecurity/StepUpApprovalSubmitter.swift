import Foundation
import LumenBoxContract
import LumenBoxTransport

/// Signs a high-risk approval and posts it (`POST /api/v1/approvals/{id}`, `docs/106 §4.2`,
/// `docs/110 §4.4`). The biometric prompt runs *before* anything touches the network, so a dismissed
/// prompt throws `StepUpError.cancelled` and no request is sent.
public struct StepUpApprovalSubmitter: Sendable {
    public var signer: any StepUpSigning

    public init(signer: any StepUpSigning) {
        self.signer = signer
    }

    /// - Parameters:
    ///   - deviceId: this device's credential id, the first line the signed text binds.
    ///   - scope: for `allow`, `once` or `session`; `always` does not exist here.
    ///   - reason: for `deny`, what the agent is told. Refusing carries no proof.
    public func submit(
        deviceId: String,
        approvalId: String,
        decision: ApprovalVerdict,
        scope: ApprovalGrantScope = .once,
        reason: String? = nil,
        transport: any APITransport,
        localizedReason: String
    ) async throws -> TransportResponse {
        let stepUp: StepUpProof?
        if decision == .allow {
            let challenge = try StepUpChallenge.approval(deviceId: deviceId, approvalId: approvalId, scope: scope)
            stepUp = try await signer.sign(challenge, localizedReason: localizedReason)
        } else {
            stepUp = nil
        }
        let body = try JSONEncoder().encode(
            ApprovalDecision(decision: decision, scope: decision == .allow ? scope : nil, reason: reason, stepUp: stepUp)
        )
        return try await transport.send(
            TransportRequest(
                method: "POST",
                path: "/api/v1/approvals/\(Self.pathComponent(approvalId))",
                headers: ["content-type": "application/json"],
                body: body
            )
        )
    }

    /// An id written into a path encoded, as the server's own tests write theirs.
    static func pathComponent(_ id: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return id.addingPercentEncoding(withAllowedCharacters: allowed) ?? id
    }
}

/// The proofs the inbox answers need (`src/web/client-api/inbox.ts`): approving a draft sends
/// something outside the box, editing it sends other words, saving a secret plants a value.
public enum InboxStepUp {
    /// - Parameters:
    ///   - words: for `edit`, the words to send instead; for `save`, the secret's value. Required
    ///     for both: without them nothing is unlocked and `invalidChallenge("words")` is thrown.
    public static func proof(
        for action: InboxAction,
        deviceId: String,
        itemId: String,
        words: String? = nil,
        signer: any StepUpSigning,
        localizedReason: String
    ) async throws -> StepUpProof {
        let challenge: StepUpChallenge
        switch action {
        case .approve:
            challenge = try StepUpChallenge.draftApproval(deviceId: deviceId, itemId: itemId)
        case .edit:
            // Without the words there is nothing to stand for: a proof over the digest of "" would
            // be refused by the server, after the person unlocked the key for it.
            guard let words else { throw StepUpError.invalidChallenge("words") }
            challenge = try StepUpChallenge.draftEdit(deviceId: deviceId, itemId: itemId, words: words)
        case .save:
            guard let words else { throw StepUpError.invalidChallenge("words") }
            challenge = try StepUpChallenge.secret(deviceId: deviceId, itemId: itemId, value: words)
        default:
            throw StepUpError.invalidChallenge("action")
        }
        return try await signer.sign(challenge, localizedReason: localizedReason)
    }
}
