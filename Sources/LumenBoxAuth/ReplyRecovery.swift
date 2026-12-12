import Foundation
import LumenBoxContract

public enum ReplyDecision: String, Identifiable, Sendable {
    case resend, discard
    public var id: String { rawValue }
}

public extension InboxItem {
    var canPreviewReply: Bool {
        decision && kind == .known(.undeliverable) && !stepUpRequired &&
            actions.contains { $0.rawValue == "read-reply" }
    }

    func permits(_ action: ReplyDecision, preview: InboxReply) -> Bool {
        canPreviewReply && preview.id == id && !preview.recoveryToken.isEmpty &&
            actions.contains { $0.rawValue == action.rawValue + "-reply" } &&
            (action == .resend ? preview.canResend : preview.canDiscard)
    }
}
