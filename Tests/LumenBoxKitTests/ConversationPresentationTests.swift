import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract

/// What the conversation screen is made of (`ConversationPresentation`, `INV-2281`): reasoning and
/// tool steps folded into one capsule each run, a scroll that is never taken from someone reading
/// earlier words, a working indicator that says only what is true of the host, the agent's Markdown
/// as blocks, and a search over all of it.
@Suite("The conversation's texture", .timeLimit(.minutes(2)))
struct ConversationTimelineTests {
    private func message(_ id: String, _ kind: Message.Kind, text: String? = nil, from: String? = nil, aside: Bool? = nil, files: [String]? = nil, steps: [String]? = nil) -> Message {
        Message(id: id, conversationId: "c-1", kind: .known(kind), text: text, from: from, aside: aside, files: files, steps: steps)
    }

    @Test("Consecutive steps, notices, and status lines fold into one capsule")
    func consecutiveProcessFolds() {
        let items = ConversationTimeline.build(from: [
            message("m-1", .steps, steps: ["Reading the notes", "", "Writing the draft"]),
            message("m-2", .notice, text: "A turn started"),
            message("m-3", .status, text: "Halfway"),
            message("m-4", .agent, text: "Here it is."),
            message("m-5", .person, text: "Thanks"),
            message("m-6", .steps, steps: ["Packing up"]),
        ])

        #expect(items.map(\.id) == ["proc:m-1", "msg:m-4", "msg:m-5", "proc:m-6"])
        guard case .processGroup(let first) = items[0], case .processGroup(let last) = items[3] else {
            Issue.record("the steps fold into capsules")
            return
        }
        #expect(first.sourceMessageIDs == ["m-1", "m-2", "m-3"])
        #expect(first.entries.map(\.kind) == [.toolStep, .toolStep, .notice, .status], "an empty step line is not an entry")
        #expect(first.entries.map(\.text) == ["Reading the notes", "Writing the draft", "A turn started", "Halfway"])
        #expect(first.entries.map(\.id) == ["m-1:step:0", "m-1:step:2", "m-2:notice", "m-3:status"])
        #expect(first.stepCount == 2)
        #expect(!first.isActive)
        #expect(first.latestSummary == "Halfway", "the last line said")
        #expect(last.sourceMessageIDs == ["m-6"])
        guard case .message(let answer) = items[1] else {
            Issue.record("the answer stays a message")
            return
        }
        #expect(answer.id == "m-4")
    }

    @Test("A notice's label stands in for its words")
    func noticeLabel() {
        let items = ConversationTimeline.build(from: [
            Message(id: "m-1", conversationId: "c-1", kind: .known(.notice), text: "ignored", label: "Turn 2"),
            message("m-2", .notice, text: "   "),
        ])
        guard case .processGroup(let group) = items[0] else {
            Issue.record("a notice folds into a capsule")
            return
        }
        #expect(group.entries.map(\.text) == ["Turn 2"], "a blank notice is no entry")
    }

    @Test("Reasoning in the agent's words goes into the capsule above the answer, which keeps only what was said")
    func thinkingGoesIntoTheCapsule() {
        let items = ConversationTimeline.build(from: [
            message("m-1", .agent, text: "<think>\nLet me see.\n</think>\n\nThe answer is **four**.", steps: ["Checking"]),
        ])
        #expect(items.map(\.id) == ["proc:m-1", "msg:m-1"])
        guard case .processGroup(let group) = items[0], case .message(let answer) = items[1] else {
            Issue.record("one capsule, then the answer")
            return
        }
        #expect(group.entries.map(\.kind) == [.toolStep, .thinking])
        #expect(group.entries.map(\.text) == ["Checking", "Let me see."])
        #expect(group.thinkingCount == 1)
        #expect(group.latestSummary == "Let me see.")
        #expect(answer.text == "The answer is **four**.", "the reasoning is not in the answer")
        #expect(answer.steps == nil, "nor the steps, which are in the capsule")
        #expect(answer.from == nil)
    }

