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
        let narrow = try Self.part(roster, from: "NavigationStack(path: $path) {", until: "// Named before this screen stood")
        let stack = """
            NavigationStack(path: $path) {
                roster
                    .navigationDestination(for: ConversationRoute.self) { route in
                        destination(route)
            """
        // The stack keeps what led from the roster to a conversation before.
        #expect(Self.says(narrow, stack))
        // A line of the roster is chosen where there is room for both, and pushed on where there is not.
        #expect(roster.contains("List(selection: chosen) { rows }"))
        #expect(roster.contains("NavigationLink(value: ConversationRoute(conversationId: conversation.id, locate: nil))"))
    }

    @Test("What stands beside the roster is the conversation chosen, told apart by the choice; nothing chosen says where to choose from")
    func besideTheRoster() throws {
        let roster = try Self.source("RosterScreen.swift")
        let beside = try Self.part(roster, from: "private var beside: some View {", until: "/// A conversation opened from here (`INV-2688`)")
        let shown = """
            NavigationStack {
            AgentConversationScreen(conversation: conversation, list: list, locate: choice.locating, onOpenOthers: openOthers)
                .environment(\\.rosterBeside, true)
            }
            .id(choice)
            """
        // Keyed by the choice: what it holds is never another conversation's, nor the last choosing's.
        #expect(Self.says(beside, shown))
        let empty = """
            ContentUnavailableView(
                "Choose a conversation",
            """
        #expect(Self.says(beside, empty))
        // A line chosen stands the agent's own conversation there.
        let chosen = try Self.part(roster, from: "private var chosen: Binding<String?> {", until: "/// What stands beside the roster")
        #expect(Self.says(chosen, "list?.conversations.first { $0.id == choice.conversationId }?.agentId"))
        #expect(Self.says(chosen, "RosterPresentation.mainConversation(of: agentId, in: list?.conversations ?? [])"))
        #expect(Self.says(chosen, "selection.select(main.id)"))
    }

    @Test("The conversation beside the roster is on a stack of its own, and the tab bar stays: the screen is the tabs' still")
    func itsOwnStack() throws {
        let roster = try Self.source("RosterScreen.swift")
        let beside = try Self.part(roster, from: "private var beside: some View {", until: "/// A conversation opened from here (`INV-2688`)")
        // Its title bar, its menu of the agent's conversations, a task's page it opens: each needs
        // a stack to stand on, and what it pushes covers its column alone.
        let stack = try Self.part(beside, from: "NavigationStack {", until: ".id(choice)")
        #expect(Self.says(stack, "AgentConversationScreen(conversation: conversation, list: list, locate: choice.locating, onOpenOthers: openOthers)"))
        // The stack is keyed by the choice, so that each choosing of a conversation starts its own.
        #expect(Self.says(beside, ".id(choice)"))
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
        let door = try Self.part(roster, from: "private func show(_ route: ConversationRoute) {", until: "/// A conversation opened from here on the stack")
        let beside = try Self.position(of: "selection.select(route.conversationId, locating: route.locate)", in: door)
        let pushed = try Self.position(of: "path = [route]", in: door)
        #expect(beside < pushed, "the conversation beside the roster where there is room for both, else pushed")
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
        #expect(roster.contains(".onChange(of: installation?.id) { _, _ in selection.clear() }"))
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
    }

    private static func chinese(_ key: String, in strings: [String: Any]) -> String? {
        let entry = (strings[key] as? [String: Any])?["localizations"] as? [String: Any]
        return ((entry?["zh-Hans"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
    }
}
