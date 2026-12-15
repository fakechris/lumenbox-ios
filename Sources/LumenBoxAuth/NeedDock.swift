import Foundation
import LumenBoxContract
import Observation

/// What one agent waits on the person for, as its conversation's dock shows it (`INV-2698`): the
/// agent's items in the one order every list of what waits reads (`NeedsYouOrdering`), what may be
/// done with each from its card, and the one line of fact under its title. On the Mac these are one
/// entry above the box a person types in (`next-dock-ui.ts`): what waits must never be where a
/// person has to scroll to look. The views read this and keep a `NeedDockState`; nothing here
/// touches SwiftUI, so all of it runs in `swift test`.
public enum NeedDock {
    /// The agent's items, tightest first. An item with no agent to it has no conversation to stand
    /// in: it is the `Needs you` list's.
    public static func entries(for agentId: String?, of items: [InboxItem]) -> [InboxItem] {
        guard let agentId else { return [] }
        return NeedsYouOrdering.sorted(items.filter { $0.agentId == agentId })
    }

    /// What may be done with an item from its card — each for what the item offers (`actions`),
    /// never by its kind alone. A kind this app was not built with is shown and not answered
    /// (`InboxFlow.act`), so it offers nothing.
    public enum Offer: Equatable, Identifiable, Sendable {
        case allow(ApprovalGrantScope)
        case refuse
        /// One of the question's own answers: one press is one answer.
        case option(String)
        /// Words of the person's own.
        case answer
        /// The draft as it stands.
        case send
        case edit
        case reject
        case provide
        case dismiss
        case decide(WorkDecision.Decision)

        public var id: String {
            switch self {
            case .allow(let scope): "allow:" + scope.rawValue
            case .option(let option): "option:" + option
            case .decide(let decision): "decide:" + decision.rawValue
            case .refuse: "refuse"
            case .answer: "answer"
            case .send: "send"
            case .edit: "edit"
            case .reject: "reject"
            case .provide: "provide"
            case .dismiss: "dismiss"
            }
        }

        /// Answered with words typed for it — a reason, other words, a value: in the card's own
        /// sheet, which takes the keyboard and half the screen (`NeedDockLayout`), never in the
        /// composer under it.
        public var needsWords: Bool {
            switch self {
            case .refuse, .answer, .edit, .reject, .provide: true
            case .allow, .option, .send, .dismiss, .decide: false
            }
        }
    }

    /// What the card offers, in the order the item lists its actions.
    public static func offers(of item: InboxItem) -> [Offer] {
        guard case .known = item.kind else { return [] }
        var offers: [Offer] = []
        for action in item.actions {
            guard case .known(let action) = action else { continue }
            switch action {
            case .allow:
                // Each scope the approval itself offers; `always` does not exist on a phone.
                for scope in item.approval?.scopes ?? [] {
                    if case .known(let scope) = scope { offers.append(.allow(scope)) }
                }
            case .deny: offers.append(.refuse)
            case .answer:
                for option in item.question?.options ?? [] { offers.append(.option(option)) }
                offers.append(.answer)
            case .approve: offers.append(.send)
            case .edit: offers.append(.edit)
            case .reject: offers.append(.reject)
            case .save: offers.append(.provide)
            case .dismiss: offers.append(.dismiss)
            case .done: offers.append(.decide(.done))
            case .keepOpen: offers.append(.decide(.keepOpen))
            case .putOff: offers.append(.decide(.putOff))
            case .stop: offers.append(.decide(.stop))
            // Nothing here: resuming the agent is the Needs you list's (`AgentControlFlow`), never
            // an answer to the item.
            case .resume: break
            // Nothing here: it is opened where it lives, which on a phone is its card.
            case .openOnPage: break
            }
        }
        return offers
    }

    /// One thing worth knowing before answering, from the item's own structured fields: never from
    /// what a model wrote.
    public enum Fact: Equatable, Sendable {
        /// Allowing it asks first that it is the person (`stepUpRequired`).
        case identity
        /// What the action does, in the classes that leave the box or touch authority.
        case tier(InboxApproval.Tier)
        /// When the clock runs out and the default happens.
        case deadline(Date)
    }

