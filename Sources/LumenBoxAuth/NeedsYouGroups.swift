import Foundation
import LumenBoxContract

/// The sections the `Needs you` list is read in (`INV-2700`). The Mac's page groups what waits
/// this way (`src/web/next-logic-ui.ts`, `nextInboxGroupOf`; the names are `ui.next.group.*`), and
/// the phone reads it in the same five, under the same full names.
public enum NeedsYouGroup: String, CaseIterable, Sendable, Equatable {
    /// A question waits for the person's own words.
    case answer
    /// Something leaves the box or touches authority, and waits to be let.
    case approve
    /// Handed in, waiting for the person to look at it.
    case review
    /// Waiting on something it cannot get past.
    case stuck
    case other

    /// The order the groups are read in — the Mac page's.
    public static let order: [NeedsYouGroup] = [.answer, .approve, .review, .stuck, .other]

    /// The group an item waits in. Something only to know — no decision asked of the person — is
    /// among the other things to handle, whatever its kind.
    public static func of(_ item: InboxItem) -> NeedsYouGroup {
        guard item.decision else { return .other }
        return ofKind(item.kind.rawValue)
    }

    /// By the kind's name as it came: a kind the Mac knows and this app was not built with stands
    /// where the Mac puts it, and so does one neither knows — with the other things to handle.
    public static func ofKind(_ raw: String) -> NeedsYouGroup {
        switch raw {
        case "question", "unanswered": .answer
        case "approval", "outbox", "close-proposal", "reauthorize": .approve
        case "review": .review
        case "paused", "undeliverable", "exception", "spend-limit", "provider-resting", "routine-paused", "boundary-probe": .stuck
        default: .other
        }
    }

    /// The rows in their groups, the groups in the order they are read in and each row where the
    /// list had it. A group with nothing in it is left out.
    public static func grouped<Row>(_ rows: [Row], item: (Row) -> InboxItem) -> [(group: NeedsYouGroup, rows: [Row])] {
        let byGroup = Dictionary(grouping: rows) { of(item($0)) }
        return order.compactMap { group in
            guard let rows = byGroup[group], !rows.isEmpty else { return nil }
            return (group, rows)
        }
    }
}

/// What an item asks of the person: the first words of its row (`INV-2700`). What they are is the
/// app's to say; which they are is the kind's.
public enum NeedsYouAsking: Equatable, Sendable {
    case confirm, confirmSending, answer, provide, decideWhetherToEnd, accept
    case nudgedTwice, authorizeAgain, look, resume, failed, undeliverable, nobodyAnswered
    case verify, verifyOrgKnowledge

    /// By the kind; nil for a kind this app was not built with, whose row says what the item's own
    /// title and detail say and nothing of this app's.
    public static func of(_ kind: OpenEnum<InboxItem.Kind>) -> NeedsYouAsking? {
        switch kind {
        case .known(.approval): .confirm
        case .known(.outbox): .confirmSending
        case .known(.question): .answer
        case .known(.secret): .provide
        case .known(.closeProposal): .decideWhetherToEnd
        case .known(.review): .accept
        case .known(.nudged): .nudgedTwice
        case .known(.reauthorize): .authorizeAgain
        case .known(.flagged): .look
        case .known(.paused), .known(.routinePaused): .resume
        case .known(.exception): .failed
        case .known(.undeliverable): .undeliverable
        case .known(.unanswered): .nobodyAnswered
        case .known(.verification): .verify
        case .known(.orgKnowledge): .verifyOrgKnowledge
        case .other: nil
        }
    }
}

/// Where a row of the `Needs you` list goes when tapped (`INV-2700`). Where the item is settled is
/// decided by what it is with — never a place written in for its kind.
public enum NeedsYouOpening: Equatable, Sendable {
    /// The conversation whose dock holds the item: it finds and opens it.
    case conversation(String)
    /// The task's page.
    case task(String)
    /// With neither: answered where it lies, in its row.
    case here

    public static func of(_ item: InboxItem, in conversations: [Conversation]) -> NeedsYouOpening {
        // The conversation its answer goes into, or the agent's own.
        if let conversation = NeedDock.conversation(for: item, in: conversations) {
            return .conversation(conversation.id)
        }
        // About a task, and no conversation on this phone to stand in.
        if let workId = item.workId {
            return .task(workId)
        }
        return .here
    }
}

