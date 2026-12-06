import Foundation
import Testing

/// The roster with a conversation beside it (`INV-2688`) as its sources say it: where each width
/// puts a conversation, what stands on the right and what it is told apart by, where a task's page
/// sends its conversation, and the one sheet that keeps its own. The layout itself is not run here
/// (`App/` is outside the package tests): what is chosen and kept is read in
/// `ConversationSelectionTests`.
struct RosterSplitTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func source(_ file: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent("App/\(file)"), encoding: .utf8)
    }

    /// The text with its indentation let go of — a line begins at its first word, and the spaces
    /// within a line are one: what is read for is what it says, not how far in it stands.
    private static func unfolded(_ text: String) -> String {
        text
            .replacingOccurrences(of: "[ \\t]*\\n[ \\t]*", with: "\n", options: .regularExpression)
            .replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
    }

    /// Whether `text` says `words`, line for line, however far in either stands.
    private static func says(_ text: String, _ words: String) -> Bool {
        unfolded(text).contains(unfolded(words))
    }

    /// Where in `text` the mark is, that what comes before and after it can be told.
    private static func position(of mark: String, in text: String) throws -> Int {
        let at = try #require(text.range(of: mark), "\(mark) is not there")
        return text.distance(from: text.startIndex, to: at.lowerBound)
    }

    /// The source from a mark on, cut where the next part begins.
    private static func part(_ text: String, from head: String, until tail: String) throws -> String {
        let start = try #require(text.range(of: head), "\(head) is not there")
        let end = try #require(text.range(of: tail, range: start.upperBound..<text.endIndex), "\(tail) does not follow \(head)")
        return String(text[start.lowerBound..<end.lowerBound])
    }

    @Test("In the regular width the roster is one column of a split view and the conversation stands beside it; in the compact it is a stack, as before")
    func whereEachWidthPutsIt() throws {
        let roster = try Self.source("RosterScreen.swift")
        #expect(roster.contains("@Environment(\\.horizontalSizeClass) private var horizontalSizeClass"))
        let body = try Self.part(roster, from: "var body: some View {", until: "// Named before this screen stood")
        let wide = try Self.part(body, from: "if regular {", until: "} else {")
        let split = """
            NavigationSplitView(columnVisibility: $columnVisibility) {
                roster
            } detail: {
                beside
            }
            """
        #expect(Self.says(wide, split))
        let narrow = try Self.part(roster, from: "NavigationStack(path: pushed) {", until: "// Named before this screen stood")
        let stack = """
            NavigationStack(path: pushed) {
                roster
                    .navigationDestination(for: ConversationRoute.self) { route in
                        destination(route)
            """
        // The stack keeps what led from the roster to a conversation before.
        #expect(Self.says(narrow, stack))
        // A line of the roster is chosen where there is room for both, and pushed on where there is not.
        #expect(roster.contains("List(selection: chosen) { rows }"))
        #expect(roster.contains("NavigationLink(value: ConversationRoute(conversationId: conversation.id, locate: nil))"))
        // Pushed onto — a line tapped — the stack asks for nothing first: what was asked for and not
        // had yet would stand in that one's place were it found after. Let go from — a page going
        // back — asks as before, and so does a change of width, which sets the stack itself.
        let stackBinding = try Self.part(roster, from: "private var pushed: Binding<[ConversationRoute]> {", until: "/// The list, and where it leads")
        #expect(Self.says(stackBinding, "get: { path }"))
        #expect(Self.says(stackBinding, """
            if routes.count >= path.count, routes.last != path.last { selection.unask() }
            path = routes
            """))
    }

    @Test("What stands beside the roster is the conversation chosen, told apart by the choosing; nothing chosen says where to choose from")
    func besideTheRoster() throws {
        let roster = try Self.source("RosterScreen.swift")
        let beside = try Self.part(roster, from: "private var beside: some View {", until: "/// What is said for a conversation asked for")
        let shown = """
            NavigationStack {
                AgentConversationScreen(
                    conversation: conversation,
                    list: list,
                    locate: choice.locating,
                    onOpenOthers: openOthers,
                    onSwitched: { id in selection.showInstead(id) }
                )
                .environment(\\.rosterBeside, true)
            }
            .id(choice.serial)
            """
        // Keyed by which choosing it is: what it holds is never another conversation's, nor the
        // last choosing's — while another of the agent's conversations shown in its place, the
        // same choosing, keeps what it holds.
        #expect(Self.says(beside, shown))
        let empty = """
            ContentUnavailableView(
                "Choose a conversation",
            """
        #expect(Self.says(beside, empty))
        // What is asked for and not had yet says so before what was chosen shows: the place is the
        // asking's (`ConversationSelectionTests.anAskingOwnsThePlace`).
        let status = try Self.position(of: "if let asked = selection.asked {", in: beside)
        let standing = try Self.position(of: "} else if let list, let choice = selection.choice,", in: beside)
        #expect(status < standing)
        // A line chosen stands the agent's own conversation there.
        let chosen = try Self.part(roster, from: "private var chosen: Binding<String?> {", until: "/// What stands beside the roster")
        #expect(Self.says(chosen, "list?.conversations.first { $0.id == choice.conversationId }?.agentId"))
        #expect(Self.says(chosen, "RosterPresentation.mainConversation(of: agentId, in: list?.conversations ?? [])"))
        #expect(Self.says(chosen, "selection.select(main.id)"))
    }

    @Test("The conversation beside the roster is on a stack of its own, and the tab bar stays: the screen is the tabs' still")
    func itsOwnStack() throws {
        let roster = try Self.source("RosterScreen.swift")
        let beside = try Self.part(roster, from: "private var beside: some View {", until: "/// What is said for a conversation asked for")
        // Its title bar, its menu of the agent's conversations, a task's page it opens: each needs
        // a stack to stand on, and what it pushes covers its column alone.
        let stack = try Self.part(beside, from: "NavigationStack {", until: ".id(choice.serial)")
        #expect(Self.says(stack, """
            AgentConversationScreen(
                conversation: conversation,
                list: list,
                locate: choice.locating,
                onOpenOthers: openOthers,
                onSwitched: { id in selection.showInstead(id) }
            )
            """))
        // The stack is keyed by the choosing, so that each choosing of a conversation starts its own.
        #expect(Self.says(beside, ".id(choice.serial)"))
        // Told that the roster stands beside it, the conversation lets the tab bar be.
        #expect(Self.says(stack, ".environment(\\.rosterBeside, true)"))
        let screen = try Self.source("ConversationScreen.swift")
        #expect(screen.contains("@Environment(\\.rosterBeside) private var rosterBeside"))
        #expect(Self.says(screen, ".toolbar(rosterBeside ? .automatic : .hidden, for: .tabBar)"))
        // And nowhere else — pushed on a stack, or in a sheet — where the tab bar goes as before.
        #expect(roster.contains("static let defaultValue = false"))
    }

    @Test("Every way onto a conversation from the first screen goes by the one door: beside the roster, or pushed")
    func theOneDoor() throws {
        let roster = try Self.source("RosterScreen.swift")
        let door = try Self.part(roster, from: "private func show(_ route: ConversationRoute) {", until: "/// Whether the list may have a page behind")
        let belongs = try Self.position(of: "selection.installationChanged(to: installation?.id)", in: door)
        let asked = try Self.position(of: "selection.ask(route.conversationId, locating: route.locate, read: conversationIds, moreBehind: moreBehind)", in: door)
        let pushed = try Self.position(of: "path = [route]", in: door)
        #expect(belongs < asked && asked < pushed, "of the installation shown, whichever it is now; beside the roster where there is room for both, else pushed")
        // A banner's, the box's: all through it.
        let banner = """
            guard let route else { return }
            show(route)
            opening = nil
            """
        #expect(Self.says(roster, banner))
        #expect(roster.contains("show(ConversationRoute(conversationId: conversation.id, locate: entry.item.id))"))
    }

    @Test("The choice is let go by the list and by a change of installation, and keeps its place across a change of width")
    func keptAndLetGo() throws {
        let roster = try Self.source("RosterScreen.swift")
        #expect(roster.contains(".onChange(of: conversationIds) { _, ids in selection.reconcile(with: ids) }"))
        // What stood there, and what was asked for, was the one before's — kept when a route made
        // another installation the one shown in the very change (`ConversationSelectionTests`).
        #expect(roster.contains(".onChange(of: installation?.id) { _, id in selection.installationChanged(to: id) }"))
        let width = try Self.part(roster, from: ".onChange(of: regular) { _, regular in", until: "// Another installation is the one shown")
        // Wider: what was on top of the stack stands beside the roster.
        #expect(Self.says(width, "if let top = path.last { selection.select(top.conversationId, locating: top.locate) }"))
        // Narrower: what stood beside the roster is pushed, and nothing is chosen.
        let narrower = """
            if let choice = selection.choice {
                path = [ConversationRoute(conversationId: choice.conversationId, locate: choice.locating)]
            }
            selection.clear()
            """
        #expect(Self.says(width, narrower))
    }

    @Test("A task's page names a conversation by its id alone: one the list has not read is read for, asked again after every page — the last one too — and only then stands beside the roster, or goes on the stack where the width turned compact")
    func aConversationTheListHasNotRead() throws {
        let roster = try Self.source("RosterScreen.swift")
        #expect(roster.contains(".task(id: selection.asked) { await readWhatWasAsked() }"))
        let reading = try Self.part(roster, from: "private func readWhatWasAsked() async {", until: "/// A conversation opened from here on the stack")
        // The list itself where its first page was not read in this run of the app — and nothing
        // coming of it is said so.
        let neverRead = try Self.position(of: "if list.firstPageReads == 0 {", in: reading)
        let loaded = try Self.position(of: "await list.load()", in: reading)
        let nothingCame = try Self.position(of: "if list.firstPageReads == 0 { selection.askingUnreadable() }", in: reading)
        #expect(neverRead < loaded && loaded < nothingCame)
        // Asked again at the top of every round, before a page is read: once the list has it — on
        // the last page too, which leaves no page behind — no page more is read. And the round is
        // entered only while it is still asked for.
        let round = try Self.position(of: "while !Task.isCancelled, case .reading(conversationId, _)? = selection.asked {", in: reading)
        let askedAgain = try Self.position(of: "switch selection.ask(conversationId, locating: locating, read: list.conversations.map(\\.id), moreBehind: list.nextCursor != nil) {", in: reading)
        let page = try Self.position(of: "await list.loadMore()", in: reading)
        #expect(round < askedAgain && askedAgain < page)
        // Found where the width turned compact meanwhile: it goes on the stack, and nothing is chosen.
        #expect(Self.says(reading, """
            if !regular {
                path = [ConversationRoute(conversationId: conversationId, locate: locating)]
                selection.clear()
            }
            return
            """))
        // A page behind the first that a whole read of the list let go — the list was read whole
        // meanwhile, and that read has ended (`ConversationsFlow.loadMore`): asked again from where
        // the list stands, before the page is said to have not come.
        let letGo = try Self.position(of: "if list.firstPageReads != reads { continue }", in: reading)
        let notCame = try Self.position(of: "if list.nextCursor == behind {", in: reading)
        #expect(page < letGo && letGo < notCame)
        #expect(Self.says(reading, "let reads = list.firstPageReads\nlet behind = list.nextCursor\nawait list.loadMore()"))

        // A conversation opened on the stack meanwhile — the width having turned compact while the
        // list was read for another — ends the asking: found after, it would stand in that one's place.
        // And what stood in the other width goes with the opening, whichever width it lands in: a
        // change of width in the same update carries what stood there over, and would carry it over
        // the conversation opened.
        let door = try Self.part(roster, from: "private func show(_ route: ConversationRoute) {", until: "/// Whether the list may have a page behind")
        let asked = try Self.position(of: "selection.ask(route.conversationId, locating: route.locate, read: conversationIds, moreBehind: moreBehind)", in: door)
        let stackLetGo = try Self.position(of: "path = []", in: door)
        let unasked = try Self.position(of: "selection.unask()", in: door)
        let besideLetGo = try Self.position(of: "selection.clear()", in: door)
        let pushed = try Self.position(of: "path = [route]", in: door)
        // Beside the roster: the stack of the compact width is let go after the asking. On the stack:
        // what stood beside the roster is let go before the pushing.
        #expect(asked < stackLetGo && stackLetGo < unasked && unasked < besideLetGo && besideLetGo < pushed)
        // A page that did not come ends the reading, said so.
        #expect(Self.says(reading, """
            if list.nextCursor == behind {
                selection.askingUnreadable()
                return
            }
            """))
        // The door says whether the list may have a page behind: it has one, or its first page was
        // not read in this run of the app.
        #expect(roster.contains("$0.nextCursor != nil || $0.firstPageReads == 0"))
        // Said in the empty state's place, in the catalog.
        let words = try Self.part(roster, from: "private func askingWords(_ asked: ConversationSelection.Asked) -> Text {", until: "/// A conversation opened from here (`INV-2688`)")
        #expect(Self.says(words, "case .reading: Text(\"Reading the list for the conversation you asked for.\")"))
        #expect(Self.says(words, "case .missing: Text(\"That conversation is not in the list. It may have been archived.\")"))
        #expect(Self.says(words, "case .unreadable: Text(\"The list could not be read further. Check the connection and try again.\")"))
    }

    @Test("Another of the agent's conversations chosen from the title's menu is told back to where the screen was opened from, so that a change of width keeps it")
    func theMenuTellsWhereItCameFrom() throws {
        let screen = try Self.source("ConversationScreen.swift")
        let agent = try Self.part(screen, from: "struct AgentConversationScreen: View {", until: "/// This agent's conversations as the list has them")
        #expect(Self.says(agent, """
            onSwitch: { id in
                conversationId = id
                onSwitched(id)
            }, onOpenOthers: onOpenOthers
            """))
        let roster = try Self.source("RosterScreen.swift")
        // Beside the roster: the choice names it, the same showing.
        #expect(roster.contains("onSwitched: { id in selection.showInstead(id) }"))
        // On the stack: the route pushed names it, with nothing left to find.
        let pushed = try Self.part(roster, from: "private func destination(_ route: ConversationRoute) -> some View {", until: "/// The box on the first screen was tapped")
        let told = try Self.position(of: "onSwitched: { id in", in: pushed)
        let names = try Self.position(of: "path[path.count - 1] = ConversationRoute(conversationId: id, locate: nil)", in: pushed)
        #expect(told < names, "the conversation the person is in, from here on")
        #expect(Self.says(pushed, """
            guard path.last == route else { return }
            path[path.count - 1] = ConversationRoute(conversationId: id, locate: nil)
            """))
    }

    @Test("Where the roster has room beside it, a line is a button of its own: chosen already, a tap still stands the agent's own conversation there")
    func aLineIsTappedHoweverChosen() throws {
        let roster = try Self.source("RosterScreen.swift")
        let button = """
            Button {
                selection.select(conversation.id)
            } label: {
                content
            }
            .buttonStyle(.plain)
            .tag(row.agent.id)
            } else {
            """
        #expect(Self.says(roster, button), "where the roster has room beside it, and the stack's link after it")
    }

    @Test("A task's page sends its conversation beside the roster where the roster has room for it, and pushes it where it has not")
    func aTasksPage() throws {
        let page = try Self.source("BoardScreen.swift")
        #expect(page.contains("@Environment(\\.openTaskConversation) private var openTaskConversation"))
        let rows = try Self.part(page, from: "private var standing: some View {", until: "if let due = shown.due {")
        let beside = try Self.position(of: "openTaskConversation(conversations.connectionId, conversation)", in: rows)
        let pushed = try Self.position(of: "NavigationLink {", in: rows)
        #expect(beside < pushed, "the one where the tabs say so, the other where they say nothing")
        // The tabs say so only where the roster has room beside it, and the banner's route goes the same way.
        let tabs = try Self.source("LumenBoxApp.swift")
        #expect(tabs.contains(".environment(\\.openTaskConversation, openTaskConversation)"))
        #expect(tabs.contains("guard horizontalSizeClass == .regular else { return nil }"))
        #expect(tabs.contains("showConversation(installationId, conversationId: conversationId, itemId: nil)"))
        let banners = """
            case .conversation(let installationId, let conversationId, let itemId):
                showConversation(installationId, conversationId: conversationId, itemId: itemId)
            """
        #expect(Self.says(tabs, banners))
    }

    @Test("A sheet is its own place: the conversation a task's page names opens in it, as on a phone")
    func aSheetKeepsItsOwn() throws {
        let conversation = try Self.source("ConversationScreen.swift")
        let sheet = try Self.position(of: ".sheet(isPresented: workShown) {", in: conversation)
        let kept = try Self.position(of: ".environment(\\.openTaskConversation, nil)", in: conversation)
        let next = try Self.position(of: ".sheet(item: preview)", in: conversation)
        #expect(sheet < kept && kept < next, "said of the sheet's content, and of nothing after it")
    }

    @Test("The empty state's words are in the catalog, in Chinese, naming an agent and a conversation as the app does")
    func words() throws {
        let data = try Data(contentsOf: Self.root.appendingPathComponent("App/Localizable.xcstrings"))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(json["strings"] as? [String: Any])
        #expect(Self.chinese("Choose a conversation", in: strings) == "选择一段对话")
        let line = try #require(Self.chinese("Choose an agent on the left. Its conversation opens here.", in: strings))
        #expect(line.contains("智能体") && line.contains("对话"))
        // And what is said for a conversation asked for and standing there not yet, or not to be had.
        let asked = [
            "Reading the list for the conversation you asked for.": "正在读取对话列表，找到你要打开的那段对话。",
            "That conversation is not in the list. It may have been archived.": "列表里没有这段对话，它可能已经归档。",
            "The list could not be read further. Check the connection and try again.": "无法继续读取对话列表。请检查连接后重试。",
        ]
        for (words, said) in asked {
            #expect(Self.chinese(words, in: strings) == said)
        }
    }

    private static func chinese(_ key: String, in strings: [String: Any]) -> String? {
        let entry = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
        return ((entry?["zh-Hans"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
    }
}