    /// `reach`, `spend`, `credential`, `irreversible` and `run-later` leave the box or touch
    /// authority; `observe` and `self` are not worth a line.
    private static let tierWorthALine: Set<InboxApproval.Tier> = [.reach, .spend, .credential, .irreversible, .runLater]

    public static func facts(of item: InboxItem) -> [Fact] {
        var facts: [Fact] = []
        if item.stepUpRequired { facts.append(.identity) }
        if case .known(let tier)? = item.approval?.tier, tierWorthALine.contains(tier) {
            facts.append(.tier(tier))
        }
        if let deadline = item.deadline, let date = APITime.parse(deadline) {
            facts.append(.deadline(date))
        }
        return facts
    }

    /// Whether the server's acknowledgment is of this item's answer: it names what was answered,
    /// which is the item for an answer, the approval for a consent, the work for a decision.
    public static func acknowledges(_ ack: DecisionAck, _ item: InboxItem) -> Bool {
        ack.id == item.id || ack.id == item.approval?.id || ack.id == item.workId
    }

    /// The conversation whose dock an item's card stands in: the one its answer goes into when the
    /// list has it, else the agent's own (`kind: main`); nil when neither is among the
    /// conversations — the item with no agent has no conversation, and is the `Needs you` list's.
    public static func conversation(for item: InboxItem, in conversations: [Conversation]) -> Conversation? {
        if let id = item.conversationId, let named = conversations.first(where: { $0.id == id }) {
            return named
        }
        guard let agentId = item.agentId else { return nil }
        return conversations.first { $0.agentId == agentId && $0.kind == .known(.main) }
    }
}

/// Where the dock stands in one conversation (`INV-2698`), from showing to showing: which of the
/// agent's items is on, whether its card is open, and the answer made from here whose line stands
/// once nothing of this agent waits. Kept by the conversation's view as its state.
@MainActor
@Observable
public final class NeedDockState {
    /// What is on: where it stands among the agent's items, and the item.
    public struct Shown: Equatable, Sendable {
        /// From the first: `0` is the first of them.
        public let at: Int
        public let total: Int
        public let item: InboxItem?

        public init(at: Int, total: Int, item: InboxItem?) {
            self.at = at
            self.total = total
            self.item = item
        }

        /// `1/2`: figures only, the same in every language.
        public var position: String { "\(at + 1)/\(total)" }
    }

    /// An answer made from the card, as the line that stands for it says.
    public struct Receipt: Equatable, Sendable {
        public let item: InboxItem
        public let answer: Answer
        /// When the server said it took it; when it has not yet, when it was made.
        public let at: Date
        /// The server has not said it took it: it waits on this phone to go.
        public let yetToGo: Bool
    }

    /// What an answer made from the card was. The server's word says `allowed` alone — not whether
    /// for this call or for the session — so the card keeps what the person chose.
    public enum Answer: Equatable, Sendable {
        case allowed(ApprovalGrantScope)
        case refused
        case answered
        case sent
        case edited
        case rejected
        case provided
        case dismissed
        case decided(WorkDecision.Decision)
    }

    /// Whether the card is open where it stands. The keyboard may put it away for now
    /// (`NeedDockLayout`): this says whether it is to be open when there is room.
    public private(set) var isOpen = false
    /// The answer whose line stands, while nothing of this agent waits.
    public private(set) var receipt: Receipt?
    /// The item on, by id, while it still waits.
    public private(set) var shownId: String?
    /// Where it stood: the next in line takes its place when it leaves.
    private var place = 0

    public init() {}

    /// Where the dock stands on these: the one paged to while it still waits, else the one in the
    /// place last shown — the next in line, as an answered one leaves — else the first.
    public func standing(_ entries: [InboxItem]) -> Shown {
        let at: Int
        if let shownId, let kept = entries.firstIndex(where: { $0.id == shownId }) {
            at = kept
        } else {
            at = entries.isEmpty ? 0 : min(place, entries.count - 1)
        }
        return Shown(at: at, total: entries.count, item: entries.indices.contains(at) ? entries[at] : nil)
    }