/// The tasks of an installation as the `Tasks` segment lists them (`INV-2700`): what the person
/// owes first of all, or everything. The state is the contract's six — `open`, `doing`, `blocked`,
/// `review`, `done`, `dropped` — and what is owed is `waitsOnMe`; the page's stage, which reads
/// the two together, is not worked out here.
public enum TaskList {
    public enum Scope: Equatable, Sendable {
        /// Only what the person owes something on now.
        case owesMe
        case all
    }

    /// The work shown for a scope, by an agent when one is named, in the order read — most
    /// recently changed first.
    public static func shown(_ work: [Work], scope: Scope, agentId: String? = nil) -> [Work] {
        work.filter { piece in
            (scope == .all || piece.waitsOnMe) && (agentId == nil || piece.agentId == agentId)
        }
    }
}

public extension WorkState {
    /// Nothing is owed on it any more: the two states a task ends in.
    var isFinished: Bool {
        self == .done || self == .dropped
    }
}

/// A piece of work and what was made for it (`INV-2700`): the breakdown a task's page shows.
public enum WorkTree {
    public struct Node: Equatable, Sendable, Identifiable {
        public let work: Work
        public let children: [Node]
        public var id: String { work.id }
    }

    /// The tree a top-level piece of work made: each under the work it was made for (`parentId`),
    /// in the order read. One whose parent is not among them — or that has none, or names itself,
    /// and is not the root — stands under the root. So does a ring of records that does not pass
    /// through the root: one member of the ring is let loose of its parent to stand under it, and
    /// the rest of the ring, and what hung from it, is reached from there. Every piece stands in
    /// the tree once, and the tree ends.
    public static func of(root: Work, family: [Work]) -> Node {
        var under: [String: [Work]] = [:]
        let byId = Dictionary(family.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let placed = Set(byId.keys).union([root.id])
        func parent(_ work: Work) -> String {
            let named = work.parentId == work.id ? nil : work.parentId
            return named.flatMap { placed.contains($0) ? $0 : nil } ?? root.id
        }
        for work in family where work.id != root.id {
            under[parent(work), default: []].append(work)
        }
        var seen: Set<String> = []
        reach(root, under: under, seen: &seen)
        // What the root cannot reach hangs from a ring of parents. Walking up from it, the first
        // place reached twice is on the ring: that one is let loose of its parent to stand under
        // the root, and everything that hung from the ring is reached from it, where it hung.
        for work in family where work.id != root.id && !seen.contains(work.id) {
            var path: [String] = []
            var at = work.id
            while !path.contains(at), let here = byId[at], at != root.id {
                path.append(at)
                at = parent(here)
            }
            guard let loose = byId[at], at != root.id else { continue }
            under[parent(loose)]?.removeAll { $0.id == at }
            under[root.id, default: []].append(loose)
            reach(root, under: under, seen: &seen)
        }
        return node(root, under: under, seen: [root.id])
    }

    /// Whether a task's page is the tree's own top — the top-level task the rest was made for.
    public static func isTheTop(_ page: Work, of tree: Node) -> Bool {
        page.id == tree.work.id
    }

    /// The first rows a task's page shows under what was made for it (`WorkTreeRows`). The page
    /// is the top-level task's own: what was made for it, its children — the task itself is the
    /// page. The page is a subtask's: the top-level task stands first, all under it — the subtask,
    /// its siblings and the tasks between it and the top, which is the way back up.
    public static func shown(on page: Work, tree: Node) -> [Node] {
        isTheTop(page, of: tree) ? tree.children : [tree]
    }

    private static func reach(_ work: Work, under: [String: [Work]], seen: inout Set<String>) {
        for child in under[work.id] ?? [] where !seen.contains(child.id) {
            seen.insert(child.id)
            reach(child, under: under, seen: &seen)
        }
    }

    private static func node(_ work: Work, under: [String: [Work]], seen: Set<String>) -> Node {
        let children = (under[work.id] ?? []).filter { !seen.contains($0.id) }
        return Node(work: work, children: children.map { node($0, under: under, seen: seen.union([$0.id])) })
    }
}
