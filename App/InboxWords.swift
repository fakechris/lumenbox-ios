import LumenBoxAuth
import LumenBoxContract
import SwiftUI

struct ApprovalReceiptLine: View {
    let status: InboxFlow.ApprovalStatus
    let installation: String?

    private var result: String {
        switch status.result {
        case .pending: String(localized: "Awaiting confirmation")
        case .allowed: InboxWords.outcome("allowed")
        case .denied: InboxWords.outcome("denied")
        case .unknown: String(localized: "Outcome unavailable")
        }
    }

    var body: some View {
        let item = status.item
        let parts = [result, status.by.map(InboxWords.who), installation, item.agentName ?? item.agentId, item.title]
        Label(parts.compactMap { $0 }.joined(separator: " · "),
              systemImage: status.result == .pending ? "clock" : "doc.text")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("approval.receipt")
    }
}

/// What the app calls a kind of what waits, what became of it, who did it and from where, and why
/// the server did not allow one of several (`INV-2997`), in the person's language. The contract's
/// words (`InboxReceipt.outcome`, `by.kind`, `by.door`) are the server's; one this app was not
/// built with comes as it came.
enum InboxWords {
    /// The kinds a list is chosen by: the contract's own, in its order.
    static let kinds: [InboxItem.Kind] = [
        .approval, .outbox, .question, .secret, .closeProposal, .review, .reauthorize, .flagged, .nudged,
        .paused, .routinePaused, .exception, .undeliverable, .unanswered, .verification, .orgKnowledge,
    ]

    /// A kind of what waits, as a list offers it to choose by.
    static func kind(_ kind: OpenEnum<InboxItem.Kind>) -> String {
        switch kind {
        case .known(.approval): String(localized: "An approval")
        case .known(.outbox): String(localized: "A message to send")
        case .known(.question): String(localized: "A question")
        case .known(.secret): String(localized: "A secret to provide")
        case .known(.closeProposal): String(localized: "A decision to finish")
        case .known(.review): String(localized: "A result to review")
        case .known(.reauthorize): String(localized: "Signing in again")
        case .known(.flagged): String(localized: "Flagged")
        case .known(.nudged): String(localized: "Nudged")
        case .known(.paused): String(localized: "Paused")
        case .known(.routinePaused): String(localized: "A paused routine")
        case .known(.exception): String(localized: "An exception")
        case .known(.undeliverable): String(localized: "Not delivered")
        case .known(.unanswered): String(localized: "Unanswered")
        case .known(.verification): String(localized: "To verify")
        case .known(.orgKnowledge): String(localized: "The organisation's knowledge")
        case .other(let raw): raw
        }
    }

    /// A kind by the contract's name for it.
    static func kind(_ raw: String) -> String {
        InboxItem.Kind(rawValue: raw).map { kind(.known($0)) } ?? raw
    }

    /// What a receipt is about, by the contract's name for it.
    static func receiptKind(_ raw: String) -> String {
        switch raw {
        case "approval": kind(.known(.approval))
        case "question": kind(.known(.question))
        case "review": kind(.known(.review))
        default: raw
        }
    }

    /// What became of what waited.
    static func outcome(_ outcome: String) -> String {
        switch outcome {
        case "allowed": String(localized: "Allowed")
        case "denied": String(localized: "Refused")
        case "answered": String(localized: "Answered")
        case "done": String(localized: "Counted as done")
        case "stopped": String(localized: "Stopped")
        case "returned": String(localized: "Sent back")
        case "closed": String(localized: "Closed")
        case "lapsed": String(localized: "Timed out")
        case "expired": String(localized: "Expired")
        case "withdrawn": String(localized: "Withdrawn")
        default: outcome
        }
    }

    /// For how long an approval was allowed, as its receipt says.
    static func term(_ decision: String) -> String? {
        switch decision {
        case "once": String(localized: "once")
        case "session": String(localized: "for this session")
        default: nil
        }
    }

    /// Who did it: the person on this phone, somebody named, an agent, or the sandbox itself.
    static func who(_ by: InboxReceiptBy) -> String {
        switch by.kind {
        case "person": by.you == true ? String(localized: "you") : (by.name ?? String(localized: "somebody"))
        case "agent": by.name ?? String(localized: "an agent")
        case "host": String(localized: "the sandbox")
        default: by.name ?? by.kind
        }
    }

    /// From where.
    static func door(_ door: String) -> String? {
        switch door {
        case "web": String(localized: "the web")
        // Any phone signed in, not only this one (`deviceId` says which).
        case "phone": String(localized: "a phone")
        case "app": String(localized: "the app")
        case "feishu": "Feishu"
        case "dingtalk": "DingTalk"
        case "telegram": "Telegram"
        case "chat": String(localized: "chat")
        case "host": String(localized: "the sandbox")
        default: nil
        }
    }

    /// Why the server did not allow one of several: nothing was done to it, and it waits as it did.
    static func refusal(_ refusal: InboxBatchReport.Refusal) -> String {
        switch refusal {
        case .notFound: String(localized: "It is gone, or is not yours to answer.")
        case .stepUpRequired: String(localized: "It needs you to confirm it is you. Allow it on its own.")
        case .changed: String(localized: "It changed since it was listed. Look at it again.")
        case .alwaysRefused: String(localized: "You said to always refuse this.")
        case .scopeInvalid: String(localized: "It is not allowed for as long as was asked.")
        case .other: String(localized: "The server would not allow it.")
        }
    }

    static func when(_ iso: String) -> String {
        guard let date = APITime.parse(iso) else { return iso }
        return date.formatted(.relative(presentation: .named))
    }
}