    @Test("Words that are only reasoning, or only an aside, are the capsule and nothing else")
    func pureReasoningIsOnlyTheCapsule() {
        let reasoning = ConversationTimeline.build(from: [message("m-1", .agent, text: "<think>Only thinking.</think>")])
        #expect(reasoning.map(\.id) == ["proc:m-1"])

        let aside = ConversationTimeline.build(from: [
            message("m-1", .agent, text: "Checking the file.", aside: true),
            message("m-2", .agent, text: "The file.", aside: true, files: ["notes.md"]),
            message("m-3", .agent, text: "Beside the point.", aside: false),
        ])
        #expect(aside.map(\.id) == ["proc:m-1", "msg:m-2", "msg:m-3"], "an aside with files is an answer")
        guard case .processGroup(let group) = aside[0] else {
            Issue.record("the aside folds into a capsule")
            return
        }
        #expect(group.entries.map(\.kind) == [.thinking])
        #expect(group.isActive == false)
    }

    @Test("An answer with nothing to fold stays exactly as it was")
    func plainAnswerIsUntouched() {
        let plain = message("m-1", .agent, text: "Plain words.")
        #expect(ConversationTimeline.build(from: [plain]) == [.message(plain)])
        let teammate = message("m-2", .teammate, text: "From a teammate.", from: "Ada")
        #expect(ConversationTimeline.build(from: [teammate]) == [.message(teammate)])
    }

    @Test("The person's words and the record's cards and questions are never folded")
    func questionsAreNeverFolded() {
        let question = Message(id: "m-2", conversationId: "c-1", kind: .known(.question), question: MessageQuestion(question: "Which?", options: ["A", "B"]))
        let card = Message(id: "m-3", conversationId: "c-1", kind: .known(.card), card: MessageCard(surfaceId: "s-1", a2ui: "{}"))
        let items = ConversationTimeline.build(from: [
            message("m-1", .steps, steps: ["Looking"]), question, card, message("m-4", .person, text: "A"),
        ])
        #expect(items.map(\.id) == ["proc:m-1", "msg:m-2", "msg:m-3", "msg:m-4"])
        #expect(items[1] == .message(question))
        #expect(items[2] == .message(card))
    }

    @Test("A kind the app does not know is shown as it is, and ends the capsule before it")
    func unknownKindIsShown() {
        let unknown = Message(id: "m-2", conversationId: "c-1", kind: .other("mystery"), text: "?")
        let items = ConversationTimeline.build(from: [message("m-1", .steps, steps: ["Looking"]), unknown])
        #expect(items.map(\.id) == ["proc:m-1", "msg:m-2"])
        #expect(items[1] == .message(unknown))
    }

    @Test("Steps recorded on the answer fold into the capsule above it, without reasoning")
    func stepsOnTheAnswer() {
        let items = ConversationTimeline.build(from: [message("m-1", .agent, text: "Done.", steps: ["One", "Two"])])
        #expect(items.map(\.id) == ["proc:m-1", "msg:m-1"])
        guard case .processGroup(let group) = items[0], case .message(let answer) = items[1] else {
            Issue.record("one capsule, then the answer")
            return
        }
        #expect(group.stepCount == 2)
        #expect(answer.text == "Done.")
        #expect(answer.steps == nil)
    }

    @Test("What the person sent and the record does not show yet comes after, in order")
    func echoesComeLast() {
        let items = ConversationTimeline.build(
            from: [message("m-1", .agent, text: "Hello.")],
            echoes: [message("e-1", .person, text: "Hi"), message("e-2", .steps, steps: ["Again"])]
        )
        #expect(items.map(\.id) == ["msg:m-1", "msg:e-1", "proc:e-2"])
    }

    @Test("Empty in, empty out")
    func empty() {
        #expect(ConversationTimeline.build(from: []).isEmpty)
    }

