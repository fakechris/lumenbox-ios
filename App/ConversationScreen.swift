import AVFoundation
import LumenBoxAuth
import LumenBoxContract
import LumenBoxStorage
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ConversationSource: View {
    @Environment(AppModel.self) private var model
    let connection: InstallationConnection?

    var body: some View {
        if model.installations.count > 1, let connection {
            Label(connection.displayName, systemImage: connection.kind == .personalMac ? "desktopcomputer" : "building")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity)
                .background(.bar)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(connection.displayName)
                .accessibilityIdentifier("conversation.connection")
        }
    }
}

/// An agent's conversation, with its others a tap away (`INV-2697`): the title is a menu of this
/// agent's conversations as the list has them — its own first — and choosing one shows it in this
/// place. A roster line is an agent, never a conversation; this is where its conversations are.
struct AgentConversationScreen: View {
    let list: ConversationsFlow
    /// The item a box or a notification named (`INV-2698`): its card is found and opened once the
    /// agent's waiting is read.
    var locate: String? = nil
    /// 「还有 n 条 ›」on the line a finished agent leaves: to the tightest of what waits elsewhere.
    var onOpenOthers: () -> Void = {}
    /// Another of them was chosen, and where this screen was opened from is told (`RosterScreen`):
    /// there the conversation the person is in is what a change of width keeps.
    var onSwitched: (String) -> Void = { _ in }
    @State private var conversationId: String
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    init(
        conversation: Conversation,
        list: ConversationsFlow,
        locate: String? = nil,
        onOpenOthers: @escaping () -> Void = {},
        onSwitched: @escaping (String) -> Void = { _ in }
    ) {
        self.list = list
        self.locate = locate
        self.onOpenOthers = onOpenOthers
        self.onSwitched = onSwitched
        _conversationId = State(initialValue: conversation.id)
    }

    var body: some View {
        ConversationScreen(
            flow: list.conversation(conversationId), list: list, siblings: siblings,
            locate: locate, onSwitch: { id in
                conversationId = id
                onSwitched(id)
            }, onOpenOthers: onOpenOthers
        )
        .id(conversationId)
        .onChange(of: model.installations.contains { $0.id == list.connectionId }, initial: false) { _, shown in
            // Signed out of, its access removed, the Mac forgotten: back to the roster.
            if !shown { dismiss() }
        }
        // Another installation was chosen, or a notification named one: what is shown belongs to
        // the installation before.
        .onChange(of: model.currentInstallation?.id, initial: false) { _, _ in
            dismiss()
        }
    }

    /// This agent's conversations as the list has them: its own first, then the latest written.
    private var siblings: [Conversation] {
        guard let agentId = list.conversations.first(where: { $0.id == conversationId })?.agentId else { return [] }
        return list.conversations
            .filter { $0.agentId == agentId }
            .sorted { lhs, rhs in
                let own = lhs.kind == .known(.main)
                if own != (rhs.kind == .known(.main)) { return own }
                return (lhs.updatedAt ?? "") > (rhs.updatedAt ?? "")
            }
    }
}

/// One conversation on the phone (`ConversationFlow`): the record, the agent's words as they come,
/// and the person's own — sent once however the way behaves. Its stream is read while the screen is
/// on, and no longer.
///
/// The screen's texture (`INV-2281`): the stream never pulls the person back to the bottom while
/// they are reading earlier words (a capsule counts what is new instead), consecutive thinking and
/// tool steps fold into one low-contrast capsule, the agent's working indicator breathes only while
/// the host is reachable and a turn is really running, and the moments that matter tap the wrist.
struct ConversationScreen: View {
    let flow: ConversationFlow
    let list: ConversationsFlow
    /// The agent's other conversations, when it has more than one (`AgentConversationScreen`).
    var siblings: [Conversation] = []
    /// Another of them was chosen to be shown in this one's place.
    var onSwitch: (String) -> Void = { _ in }
    /// 「还有 n 条 ›」on the line a finished agent leaves (`INV-2698`): to the tightest of what
    /// waits elsewhere.
    var onOpenOthers: () -> Void = {}
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    /// The roster stands beside this conversation, on an iPad in its regular width (`INV-2688`).
    @Environment(\.rosterBeside) private var rosterBeside
    @Environment(\.signInAgain) private var signInAgain
    let isSidechat: Bool
    @State private var sidechat: SidechatRoute?
    /// What is shown of them here; every change is kept in `model.drafts`, where it outlives this screen.
    @State private var sidechatDrafts: [String: SidechatDrafts] = [:]
    @State private var recoveredQuestion: String?
    @State private var sidechatSupported = false
    @State private var drafting = ""
    @State private var attachments: [Upload] = []
    @State private var photos: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var uploadingCount = 0
    @State private var sending = false
    @State private var problem: InstallationProblem?
    @State private var failedUploads: [FailedUpload] = []
    @State private var showingFailedUploads = false

    private struct FailedUpload: Identifiable {
        let id: String
        let name: String
        let error: any Error
        let retry: ConversationUpload?
    }
    /// The files a message refused for good had that the server has let go of since, by name: put
    /// back, the words are, and these are not — the person chooses them again (`INV-2993`).
    @State private var filesGone: [String] = []
    /// Whether this composer is the one on screen. An upload can land after the person has left;
    /// then this composer's words are not what is kept — the draft as it stands gets the upload.
    @State private var onScreen = false
    @State private var voice = VoiceMemo()
    /// Where the person is reading: at the bottom, or up in earlier words (`INV-2281`).
    @State private var anchor = ConversationScrollAnchor()
    @State private var legacyScroll = LegacyScrollObserver()
    /// The honest working indicator (`INV-2281`).
    @State private var working = HonestWorkingStateMachine()
    @State private var collapsedTurns: Set<String> = []
    /// Process capsules opened by hand or by a search hit.
    @State private var expandedGroups: Set<String> = []
    @State private var exporting = false
    @State private var showingQuestions = false
    @State private var questionTarget: String?
    @AccessibilityFocusState private var focusedQuestion: String?
    @State private var searching = false
    @State private var query = ""
    @State private var searchIndex: Int?
    /// Whether the agent's first words of the turn were already felt.
    @State private var feltFirstWord = false
    /// The questions and cards already felt as they arrived.
    @State private var feltQuestionIDs: Set<String> = []
    /// The last message of the record as it was last looked at: what comes after it is news.
    @State private var lastKnownMessageID: String?
    /// The list's scroll proxy, kept so the search bar and the capsule can scroll it.
    @State private var scrollProxy: ScrollViewProxy?
    /// Where the dock stands from showing to showing (`INV-2698`).
    @State private var dock = NeedDockState()
    /// The item a box or a notification named: the dock finds it and opens its card.
    @State private var toLocate: String?
    /// The card just found is marked for a moment, then is only a card again.
    @State private var dockMarked = false
    /// Whether the composer has the keyboard, and whether the search field has it. With either
    /// up, the words have the room: the dock is one line and the bar of the agent's work is put
    /// away (`NeedDockLayout`).
    @FocusState private var composing: Bool
    @State private var editor = ComposerEditor()

    private final class ComposerEditor {
        weak var field: UITextView?
    }

    @FocusState private var searchFocused: Bool
    /// The height on show, as an open card is measured against it (`NeedDockLayout.openAtMost`).
    @State private var pageHeight: CGFloat = 0
    /// A task named in the words was tapped: its page opens here.
    @State private var openedWork: WorkRoute?
    /// The agent's unfinished work, opened from the bar at the top.
    @State private var workShown = false
    /// The background runs this conversation sent out (`ForksFlow`, `INV-2996`): counted in the bar
    /// at the top, and opened from it.
    @State private var runs: ForksFlow?
    @State private var runsShown = false
    @State private var opening: String?
    @State private var preview: PreparedPreviewFile?
    @State private var previewProblem: InstallationProblem?

    init(
        flow: ConversationFlow,
        list: ConversationsFlow,
        isSidechat: Bool = false,
        siblings: [Conversation] = [],
        locate: String? = nil,
        onSwitch: @escaping (String) -> Void = { _ in },
        onOpenOthers: @escaping () -> Void = {}
    ) {
        self.flow = flow
        self.list = list
        self.isSidechat = isSidechat
        self.siblings = siblings
        self.onSwitch = onSwitch
        self.onOpenOthers = onOpenOthers
        _toLocate = State(initialValue: locate)
    }

