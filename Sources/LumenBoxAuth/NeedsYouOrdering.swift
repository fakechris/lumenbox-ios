import Foundation
import LumenBoxContract

/// The one order of what waits on the person (`INV-2697`). The box on the first screen, its
/// tightest three and the `Needs you` list all read an inbox through here, so none of them works
/// the order out on its own and the three can never disagree.
///
/// Approvals and drafts to confirm come first, then questions, then the rest — a notice among them,
/// as the count of what waits has always held everything. Within a level what has a deadline comes
/// before what has none, the sooner first; what is left stands as the server listed it. Raised
/// incidents go ahead of all of these once the contract can tell of one: no kind does today.
public enum NeedsYouOrdering {
    public enum Level: Int, Comparable, Sendable {
        case confirmation
        case question
        case rest

        public static func < (lhs: Level, rhs: Level) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    /// Where an item stands: its level, and its deadline when it has one that can be read.
    public struct Rank: Comparable, Sendable {
        public let level: Level
        public let deadline: Date?

        public static func < (lhs: Rank, rhs: Rank) -> Bool {
            if lhs.level != rhs.level { return lhs.level < rhs.level }
            switch (lhs.deadline, rhs.deadline) {
            case let (left?, right?):
                return left < right
            // What has a deadline stands before what has none.
            case (_?, nil):
                return true
            default:
                return false
            }
        }
    }

    public static func level(of item: InboxItem) -> Level {
        switch item.kind {
        case .known(.approval), .known(.outbox): .confirmation
        case .known(.question): .question
        default: .rest
        }
    }

    public static func rank(of item: InboxItem) -> Rank {
        Rank(level: level(of: item), deadline: item.deadline.flatMap(APITime.parse))
    }

    /// The items in the order; those that stand equal keep the order they came in.
    public static func sorted(_ items: [InboxItem]) -> [InboxItem] {
        items.enumerated().sorted { lhs, rhs in
            let left = rank(of: lhs.element)
            let right = rank(of: rhs.element)
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
    }

    /// The first of them in the order.
    public static func tightest(of items: [InboxItem]) -> InboxItem? {
        sorted(items).first
    }
}