    // MARK: - Reasoning in the text

    @Test("Reasoning is told apart from words, whatever the case of its tags")
    func splitThinking() {
        let plain = ConversationTimeline.splitThinking(from: "Just words, < 5 and > 2.")
        #expect(plain == .init(thoughts: [], visibleText: "Just words, < 5 and > 2.", hasUnclosedThinking: false))

        let both = ConversationTimeline.splitThinking(from: "<THINK>first</THINK>visible one<THINK>second</THINK>\nvisible two\n")
        #expect(both == .init(thoughts: ["first", "second"], visibleText: "visible one\nvisible two", hasUnclosedThinking: false))

        let leading = ConversationTimeline.splitThinking(from: "before<think>mid</think>after")
        #expect(leading == .init(thoughts: ["mid"], visibleText: "beforeafter", hasUnclosedThinking: false))
    }

    @Test("Reasoning still streaming is kept, and marked as not finished")
    func unclosedThinking() {
        let split = ConversationTimeline.splitThinking(from: "<think>still going")
        #expect(split == .init(thoughts: ["still going"], visibleText: "", hasUnclosedThinking: true))

        let empty = ConversationTimeline.splitThinking(from: "<think>   ")
        #expect(empty == .init(thoughts: [], visibleText: "", hasUnclosedThinking: true), "nothing to show yet, but not finished")
    }

    // MARK: - The turn under way

    @Test("While the agent works and has said nothing, the capsule breathes; once it is not working, there is none")
    func liveCapsuleBreathesOnlyWhileWorking() {
        let working = ConversationTimeline.liveProcessGroup(from: ConversationFlow.Live(), isWorking: true)
        #expect(working.visibleText == "")
        #expect(working.group?.isActive == true)
        #expect(working.group?.entries.map(\.kind) == [.thinking])
        #expect(working.group?.entries.map(\.id) == ["live:thinking"])
        #expect(working.group?.entries.map(\.text) == [""])

        let idle = ConversationTimeline.liveProcessGroup(from: ConversationFlow.Live(), isWorking: false)
        #expect(idle.group == nil)
        #expect(idle.visibleText == "")
    }

    @Test("The steps of the turn under way are the capsule, by how they stand, and the words beside them")
    func liveStepsAndWords() {
        var live = ConversationFlow.Live()
        live.text = "Here is what I found."
        live.steps = [
            .init(phrase: "Reading the notes", ended: true, ok: true),
            .init(phrase: "Writing the draft", ended: true, ok: false),
            .init(phrase: "Packing up"),
        ]
        let result = ConversationTimeline.liveProcessGroup(from: live, isWorking: true)
        #expect(result.visibleText == "Here is what I found.")
        #expect(result.group?.id == "live")
        #expect(result.group?.entries == [
            ProcessEntry(id: "live:step:0", kind: .toolStep, text: "Reading the notes", finished: true, ok: true),
            ProcessEntry(id: "live:step:1", kind: .toolStep, text: "Writing the draft", finished: true, ok: false),
            ProcessEntry(id: "live:step:2", kind: .toolStep, text: "Packing up", finished: false, ok: nil),
        ])
        #expect(result.group?.isActive == true)
        #expect(result.group?.latestSummary == "Packing up")
    }

    @Test("Reasoning streaming with the words stays in the capsule until it closes")
    func liveThinking() {
        var live = ConversationFlow.Live()
        live.text = "<think>Let me see.</think>So far"
        let closed = ConversationTimeline.liveProcessGroup(from: live, isWorking: true)
        #expect(closed.visibleText == "So far")
        #expect(closed.group?.entries.map(\.text) == ["Let me see."])
        #expect(closed.group?.isActive == false)

        live.text = "<think>Let me see.</think>So far<think>and again"
        let open = ConversationTimeline.liveProcessGroup(from: live, isWorking: true)
        #expect(open.group?.entries.map(\.text) == ["Let me see.", "and again"])
        #expect(open.group?.entries.map(\.finished) == [true, false], "the open one is still streaming")
        #expect(open.group?.isActive == true)
    }

    // MARK: - The capsule

    @Test("A capsule says whether it is still under way, and summarises its last line on one line")
    func capsuleSummary() {
        let active = ProcessGroup(id: "p", entries: [
            ProcessEntry(id: "a", kind: .toolStep, text: "first", finished: true, ok: true),
            ProcessEntry(id: "b", kind: .toolStep, text: "second\nline\r\nbreak", finished: false),
        ])
        #expect(active.isActive)
        #expect(active.stepCount == 2)
        #expect(active.thinkingCount == 0)
        #expect(active.latestSummary == "second line break")

        let blank = ProcessGroup(id: "p", entries: [ProcessEntry(id: "a", kind: .thinking, text: " \n", finished: true)])
        #expect(blank.latestSummary.isEmpty, "a blank line is no summary")
        #expect(blank.thinkingCount == 1)
    }

    @Test("A timeline item is known by its message or its capsule")
    func itemIDs() {
        let item = ConversationTimelineItem.message(message("m-1", .agent, text: "x"))
        #expect(item.id == "msg:m-1")
        #expect(ConversationTimelineItem.processGroup(ProcessGroup(id: "m-2", entries: [])).id == "proc:m-2")
    }
}