    private var trimmed: String { drafting.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var timeline: [ConversationTimelineItem] {
        ConversationTimeline.build(from: flow.displayedMessages, echoes: flow.echoes)
    }

    private var liveProcess: (group: ProcessGroup?, visibleText: String) {
        var result = ConversationTimeline.liveProcessGroup(
            from: flow.displayedLive, isWorking: flow.displayedLive.running && working.phase == .working
        )
        // Out of reach, nothing is under way: the steps are shown as they stood, without the breath.
        if !hostIsReachable { result.group = result.group?.asItStood() }
        return result
    }

    private var searchMatches: [ConversationSearch.Match] {
        ConversationSearch.matches(query: query, in: timeline)
    }

    /// The host is reachable while the stream stands open; a personal Mac that is asleep or out of
    /// reach is not, whatever the stream last said.
    private var hostIsReachable: Bool {
        if flow.isPersonalMac, model.personal(flow.connectionId).isAsleepOrAway { return false }
        return flow.streamConnected
    }

    private var hostIsSleeping: Bool {
        flow.isPersonalMac && model.personal(flow.connectionId).isAsleep
    }

    // MARK: - What the page stands on (`INV-2698`)

    private var connection: InstallationConnection? {
        model.installations.first { $0.id == flow.connectionId }
    }

    private func sidechatDraft(for id: String) -> Binding<SidechatDrafts> {
        Binding(get: {
            sidechatDrafts[id] ?? model.drafts.sidechat(installation: flow.connectionId, conversation: flow.conversationId, message: id)
        }, set: {
            sidechatDrafts[id] = $0
            model.drafts.keep($0, installation: flow.connectionId, conversation: flow.conversationId, message: id)
        })
    }

    private var recovered: Binding<String> {
        Binding(get: {
            recoveredQuestion ?? model.drafts.recoveredQuestion(installation: flow.connectionId, conversation: flow.conversationId)
        }, set: {
            recoveredQuestion = $0
            model.drafts.keepRecovered($0, installation: flow.connectionId, conversation: flow.conversationId)
        })
    }

    private var mainChat: Bool {
        guard !isSidechat, let chat = list.conversations.first(where: { $0.id == flow.conversationId }) else { return false }
        return chat.kind == .known(.main) && chat.mainConversationId == nil && flow.canWrite
    }

    private var agentId: String? {
        list.conversations.first { $0.id == flow.conversationId }?.agentId
    }

    /// The installation's inbox: what waits in it, and the answers made from the dock.
    private var inbox: InboxFlow? {
        connection.map { model.inbox(for: $0) }
    }

    /// The agent's items in the one order of what waits (`NeedDock.entries`).
    private var dockEntries: [InboxItem] {
        agentId.map { NeedDock.entries(for: $0, of: inbox?.items ?? []) } ?? []
    }

    /// The keyboard is on screen: the composer's or the search field's.
    private var keyboardUp: Bool { composing || searchFocused }

    /// How the dock, the bar at the top and the composer stand (`NeedDockLayout`).
    private var dockLayout: NeedDockLayout.Layout {
        NeedDockLayout.resolve(waiting: dockEntries.count, opened: dock.isOpen, keyboardUp: keyboardUp)
    }

    /// Nothing can be asked of the installation now: a personal Mac asleep or away, or a
    /// conversation this phone may not write in.
    private var dockReadOnly: Bool {
        !flow.canWrite || (flow.isPersonalMac && model.personal(flow.connectionId).isAsleepOrAway)
    }

    /// The agent's work (`RosterFlow.agentWork`): its bar at the top and the tasks its words name.
    private var workSnapshot: WorkPage {
        connection.map { model.roster(for: $0) }?.agentWork[agentId ?? ""] ?? WorkPage(items: [])
    }

    private var boardFlow: BoardFlow? {
        connection.map { model.board(for: $0) }
    }

    /// What a reading of the background runs is keyed on (`INV-2996`): when any of it moves, they
    /// are read again.
    private struct RunsReading: Equatable {
        let conversation: String
        let changes: Int64
        let turn: String?
        let running: Bool
        let connected: Bool
    }

    /// The background runs this conversation sent out (`GET /conversations/{id}/forks`), for the
    /// bar at the top. A server without them shows no bar. After the first reading, once for a run
    /// of changes rather than one each: the reading is begun again as the key moves, and the one
    /// on its way, still waiting, is dropped.
    private func readRuns() async {
        guard let connection else { return }
        let runs = self.runs ?? model.backgroundRuns(for: connection)
        let first = self.runs == nil
        self.runs = runs
        if !first {
            do {
                try await Task.sleep(for: .milliseconds(300))
            } catch {
                return
            }
        }
        await runs.load(.conversation(flow.conversationId))
    }

    /// What the rows of the stream are handed: where a task named in the words goes, and what a
    /// file the agent sent opens as (`ConversationSurroundings`).
    private var surroundings: ConversationSurroundings {
        ConversationSurroundings(
            work: workSnapshot.items,
            openFile: openAttachment,
            loadFile: loadAttachment
        )
    }

    private var conversationPage: some View {
        page
            .conversationOpenings(
                work: workSnapshot.items,
                board: boardFlow,
                list: list,
                openedWork: $openedWork,
                workShown: $workShown,
                preview: $preview,
                previewProblem: $previewProblem
            )
            // Read as the conversation appears, and again as something happens that may have sent
            // a run out or ended one: a change on the installation (`fork` changes come there
            // too), the agent's turn starting or ending, the line coming back.
            .task(id: RunsReading(
                conversation: flow.conversationId,
                changes: list.durableSeq,
                turn: flow.displayedLive.turnId,
                running: flow.displayedLive.running,
                connected: flow.streamConnected
            )) {
                await readRuns()
            }
            .sheet(isPresented: $showingQuestions, onDismiss: finishQuestionPreview) {
                QuestionHistory(questions: ConversationTimeline.questions(in: timeline), hasOlder: flow.hasOlder) { id in
                    questionTarget = id
                    showingQuestions = false
                }
            }
            .sheet(isPresented: $runsShown) {
                if let runs {
                    BackgroundRunsSheet(runs: runs, conversations: list)
                }
            }
            .navigationTitle(title)
            .safeAreaInset(edge: .top, spacing: 0) { ConversationSource(connection: connection) }
        .navigationBarTitleDisplayMode(.inline)
    }

    var body: some View {
        conversationPage
        .task(id: mainChat) {
            sidechatSupported = false
            guard mainChat else { return }
            let supported = await list.supportsSidechat()
            if !Task.isCancelled { sidechatSupported = supported }
        }
        .sheet(item: $sidechat, onDismiss: { anchor.endPreview(target: nil) }) { route in
            SidechatSheet(route: route, main: flow, list: list,
                          drafts: sidechatDraft(for: route.id),
                          recoveredQuestion: recovered)
        }
        .sheet(isPresented: $exporting) { MessageExportSheet(flow: flow) }
        // Entering a conversation, the tab bar goes: the room is the conversation's (`INV-2698`) —
        // not where the roster stands beside it: there the screen is the tabs' still (`INV-2688`).
        .toolbar(rosterBeside ? .automatic : .hidden, for: .tabBar)
        .toolbar {
            // More than one conversation to this agent: the title says which is shown, and opens
            // the others (`INV-2697`).
            if siblings.count > 1 {
                ToolbarItem(placement: .principal) {
                    Menu {
                        ForEach(siblings) { conversation in
                            Button(conversation.title) { onSwitch(conversation.id) }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(title).lineLimit(1)
                            Image(systemName: "chevron.down")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("conversation.switch")
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !flow.canWrite {
                    Image(systemName: "lock")
                        .accessibilityLabel("Read only")
                }
                Button {
                    composing = false
                    searchFocused = false
                    exporting = true
                } label: {
                    Label("Share as image", systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("conversation.export")
                Button {
                    anchor.beginPreview()
                    composing = false
                    searchFocused = false
                    showingQuestions = true
                } label: {
                    Label("Question history", systemImage: "list.number")
                }
                .accessibilityIdentifier("conversation.questions")
                Button {
                    searching.toggle()
                    if !searching {
                        query = ""
                        searchIndex = nil
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel("Search this conversation")
            }
        }
        .task {
            ChatHaptics.prepare()
            // What the record already holds is not news; only what comes after it is.
            lastKnownMessageID = flow.messages.last?.id
            // What waits in this installation was not read yet (a conversation opened from
            // elsewhere than the first screen): the dock stands on it.
            if let inbox, inbox.phase == .idle { await inbox.load() }
            await flow.start()
            list.markRead(flow.conversationId)
            markOpened()
            updateWorking()
            if let connection, inbox?.items.contains(where: { $0.approval != nil && $0.agentId == agentId }) == true {
                await model.receipts(for: connection).load()
            }
        }
        // The agent's work — the bar at the top and the tasks its words name — is
        // read now and again with the roster while this conversation is on screen (`RosterFlow.follow`).
        .task(id: agentId) {
            guard let agentId, let roster = connection.map({ model.roster(for: $0) }) else { return }
            roster.follow(agentId)
            await roster.loadWork(agentId: agentId)
        }
        // Who is signed in here, for the words about to be sent (`INV-2995`).
        .task(id: flow.connectionId) {
            await identity?.load()
        }
        // Written in while the person is here: read as it arrives, so only what comes after they
        // leave is news.
        .onChange(of: list.conversations.first { $0.id == flow.conversationId }?.updatedAt) { _, _ in
            markOpened()
        }
        // What was being written when the person left this conversation: back whole, attachments
        // too, and only from this conversation of this installation (`ConversationDrafts`, `INV-2666`).
        .onAppear {
            onScreen = true
            restoreDraft()
        }
        .onChange(of: drafting) { _, _ in keepDraft() }
        .onChange(of: attachments) { _, _ in keepDraft() }
        .onChange(of: composing, initial: true) { _, editing in flow.setComposing(editing) }
        .onDisappear {
            // A back gesture can remove the view before the last edit's onChange runs.
            keepDraft()
            flow.setComposing(false)
            onScreen = false
            voice.cancel()
            working.stop()
            flow.stop()
            markOpened()
            // Nobody's conversation is on screen: the roster reads no agent's work on its own.
            connection.map { model.roster(for: $0) }?.follow(nil)
        }
        .onChange(of: scenePhase) { _, phase in
            // Away from the front, the indicator has nothing true to say.
            if phase != .active { working.stop() } else { updateWorking() }
        }
        .onChange(of: photos) { _, items in
            photos = []
            Task { await upload(items) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            Task { await importFile(result) }
        }
    }

    private var title: String {
        if isSidechat { return String(localized: "Side chat") }
        return list.conversations.first { $0.id == flow.conversationId }?.title ?? String(localized: "Conversation")
    }

    /// What the conversation holds now is read: only what is written after is news to the roster
    /// (`ConversationsFlow.hasNews`, `INV-2697`).
    private func markOpened() {
        if let conversation = list.conversations.first(where: { $0.id == flow.conversationId }) {
            list.markOpened(conversation)
        }
    }

    /// The page itself: the stream, what stands at its edges, and the height on show.
    private var page: some View {
        ScrollViewReader { proxy in
            VStack(spacing: 0) {
                GeometryReader { viewport in
                    timelineList(proxy, viewportHeight: viewport.size.height)
                }
                jumpToBottom
            }
            .onAppear { scrollProxy = proxy }
        }
        // The height on show, measured before the insets at its edges take their share: what an
        // open card is measured against (`NeedDockLayout.openAtMost`). The insets change the safe
        // area, never this frame.
        .background {
            GeometryReader { page in
                Color.clear.preference(key: PageHeightKey.self, value: page.size.height)
            }
        }
        .onPreferenceChange(PageHeightKey.self) { height in
            // Handed to the main actor: the change arrives on a sendable closure.
            Task { @MainActor in pageHeight = height }
        }
        .overlay {
            if flow.phase == .loading {
                ProgressView()
            } else if case .failed(let problem) = flow.phase {
                ContentUnavailableView {
                    Label("Could not read the conversation", systemImage: "exclamationmark.bubble")
                } description: {
                    problem.message
                } actions: {
                    Button("Try again") { Task { await flow.start() } }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                statusBanner
                // What the agent has not finished (`INV-2698`); put away while the keyboard is up.
                AgentWorkBar(snapshot: workSnapshot, hidden: !dockLayout.topBarShown) { workShown = true }
                // The background runs it sent out that still go (`INV-2996`), under the same rule.
                if let runs {
                    BackgroundRunsBar(active: Int(runs.active), hidden: !dockLayout.topBarShown) { runsShown = true }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                // Above the composer and outside what scrolls: what the agent waits for, and
                // — where others read it too — who reads what is about to be sent.
                needDock
                if !dockLayout.composerOneLine && !keyboardUp { audienceNotice }
                composer
            }
            .frame(maxWidth: .infinity)
            .background(Color(uiColor: .systemGroupedBackground))
        }
    }

    /// The list's coordinate space, in which the bottom sentinel is measured.
    private static let timelineSpace = "timeline"

    private func finishQuestionPreview() {
        let target = questionTarget.flatMap { id in timeline.contains { $0.id == id } ? id : nil }
        questionTarget = nil
        anchor.endPreview(target: target)
        guard let target else { return }
        scrollProxy?.scrollTo(target, anchor: .top)
        focusedQuestion = target
    }

    private struct Row: Identifiable {
        let id: String
        let item: ConversationTimelineItem

        var messageID: String? {
            if case .message = item { return id }
            return nil
        }

        var tail: Tail {
            switch item {
            case .message(let message):
                return Tail(id: id, text: message.text, attachments: message.attachments)
            case .processGroup(let group):
                return Tail(id: id, entries: group.entries)
            }
        }
    }

    private struct Tail: Equatable {
        let id: String
        var text: String?
        var attachments: [MessageAttachment]?
        var entries: [ProcessEntry]?
    }

    private func rowID(_ id: String) -> String {
        guard let colon = id.firstIndex(of: ":"),
              let alias = flow.savedRowIDs[String(id[id.index(after: colon)...])] else { return id }
        return String(id[...colon]) + alias
    }

    private func rows(_ items: [ConversationTimelineItem]) -> [Row] {
        var result = items.map { Row(id: rowID($0.id), item: $0) }
        let live = liveProcess
        if let group = live.group {
            result.append(Row(id: "proc:" + flow.liveRowID, item: .processGroup(group)))
        }
        if !live.visibleText.isEmpty {
            let message = Message(id: flow.liveRowID, conversationId: flow.conversationId,
                                  kind: .known(.agent), text: live.visibleText)
            result.append(Row(id: "msg:" + message.id, item: .message(message)))
        }
        return result
    }

    private func timelineList(_ proxy: ScrollViewProxy, viewportHeight: CGFloat) -> some View {
        let items = timeline
        let turns = ProcessTurns(items, record: flow.displayedMessages + flow.echoes)
        let visible = rows(turns.visible(items, collapsed: collapsedTurns))
        return List {
            if flow.hasOlder {
                Section {
                    Button("Load earlier messages") { Task { await flow.loadOlder() } }
                }
            }
            ForEach(visible) { row in
                let item = row.item
                switch item {
                case .message(let message):
                    MessageView(
                        message: message, flow: flow, surroundings: surroundings,
                        earlierDeliveries: turns.earlierDeliveries[message.id] ?? [],
                        installation: connection?.kind ?? .organisation
                    )
                        .modifier(SidechatMenu(message: message, enabled: sidechatSupported && mainChat && message.id != flow.liveRowID,
                                               mainId: flow.conversationId) { route in
                            composing = false
                            anchor.beginPreview()
                            if route.destination == nil, !recovered.wrappedValue.isEmpty {
                                sidechatDraft(for: route.id).wrappedValue.recover(recovered.wrappedValue)
                                recovered.wrappedValue = ""
                            }
                            sidechat = route
                        })
                        .listRowBackground(anchor.readingQuestionID == item.id ? Color.accentColor.opacity(0.12) : nil)
                        .accessibilityFocused($focusedQuestion, equals: item.id)
                        .id(row.id)
                    if let groups = turns.groups[message.id], groups.count > 1 || collapsedTurns.contains(message.id) {
                        turnDisclosure(message.id)
                            .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                            .id("turn:" + message.id)
                    }
                case .processGroup(let group):
                    ProcessCapsule(group: group, rowID: row.id, expandedGroups: $expandedGroups)
                        .id(row.id)
                }
            }
            ForEach(flow.pending) { pending in
                PendingView(pending: pending, flow: flow, restore: { restore(pending) }) {
                    // It would not go: said, and the message stays to be let go of again.
                    if !flow.letGo(of: pending.id) { problem = .unexpected }
                }
                    .id("pending:" + pending.id)
            }
            // Whether the list stands at its bottom: the sentinel sits under the last row, so it
            // is in the list's viewport only while the person reads the newest words.
            GeometryReader { geometry in
                Color.clear.preference(
                    key: ConversationBottomPreferenceKey.self,
                    value: geometry.frame(in: .named(Self.timelineSpace)).maxY <= viewportHeight + 24
                )
            }
            .frame(height: 1)
            .background {
                if #unavailable(iOS 18) {
                    LegacyScrollProbe(observer: legacyScroll, anchor: anchor)
                }
            }
            .id("bottom")
        }
        .accessibilityIdentifier("conversation.timeline." + (visible.last?.item.id ?? "empty"))
        .coordinateSpace(.named(Self.timelineSpace))
        .onChange(of: flow.messages.last?.id) { _, _ in feelNewQuestions() }
        .onChange(of: visible.compactMap(\.messageID)) { old, new in
            anchor.recordAppendedMessages(from: old, to: new)
        }
        .onChange(of: visible.last?.tail) { _, _ in follow(proxy) }
        .onChange(of: flow.pending.map(\.id)) { old, new in
            // One's own words just queued bring the person back to the bottom; one that the server
            // took and removed does not pull them away from what they are reading.
            if new.count > old.count { anchor.userSentMessage() }
            follow(proxy)
        }
        .onChange(of: flow.displayedLive.text) { old, new in
            if old.isEmpty, !new.isEmpty, !feltFirstWord {
                feltFirstWord = true
                ChatHaptics.firstWord()
            }
        }
        .onChange(of: flow.displayedLive.running) { _, running in
            if !running { feltFirstWord = false }
            updateWorking()
        }
        .onChange(of: flow.streamConnected) { _, _ in updateWorking() }
        .onChange(of: flow.isPersonalMac ? model.personal(flow.connectionId).phase : nil) { _, _ in updateWorking() }
        // The person scrolled: at the bottom again, or up in earlier words.
        .modifier(BottomTracking(anchor: anchor))
    }

    private func turnDisclosure(_ turn: String) -> some View {
        let collapsed = collapsedTurns.contains(turn)
        return Button {
            ChatHaptics.tap()
            if collapsed {
                collapsedTurns.remove(turn)
            } else {
                collapsedTurns.insert(turn)
            }
        } label: {
            Label(collapsed ? String(localized: "Show this turn’s steps") : String(localized: "Hide this turn’s steps"),
                  systemImage: collapsed ? "chevron.right" : "chevron.down")
                .font(.subheadline)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("conversation.turn." + turn)
    }

    /// The sentinel can disappear because the answer grew, or because VoiceOver, a status-bar
    /// tap or a gesture scrolled the list. On iOS 17 observe the offset independently of it.
    @MainActor
    private final class LegacyScrollObserver {
        private var observation: NSKeyValueObservation?
        private weak var list: UIScrollView?

        func attach(to view: UIView, anchor: ConversationScrollAnchor) {
            var parent = view.superview
            while let candidate = parent, !(candidate is UIScrollView) { parent = candidate.superview }
            guard let scroll = parent as? UIScrollView, scroll !== list else { return }
            list = scroll
            observation = scroll.observe(\.contentOffset, options: [.old, .new]) { scroll, change in
                guard let old = change.oldValue, let new = change.newValue, new.y < old.y else { return }
                MainActor.assumeIsolated {
                    if new.y + scroll.bounds.height + 24 < scroll.contentSize.height + scroll.adjustedContentInset.bottom {
                        anchor.userScrolledAwayFromBottom()
                    }
                }
            }
        }
    }

    private struct LegacyScrollProbe: UIViewRepresentable {
        let observer: LegacyScrollObserver
        let anchor: ConversationScrollAnchor

        final class Probe: UIView {
            var attach: ((UIView) -> Void)?
            override func didMoveToWindow() {
                super.didMoveToWindow()
                if window != nil { attach?(self) }
            }
        }

        func makeUIView(context: Context) -> Probe {
            let view = Probe()
            view.attach = { observer.attach(to: $0, anchor: anchor) }
            return view
        }

        func updateUIView(_ view: Probe, context: Context) {}
    }

    private struct BottomTracking: ViewModifier {
        let anchor: ConversationScrollAnchor
        func body(content: Content) -> some View {
            let tracked = content.simultaneousGesture(DragGesture(minimumDistance: 3).onChanged { value in
                if value.translation.height > abs(value.translation.width) {
                    anchor.userScrolledAwayFromBottom()
                }
            })
            if #available(iOS 18, *) {
                // A growing row can move the sentinel without the user scrolling at all.
                tracked.onScrollGeometryChange(for: Position.self) { geometry in
                    Position(offset: geometry.contentOffset.y, bottom: geometry.contentSize.height
                             + geometry.contentInsets.bottom - geometry.containerSize.height)
                } action: { old, new in
                    if new.bottom == old.bottom {
                        if new.offset + 24 < new.bottom, new.offset < old.offset {
                            anchor.userScrolledAwayFromBottom()
                        } else if new.offset + 24 >= new.bottom, new.offset > old.offset {
                            anchor.userReachedBottom()
                        }
                    }
                }
            } else {
                tracked.onPreferenceChange(ConversationBottomPreferenceKey.self) { atBottom in
                    if atBottom { Task { @MainActor in anchor.userReachedBottom() } }
                }
            }
        }

        private struct Position: Equatable {
            let offset: CGFloat
            let bottom: CGFloat
        }

    }

    /// The capsule that counts what is new while the person reads earlier words.
    @ViewBuilder
    private var jumpToBottom: some View {
        if anchor.showsJumpToBottom {
            Button {
                ChatHaptics.tap()
                anchor.jumpToBottom()
                // Removing the jump row resizes the list before the sentinel is resolved.
                DispatchQueue.main.async {
                    if anchor.isPinnedToBottom { scrollProxy?.scrollTo("bottom", anchor: .bottom) }
                }
            } label: {
                Text(anchor.unreadUpdateCount == 0
                     ? String(localized: "Back to bottom")
                     : L10n.format("Back to bottom · %lld new", anchor.unreadUpdateCount))
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.regularMaterial, in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
            .accessibilityLabel("Back to bottom")
            .accessibilityValue(unreadDescription)
        }
    }

    private var unreadDescription: Text {
        switch anchor.unreadUpdateCount {
        case 0: Text("")
        case 1: Text("1 new message")
        default: Text(L10n.format("%lld new messages", anchor.unreadUpdateCount))
        }
    }

    /// Whether the host can be reached, whether the agent is in a turn, and what that says.
    private func updateWorking() {
        working.update(
            isHostReachable: hostIsReachable,
            isHostSleeping: hostIsSleeping,
            isTurnRunning: flow.displayedLive.running
        )
    }

    /// Text can grow without a new message arriving.
    private func follow(_ proxy: ScrollViewProxy) {
        if anchor.shouldFollow {
            // Let List lay out the new tail before resolving the sentinel.
            DispatchQueue.main.async {
                if anchor.shouldFollow { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
    }

    /// A question or a card that arrives while the screen is on taps the wrist. What the record
    /// already held when it was first read, and what reading earlier messages brings, is not news:
    /// only what comes after the message that was last in the record is.
    private func feelNewQuestions() {
        let messages = flow.messages
        let known = lastKnownMessageID.flatMap { id in messages.lastIndex { $0.id == id } }
        if let known {
            for message in messages[(known + 1)...] where isWaitingOnPerson(message) {
                if feltQuestionIDs.insert(message.id).inserted { ChatHaptics.needsYou() }
            }
        } else {
            feltQuestionIDs.formUnion(messages.filter { isWaitingOnPerson($0) }.map(\.id))
        }
        lastKnownMessageID = messages.last?.id
    }

    private func isWaitingOnPerson(_ message: Message) -> Bool {
        message.kind == .known(.question) || message.kind == .known(.card)
    }

    /// The honest word on the connection: offline or asleep at once, working while a turn really
    /// runs, and a smooth 2.5s hold after it ends. The search shows whatever the connection says:
    /// what is already read can be searched without the host.
    private var statusBanner: some View {
        VStack(spacing: 0) {
            if searching {
                searchBanner
            }
            if working.isOfflineBannerVisible {
                if hostIsSleeping {
                    offlineBanner("The Mac is asleep. Nothing moves until it is back.", systemImage: "moon.zzz")
                } else {
                    offlineBanner("Not connected. Nothing moves until the line is back.", systemImage: "wifi.slash")
                }
            } else if working.phase == .working && flow.displayedLive.running && flow.displayedLive.text.isEmpty {
                HStack(spacing: 6) {
                    BreathingDot()
                    Text("Working on it")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: working.phase)
        .animation(.easeInOut(duration: 0.25), value: searching)
    }

    /// The one line that says the host cannot be reached, and why.
    private func offlineBanner(_ titleKey: LocalizedStringKey, systemImage: String) -> some View {
        Label(titleKey, systemImage: systemImage)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(.bar)
    }

    private var searchBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search this conversation", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searchFocused)
                .autocorrectionDisabled()
                .onChange(of: query) { _, _ in searchIndex = nil }
            // Which match is current, of how many: figures only, the same in every language.
            Text(searchCount)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Button {
                step(-1)
            } label: {
                Image(systemName: "chevron.up")
            }
            .disabled(searchMatches.isEmpty)
            .accessibilityLabel("Previous match")
            Button {
                step(1)
            } label: {
                Image(systemName: "chevron.down")
            }
            .disabled(searchMatches.isEmpty)
            .accessibilityLabel("Next match")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private var searchCount: String {
        let current = searchIndex.map { $0 + 1 } ?? 0
        return String(current) + "/" + String(searchMatches.count)
    }

    /// To the match before or after the current one, wrapping around; a match inside a collapsed
    /// capsule opens the capsule first.
    private func step(_ direction: Int) {
        let matches = searchMatches
        guard let next = ConversationSearch.selectIndex(
            current: searchIndex, count: matches.count, direction: direction, anchor: anchor
        ) else { return }
        searchIndex = next
        let match = matches[next]
        if let groupID = match.processGroupID {
            if let turn = ProcessTurns(timeline).owner[groupID] { collapsedTurns.remove(turn) }
            expandedGroups.insert(rowID("proc:" + groupID))
        }
        ChatHaptics.tap()
        DispatchQueue.main.async { scrollProxy?.scrollTo(rowID(match.itemID), anchor: .center) }
    }

    // MARK: - The dock

    /// What the agent waits on the person for (`NeedDockView`, `INV-2698`): one card above the
    /// composer, the next taking its place as each is answered, and one line where the last was.
    private var needDock: some View {
        let reauthenticate: (() -> Void)? = if let connection, connection.kind == .organisation, let signInAgain {
            { signInAgain(connection.serverOriginOrRelayURL) }
        } else {
            nil
        }
        return NeedDockView(
            entries: dockEntries,
            state: dock,
            inbox: inbox,
            installationName: connection?.displayName,
            keyboardUp: keyboardUp,
            openAtMost: NeedDockLayout.openAtMost(visibleHeight: pageHeight),
            readOnly: dockReadOnly,
            agentId: agentId,
            signInAgain: reauthenticate,
            toLocate: $toLocate,
            marked: $dockMarked,
            opened: { composing = false },
            waitingElsewhere: model.needsYouBox.count,
            openOthers: onOpenOthers
        )
    }

    private func openAttachment(_ attachment: MessageAttachment) {
        guard opening == nil else { return }
        opening = attachment.id
        Task {
            defer { opening = nil }
            do {
                let file = try await loadAttachment(attachment)
                preview = try PreparedPreviewFile(file: file)
            } catch let problem as InstallationProblem {
                previewProblem = problem
            } catch {
                previewProblem = .unexpected
            }
        }
    }

    private func loadAttachment(_ attachment: MessageAttachment) async throws -> BoardFlow.File {
        guard let boardFlow else { throw InstallationProblem.unexpected }
        return try await boardFlow.file(of: attachment, in: flow.conversationId)
    }

    // MARK: - Who reads it (`INV-2995`)

    /// Who is signed in to this installation, asked as the conversation opens.
    private var identity: IdentityFlow? {
        connection.map { model.identity(for: $0) }
    }

    /// Who may read what the person is about to send here: the installation's kind, the
    /// conversation, and the agent's box (`ConversationAudience`). Where the contract says nothing
    /// of who reads — a personal installation's one Owner, another thread — nothing is said.
    private var audience: ConversationAudience? {
        guard let connection,
              let conversation = list.conversations.first(where: { $0.id == flow.conversationId }) else { return nil }
        let roster = model.roster(for: connection)
        let found = ConversationAudience.of(
            installation: connection.kind,
            conversation: conversation,
            agent: roster.agents.first { $0.id == conversation.agentId },
            heldBoxIds: roster.heldBoxIds
        )
        switch found {
        case .membersWithAccess: return found
        case .owner, .asTheThreadIs: return nil
        }
    }

    /// Above the composer, before the person sends (`INV-2995`): who they are signed in as, and
    /// who else reads it — an organisation's agent's own conversation is every member's with
    /// access to the agent. An agent in the person's own sandbox is said first. Put away while an
    /// open card has the room (`NeedDockLayout`) and while the keyboard is up.
    @ViewBuilder
    private var audienceNotice: some View {
        if case .membersWithAccess(let agentName, let inOwnBox)? = audience {
            VStack(alignment: .leading, spacing: 2) {
                if inOwnBox {
                    Text(L10n.format("To %@ in your sandbox", agentName))
                        .font(.caption)
                }
                Text(audienceWords)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
            .accessibilityIdentifier("conversation.audience")
        }
    }

    /// Who is signed in is said when the installation has said it; who else reads is said either way.
    private var audienceWords: String {
        if let name = identity?.me?.name, !name.isEmpty {
            return L10n.format("Sending as %@. Other members with access to this agent may see your messages.", name)
        }
        return String(localized: "Other members with access to this agent may see your messages.")
    }

    // MARK: - The composer

    private var composer: some View {
        // An open card has the room: the composer's field is one line while it is
        // (`NeedDockLayout`). What the composer holds stays where the person can see it — the
        // files Send will send, a recording under way — and can be taken back from there.
        let oneLine = dockLayout.composerOneLine
        return VStack(alignment: .leading, spacing: 6) {
            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(attachments) { upload in
                            HStack(spacing: 4) {
                                Label(upload.name, systemImage: "paperclip")
                                Button {
                                    attachments.removeAll { $0.id == upload.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove")
                            }
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(.fill.quaternary, in: Capsule())
                        }
                    }
                }
            }
            if uploadingCount > 0 {
                ProgressView("Uploading…")
            }
            if !failedUploads.isEmpty {
                Button {
                    showingFailedUploads = true
                } label: {
                    Label("Review failed uploads", systemImage: "exclamationmark.circle")
                }
            }
            if !filesGone.isEmpty {
                Text(L10n.format("The server no longer keeps %@. Choose the file again.", filesGone.joined(separator: ", ")))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let problem {
                problem.message
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if voice.recording {
                HStack {
                    Label("Recording…", systemImage: "mic.fill")
                        .foregroundStyle(.red)
                    Spacer()
                    Button("Stop and attach") {
                        if let memo = voice.stop() {
                            Task {
                                uploadingCount += 1
                                defer { uploadingCount -= 1 }
                                await put(memo.data, name: memo.name, mimeType: memo.mimeType)
                            }
                        }
                    }
                }
            }
            if flow.canWrite, let agentId, let connection, identity?.me?.credential.scopes.contains("agents:read") == true {
                ComposerOptionsView(list: list, agentId: agentId, roster: model.roster(for: connection),
                                    showTemplates: flow.messages.isEmpty && !oneLine, draft: $drafting)
                    .id(flow.conversationId)
            }
            HStack(alignment: .bottom) {
                TextField("Message", text: $drafting, axis: .vertical)
                    .accessibilityIdentifier(isSidechat ? "sidechat.follow" : "conversation.input")
                    .textFieldStyle(.roundedBorder)
                    .focused($composing)
                    .disabled(!flow.canWrite)
                    // Changing the modifier's identity would discard the active input session.
                    .lineLimit(1...(oneLine ? 1 : 6))
                    .onReceive(NotificationCenter.default.publisher(for: UITextView.textDidBeginEditingNotification)) {
                        editor.field = $0.object as? UITextView
                    }
                if flow.canWrite {
                    Menu {
                        PhotosPicker(selection: $photos, matching: .images) {
                            Label("Photo", systemImage: "photo")
                        }
                        Button {
                            importing = true
                        } label: {
                            Label("File", systemImage: "doc")
                        }
                        Button {
                            Task { await voice.start() }
                        } label: {
                            Label("Voice memo", systemImage: "mic")
                        }
                    } label: {
                        Image(systemName: "paperclip")
                    }
                    .accessibilityLabel("Attach")
                    // Words can be sent whatever the agent is doing: the server takes them, keeps
                    // them behind the step under way, and says which it has not read yet. So a
                    // running turn puts Stop beside Send, and Send keeps its place: typing the
                    // first word moves nothing in the row, and a second tap of the same press
                    // never lands on Stop.
                    if flow.displayedLive.running {
                        Button {
                            Task { await flow.stopTurn() }
                        } label: {
                            Image(systemName: "stop.circle.fill")
                        }
                        .accessibilityLabel("Stop")
                    }
                    Button {
                        send()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                    }
                    .disabled(sending || uploadingCount > 0 || !failedUploads.isEmpty || (trimmed.isEmpty && attachments.isEmpty))
                    .accessibilityLabel("Send")
                    .accessibilityIdentifier(isSidechat ? "sidechat.send" : "conversation.send")
                }
            }
        }
        .padding(8)
        .background(.bar)
        .sheet(isPresented: $showingFailedUploads) {
            NavigationStack {
                List(failedUploads) { failure in
                    VStack(alignment: .leading) {
                        Label(failure.name, systemImage: "exclamationmark.circle")
                        uploadProblemText(failure.error)
                            .font(.caption)
                        HStack {
                            if let upload = failure.retry {
                                Button("Try again") { retryUpload(upload) }
                                    .buttonStyle(.bordered)
                            }
                            Button("Remove") { failedUploads.removeAll { $0.id == failure.id } }
                                .buttonStyle(.bordered)
                        }
                    }
                }
                .navigationTitle("Review failed uploads")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingFailedUploads = false }
                    }
                }
                .onChange(of: failedUploads.isEmpty) { _, empty in
                    if empty { showingFailedUploads = false }
                }
            }
        }
    }

    private func send() {
        guard !sending, uploadingCount == 0, failedUploads.isEmpty else { return }
        // A tap while picking a candidate must not submit even the already committed prefix.
        if composing, let field = editor.field, field.isFirstResponder, field.markedTextRange != nil { return }
        let words = trimmed
        let sentAttachments = attachments
        let ids = sentAttachments.map(\.id)
        sending = true
        drafting = ""
        attachments = []
        problem = nil
        filesGone = []
        Task {
            defer { sending = false }
            // The files go along as the server described them, so this phone keeps them with the
            // message until it is settled (`ConversationFlow.send`, `INV-2993`).
            let failure = await flow.send(words, attachmentIds: ids, uploads: sentAttachments)
            // Keep newer user edits intact; if the composer is still untouched, restore the whole
            // failed message, otherwise PendingView lets the user restore both text and attachments.
            if let failure {
                // A refusal for good is kept with the message, in the list, until the person takes
                // its words back or lets it go (`INV-2993`): not put back here too, or the words
                // would be in two places and the kept one outlive the sending. Any other failure
                // keeps nothing, so the words come back now.
                var refusedForGood = false
                switch failure {
                case .refused, .stepUpRejected: refusedForGood = true
                default: break
                }
                if !refusedForGood { problem = failure }
                if !refusedForGood, drafting.isEmpty, attachments.isEmpty {
                    drafting = words
                    attachments = sentAttachments
                }
            }
        }
    }

    /// What was kept for this conversation of this installation, when the composer holds nothing of
    /// this visit's own (`INV-2666`).
    private func restoreDraft() {
        let kept = model.drafts.draft(installation: flow.connectionId, conversation: flow.conversationId)
        guard drafting.isEmpty, attachments.isEmpty, !kept.isEmpty else { return }
        // An upload is the server's for a day: one that has expired is not brought back.
        let now = Date()
        let uploads = kept.attachments.filter { upload in
            guard let expiry = APITime.parse(upload.expiresAt) else { return true }
            return expiry > now
        }
        drafting = kept.text
        attachments = uploads
    }

    /// Keeps what the composer holds — words, attachments — or lets it go once it is empty, as it
    /// is once a message is sent (`INV-2666`).
    private func keepDraft() {
        model.drafts.keep(
            ConversationDrafts.Draft(text: drafting, attachments: attachments),
            installation: flow.connectionId, conversation: flow.conversationId
        )
    }

    /// What the server said of an upload, in words for the kind of file (`UploadPolicy`, `INV-2666`).
    private func uploadProblemText(_ error: any Error) -> Text {
        guard let refused = error as? UploadRefused else { return InstallationProblem.of(error).message }
        switch refused.reason {
        case .tooLarge(let kind, let limit):
            let size = ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)
            switch kind {
            case .image:
                return Text(L10n.format("Images can be at most %@. Choose a smaller one.", size))
            case .voiceNote:
                return Text(L10n.format("Voice notes can be at most %@. Record a shorter one.", size))
            case .file:
                return Text(L10n.format("Files can be at most %@. Choose a smaller one.", size))
            }
        case .typeRefused:
            return Text("This kind of file cannot be sent here. An image must be PNG, JPEG, GIF, WebP or HEIC, and its bytes must be the image it says it is.")
        case .boxNotRunning:
            return Text("The agent's sandbox is not running, so a file cannot be put in it now. Start it and try again.")
        }
    }

    /// Puts a message the server refused for good back into the composer — its words after what is
    /// written there, its files unless the server has let them go — and lets the message go: its
    /// words are where they were written again (`INV-2993`).
    private func restore(_ failed: ConversationFlow.Pending) {
        let back = ConversationDrafts.puttingBack(
            failed, into: ConversationDrafts.Draft(text: drafting, attachments: attachments), now: Date()
        )
        // Let go of first. Were the words put back while the message stayed, asking again would put
        // them back a second time.
        guard flow.letGo(of: failed.id) else {
            problem = .unexpected
            return
        }
        drafting = back.draft.text
        attachments = back.draft.attachments
        // What another message put back had to leave behind is still unsaid.
        filesGone += back.filesGone.filter { !filesGone.contains($0) }
    }

    private func upload(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        uploadingCount += 1
        defer { uploadingCount -= 1 }
        var loadFailed = false
        for (index, item) in items.enumerated() {
            guard let data = try? await item.loadTransferable(type: Data.self) else {
                loadFailed = true
                continue
            }
            let type = item.supportedContentTypes.first
            let ext = type?.preferredFilenameExtension ?? "jpg"
            await put(data, name: "photo-" + String(index + 1) + "." + ext, mimeType: type?.preferredMIMEType ?? "image/jpeg")
        }
        if loadFailed, problem == nil {
            problem = .unexpected
        }
    }

    private func importFile(_ result: Result<URL, Error>) async {
        uploadingCount += 1
        defer { uploadingCount -= 1 }
        guard case .success(let url) = result else {
            problem = .unexpected
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            problem = .unexpected
            return
        }
        let type = UTType(filenameExtension: url.pathExtension)
        await put(data, name: url.lastPathComponent, mimeType: type?.preferredMIMEType ?? "application/octet-stream")
    }

    private func put(_ data: Data, name: String, mimeType: String) async {
        await put(ConversationUpload(data: data, name: name, mimeType: mimeType))
    }

    private func retryUpload(_ upload: ConversationUpload) {
        guard failedUploads.contains(where: { $0.id == upload.id }) else { return }
        failedUploads.removeAll { $0.id == upload.id }
        uploadingCount += 1
        Task {
            defer { uploadingCount -= 1 }
            await put(upload)
        }
    }

    private func put(_ upload: ConversationUpload) async {
        do {
            let uploaded = try await flow.upload(upload)
            if !attachments.contains(where: { $0.id == uploaded.id }) {
                attachments.append(uploaded)
            }
            // Kept here as well as by the observers: an upload can land after the person has left.
            // Off screen, the composer's own words are old news — the person may have written anew
            // since — so only the upload goes to the draft as it stands.
            if onScreen {
                keepDraft()
            } else {
                model.drafts.attach(uploaded, installation: flow.connectionId, conversation: flow.conversationId)
            }
        } catch {
            failedUploads.append(FailedUpload(
                id: upload.id, name: upload.name, error: error, retry: UploadPolicy.retry(upload, after: error)
            ))
        }
    }
}

/// A voice memo, recorded to a file the conversation's upload takes (`POST /uploads`, `voice`).
@MainActor
@Observable
final class VoiceMemo {
    private(set) var recording = false
    private var recorder: AVAudioRecorder?
    private var file: URL?
    private var generation = 0

    func start() async {
        guard !recording else { return }
        let token = generation
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted, token == generation else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default)
            try session.setActive(true)
        } catch {
            return
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("memo-" + UUID().uuidString + ".m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]
        guard let recorder = try? AVAudioRecorder(url: url, settings: settings), recorder.record() else {
            try? FileManager.default.removeItem(at: url)
            try? session.setActive(false)
            return
        }
        self.recorder = recorder
        file = url
        recording = true
    }

    func stop() -> (data: Data, name: String, mimeType: String)? {
        generation += 1
        recorder?.stop()
        recorder = nil
        recording = false
        try? AVAudioSession.sharedInstance().setActive(false)
        guard let file else { return nil }
        self.file = nil
        defer { try? FileManager.default.removeItem(at: file) }
        guard let data = try? Data(contentsOf: file) else { return nil }
        return (data, file.lastPathComponent, "audio/mp4")
    }

    func cancel() {
        generation += 1
        guard recording || recorder != nil || file != nil else { return }
        recorder?.stop()
        recorder = nil
        recording = false
        try? AVAudioSession.sharedInstance().setActive(false)
        if let file {
            self.file = nil
            try? FileManager.default.removeItem(at: file)
        }
    }
}

// MARK: - Messages

/// Whether the list's bottom sentinel is in the list's viewport, so the person is reading the
/// newest words. `false` is the identity of the OR it is reduced with: a sentinel out of view, or
/// none in view at all, says "not at the bottom"; where the person starts out is the anchor's.
struct ConversationBottomPreferenceKey: PreferenceKey {
    static let defaultValue: Bool = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// One message of the record, by its kind.
struct MessageView: View {
    let message: Message
    let flow: ConversationFlow
    var surroundings = ConversationSurroundings()
    var earlierDeliveries: [MessageAttachment] = []
    /// The installation the conversation is of: on a personal one a person's words are its one
    /// Owner's; in an organisation, only what this phone sent is this phone's (`INV-2995`).
    var installation: InstallationConnection.Kind = .organisation

    var body: some View {
        switch message.kind {
        case .known(.person):
            switch speaker {
            case .me:
                mine
            default:
                anotherPersons
            }
        case .known(.agent), .known(.teammate):
            let live = message.id == flow.liveRowID
            AgentWordsView(
                text: message.text ?? "", from: message.from, attachments: message.attachments,
                fileReferences: message.fileReferences,
                legacyFiles: message.files ?? [],
                incomplete: live ? flow.displayedLive.missedWords : flow.incompleteStandIns.contains(message.id),
                live: live, surroundings: surroundings, earlierDeliveries: earlierDeliveries
            )
        case .known(.notice):
            Label(message.label ?? message.text ?? String(localized: "A turn started"), systemImage: "bolt")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .known(.status):
            Text(message.text ?? "")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .known(.steps):
            // Folded into a process capsule by `ConversationTimeline`; a lone one still shows.
            DisclosureGroup("Steps") {
                ForEach(message.steps ?? [], id: \.self) { step in
                    Text(step)
                        .font(.callout)
                }
            }
        case .known(.card):
            if let card = message.card {
                CardView(card: card, flow: flow, surroundings: surroundings, attachments: message.attachments ?? [])
                    .id(card.surfaceId)
            }
        case .known(.question):
            QuestionView(question: message.question, flow: flow)
        case .other:
            // A kind this app was not built with: what the message itself says — its label and its
            // words — and nothing of this app's own.
            VStack(alignment: .leading, spacing: 2) {
                if let label = message.label {
                    Text(label)
                }
                if let text = message.text {
                    Text(text)
                }
            }
        }
    }

    /// Who said it, as far as the record says (`MessageSpeaker`, `INV-2995`).
    private var speaker: MessageSpeaker {
        MessageSpeaker.of(message, on: installation, sentFromHere: flow.wasSentFromHere(message))
    }

    /// What this phone sent: on this side, with the marks of what the agent has not taken in.
    private var mine: some View {
        VStack(alignment: .trailing, spacing: 4) {
            personContent
            if flow.wasAskedToReadNow(message) {
                // Asked for at once: the agent takes it in once the step under way ends.
                Text("Asked to read it now")
                    .font(.caption)
            } else if flow.isUnread(message) {
                notReadYet
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .foregroundStyle(.secondary)
    }

    /// A person's words that are not known to be this phone's (`INV-2995`): on the other side,
    /// under who said them — the chat they came through, or a member of the organisation, whose
    /// name the record does not give.
    private var anotherPersons: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch speaker {
            case .personIn(let chat):
                Text(chat)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .member:
                Text("Someone")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            default:
                EmptyView()
            }
            personContent
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("conversation.words-from-another")
    }

    @ViewBuilder
    private var personContent: some View {
        if let text = message.text, !text.isEmpty { WordsView(text: text) }
        ConversationFiles(attachments: message.attachments ?? [], legacyFiles: message.files ?? [],
                          surroundings: surroundings)
    }

    /// What a person sent that the agent has not taken in yet — queued behind what it is doing —
    /// and asking for it to be read at once (`ConversationFlow.sendNow`, `INV-2667`). A server
    /// without "send now" is not asked: the mark stays, the action does not. A "send now" that was
    /// refused or could not reach the server is said under the mark, which stays.
    @ViewBuilder
    private var notReadYet: some View {
        if flow.sendNowUnsupported || flow.queuedSentId(for: message) == nil {
            mark
        } else if let sentId = flow.queuedSentId(for: message) {
            HStack(spacing: 8) {
                mark
                Button("Send now") { Task { await flow.sendNow(sentId: sentId) } }
                    .disabled(flow.sendingNow != nil)
                    .accessibilityIdentifier("conversation.send-now")
            }
            .font(.caption)
        }
        if let failure = flow.sendNowFailure, (message.sentIds ?? [message.id]).contains(failure.sentId) {
            failureText(failure)
                .font(.caption)
        }
    }

    private var mark: some View {
        Text("Not read yet · it will read it after this step")
            .font(.caption)
            .lineLimit(2)
    }

    /// Why a "send now" did not go through, for the message it was asked for: the server's own
    /// sentence when it gave one. Not the inbox's wording (`InstallationProblem.message`), which
    /// speaks of an answer kept to be sent later.
    private func failureText(_ failure: ConversationFlow.SendNowFailure) -> Text {
        switch failure.problem {
        case .offline:
            Text("Could not reach the server. Try again.")
        case .refused(let code, let message, _):
            if message.isEmpty {
                Text(L10n.format("The server refused it (%@).", code))
            } else {
                Text(verbatim: message)
            }
        case .accessRemoved:
            Text("This device no longer has access to the organisation.")
        default:
            Text("That did not go through. Try again.")
        }
    }
}

/// The agent's words as blocks — prose, highlighted code with a copy button, pipe tables — with the
/// files it sent as cards of a fixed aspect ratio, so nothing shifts under the person's eyes
/// while a turn streams (`INV-2281`).
///
/// `incomplete`: the words are known not to be the whole reply — the stream opened onto the turn,
/// or came back to it after a drop (`ConversationFlow.Live.missedWords`, `INV-2663`) — and one line
/// above them says so, until the record's whole ones take their place.
struct AgentWordsView: View {
    @State private var markdown = MarkdownBlockParser.Stream()
    @State private var peak = CGSize.zero
    let text: String
    let from: String?
    var attachments: [MessageAttachment]? = nil
    var fileReferences: [MessageFileReference]?
    var legacyFiles: [String] = []
    var incomplete = false
    var live = false
    /// The tasks the words may name, and what the files open as (`INV-2698`).
    var surroundings = ConversationSurroundings()
    var earlierDeliveries: [MessageAttachment] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let from, !from.isEmpty {
                Text(from)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if incomplete {
                Label("Part of this reply is missing. The full reply shows when the turn ends.", systemImage: "text.badge.minus")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !text.isEmpty {
                ConversationMarkdownView(blocks: markdown.blocks(for: text, live: live), work: surroundings.work,
                                         attachments: attachments ?? [], fileReferences: fileReferences,
                                         earlierDeliveries: earlierDeliveries,
                                         openFile: surroundings.openFile)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                        if live, size.width != peak.width || size.height > peak.height { peak = size }
                    }
                    .frame(minHeight: live ? peak.height : nil, alignment: .top)
            }
            ConversationFiles(attachments: attachments ?? [], legacyFiles: legacyFiles, surroundings: surroundings)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ConversationFiles: View {
    let attachments: [MessageAttachment]
    let legacyFiles: [String]
    let surroundings: ConversationSurroundings

    var body: some View {
        ForEach(attachments.indices, id: \.self) { index in
            let attachment = attachments[index]
            AttachmentCard(attachment: attachment,
                           open: { surroundings.openFile(attachment) },
                           load: { try await surroundings.loadFile(attachment) })
                .id(attachment.id)
        }
        let unavailable = ConversationTimeline.unrepresentedFiles(legacyFiles, attachments: attachments)
        ForEach(unavailable.indices, id: \.self) { index in
            AttachmentCardShape(name: unavailable[index], unavailable: true)
        }
    }
}

/// What a conversation page hands its rows (`INV-2698`): where a task named in the words goes, and
/// what a file the agent sent opens as.
struct ConversationSurroundings {
    /// The agent's work, among which the words' task ids are looked for.
    var work: [Work] = []
    var openFile: (MessageAttachment) -> Void = { _ in }
    var loadFile: (MessageAttachment) async throws -> BoardFlow.File = { _ in throw InstallationProblem.unexpected }
}

/// A task named in the words, tapped: its page opens (`WorkScreen`).
struct WorkRoute: Hashable {
    let id: String
}

extension View {
    /// What a conversation page opens onto (`INV-2698`): a task named in the words goes to its
    /// page — the address is this app's own, and is never handed to the system: a task the agent's
    /// work has opens here, one it does not have goes nowhere; the bar at the top opens the agent's
    /// unfinished work; a file the agent sent opens whole in the system's preview.
    func conversationOpenings(
        work: [Work],
        board: BoardFlow?,
        list: ConversationsFlow,
        openedWork: Binding<WorkRoute?>,
        workShown: Binding<Bool>,
        preview: Binding<PreparedPreviewFile?>,
        previewProblem: Binding<InstallationProblem?>
    ) -> some View {
        environment(\.openURL, OpenURLAction { url in
            if AgentWork.isTaskAddress(url) {
                if let id = AgentWork.workId(at: url), work.contains(where: { $0.id == id }) {
                    openedWork.wrappedValue = WorkRoute(id: id)
                }
                return .handled
            }
            // The agent's own links go where they wrote.
            return .systemAction
        })
        .navigationDestination(item: openedWork) { route in
            if let work = work.first(where: { $0.id == route.id }), let board {
                WorkScreen(work: work, board: board, conversations: list)
            }
        }
        .sheet(isPresented: workShown) {
            NavigationStack {
                if let board {
                    AgentWorkScreen(work: work, board: board, conversations: list)
                }
            }
            // A sheet is its own place: the conversation a task's page names opens in it, pushed
            // on the sheet's stack, as on a phone (`INV-2688`).
            .environment(\.openTaskConversation, nil)
        }
        .sheet(item: preview) { file in
            DeliverablePreviewSheet(file: file)
        }
        .alert(
            "Could not open it",
            isPresented: Binding(get: { previewProblem.wrappedValue != nil }, set: { if !$0 { previewProblem.wrappedValue = nil } }),
            presenting: previewProblem.wrappedValue
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { problem in
            switch problem {
            case .refused("attachment-too-large", _, _):
                Text("This file is too large to open.")
            case .refused("attachment-missing", _, _):
                Text("This file is no longer available.")
            default:
                problem.message
            }
        }
    }
}

/// The height of the conversation page on show (`NeedDockLayout.openAtMost`).
struct PageHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// A file the agent sent, shown inline when it is a small image.
struct AttachmentCard: View {
    let attachment: MessageAttachment
    let open: () -> Void
    let load: () async throws -> BoardFlow.File

    var body: some View {
        if attachment.unavailable == true, attachment.deliverableId == nil {
            AttachmentCardShape(name: attachment.name, sizeBytes: attachment.sizeBytes, unavailable: true)
        } else {
            Group {
                if AgentWork.showsInline(attachment) {
                    InlineImageCard(attachment: attachment, load: load, open: open)
                } else {
                    Button(action: open) {
                        AttachmentCardShape(name: attachment.name, sizeBytes: attachment.sizeBytes)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .accessibilityLabel(Text(attachment.name))
            .accessibilityIdentifier("conversation.file." + attachment.id)
        }
    }
}

/// The card itself: an icon, its name, and what kind it is and how big, when something knows.
struct AttachmentCardShape: View {
    let name: String
    var sizeBytes: Int64? = nil
    var unavailable = false

    private var ext: String {
        (name as NSString).pathExtension.uppercased()
    }

    private var icon: String {
        switch ext.lowercased() {
        case "png", "jpg", "jpeg", "gif", "webp", "heic": "photo"
        case "pdf": "doc.richtext"
        case "zip", "tar", "gz": "doc.zipper"
        case "md", "txt": "doc.text"
        default: "doc"
        }
    }

    /// Its kind by its name, and how big it is when that is known.
    private var kind: String {
        if unavailable { return String(localized: "File unavailable") }
        let kind = ext.isEmpty ? String(localized: "File") : ext
        guard let sizeBytes else { return kind }
        return L10n.format("%@ · %@", kind, ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file))
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text((name as NSString).lastPathComponent)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(kind)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }
}

/// The person's own words: prose with its inline marks, and any fenced code in them monospaced
/// and scrolled sideways. A pipe table shows as the lines the person typed.
struct WordsView: View {
    private enum Part {
        case prose(String)
        case code(String)
    }

    let text: String
    private var parts: [Part] {
        var parts: [Part] = []
        for block in MarkdownBlockParser.parse(text) {
            switch block {
            case .prose(let prose):
                parts.append(.prose(prose))
            case .code(_, let code):
                parts.append(.code(code))
            case .table(let headers, let rows):
                var lines = [headers.joined(separator: " | ")]
                lines.append(contentsOf: rows.map { $0.joined(separator: " | ") })
                parts.append(.prose(lines.joined(separator: "\n")))
            }
        }
        return parts
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(parts.enumerated()), id: \.offset) { _, part in
                switch part {
                case .prose(let prose):
                    Text(Self.attributed(prose))
                        .readingText()
                        .modifier(MessageSelection())
                case .code(let code):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(code)
                            .font(.system(.callout, design: .monospaced))
                            .modifier(MessageSelection())
                    }
                    .padding(8)
                    .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    /// Inline marks only — bold, links, inline code — as the agent wrote them; what cannot be read
    /// is shown as it is.
    private static func attributed(_ prose: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: prose, options: options)) ?? AttributedString(prose)
    }
}

/// A question the agent asked with answers to choose from: one press is one answer.
struct QuestionView: View {
    let question: MessageQuestion?
    let flow: ConversationFlow
    @State private var problem: InstallationProblem?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(question?.question ?? "")
            ForEach(question?.options ?? [], id: \.self) { option in
                Button {
                    Task {
                        let failure = await flow.send(option)
                        problem = failure
                        // The answer went, or did not (`INV-2281`).
                        if failure == nil { ChatHaptics.success() } else { ChatHaptics.failure() }
                    }
                } label: {
                    Text(option)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(!flow.canWrite)
            }
            if let problem {
                problem.message
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// A message whose delivery is not confirmed, by how it stands (`INV-2993`):
/// on its way; saved here until confirmed; or refused for good, its words the
/// person's to take back or to let go of.
struct PendingView: View {
    let pending: ConversationFlow.Pending
    let flow: ConversationFlow
    let restore: () -> Void
    let discard: () -> Void
    @State private var askingToDiscard = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !pending.text.isEmpty {
                Text(pending.text)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            ForEach(pending.attachments) { file in
                Label(file.name, systemImage: "paperclip")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            switch pending.state {
            case .sending:
                ProgressView()
                    .controlSize(.small)
            case .queued:
                HStack {
                    Group {
                        if pending.checkOnly {
                            Text("Delivery uncertain. Too late to retry safely.")
                        } else {
                            Text("Confirming delivery. Saved on this phone.")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    Spacer()
                    Button("Check delivery") { Task { await flow.flush() } }
                        .font(.caption)
                        .buttonStyle(.borderless)
                }
            case .failed(let problem):
                problem.message
                    .font(.caption)
                    .foregroundStyle(.red)
                HStack {
                    Button("Put the words back") { restore() }
                    Spacer()
                    Button("Discard") { askingToDiscard = true }
                        .foregroundStyle(.red)
                }
                .font(.caption)
                // In a list row a tap is every plain button's: each takes its own.
                .buttonStyle(.borderless)
                // Letting go is for good, so it is asked first.
                .confirmationDialog(
                    "Discard this message? Its words will not be kept.",
                    isPresented: $askingToDiscard,
                    titleVisibility: .visible
                ) {
                    Button("Discard", role: .destructive) { discard() }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}
