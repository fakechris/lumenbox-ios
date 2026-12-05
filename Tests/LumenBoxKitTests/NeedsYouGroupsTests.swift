import Foundation
import LumenBoxAuth
import LumenBoxContract
import Testing

/// What waits as the `Needs you` list reads it (`INV-2700`): in the Mac's five groups, each asking
/// in words of its kind, each row going where its item is settled, with buttons from the item's own
/// actions. And the tasks: what is owed, and the tree a task made.
@Suite("What waits, grouped as the Mac groups it", .timeLimit(.minutes(1)))
struct NeedsYouGroupsTests {
    private static let kinds: [(InboxItem.Kind, NeedsYouGroup, NeedsYouAsking?)] = [
        (.approval, .approve, .confirm),
        (.outbox, .approve, .confirmSending),
        (.question, .answer, .answer),
        (.secret, .other, .provide),
        (.closeProposal, .approve, .decideWhetherToEnd),
        (.review, .review, .accept),
        (.reauthorize, .approve, .authorizeAgain),
        (.flagged, .other, .look),
        (.nudged, .other, .nudgedTwice),
        (.paused, .stuck, .resume),
        (.routinePaused, .stuck, .resume),
        (.exception, .stuck, .failed),
        (.undeliverable, .stuck, .undeliverable),
        (.unanswered, .answer, .nobodyAnswered),
        (.verification, .other, .verify),
        (.orgKnowledge, .other, .verifyOrgKnowledge),
    ]

    @Test func everyKindHasItsGroupAsTheMacGroupsIt() {
        #expect(Self.kinds.count == 16)
        for (kind, group, _) in Self.kinds {
            #expect(NeedsYouGroup.of(Self.item(kind)) == group, "\(kind.rawValue)")
        }
        // Kinds the Mac knows and this app was not built with stand where the Mac puts them.
        #expect(NeedsYouGroup.ofKind("spend-limit") == .stuck)
        #expect(NeedsYouGroup.ofKind("provider-resting") == .stuck)
        #expect(NeedsYouGroup.ofKind("boundary-probe") == .stuck)
    }

    @Test func aKindNobodyKnowsIsAmongTheOtherThingsAndSaysWhatItHas() {
        let item = Self.item(.other("new-kind"), title: "A title", detail: "What it is about")
        #expect(NeedsYouGroup.of(item) == .other)
        #expect(NeedsYouAsking.of(item.kind) == nil)
        #expect(NeedDock.offers(of: item) == [], "answered only with what it offers, and an unknown kind offers nothing")
    }

    @Test func somethingOnlyToKnowIsAmongTheOtherThings() {
        // Whatever its kind: a question only to know is not a question waited on.
        #expect(NeedsYouGroup.of(Self.item(.question, decision: false)) == .other)
        #expect(NeedsYouGroup.of(Self.item(.approval, decision: false)) == .other)
    }

    @Test func groupsAreReadInOrderAndEmptyOnesAreLeftOut() {
        let rows = [
            Self.item(.flagged, id: "flag"),
            Self.item(.approval, id: "ap-1"),
            Self.item(.exception, id: "ex"),
            Self.item(.question, id: "q-2"),
            Self.item(.question, id: "q-1"),
            Self.item(.review, id: "rev"),
        ]
        let grouped = NeedsYouGroup.grouped(rows, item: { $0 })
        #expect(grouped.map(\.group) == [.answer, .approve, .review, .stuck, .other])
        // Each row where the list had it, among its own.
        #expect(grouped.map { $0.rows.map(\.id) } == [["q-2", "q-1"], ["ap-1"], ["rev"], ["ex"], ["flag"]])
        #expect(NeedsYouGroup.grouped([], item: { $0 }).isEmpty)
    }

    @Test func everyKindAsksInWordsOfItsOwn() {
        for (kind, _, asking) in Self.kinds {
            #expect(NeedsYouAsking.of(.known(kind)) == asking, "\(kind.rawValue)")
        }
        // Fifteen ways of asking: the two paused kinds ask the same.
        #expect(Set(Self.kinds.map(\.2)).count == 15)
    }