@Suite("The scroll anchor", .timeLimit(.minutes(1)))
@MainActor
struct ConversationScrollAnchorTests {
    @Test("At the bottom, new words follow; up in earlier words they are counted and the scroll is left alone")
    func followOnlyAtTheBottom() {
        let anchor = ConversationScrollAnchor()
        #expect(anchor.isPinnedToBottom)
        #expect(anchor.recordIncomingUpdate(), "at the bottom: follow")
        #expect(anchor.recordIncomingUpdate(count: 3))
        #expect(anchor.unreadUpdateCount == 0, "nothing is unread at the bottom")
        #expect(!anchor.showsJumpToBottom)

        anchor.userScrolledAwayFromBottom()
        #expect(!anchor.isPinnedToBottom)
        #expect(!anchor.recordIncomingUpdate(), "reading earlier words: never pulled away")
        #expect(!anchor.recordIncomingUpdate(count: 3))
        #expect(anchor.unreadUpdateCount == 4)
        #expect(anchor.showsJumpToBottom)
        #expect(!anchor.recordIncomingUpdate(count: 0))
        #expect(anchor.unreadUpdateCount == 5, "an update counts as one at least")
    }

    @Test("Coming back to the bottom, by hand or by the capsule, clears what was unread")
    func returningClearsTheCount() {
        let anchor = ConversationScrollAnchor()
        anchor.userScrolledAwayFromBottom()
        anchor.recordIncomingUpdate(count: 2)
        anchor.userReachedBottom()
        #expect(anchor.isPinnedToBottom)
        #expect(anchor.unreadUpdateCount == 0)
        #expect(!anchor.showsJumpToBottom)

        anchor.userScrolledAwayFromBottom()
        anchor.recordIncomingUpdate()
        #expect(anchor.jumpToBottom())
        #expect(anchor.isPinnedToBottom && anchor.unreadUpdateCount == 0)

        anchor.userScrolledAwayFromBottom()
        anchor.recordIncomingUpdate()
        #expect(anchor.userSentMessage(), "one's own words bring one back to the bottom")
        #expect(anchor.isPinnedToBottom && anchor.unreadUpdateCount == 0)
    }

    @Test("A reset is a fresh anchor")
    func reset() {
        let anchor = ConversationScrollAnchor()
        anchor.userScrolledAwayFromBottom()
        anchor.recordIncomingUpdate(count: 5)
        anchor.reset()
        #expect(anchor.isPinnedToBottom && anchor.unreadUpdateCount == 0 && !anchor.showsJumpToBottom)
    }
}

