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
    @Test("Streaming links hide destinations until complete; saved text stays lossless")
    func streamedLinks() {
        let stream = MarkdownBlockParser.Stream()
        let link = "[文档](https://example.org/path_(1)"
        #expect(stream.blocks(for: "Start\n\n" + link, live: true) == [.prose("Start"), .prose("文档")])
        #expect(stream.blocks(for: "Start\n\n" + link + ")", live: true) == [.prose("Start"), .prose(link + ")")])
        #expect(stream.blocks(for: link, live: true) == [.prose("文档")])
        #expect(stream.blocks(for: link, live: false) == [.prose(link)])
        #expect(stream.blocks(for: "`" + link, live: true) == [.prose("`" + link)])
        let code = "``use ` and " + link + "``"
        #expect(stream.blocks(for: code, live: true) == [.prose(code)])
        #expect(stream.blocks(for: code + " " + link, live: true) == [.prose(code + " 文档")])
    }

    @Test("Sealed blocks respect fences, tables and the document-wide expansion limit")
    func streamedBlocks() {
        let stream = MarkdownBlockParser.Stream()
        let code = "~~~swift\nlet a = 1\n\nlet b = 2\n~~~\n\n"
        let table = "|a|b|\n|---|---|\n|1|2|\n\n"
        var text = ""
        for character in code + table { text.append(character); _ = stream.blocks(for: text, live: true) }
        #expect(stream.blocks(for: text, live: false) == MarkdownBlockParser.parse(text))
        let huge = String(repeating: table, count: 1025)
        #expect(stream.blocks(for: huge, live: true) == [.prose(huge)])
    }

    private func message(_ id: String, _ kind: Message.Kind, text: String? = nil, from: String? = nil, aside: Bool? = nil, files: [String]? = nil, steps: [String]? = nil) -> Message {
        Message(id: id, conversationId: "c-1", kind: .known(kind), text: text, from: from, aside: aside, files: files, steps: steps)
    }

    @Test("Folding process steps preserves the source cutoff and every linked side chat")
    func sidechatLinks() throws {
        let data = Data(#"""
        {"id":"m","conversationId":"main","kind":"agent","steps":["lookup"],"text":"Plan A",
         "sidePoint":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","sidechats":[
           {"conversationId":"a","title":"Costs"},{"conversationId":"b","title":"Time"}]}
        """#.utf8)
        let message = try JSONDecoder().decode(Message.self, from: data)
        guard case .message(let shown) = ConversationTimeline.build(from: [message]).last else {
            Issue.record("Missing reply")
            return
        }
        #expect(shown.steps == nil)
        #expect(shown.sidePoint == String(repeating: "a", count: 32))
        #expect(shown.sidechats?.map(\.conversationId) == ["a", "b"])
    }

    @Test("Question numbers follow page order but repeated prompts keep distinct row IDs")
    func questions() {
        let other = [message("a", .agent), message("q", .question), message("s", .steps)]
        #expect(ConversationTimeline.questions(in: ConversationTimeline.build(from: other)).isEmpty)
        let last = message("last", .person, text: "Again?")
        let one = ConversationTimeline.questions(in: [.message(last)])
        #expect(one.map(\.number) == [1])
        let page = (1...10).map { message(String($0), .person, text: "Again?") }
        let all = ConversationTimeline.questions(in: ConversationTimeline.build(from: page + other + [last]))
        #expect(all.map(\.number) == Array(1...11))
        #expect(all.first?.id == "msg:1")
        #expect(all.last?.id == one.first?.id)
    }

    @Test("Consecutive steps still coalesce, but a turn notice and a failure stay distinct")
    func consecutiveProcessFolds() throws {
        let items = ConversationTimeline.build(from: [
            message("m-1", .steps, steps: ["Reading", "", "Writing"]),
            message("m-2", .steps, steps: ["Checking"]),
            Message(id: "m-3", conversationId: "c-1", kind: .known(.notice), label: "Turn 2"),
            message("m-4", .status, text: "Upload failed"),
        ])
        try #require(items.map(\.id) == ["proc:m-1", "msg:m-3", "msg:m-4"])
        guard case .processGroup(let group) = items[0] else {
            Issue.record("Missing steps")
            return
        }
        #expect(group.sourceMessageIDs == ["m-1", "m-2"])
        #expect(group.entries.map(\.id) == ["m-1:step:0", "m-1:step:2", "m-2:step:0"])
        #expect(group.stepCount == 3)
        #expect(!group.isActive)
        #expect(group.latestSummary == "Checking")
    }

    @Test("A folded turn keeps its anchor, answers, failures, requests and files as more steps arrive")
    func foldingOneTurn() throws {
        var messages = [
            message("ask", .person, text: "Draft"),
            message("read", .steps, steps: ["Read", "", "Write"]),
            message("draft", .agent, text: "Draft ready", files: ["draft.txt"]),
            message("review", .agent, text: "<think>Reviewing</think>Done"),
            message("error", .status, text: "Upload failed"),
            message("approval", .card),
            message("question", .question),
        ]
        let initial = ConversationTimeline.build(from: messages)
        try #require(initial.count == 8)
        guard case .processGroup(let first) = initial[1] else {
            Issue.record("Missing first capsule")
            return
        }
        #expect(first.entries.map(\.text) == ["Read", "Write"])
        let collapsed: Set<String> = ["ask"]
        let before = ProcessTurns(initial).visible(initial, collapsed: collapsed)
        #expect(before.map(\.id) == ["msg:ask", "msg:draft", "msg:review", "msg:error", "msg:approval", "msg:question"])
        messages.append(message("later", .steps, steps: ["Retry"]))
        let appended = ConversationTimeline.build(from: messages)
        #expect(ProcessTurns(appended).visible(appended, collapsed: collapsed) == before)
        messages += [
            message("next", .person, text: "Continue"),
            message("fetch", .steps, steps: ["Fetch"]),
            message("answer", .agent, text: "Answer"),
            message("finish", .steps, steps: ["Finish"]),
        ]
        let items = ConversationTimeline.build(from: messages)
        let turns = ProcessTurns(items)
        #expect(turns.groups == ["ask": ["read", "review", "later"], "next": ["fetch", "finish"]])
        #expect(turns.visible(items, collapsed: collapsed) == before + Array(items.suffix(4)))
        #expect(turns.visible(items, collapsed: []) == items)
        #expect(ConversationSearch.matches(query: "Retry", in: items).first?.processGroupID == "later")
    }

    @Test("Unattributed settled stream steps neither join nor inherit the preceding turn")
    func settledStepsStaySeparate() {
        let items = ConversationTimeline.build(from: [
            message("ask", .person),
            message("first", .steps, steps: ["Read"]),
            message("reply", .agent, text: "Notes"),
            message("last", .steps, steps: ["Review"]),
            message("live-stub", .agent, steps: ["Unattributed"]),
            message("later", .steps, steps: ["More"]),
        ])
        let turns = ProcessTurns(items)
        #expect(turns.visible(items, collapsed: ["ask"]).map(\.id) == [
            "msg:ask", "msg:reply", "proc:live-stub", "proc:later",
        ])
    }

    @Test("Partial history, notices, teammates and unknown triggers never bridge turns")
    func ambiguousProcess() {
        let items = ConversationTimeline.build(from: [
            message("old", .steps, steps: ["Read"]),
            message("a", .person),
            message("one", .steps, steps: ["One"]),
            message("b", .notice, text: "Scheduled"),
            message("two", .steps, steps: ["Two"]),
            message("peer", .teammate),
            message("three", .steps, steps: ["Three"]),
            message("c", .person),
            Message(id: "unknown", conversationId: "c-1", kind: .other("future")),
            message("four", .steps, steps: ["Four"]),
        ])
        #expect(ProcessTurns(items).owner == ["one": "a", "two": "b"])
    }

    @Test("Reasoning in the agent's words goes into the capsule above the answer, which keeps only what was said")
    func thinkingGoesIntoTheCapsule() throws {
        let items = ConversationTimeline.build(from: [
            message("m-1", .agent, text: "<think>\nLet me see.\n</think>\n\nThe answer is **four**.", steps: ["Checking"]),
        ])
        try #require(items.map(\.id) == ["proc:m-1", "msg:m-1"])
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

    @Test("A tag that held nothing is taken out all the same, and the words around it kept")
    func emptyThinkIsNotRestored() throws {
        let items = ConversationTimeline.build(from: [message("m-1", .agent, text: "Answer<think> </think>")])
        try #require(items.map(\.id) == ["msg:m-1"])
        guard case .message(let answer) = items[0] else {
            Issue.record("no capsule for an empty thought")
            return
        }
        #expect(answer.text == "Answer", "the empty tag is not put back")
        #expect(items.count == 1)
    }

    @Test("Reasoning cut off when the turn stopped is over in the record: nothing breathes in history")
    func cutOffReasoningIsFinishedInTheRecord() throws {
        let items = ConversationTimeline.build(from: [message("m-1", .agent, text: "<think>Checking the file")])
        let first = try #require(items.first)
        guard case .processGroup(let group) = first else {
            Issue.record("the cut-off reasoning folds into a capsule")
            return
        }
        #expect(items.count == 1, "nothing was answered")
        #expect(group.entries.map(\.text) == ["Checking the file"])
        #expect(group.entries.allSatisfy { $0.finished }, "the record's reasoning is over, whatever its tags say")
        #expect(!group.isActive)
    }

    @Test("Words that are only reasoning, or only an aside, are the capsule and nothing else")
    func pureReasoningIsOnlyTheCapsule() throws {
        let reasoning = ConversationTimeline.build(from: [message("m-1", .agent, text: "<think>Only thinking.</think>")])
        #expect(reasoning.map(\.id) == ["proc:m-1"])

        let aside = ConversationTimeline.build(from: [
            message("m-1", .agent, text: "Checking the file.", aside: true),
            message("m-2", .agent, text: "The file.", aside: true, files: ["notes.md"]),
            message("m-3", .agent, text: "Beside the point.", aside: false),
        ])
        try #require(aside.map(\.id) == ["proc:m-1", "msg:m-2", "msg:m-3"], "an aside with files is an answer")
        guard case .processGroup(let group) = aside[0] else {
            Issue.record("the aside folds into a capsule")
            return
        }
        #expect(group.entries.map(\.kind) == [.thinking])
        #expect(group.isActive == false)
    }

    @Test("Steps recorded on an aside are the capsule's too")
    func asideKeepsItsSteps() throws {
        let items = ConversationTimeline.build(from: [message("m-1", .agent, text: "Checking", aside: true, steps: ["Read notes"])])
        let first = try #require(items.first)
        guard case .processGroup(let group) = first else {
            Issue.record("the aside folds into a capsule")
            return
        }
        #expect(items.count == 1)
        #expect(group.entries.map(\.kind) == [.toolStep, .thinking])
        #expect(group.entries.map(\.text) == ["Read notes", "Checking"], "what it did, then what it said")
        #expect(group.latestSummary == "Checking")
    }

    @Test("An agent's message with no words, files or steps takes no row (`INV-2666`)")
    func emptyAgentMessageTakesNoRow() throws {
        let items = ConversationTimeline.build(from: [
            message("m-1", .agent, text: "Here it is."),
            message("m-2", .agent, text: nil),
            message("m-3", .agent, text: "  \n "),
            message("m-4", .person, text: "Thanks"),
        ])
        #expect(items.map(\.id) == ["msg:m-1", "msg:m-4"], "nothing is left between them")
        #expect(ConversationTimeline.build(from: [message("m-1", .agent, text: "")]).isEmpty)

        // Its files alone make it a row.
        #expect(ConversationTimeline.build(from: [message("m-1", .agent, text: nil, files: ["notes.md"])]).map(\.id) == ["msg:m-1"])
    }

    @Test("An answer with nothing to fold stays exactly as it was")
    func plainAnswerIsUntouched() {
        let plain = message("m-1", .agent, text: "Plain words.")
        #expect(ConversationTimeline.build(from: [plain]) == [.message(plain)])
        let spaced = message("m-1", .agent, text: "  Plain words.  ")
        #expect(ConversationTimeline.build(from: [spaced]) == [.message(spaced)], "untouched, spaces and all")
        let teammate = message("m-2", .teammate, text: "From a teammate.", from: "Ada")
        #expect(ConversationTimeline.build(from: [teammate]) == [.message(teammate)])
    }

    @Test("The person's words and the record's cards and questions are never folded")
    func questionsAreNeverFolded() throws {
        let question = Message(id: "m-2", conversationId: "c-1", kind: .known(.question), question: MessageQuestion(question: "Which?", options: ["A", "B"]))
        let card = Message(id: "m-3", conversationId: "c-1", kind: .known(.card), card: MessageCard(surfaceId: "s-1", a2ui: "{}"))
        let items = ConversationTimeline.build(from: [
            message("m-1", .steps, steps: ["Looking"]), question, card, message("m-4", .person, text: "A"),
        ])
        try #require(items.map(\.id) == ["proc:m-1", "msg:m-2", "msg:m-3", "msg:m-4"])
        #expect(items[1] == .message(question))
        #expect(items[2] == .message(card))
    }

    @Test("A kind the app does not know is shown as it is, and ends the capsule before it")
    func unknownKindIsShown() throws {
        let unknown = Message(id: "m-2", conversationId: "c-1", kind: .other("mystery"), text: "?")
        let items = ConversationTimeline.build(from: [message("m-1", .steps, steps: ["Looking"]), unknown])
        try #require(items.map(\.id) == ["proc:m-1", "msg:m-2"])
        #expect(items[1] == .message(unknown))
    }

    @Test("Steps recorded on the answer fold into the capsule above it, without reasoning")
    func stepsOnTheAnswer() throws {
        let items = ConversationTimeline.build(from: [message("m-1", .agent, text: "Done.", steps: ["One", "Two"])])
        try #require(items.map(\.id) == ["proc:m-1", "msg:m-1"])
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

        let emptyClosed = ConversationTimeline.splitThinking(from: "Answer<think> </think>")
        #expect(emptyClosed == .init(thoughts: [], visibleText: "Answer", hasUnclosedThinking: false), "a closed tag that held nothing is no thought")
    }

    @Test("Reasoning still streaming is kept as the last thought, blank or not, and marked as not finished")
    func unclosedThinking() {
        let split = ConversationTimeline.splitThinking(from: "<think>still going")
        #expect(split == .init(thoughts: ["still going"], visibleText: "", hasUnclosedThinking: true))

        let blank = ConversationTimeline.splitThinking(from: "<think>   ")
        #expect(blank == .init(thoughts: [""], visibleText: "", hasUnclosedThinking: true), "nothing said yet, but a thought is open")

        let afterOne = ConversationTimeline.splitThinking(from: "<think>Done.</think><think> ")
        #expect(afterOne == .init(thoughts: ["Done.", ""], visibleText: "", hasUnclosedThinking: true), "the open tail is the last thought, so the closed one before it is over")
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

        // An open tail that says nothing yet: the capsule breathes over a blank line, and the
        // closed thought before it is over.
        live.text = "<think>Done.</think><think> "
        let blankTail = ConversationTimeline.liveProcessGroup(from: live, isWorking: true)
        #expect(blankTail.group?.entries.map(\.finished) == [true, false])
        #expect(blankTail.group?.isActive == true)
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

    @Test("As it stood: the steps of a turn the host left off, with nothing under way")
    func asItStood() {
        var live = ConversationFlow.Live()
        live.steps = [.init(phrase: "Reading the notes", ended: true, ok: true), .init(phrase: "Packing up")]
        live.text = "<think>Let me see.</think>Partly said<think>and more"
        let result = ConversationTimeline.liveProcessGroup(from: live, isWorking: true)
        let standing = result.group?.asItStood()
        #expect(standing?.isActive == false, "nothing breathes while the host is out of reach")
        #expect(standing?.entries.map(\.finished) == [true, true, true, true])
        #expect(standing?.entries.map(\.ok) == [true, nil, nil, nil], "a step cut off was neither done nor failed")
        #expect(standing?.entries.map(\.text) == result.group?.entries.map(\.text), "what was done is still shown")
        #expect(standing?.id == result.group?.id)

        let finished = ProcessGroup(id: "p", entries: [ProcessEntry(id: "a", kind: .toolStep, text: "done", finished: true, ok: false)], sourceMessageIDs: ["m-1"])
        #expect(finished.asItStood() == finished, "a group with nothing under way is already as it stood")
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
    @Test("Only additional messages count, not deltas, saved aliases or older history")
    func countsMessages() {
        let anchor = ConversationScrollAnchor()
        let current = ["question", "answer"]
        anchor.userScrolledAwayFromBottom()
        for _ in 0..<220 {
            anchor.recordAppendedMessages(from: current, to: current)
        }
        anchor.recordAppendedMessages(from: current, to: ["older"] + current)
        #expect(anchor.unreadUpdateCount == 0)
        #expect(!anchor.shouldFollow)
        let next = current + ["next"]
        anchor.recordAppendedMessages(from: current, to: next)
        anchor.recordAppendedMessages(from: next, to: next)
        #expect(anchor.unreadUpdateCount == 1)
        anchor.recordAppendedMessages(from: next, to: next + ["a", "b"])
        #expect(anchor.unreadUpdateCount == 3)
        anchor.jumpToBottom()
        #expect(anchor.shouldFollow && anchor.unreadUpdateCount == 0)
    }

    @Test("A search jump pauses following before the next layout callback")
    func searchJumpPausesFollowing() {
        for direction in [-1, 1] {
            let anchor = ConversationScrollAnchor()
            #expect(ConversationSearch.selectIndex(current: nil, count: 0, direction: direction, anchor: anchor) == nil)
            #expect(anchor.isPinnedToBottom)
            #expect(ConversationSearch.selectIndex(current: nil, count: 2, direction: direction, anchor: anchor) != nil)
            #expect(!anchor.recordIncomingUpdate())
            #expect(anchor.unreadUpdateCount == 1)
            anchor.userReachedBottom()
            #expect(anchor.recordIncomingUpdate())
        }
    }

    @Test("Preview cancellation preserves position and only explicit return ends question reading")
    func historyNavigation() {
        let anchor = ConversationScrollAnchor()
        anchor.beginPreview()
        anchor.userScrolledAwayFromBottom()
        anchor.endPreview(target: nil)
        #expect(anchor.isPinnedToBottom)
        anchor.userScrolledAwayFromBottom()
        anchor.beginPreview()
        anchor.userReachedBottom()
        anchor.endPreview(target: nil)
        #expect(!anchor.isPinnedToBottom)
        anchor.jumpToBottom()
        anchor.beginPreview()
        #expect(!anchor.recordIncomingUpdate())
        anchor.endPreview(target: "msg:1")
        anchor.userReachedBottom()
        #expect(!anchor.userSentMessage())
        #expect(!anchor.recordIncomingUpdate())
        #expect(anchor.unreadUpdateCount == 2)
        anchor.jumpToBottom()
        #expect(anchor.recordIncomingUpdate())
    }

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

/// The machine's hold, by hand: each wait is recorded and released when the test says so; a wait
/// that was cancelled is still released, so the test can prove the cancellation counts; and the
/// fixture is closed when the test ends, whatever it reached, so no hold is left waiting.
private final class HeldSleep: @unchecked Sendable {
    private enum Failure: Error { case waitFailed }

    private let lock = NSLock()
    private var recorded: [TimeInterval] = []
    private var waits: [CheckedContinuation<Void, any Error>] = []
    private var closed = false

    /// The durations asked for so far.
    var durations: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func sleep(_ duration: TimeInterval) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            lock.lock()
            if closed {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            recorded.append(duration)
            waits.append(continuation)
            lock.unlock()
        }
    }

    /// Lets every wait run out.
    func releaseAll() {
        resumeAll { $0.resume() }
    }

    /// Fails every wait, as a sleeper that broke would, without the task being cancelled.
    func failAll() {
        resumeAll { $0.resume(throwing: Failure.waitFailed) }
    }

    /// Ends the waits that stand and turns away any that come after.
    func close() {
        lock.lock()
        closed = true
        lock.unlock()
        releaseAll()
    }

    private func resumeAll(_ resume: (CheckedContinuation<Void, any Error>) -> Void) {
        lock.lock()
        let pending = waits
        waits = []
        lock.unlock()
        pending.forEach(resume)
    }
}

@Suite("The honest working indicator", .timeLimit(.minutes(1)))
@MainActor
struct HonestWorkingStateMachineTests {
    @Test("Working only while the host is reachable and a turn runs; out of reach, the banner says so")
    func workingOnlyWhileRunning() {
        let held = HeldSleep()
        defer { held.close() }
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
        defer { held.close() }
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
        defer { held.close() }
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
        #expect(machine.finishedHolds == 0)

        held.releaseAll()
        try await holdRanOut(machine, count: 1)
        #expect(machine.phase == .idle)
        #expect(!machine.isWorkingIndicatorVisible)
    }

    @Test("The hold is cancelled when the host drops, and its end changes nothing after that")
    func droppedHoldChangesNothing() async throws {
        let held = HeldSleep()
        defer { held.close() }
        let machine = HonestWorkingStateMachine(sleep: { try await held.sleep($0) })
        machine.update(isHostReachable: true, isTurnRunning: true)
        machine.update(isHostReachable: true, isTurnRunning: false)
        #expect(machine.phase == .settling)
        try await holdStarted(held)

        machine.update(isHostReachable: false, isTurnRunning: false)
        #expect(machine.phase == .offline)
        // Released late, as a cancelled sleep that already returned would be.
        held.releaseAll()
        try await holdRanOut(machine, count: 1)
        #expect(machine.phase == .offline, "a hold that was cancelled does not settle to idle")
        #expect(machine.isOfflineBannerVisible)
    }

    @Test("A turn that starts again during the hold goes back to working, and its hold begins anew")
    func workingAgainDuringHold() async throws {
        let held = HeldSleep()
        defer { held.close() }
        let machine = HonestWorkingStateMachine(sleep: { try await held.sleep($0) })
        machine.update(isHostReachable: true, isTurnRunning: true)
        machine.update(isHostReachable: true, isTurnRunning: false)
        try await holdStarted(held)
        machine.update(isHostReachable: true, isTurnRunning: true)
        #expect(machine.phase == .working)

        // The first hold is released late: it must not settle the machine out of its new turn.
        held.releaseAll()
        try await holdRanOut(machine, count: 1)
        #expect(machine.phase == .working)

        machine.update(isHostReachable: true, isTurnRunning: false)
        #expect(machine.phase == .settling)
        try await holdStarted(held, count: 2)
        held.releaseAll()
        try await holdRanOut(machine, count: 2)
        #expect(machine.phase == .idle)
        #expect(held.durations.count == 2)
    }

    @Test("Leaving the screen stops the indicator, and a hold that was under way ends nothing")
    func stopCancelsTheHold() async throws {
        let held = HeldSleep()
        defer { held.close() }
        let machine = HonestWorkingStateMachine(sleep: { try await held.sleep($0) })
        machine.update(isHostReachable: true, isTurnRunning: true)
        machine.update(isHostReachable: true, isTurnRunning: false)
        try await holdStarted(held)
        machine.stop()
        #expect(machine.phase == .idle)
        held.releaseAll()
        try await holdRanOut(machine, count: 1)
        #expect(machine.phase == .idle)
    }

    @Test("A wait that fails while its hold still stands ends the hold: the indicator does not stay on")
    func failedWaitSettles() async throws {
        let held = HeldSleep()
        defer { held.close() }
        let machine = HonestWorkingStateMachine(sleep: { try await held.sleep($0) })
        machine.update(isHostReachable: true, isTurnRunning: true)
        machine.update(isHostReachable: true, isTurnRunning: false)
        try await holdStarted(held)
        held.failAll()
        try await holdRanOut(machine, count: 1)
        #expect(machine.phase == .idle)
        #expect(!machine.isWorkingIndicatorVisible, "not stuck settling")

        // And the machine still works after.
        machine.update(isHostReachable: true, isTurnRunning: true)
        #expect(machine.phase == .working)
    }

    @Test("With no hold to give, a turn that ends settles at once")
    func noHold() {
        let machine = HonestWorkingStateMachine(holdDuration: 0)
        machine.update(isHostReachable: true, isTurnRunning: true)
        machine.update(isHostReachable: true, isTurnRunning: false)
        #expect(machine.phase == .idle)
    }

    @Test("Told nothing changed, a settling machine keeps settling and an idle one stays idle")
    func repeatedUpdates() async throws {
        let held = HeldSleep()
        defer { held.close() }
        let machine = HonestWorkingStateMachine(sleep: { try await held.sleep($0) })
        machine.update(isHostReachable: true, isTurnRunning: false)
        #expect(machine.phase == .idle)
        machine.update(isHostReachable: true, isTurnRunning: false)
        #expect(machine.phase == .idle)
        machine.update(isHostReachable: false, isTurnRunning: false)
        #expect(machine.phase == .offline)
        machine.update(isHostReachable: true, isTurnRunning: true)
        machine.update(isHostReachable: true, isTurnRunning: false)
        try await holdStarted(held)
        machine.update(isHostReachable: true, isTurnRunning: false)
        #expect(machine.phase == .settling, "the wind-down runs its course")
        #expect(held.durations.count == 1, "and is not begun again")
    }

    /// Runs the main actor until the machine has asked for its `count`th hold.
    private func holdStarted(_ held: HeldSleep, count: Int = 1) async throws {
        try await waitUntil { held.durations.count >= count }
    }

    /// Runs the main actor until `count` holds have run out — settled or cut short — so that
    /// what a hold left behind has happened by the time the test looks.
    private func holdRanOut(_ machine: HonestWorkingStateMachine, count: Int) async throws {
        try await waitUntil { machine.finishedHolds >= count }
    }
}

@Suite("The agent's Markdown as blocks", .timeLimit(.minutes(1)))
struct MarkdownBlockParserTests {
    @Test func previewBoundsExpandedTablesBeforePaddingRows() {
        let wide = String(repeating: "|a", count: 65) + "|\n" + String(repeating: "|---", count: 65) + "|"
        #expect(MarkdownBlockParser.previewBlocks(wide) == nil)
        let table = "a|b\n---|---\n" + String(repeating: "|x|\n", count: 1023)
        #expect(MarkdownBlockParser.previewBlocks(table + "\n" + table) != nil)
        let overflow = table + "\n" + table + "|x|"
        #expect(MarkdownBlockParser.previewBlocks(overflow) == nil)
        #expect(MarkdownBlockParser.parse(overflow) == [.prose(overflow)])
    }

    @Test func rulesAreNotBulletsOrCode() {
        #expect(MarkdownBlockParser.paragraphs("前言\n---\n* * *\n___\n- 项目\n\n--") == [
            .paragraph("前言"), .divider, .divider, .divider, .bullet("项目"), .paragraph("--")
        ])
        #expect(MarkdownBlockParser.parse("```\n---\n```") == [.code(language: nil, code: "---")])
    }

    @Test func chineseEmphasisAndSpacedFileNames() {
        let text = "**检查范围：**源码。结论不变：**团队。**本次核查"
        let words = MarkdownBlockParser.inline(text)
        #expect(String(words.characters) == "检查范围：源码。结论不变：团队。本次核查")
        let bold = words.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
        #expect(bold.map { String(words[$0.range].characters) } == ["检查范围：", "团队。"])
        let path = "/home/box/work/chats/fork/demo/outbox/Noop 与 Noob.md"
        let link = "[下载](\(path))"
        #expect(MarkdownBlockParser.inline(link).runs.first?.link?.path(percentEncoded: false) == path)
        let code = text + " " + link
        #expect(String(MarkdownBlockParser.inline("`" + code + "`").characters) == code)
    }

    @Test func directReadClearsAnAnsweredOrManuallyCompletedWait() {
        func task(_ state: WorkState, _ date: String) -> Work {
            Work(id: "report", title: "Report", state: .known(state), topLevelId: "report",
                 waitsOnMe: state == .blocked, waitKind: state == .blocked ? .known(.question) : nil,
                 deliverableIds: [], createdAt: date, updatedAt: date)
        }
        let held = task(.blocked, "2026-12-30T08:00:00Z")
        for state in [WorkState.done, .doing] {
            let fresh = task(state, held.updatedAt)
            #expect(AgentWork.refreshed(held, with: fresh) == fresh)
            #expect(AgentWork.refreshed(fresh, with: task(.blocked, "2026-12-30T07:00:00Z")) == fresh)
        }
    }

    @Test func internalNoticesKeepPublicProgressInTheTurn() throws {
        let messages = ["continued from a handoff the host wrote", "System context", "系统"].enumerated().map {
            Message(id: String($0.offset), conversationId: "c", kind: .known(.notice), text: $0.element, label: $0.element)
        }
        let result = Message(id: "result", conversationId: "c", kind: .known(.notice), text: "Report ready", label: "System context")
        let task = Message(id: "request", conversationId: "c", kind: .known(.person), text: "Report")
        let items = ConversationTimeline.build(from: [task] + messages + [result])
        #expect(items.count == 2)
        guard case .processGroup(let group) = items.last else { Issue.record("Missing progress"); return }
        #expect(group.entries.map(\.text) == ["Report ready"])
        #expect(ProcessTurns(items).owner[group.id] == task.id)
    }

    @Test func historicalReferenceSurvivesCacheAndReasoningExtraction() throws {
        let path = "/home/box/work/research/noop-noob/对比研究.md"
        let href = "/home/box/work/research/noop-noob/%E5%AF%B9%E6%AF%94%E7%A0%94%E7%A9%B6.md"
        let json = #"{"id":"r","conversationId":"c","kind":"agent","text":"<think>thinking</think>[下载](\#(path))","fileReferences":[{"href":"\#(href)","name":"对比研究.md","deliverableId":"dl_a"}]}"#
        let decoded = try JSONDecoder().decode(Message.self, from: Data(json.utf8))
        let cached = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(decoded))
        guard case .message(let message) = ConversationTimeline.build(from: [cached]).last else {
            Issue.record("Missing report"); return
        }
        let refs = try #require(message.fileReferences)
        let url = try #require(MarkdownBlockParser.inline(message.text ?? "").runs.first?.link)
        let file = try #require(MarkdownBlockParser.attachment(for: url, in: [], references: refs))
        #expect(file.deliverableId == "dl_a")
        #expect(file.unavailable == true)
        #expect(MarkdownBlockParser.attachment(for: url, in: [file], references: []) == nil)
        #expect(MarkdownBlockParser.attachment(for: url, in: [], references: refs + refs) == nil)
        let other = try #require(URL(string: "/home/box/work/reports/对比研究.md"))
        #expect(MarkdownBlockParser.attachment(for: other, in: [file], references: refs) == nil)
    }

    @Test func outboxLinksRequireOneMatchingMessageFile() throws {
        let file = try JSONDecoder().decode(MessageAttachment.self, from: Data(
            #"{"id":"report","name":"示例报告.md"}"#.utf8
        ))
        let path = "/home/box/work/chats/fork/demo/outbox/示例报告.md"
        let link = try AttributedString(markdown: "[下载](\(path))", options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        let url = try #require(link.runs.first?.link)
        #expect(MarkdownBlockParser.attachment(for: url, in: [file]) == file)
        #expect(MarkdownBlockParser.attachment(for: url, in: []) == nil)
        #expect(MarkdownBlockParser.attachment(for: url, in: [file, file]) == nil)
        for invalid in ["file://" + path, "https://example.org" + path, "/tmp/示例报告.md",
                        path + ".txt", "/home/box/work/chats/../outbox/示例报告.md"] {
            let target = try #require(URL(string: invalid))
            #expect(MarkdownBlockParser.attachment(for: target, in: [file]) == nil)
        }
    }

    @Test func outboxLinksResolveEarlierDeliveryInTheSameTurnOnly() throws {
        let file = try JSONDecoder().decode(MessageAttachment.self, from: Data(
            #"{"id":"file","name":"对比研究.md","unavailable":true,"deliverableId":"delivery"}"#.utf8
        ))
        let delivery = Message(id: "delivery", conversationId: "c-1", kind: .known(.agent), attachments: [file])
        let question = Message(id: "request", conversationId: "c-1", kind: .known(.person), text: "请整理对比研究。")
        let link = "[下载《Noop 与 Noob 对比研究》](/home/box/work/chats/fork/demo/outbox/对比研究.md)"
        let reply = Message(id: "reply", conversationId: "c-1", kind: .known(.agent), text: link)
        let url = try #require(MarkdownBlockParser.inline(link).runs.first?.link)
        let turns = ProcessTurns([.message(question), .message(delivery), .message(reply)])
        let earlier = try #require(turns.earlierDeliveries[reply.id])
        #expect(MarkdownBlockParser.attachment(for: url, in: [], earlierDeliveries: earlier) == file)
        #expect(MarkdownBlockParser.attachment(for: url, in: [], earlierDeliveries: earlier + earlier) == nil)
        let followUp = Message(id: "follow-up", conversationId: "c-1", kind: .known(.person), text: "还有呢？")
        let separate = ProcessTurns([.message(question), .message(delivery), .message(followUp), .message(reply)])
        #expect(separate.earlierDeliveries[reply.id] == nil)
        let hidden = Message(id: "system", conversationId: "c-1", kind: .known(.notice), label: "System context")
        let record = [question, delivery, hidden, reply]
        let folded = ProcessTurns(ConversationTimeline.build(from: record), record: record)
        #expect(folded.earlierDeliveries[reply.id] == nil)
    }

    @Test func proseGroupsKeepInlineSourceAndContinuationLines() {
        let text = "## 发布前检查\n这次更新解决了LumenBox在弱网下的问题。\n见 `sync-report.json`\n \n### 确认\n- **断网**\n继续\n* [恢复](https://example.org)\n\n如果30秒后仍显示Pending"
        #expect(MarkdownBlockParser.paragraphs(text) == [
            .heading(level: 2, text: "发布前检查"),
            .paragraph("这次更新解决了LumenBox在弱网下的问题。\n见 `sync-report.json`"),
            .heading(level: 3, text: "确认"),
            .bullet("**断网**\n继续"),
            .bullet("[恢复](https://example.org)"),
            .paragraph("如果30秒后仍显示Pending")
        ])
    }

    @Test func incompleteMarkersAndIdentifiersStayLiteral() {
        let text = "#123\n##\n####### invalid\n-42\n**bold**\n+1"
        #expect(MarkdownBlockParser.paragraphs(text) == [.paragraph(text)])
        #expect(MarkdownBlockParser.paragraphs(" \n\n").isEmpty)
    }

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

    @Test("A fence closes on its own marker, as long, with nothing after it")
    func fenceClosingRule() {
        // A longer fence holds a shorter one inside it.
        #expect(MarkdownBlockParser.parse("````md\n```js\ninner\n```\n````\nafter") == [
            .code(language: "md", code: "```js\ninner\n```"),
            .prose("after"),
        ])
        // Tildes are fences too, and a backtick line does not close a tilde one.
        #expect(MarkdownBlockParser.parse("~~~swift\nlet a = `x`\n~~~\nafter") == [
            .code(language: "swift", code: "let a = `x`"),
            .prose("after"),
        ])
        #expect(MarkdownBlockParser.parse("~~~\n```\nstill inside\n~~~") == [.code(language: nil, code: "```\nstill inside")])
        // A closing marker with words after it is a code line, and the fence runs on.
        #expect(MarkdownBlockParser.parse("```\ncode\n``` not a close\n```\nafter") == [
            .code(language: nil, code: "code\n``` not a close"),
            .prose("after"),
        ])
        // What follows a backtick fence has no backtick in it: this line is prose.
        #expect(MarkdownBlockParser.parse("`` ` ``\nplain") == [.prose("`` ` ``\nplain")])
        // Two marks are not a fence.
        #expect(MarkdownBlockParser.parse("``\nplain") == [.prose("``\nplain")])
    }

    @Test("What is inside a fence is not read as Markdown")
    func fenceContentsAreKept() {
        let blocks = MarkdownBlockParser.parse("```\n| a | b |\n|---|---|\n```\n```md\n# not a heading\n```")
        #expect(blocks == [
            .code(language: nil, code: "| a | b |\n|---|---|"),
            .code(language: "md", code: "# not a heading"),
        ])
    }

    @Test("Lines are split as written, whether the text ends them with LF, CRLF, or CR")
    func lineEndings() {
        let expected: [MarkdownBlockParser.Block] = [
            .prose("Before"),
            .code(language: "swift", code: "let x = 1"),
            .prose("After"),
        ]
        #expect(MarkdownBlockParser.parse("Before\r\n```swift\r\nlet x = 1\r\n```\r\nAfter") == expected)
        #expect(MarkdownBlockParser.parse("Before\r```swift\rlet x = 1\r```\rAfter") == expected)
        #expect(MarkdownBlockParser.parse("a\r\n| b | c |\r\n|---|---|\r\n| 1 | 2 |") == [.prose("a"), .table(headers: ["b", "c"], rows: [["1", "2"]])])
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

    @Test("The delimiter row takes one dash, with its colons; and no less than that")
    func delimiterRow() {
        #expect(MarkdownBlockParser.parse("| a | b |\n|:-:|---:|\n| 1 | 2 |") == [
            .table(headers: ["a", "b"], rows: [["1", "2"]]),
        ])
        #expect(MarkdownBlockParser.parse("| a | b |\n| - x | - |") == [.prose("| a | b |\n| - x | - |")], "a dash, and only dashes")
        #expect(MarkdownBlockParser.parse("| a | b |\n| :: | - |") == [.prose("| a | b |\n| :: | - |")], "colons alone are no dashes")
        #expect(MarkdownBlockParser.parse("| a | b |\n| - | - | - |") == [.prose("| a | b |\n| - | - | - |")], "as many as the headers")
        #expect(MarkdownBlockParser.parse("only one\n|---|---|") == [.prose("only one\n|---|---|")], "a header has two cells")
    }

    @Test("Pipes without a delimiter row under them are prose")
    func notATable() {
        #expect(MarkdownBlockParser.parse("| a | b |\na | b") == [.prose("| a | b |\na | b")])
    }

    @Test("A paragraph that follows a table without a blank line stays prose")
    func proseAfterTableStaysProse() {
        #expect(MarkdownBlockParser.parse("| a | b |\n|---|---|\n| 1 | 2 |\nOnly one\nMore words") == [
            .table(headers: ["a", "b"], rows: [["1", "2"]]),
            .prose("Only one\nMore words"),
        ])
        #expect(MarkdownBlockParser.parse("| a | b |\n|---|---|\n| 1 | 2 |\n```\ncode\n```") == [
            .table(headers: ["a", "b"], rows: [["1", "2"]]),
            .code(language: nil, code: "code"),
        ], "a fence ends the table")
    }

    @Test("Backslashes are the cell's own unless they escape a pipe")
    func backslashesInCells() {
        #expect(MarkdownBlockParser.parse("| Path | Note |\n|---|---|\n| C:\\temp\\notes | a \\| b |\n| two \\\\ | end \\|") == [
            .table(headers: ["Path", "Note"], rows: [["C:\\temp\\notes", "a | b"], ["two \\\\", "end |"]]),
        ], "a path keeps its backslashes; an escaped pipe is the cell's, at the end too")
        // Two backslashes before a pipe: the pipe is a separator, and both backslashes stay.
        #expect(MarkdownBlockParser.parse("| a \\\\| b |\n|---|---|\n| 1 | 2 |") == [
            .table(headers: ["a \\\\", "b"], rows: [["1", "2"]]),
        ])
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

@Suite struct MarkdownMathTests {
    @Test func displayBeforeMarkdown() {
        let tex = #"""
        p=\arg\min_{k\in\{0,\ldots,9\}}
        \left(\sum_{j=1}^{54} W_{k,j}\phi_j(X)\right)
        """#
        for block in ["\\[\n\(tex)\n\\]", "$$\(tex)$$"] {
            #expect(MarkdownBlockParser.paragraphs("用公式表示：\n\(block)\n- $X$") == [
                .paragraph("用公式表示："), .equation(tex, source: block), .bullet("$X$")
            ])
        }
    }

    @Test func inlineAndLiteral() {
        let words = #"变量 \(\phi(X)\) 和 $x_i^2$，价格 $5 和 $10，\$(USD) `\(a\)` ``$x$`` [link](a$b$c)"#
        #expect(MarkdownMath.formulas(in: words).map(\.latex) == [#"\phi(X)"#, "x_i^2"])
        #expect(MarkdownMath.formulas(in: #"\\[escaped\\] $$unfinished"#).isEmpty)
        #expect(MarkdownBlockParser.parse("~~~\n$$a$$\n~~~") == [.code(language: nil, code: "$$a$$")])
    }

    @Test func mathBoundaries() {
        let line = #"[link](https://example.org/(a)/$x$) and $2 + 2 = 4$"#
        #expect(MarkdownMath.formulas(in: line).map(\.latex) == ["2 + 2 = 4"])
        let escaped = #"\[ [a \\] + b \] and \( (a \\) + b \)"#
        #expect(MarkdownMath.formulas(in: escaped).map(\.latex) == [#"[a \\] + b"#, #"(a \\) + b"#])
        #expect(MarkdownMath.formulas(in: #"\[ a \\] and \( a \\)"#).isEmpty)
        #expect(MarkdownMath.formulas(in: String(repeating: #"\[\("#, count: 10000)).isEmpty)
    }
}