    @Test func aRowGoesToTheConversationWhoseDockHoldsTheItem() {
        let main = Self.conversation("main-1", agent: "a-1", kind: .main)
        let named = Self.conversation("chat-1", agent: "a-1", kind: .chat)

        // The one its answer goes into.
        #expect(NeedsYouOpening.of(Self.item(.question, agentId: "a-1", conversationId: "chat-1"), in: [main, named]) == .conversation("chat-1"))
        // Only the agent: the agent's own.
        #expect(NeedsYouOpening.of(Self.item(.question, agentId: "a-1"), in: [main, named]) == .conversation("main-1"))
        // With a task as well: the conversation still holds it.
        #expect(NeedsYouOpening.of(Self.item(.question, agentId: "a-1", workId: "w-1"), in: [main]) == .conversation("main-1"))
    }

    @Test func aRowAboutATaskWithNoConversationGoesToTheTask() {
        // The agent's conversation is not on this phone.
        #expect(NeedsYouOpening.of(Self.item(.review, agentId: "a-2", workId: "w-1"), in: []) == .task("w-1"))
        #expect(NeedsYouOpening.of(Self.item(.review, workId: "w-1"), in: []) == .task("w-1"))
    }

    @Test func aRowWithNeitherIsAnsweredWhereItLies() {
        #expect(NeedsYouOpening.of(Self.item(.orgKnowledge), in: []) == .here)
        // A conversation named that this phone does not have, and nothing else to go by.
        #expect(NeedsYouOpening.of(Self.item(.question, conversationId: "elsewhere"), in: []) == .here)
        // The agent's own conversation is not among them — a chat's never stands in.
        let chat = Self.conversation("chat-1", agent: "a-1", kind: .chat)
        #expect(NeedsYouOpening.of(Self.item(.question, agentId: "a-1"), in: [chat]) == .here)
    }