/// The machine's hold, by hand: each wait is recorded and released when the test says so, and a
/// wait that was cancelled is still released, so the test can prove the cancellation counts.
private final class HeldSleep: @unchecked Sendable {
    private let lock = NSLock()
    private var waits: [CheckedContinuation<Void, any Error>] = []
    private(set) var durations: [TimeInterval] = []

    func sleep(_ duration: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            durations.append(duration)
            waits.append(continuation)
            lock.unlock()
        }
    }

    func releaseAll() {
        lock.lock()
        let pending = waits
        waits = []
        lock.unlock()
        pending.forEach { $0.resume() }
    }
}

@Suite("The honest working indicator", .timeLimit(.minutes(1)))
@MainActor
struct HonestWorkingStateMachineTests {
    @Test("Working only while the host is reachable and a turn runs; out of reach, the banner says so")
    func workingOnlyWhileRunning() {
        let held = HeldSleep()
        let machine = HonestWorkingStateMachine(sleep: { try await held.sleep($0) })
        #expect(machine.phase == .idle)
        #expect(!machine.isWorkingIndicatorVisible && !machine.isOfflineBannerVisible)

        machine.update(isHostReachable: true, isTurnRunning: false)
        #expect(machine.phase == .idle, "reachable with no turn: nothing to say")

        machine.update(isHostReachable: false, isTurnRunning: false)
        #expect(machine.phase == .offline)
        #expect(machine.isOfflineBannerVisible)

        machine.update(isHostReachable: true, isTurnRunning: true)
        #expect(machine.phase == .working)
        #expect(machine.isWorkingIndicatorVisible && !machine.isOfflineBannerVisible)

        machine.stop()
        #expect(machine.phase == .idle)
        #expect(held.durations.isEmpty, "nothing was held")
    }

    @Test("A host that drops or sleeps while a turn runs stops the indicator at once, with no hold")
    func offlineAtOnce() {
        let held = HeldSleep()
        let machine = HonestWorkingStateMachine(sleep: { try await held.sleep($0) })
        machine.update(isHostReachable: true, isTurnRunning: true)
        machine.update(isHostReachable: false, isTurnRunning: true)
        #expect(machine.phase == .offline)
        #expect(!machine.isWorkingIndicatorVisible, "no working animation while the host is out of reach")
        #expect(machine.isOfflineBannerVisible)
        #expect(held.durations.isEmpty, "no wind-down from a line that dropped")

        machine.update(isHostReachable: false, isHostSleeping: true, isTurnRunning: true)
        #expect(machine.phase == .sleeping)
        #expect(machine.isOfflineBannerVisible)

        machine.update(isHostReachable: true, isTurnRunning: true)
        #expect(machine.phase == .working, "back on the line, the turn still runs")
        #expect(!machine.isOfflineBannerVisible)

        machine.update(isHostReachable: true, isTurnRunning: false)
        #expect(machine.phase == .settling)
    }

    @Test("A turn that ends while the host is reachable holds 2.5 seconds, then settles")
    func holdsThenSettles() async throws {
        let held = HeldSleep()
        let machine = HonestWorkingStateMachine(sleep: { try await held.sleep($0) })
        machine.update(isHostReachable: true, isTurnRunning: true)
        machine.update(isHostReachable: true, isTurnRunning: false)
        #expect(machine.phase == .settling)
        #expect(machine.isWorkingIndicatorVisible, "the wind-down is still shown")
        #expect(!machine.isOfflineBannerVisible)
        try await holdStarted(held)
        #expect(held.durations == [HonestWorkingStateMachine.defaultHoldDuration])
        #expect(HonestWorkingStateMachine.defaultHoldDuration == 2.5)
        #expect(machine.phase == .settling, "until the hold is over")

        held.releaseAll()
        await settle()
        #expect(machine.phase == .idle)
        #expect(!machine.isWorkingIndicatorVisible)
    }