    /// Keeps where the dock stands on these (`standing`). Nothing of this agent waiting any more
    /// puts the card away; something waiting again is a card before a line, never both.
    public func show(_ entries: [InboxItem]) -> Shown {
        let shown = standing(entries)
        place = shown.at
        shownId = shown.item?.id
        if entries.isEmpty {
            isOpen = false
        } else {
            receipt = nil
        }
        return shown
    }

    /// To the one before or after, round either end.
    public func page(_ entries: [InboxItem], by step: Int) {
        let total = entries.count
        guard total > 0 else { return }
        let at = ((standing(entries).at + step) % total + total) % total
        place = at
        shownId = entries[at].id
    }

    public func open() { isOpen = true }

    public func close() { isOpen = false }

    /// To the item a box or a notification named, when it is this agent's: on, and its card open.
    /// Whether it was this agent's.
    public func locate(_ itemId: String, in entries: [InboxItem]) -> Bool {
        guard let at = entries.firstIndex(where: { $0.id == itemId }) else { return false }
        place = at
        shownId = itemId
        isOpen = true
        return true
    }

    /// An answer made from the card went through, or waits on this phone to go: the line says what
    /// was decided, that it was decided here, and when — the server's own time when it said it took
    /// it (`DecisionAck.at`), the phone's while it is still to go. An acknowledgment of anything
    /// else is not this answer's, and says nothing of it.
    public func answered(_ item: InboxItem, as answer: Answer, acknowledgedBy ack: DecisionAck?, now: Date) {
        let own = ack.flatMap { NeedDock.acknowledges($0, item) ? $0 : nil }
        receipt = Receipt(
            item: item,
            answer: answer,
            at: own.flatMap { APITime.parse($0.at) } ?? now,
            yetToGo: own == nil
        )
        isOpen = false
    }
}

/// The height rules of the conversation page (`INV-2698`), as one reading of how things stand.
/// With the keyboard up the words have the room: the dock is one line and the bar of the agent's
/// work at the top is put away. With the keyboard down, an open card has the composer's lines and
/// at most a share of the height on show; a folded one is two lines. An answer typed into a card
/// is typed into the card's own sheet (`NeedDock.Offer.needsWords`), which takes the keyboard
/// itself: a card and the composer never both ask for it.
public enum NeedDockLayout {
    public enum Height: Equatable, Sendable {
        /// Nothing of this agent waits.
        case none
        /// One line: the keyboard is up.
        case line
        /// Two lines: what it is, and the one fact that matters.
        case folded
        /// Opened in place: everything the card holds, inside a share of the height.
        case open
    }

    public struct Layout: Equatable, Sendable {
        public let dock: Height
        /// The bar of the agent's unfinished work is put away while the keyboard is up.
        public let topBarShown: Bool
        /// The composer is one line while the card is open: the room is the card's.
        public let composerOneLine: Bool
    }

    public static let lineAtMost: CGFloat = 44
    public static let foldedAtMost: CGFloat = 72
    public static let openShare: CGFloat = 0.45

    /// - Parameters:
    ///   - waiting: how many of the agent's items wait.
    ///   - opened: whether the person opened the card; the keyboard holds that in place, and does
    ///     not undo it.
    ///   - keyboardUp: whether the keyboard is on screen.
    public static func resolve(waiting: Int, opened: Bool, keyboardUp: Bool) -> Layout {
        // The keyboard's room comes first, whether or not anything waits: the bar at the top goes
        // whatever the dock holds.
        if keyboardUp {
            return Layout(dock: waiting > 0 ? .line : .none, topBarShown: false, composerOneLine: false)
        }
        guard waiting > 0 else {
            return Layout(dock: .none, topBarShown: true, composerOneLine: false)
        }
        return Layout(dock: opened ? .open : .folded, topBarShown: true, composerOneLine: opened)
    }

    /// The most an open card takes of the height on show.
    public static func openAtMost(visibleHeight: CGFloat) -> CGFloat {
        (visibleHeight * openShare).rounded(.down)
    }
}