    @Test func buttonsComeFromTheActionsAndFromNothingElse() {
        // Every action the contract names, in the order the item lists them.
        let all = InboxItem(
            id: "i", kind: .known(.approval), title: "T", detail: "D", decision: true,
            actions: [.known(.allow), .known(.deny), .known(.answer), .known(.approve), .known(.edit), .known(.reject),
                      .known(.save), .known(.dismiss), .known(.done), .known(.keepOpen), .known(.putOff), .known(.stop)],
            stepUpRequired: false,
            approval: InboxApproval(id: "ap", description: "rm -rf", scopes: [.known(.once), .known(.session)], requestedAt: "2026-12-04T10:00:00Z"),
            question: InboxQuestion(options: ["Yes", "No"], fallback: nil)
        )
        #expect(NeedsYouGroup.of(all) == .approve)
        #expect(NeedDock.offers(of: all) == [
            .allow(.once), .allow(.session), .refuse, .option("Yes"), .option("No"), .answer, .send, .edit, .reject,
            .provide, .dismiss, .decide(.done), .decide(.keepOpen), .decide(.putOff), .decide(.stop),
        ])

        // Nothing offered: nothing to press, whatever the kind.
        for (kind, _, _) in Self.kinds {
            #expect(NeedDock.offers(of: Self.item(kind)) == [], "\(kind.rawValue)")
        }
        // Only "open on the page": on a phone that is the card itself, which offers nothing.
        #expect(NeedDock.offers(of: Self.item(.paused, actions: [.known(.openOnPage)])) == [])
        // A scope this app was not built with is not a button.
        let strange = Self.item(.approval, actions: [.known(.allow)], approval: InboxApproval(
            id: "ap", description: "d", scopes: [.other("always")], requestedAt: "2026-12-04T10:00:00Z"
        ))
        #expect(NeedDock.offers(of: strange) == [])
    }

    @Test func buttonsFollowTheActionsOfAKindNotTheKindItself() {
        // The same kind, with other actions, has other buttons; a kind given another's actions has its buttons.
        #expect(NeedDock.offers(of: Self.item(.review, actions: [.known(.done), .known(.keepOpen)])) == [.decide(.done), .decide(.keepOpen)])
        #expect(NeedDock.offers(of: Self.item(.flagged, actions: [.known(.deny)])) == [.refuse])
        #expect(NeedDock.offers(of: Self.item(.review)) == [])
    }

    @Test func tasksAreShownByWhatIsOwedAndByAgent() {
        let states: [WorkState] = [.open, .doing, .blocked, .review, .done, .dropped]
        var all: [Work] = []
        for (at, state) in states.enumerated() {
            all.append(Self.work("w-\(at)", state: state, owes: at % 2 == 0, agent: at < 3 ? "a-1" : "a-2"))
        }
        // What the person owes, in any state but the two nothing is owed in.
        #expect(TaskList.shown(all, scope: .owesMe).map(\.id) == ["w-0", "w-2", "w-4"])
        #expect(TaskList.shown(all, scope: .all).map(\.id) == ["w-0", "w-1", "w-2", "w-3", "w-4", "w-5"], "in the order read")
        #expect(TaskList.shown(all, scope: .owesMe, agentId: "a-2").map(\.id) == ["w-4"])
        #expect(TaskList.shown(all, scope: .all, agentId: "a-1").map(\.id) == ["w-0", "w-1", "w-2"])
        // The six states, and which two are an end.
        #expect(states.filter(\.isFinished) == [.done, .dropped])
        #expect(Set(all.filter { TaskList.shown([$0], scope: .owesMe).count == 1 }.map(\.id)) == ["w-0", "w-2", "w-4"])
    }

    @Test func aTreeStandsUnderTheWorkThatMadeIt() {
        let root = Self.work("top", parent: nil, top: "top")
        let family = [
            Self.work("c-1", parent: "top", top: "top"),
            Self.work("g-1", parent: "c-1", top: "top"),
            Self.work("c-2", parent: "top", top: "top"),
            Self.work("lost", parent: "gone", top: "top"),
            Self.work("loose", parent: nil, top: "top"),
            Self.work("itself", parent: "itself", top: "top"),
            Self.work("top", parent: nil, top: "top"),
        ]
        let tree = WorkTree.of(root: root, family: family)
        #expect(tree.id == "top")
        #expect(tree.children.map(\.id) == ["c-1", "c-2", "lost", "loose", "itself"])
        #expect(tree.children.first?.children.map(\.id) == ["g-1"])
        #expect(tree.children.map(\.children.count) == [1, 0, 0, 0, 0])
    }

    @Test func aRingOfRecordsIsCutWhereItMeetsWhatIsPlaced() {
        // top → c-1 → c-2 → top: the ring closes on the root, which is already placed.
        let root = Self.work("top", parent: "c-2", top: "top")
        let family = [
            Self.work("c-1", parent: "top", top: "top"),
            Self.work("c-2", parent: "c-1", top: "top"),
        ]
        let tree = WorkTree.of(root: root, family: family)
        #expect(tree.children.map(\.id) == ["c-1"])
        #expect(tree.children[0].children.map(\.id) == ["c-2"])
        #expect(tree.children[0].children[0].children.isEmpty)
    }

    @Test func aRingThatDoesNotPassThroughTheRootStandsUnderItOnceEach() {
        let root = Self.work("top", parent: nil, top: "top")
        let family = [
            Self.work("c-1", parent: "c-2", top: "top"),
            Self.work("c-2", parent: "c-1", top: "top"),
        ]
        let tree = WorkTree.of(root: root, family: family)
        // Neither can be reached from the root by record: the first stands under it, the ring from there.
        #expect(tree.children.map(\.id) == ["c-1"])
        #expect(tree.children[0].children.map(\.id) == ["c-2"])
        #expect(tree.children[0].children[0].children.isEmpty)
    }

    @Test func whatHangsFromTheRingStaysWhereItHungAndNothingStandsTwice() {
        let root = Self.work("top", parent: nil, top: "top")
        let c = Self.work("C", parent: "A", top: "top")
        let a = Self.work("A", parent: "B", top: "top")
        let b = Self.work("B", parent: "A", top: "top")
        let tree = WorkTree.of(root: root, family: [c, a, b])
        // Walking up from C: C, A, B, A — A is the first reached twice, and is let loose.
        #expect(tree.children.map(\.id) == ["A"])
        #expect(tree.children[0].children.map(\.id) == ["C", "B"])
        #expect(tree.children[0].children.map(\.children.count) == [0, 0])

        // Something that hung from the ring hangs from it still.
        let d = Self.work("D", parent: "C", top: "top")
        let withHang = WorkTree.of(root: root, family: [d, c, a, b])
        #expect(withHang.children.map(\.id) == ["A"])
        #expect(withHang.children[0].children.first?.children.map(\.id) == ["D"])
        var ids: [String] = []
        func collect(_ node: WorkTree.Node) { ids.append(node.id); node.children.forEach(collect) }
        collect(withHang)
        #expect(ids == ["top", "A", "C", "D", "B"], "each once")
    }

    @Test func aSubtasksPageStandsTheTopLevelTaskFirstAndTheTopsOwnStandsWhatWasMadeForIt() {
        let root = Self.work("top", parent: nil, top: "top")
        let middle = Self.work("c-1", parent: "top", top: "top")
        let leaf = Self.work("g-1", parent: "c-1", top: "top")
        let tree = WorkTree.of(root: root, family: [middle, leaf])
        // The top-level task's own page is that task: what stands there is what was made for it.
        #expect(WorkTree.isTheTop(root, of: tree))
        #expect(WorkTree.shown(on: root, tree: tree).map(\.id) == ["c-1"])
        // A subtask's page, however deep it sits: the top-level task stands first — the whole
        // tree, with the way back up to it.
        #expect(!WorkTree.isTheTop(middle, of: tree))
        #expect(WorkTree.shown(on: middle, tree: tree).map(\.id) == ["top"])
        #expect(WorkTree.shown(on: leaf, tree: tree).map(\.id) == ["top"])
    }

    // MARK: -

    private static func item(
        _ kind: InboxItem.Kind,
        id: String = "i-\(UUID().uuidString)",
        title: String = "Title",
        detail: String = "Detail",
        agentId: String? = nil,
        workId: String? = nil,
        conversationId: String? = nil,
        decision: Bool = true,
        actions: [OpenEnum<InboxAction>] = [],
        approval: InboxApproval? = nil,
        question: InboxQuestion? = nil
    ) -> InboxItem {
        InboxItem(
            id: id, kind: .known(kind), title: title, detail: detail, decision: decision, actions: actions,
            stepUpRequired: false, agentId: agentId, workId: workId, conversationId: conversationId,
            approval: approval, question: question
        )
    }

    private static func item(_ kind: OpenEnum<InboxItem.Kind>, title: String, detail: String) -> InboxItem {
        InboxItem(id: "i", kind: kind, title: title, detail: detail, decision: true, actions: [], stepUpRequired: false)
    }

    private static func conversation(_ id: String, agent: String, kind: Conversation.Kind) -> Conversation {
        Conversation(id: id, agentId: agent, agentName: agent, kind: .known(kind), title: agent, running: false, canWrite: true)
    }

    private static func work(
        _ id: String,
        state: WorkState = .doing,
        owes: Bool = false,
        agent: String? = "a-1",
        parent: String? = nil,
        top: String = "self"
    ) -> Work {
        Work(
            id: id, title: id, state: .known(state), topLevelId: top, parentId: parent, agentId: agent, agentName: agent,
            waitsOnMe: owes, waitKind: owes ? .known(.review) : nil, deliverableIds: [],
            createdAt: "2026-12-04T10:00:00Z", updatedAt: "2026-12-04T10:00:00Z"
        )
    }
}