    @Test("The hold is cancelled when the host drops, and its end changes nothing after that")
    func droppedHoldChangesNothing() async throws {
        let held = HeldSleep()
        let machine = HonestWorkingStateMachine(sleep: { try await held.sleep($0) })
        machine.update(isHostReachable: true, isTurnRunning: true)
        machine.update(isHostReachable: true, isTurnRunning: false)
        #expect(machine.phase == .settling)
        try await holdStarted(held)

        machine.update(isHostReachable: false, isTurnRunning: false)
        #expect(machine.phase == .offline)
        // Released late, as a cancelled sleep that already returned would be.
        held.releaseAll()
        await settle()
        #expect(machine.phase == .offline, "a hold that was cancelled does not settle to idle")
        #expect(machine.isOfflineBannerVisible)
    }

    @Test("A turn that starts again during the hold goes back to working, and its hold begins anew")
    func workingAgainDuringHold() async throws {
        let held = HeldSleep()
        let machine = HonestWorkingStateMachine(sleep: { try await held.sleep($0) })
        machine.update(isHostReachable: true, isTurnRunning: true)
        machine.update(isHostReachable: true, isTurnRunning: false)
        try await holdStarted(held)
        machine.update(isHostReachable: true, isTurnRunning: true)
        #expect(machine.phase == .working)

        // The first hold is released late: it must not settle the machine out of its new turn.
        held.releaseAll()
        await settle()
        #expect(machine.phase == .working)

        machine.update(isHostReachable: true, isTurnRunning: false)
        #expect(machine.phase == .settling)
        try await holdStarted(held, count: 2)
        held.releaseAll()
        await settle()
        #expect(machine.phase == .idle)
    }

    @Test("Leaving the screen stops the indicator, and a hold that was under way ends nothing")
    func stopCancelsTheHold() async throws {
        let held = HeldSleep()
        let machine = HonestWorkingStateMachine(sleep: { try await held.sleep($0) })
        machine.update(isHostReachable: true, isTurnRunning: true)
        machine.update(isHostReachable: true, isTurnRunning: false)
        try await holdStarted(held)
        machine.stop()
        #expect(machine.phase == .idle)
        held.releaseAll()
        await settle()
        #expect(machine.phase == .idle)
    }

    @Test("With no hold to give, a turn that ends settles at once")
    func noHold() {
        let machine = HonestWorkingStateMachine(holdDuration: 0)
        machine.update(isHostReachable: true, isTurnRunning: true)
        machine.update(isHostReachable: true, isTurnRunning: false)
        #expect(machine.phase == .idle)
    }

    @Test("Told nothing changed, a settling machine keeps settling and an idle one stays idle")
    func repeatedUpdates() {
        let machine = HonestWorkingStateMachine()
        machine.update(isHostReachable: true, isTurnRunning: false)
        #expect(machine.phase == .idle)
        machine.update(isHostReachable: true, isTurnRunning: false)
        #expect(machine.phase == .idle)
        machine.update(isHostReachable: false, isTurnRunning: false)
        #expect(machine.phase == .offline)
    }

    /// Runs the main actor until the machine has asked for its `count`th hold.
    private func holdStarted(_ held: HeldSleep, count: Int = 1) async throws {
        try await waitUntil { held.durations.count >= count }
    }

