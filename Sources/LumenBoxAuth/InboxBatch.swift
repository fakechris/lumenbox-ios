import Foundation
import LumenBoxContract

/// Which approvals may be allowed together with others, and how they are named
/// (`POST /api/v1/inbox/allow`; `INV-2997`).
public enum InboxBatch {
    /// The most one request names: the contract takes no more, and no id twice.
    public static let mostAtOnce = 50

    /// Whether an approval may be allowed together with others, as far as this phone can see. The
    /// server checks each one on its own; what it will refuse is left out here, so that a batch is
    /// not made of refusals — an approval, which offers `allow` where it stands, that needs no
    /// step-up (one that does is allowed on its own), listed with the fingerprint the request
    /// names back.
    public static func eligible(_ item: InboxItem) -> Bool {
        guard case .known(.approval) = item.kind, let approval = item.approval else { return false }
        return item.allows(.allow) && !item.stepUpRequired && approval.fingerprint != nil
    }

    /// The requests to make of the items given: those that may go together, each once, in the
    /// order given, `mostAtOnce` at a time.
    public static func groups(of items: [InboxItem]) -> [[InboxItem]] {
        var seen: Set<String> = []
        let going = items.filter { eligible($0) && seen.insert($0.id).inserted }
        return stride(from: 0, to: going.count, by: mostAtOnce).map { Array(going[$0 ..< min($0 + mostAtOnce, going.count)]) }
    }

    /// The items given that no request names, each once: not ones that may go together.
    public static func leftOut(_ items: [InboxItem]) -> [InboxItem] {
        let going = Set(groups(of: items).flatMap { $0.map(\.id) })
        var seen: Set<String> = []
        return items.filter { !going.contains($0.id) && seen.insert($0.id).inserted }
    }
}

/// What became of allowing several at once (`InboxFlow.allowTogether`).
public struct InboxBatchReport: Equatable, Sendable {
    /// Why one of them was refused: nothing was done to it, and it waits as it did.
    public enum Refusal: Equatable, Sendable {
        /// Answered already, no such item, or not this phone's to see.
        case notFound
        /// It needs a step-up: allow it on its own.
        case stepUpRequired
        /// The action is not the one the person was shown.
        case changed
        case alwaysRefused
        case scopeInvalid
        /// A reason this app was not built with.
        case other

        init(wire: String?) {
            switch wire {
            case "not-found": self = .notFound
            case "step-up-required": self = .stepUpRequired
            case "changed": self = .changed
            case "always-refused": self = .alwaysRefused
            case "scope-invalid": self = .scopeInvalid
            default: self = .other
            }
        }

        /// The contract's own name for it.
        public var wire: String {
            switch self {
            case .notFound: "not-found"
            case .stepUpRequired: "step-up-required"
            case .changed: "changed"
            case .alwaysRefused: "always-refused"
            case .scopeInvalid: "scope-invalid"
            case .other: "other"
            }
        }
    }

    public struct Refused: Equatable, Sendable {
        public let id: String
        public let reason: Refusal

        public init(id: String, reason: Refusal) {
            self.id = id
            self.reason = reason
        }
    }

    /// The approvals the server allowed, in the order named: answered on this phone.
    public var allowed: [String] = []
    /// The approvals the server refused, each with why: they wait as they did.
    public var refused: [Refused] = []
    /// The items no request named, as they may not go together.
    public var leftOut: [InboxItem] = []
    /// Why a request did not go through, when one did not: the approvals it named, and those
    /// behind it, wait as they did. Nothing is queued.
    public var problem: InboxFlow.Problem?

    public init(leftOut: [InboxItem] = []) {
        self.leftOut = leftOut
    }

    /// Whether anything came of it that is worth saying.
    public var happened: Bool { !allowed.isEmpty || !refused.isEmpty || problem != nil }
}