    /// Lets a released hold run out on the main actor.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

@Suite("The agent's Markdown as blocks", .timeLimit(.minutes(1)))
struct MarkdownBlockParserTests {
    @Test("Prose, a fenced block with its language, and prose again")
    func proseAndCode() {
        let blocks = MarkdownBlockParser.parse("Before\n```swift\nlet x = 1\n```\nAfter")
        #expect(blocks == [
            .prose("Before"),
            .code(language: "swift", code: "let x = 1"),
            .prose("After"),
        ])
    }

    @Test("A fence without a language, a fence left open, and one written with spaces around it")
    func fenceShapes() {
        #expect(MarkdownBlockParser.parse("```\nplain\n```") == [.code(language: nil, code: "plain")])
        #expect(MarkdownBlockParser.parse("```  python  \nx = 1") == [.code(language: "python", code: "x = 1")], "open to the end")
        #expect(MarkdownBlockParser.parse("text\n   ```js\nlet a\n   ```\nmore") == [.prose("text"), .code(language: "js", code: "let a"), .prose("more")])
        #expect(MarkdownBlockParser.parse("```txt\n```") == [.code(language: "txt", code: "")])
    }

    @Test("What is inside a fence is not read as Markdown")
    func fenceContentsAreKept() {
        let blocks = MarkdownBlockParser.parse("```\n| a | b |\n|---|---|\n```\n```md\n# not a heading\n```")
        #expect(blocks == [
            .code(language: nil, code: "| a | b |\n|---|---|"),
            .code(language: "md", code: "# not a heading"),
        ])
    }

    @Test("A pipe table with its alignment row, escaped pipes, and rows made even")
    func pipeTable() {
        let text = [
            "Intro line",
            "| Name | Status | Notes |",
            "| :--- | :---: | ---: |",
            "| Build | ok | fast \\| safe |",
            "| Test |",
            "| Ship | late | long note | extra |",
            "After",
        ].joined(separator: "\n")
        #expect(MarkdownBlockParser.parse(text) == [
            .prose("Intro line"),
            .table(headers: ["Name", "Status", "Notes"], rows: [["Build", "ok", "fast | safe"], ["Test", "", ""], ["Ship", "late", "long note"]]),
            .prose("After"),
        ])
    }

    @Test("A table without its pipes at the ends, and one that runs to the end of the text")
    func tableEdges() {
        #expect(MarkdownBlockParser.parse("Name | Status\n--- | ---\nok | fine") == [
            .table(headers: ["Name", "Status"], rows: [["ok", "fine"]]),
        ])
        #expect(MarkdownBlockParser.parse("| a | b |\n|---|---|\n| 1 | 2 |\n\nnot a row") == [
            .table(headers: ["a", "b"], rows: [["1", "2"]]),
            .prose("not a row"),
        ])
    }

    @Test("Pipes without a delimiter row under them are prose")
    func notATable() {
        #expect(MarkdownBlockParser.parse("| a | b |\na | b") == [.prose("| a | b |\na | b")])
        #expect(MarkdownBlockParser.parse("| a | b |\n| - | - |") == [.prose("| a | b |\n| - | - |")], "a delimiter is three dashes at least")
        #expect(MarkdownBlockParser.parse("| a | b | c |\n|---|---|") == [.prose("| a | b | c |\n|---|---|")], "as many as the headers")
        #expect(MarkdownBlockParser.parse("only one\n|---|---|") == [.prose("only one\n|---|---|")])
    }

    @Test("Nothing in, nothing out; whitespace alone is no block")
    func empty() {
        #expect(MarkdownBlockParser.parse("").isEmpty)
        #expect(MarkdownBlockParser.parse("  \n\n ").isEmpty)
    }
}

@Suite("Searching the conversation", .timeLimit(.minutes(1)))
struct ConversationSearchTests {
    private func message(_ id: String, _ kind: Message.Kind, text: String? = nil, from: String? = nil, files: [String]? = nil, steps: [String]? = nil) -> Message {
        Message(id: id, conversationId: "c-1", kind: .known(kind), text: text, from: from, files: files, steps: steps)
    }

    private var items: [ConversationTimelineItem] {
        ConversationTimeline.build(from: [
            message("m-1", .person, text: "Ship the Release notes"),
            message("m-2", .steps, steps: ["Reading the notes.pdf"]),
            message("m-3", .agent, text: "All set.", from: "Ada", files: ["summary.md"]),
            Message(id: "m-4", conversationId: "c-1", kind: .known(.question), question: MessageQuestion(question: "Which one?", options: ["The red one", "The blue"])),
            Message(id: "m-5", conversationId: "c-1", kind: .known(.card), card: MessageCard(surfaceId: "s-1", title: "Approve the deploy", a2ui: "{}")),
        ])
    }

    @Test("A word is found in the person's words, the agent's, the steps, names, files, questions, and cards, whatever its case")
    func findsEverywhere() throws {
        #expect(ConversationSearch.matches(query: "release", in: items) == [.init(itemID: "msg:m-1")])
        #expect(ConversationSearch.matches(query: "ADA", in: items) == [.init(itemID: "msg:m-3")])
        #expect(ConversationSearch.matches(query: "summary.MD", in: items) == [.init(itemID: "msg:m-3")])
        #expect(ConversationSearch.matches(query: " the ", in: items).map(\.itemID) == ["msg:m-1", "proc:m-2", "msg:m-4", "msg:m-5"], "in order, trimmed, in a step, an option, and a card title too")
        #expect(ConversationSearch.matches(query: "notes.pdf", in: items) == [.init(itemID: "proc:m-2", processGroupID: "m-2")], "inside a capsule, which says so")
        #expect(ConversationSearch.matches(query: "Which", in: items) == [.init(itemID: "msg:m-4")])
        #expect(ConversationSearch.matches(query: "deploy", in: items) == [.init(itemID: "msg:m-5")])
    }

    @Test("A card's words and the words on its buttons are searched too")
    func cardContents() throws {
        let a2ui = #"[{"updateComponents":{"surfaceId":"s-1","components":[{"id":"t","component":"Text","text":"The build is ready"},{"id":"b","component":"Button","child":"w","action":{"event":{"name":"ship"}}},{"id":"w","component":"Text","text":"Ship it"}]}}]"#
        let card = Message(id: "m-1", conversationId: "c-1", kind: .known(.card), card: MessageCard(surfaceId: "s-1", a2ui: a2ui))
        #expect(ConversationSearch.matches(query: "ready", in: [.message(card)]) == [.init(itemID: "msg:m-1")], "the card's words")
        #expect(ConversationSearch.matches(query: "ship it", in: [.message(card)]) == [.init(itemID: "msg:m-1")], "a button's words")
        #expect(ConversationSearch.matches(query: "nowhere", in: [.message(card)]).isEmpty)
    }

    @Test("Nothing asked, nothing found; a word that is nowhere is found nowhere")
    func nothing() {
        #expect(ConversationSearch.matches(query: "", in: items).isEmpty)
        #expect(ConversationSearch.matches(query: "   \n", in: items).isEmpty)
        #expect(ConversationSearch.matches(query: "zebra", in: items).isEmpty)
        #expect(ConversationSearch.matches(query: "ship", in: []).isEmpty)
    }

    @Test("The match before or after the current one wraps around")
    func indexWraps() {
        #expect(ConversationSearch.nextIndex(current: nil, count: 3) == 0)
        #expect(ConversationSearch.nextIndex(current: 0, count: 3) == 1)
        #expect(ConversationSearch.nextIndex(current: 2, count: 3) == 0, "the end wraps to the first")
        #expect(ConversationSearch.nextIndex(current: 7, count: 3) == 0, "out of range starts over")
        #expect(ConversationSearch.nextIndex(current: -1, count: 3) == 0)
        #expect(ConversationSearch.nextIndex(current: 0, count: 0) == nil)

        #expect(ConversationSearch.previousIndex(current: nil, count: 3) == 2, "from before the first, back to the last")
        #expect(ConversationSearch.previousIndex(current: 0, count: 3) == 2)
        #expect(ConversationSearch.previousIndex(current: 2, count: 3) == 1)
        #expect(ConversationSearch.previousIndex(current: 7, count: 3) == 2)
        #expect(ConversationSearch.previousIndex(current: nil, count: 0) == nil)
    }
}
