import LumenBoxAuth
import LumenBoxContract
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// The board and the work of one installation (`BoardFlow`, `INV-2247`): a section per state with
/// its cards, each leading to the work's words and what it handed over — a deliverable's bytes
/// shown in the system's preview.
struct BoardScreen: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let flow: BoardFlow
    let conversations: ConversationsFlow
    @State private var readingMore = false

    private var extraWork: [Work] {
        let onBoard = Set((flow.board?.columns ?? []).flatMap(\.cards).map(\.id))
        return flow.work.filter { !onBoard.contains($0.id) }
    }

    var body: some View {
        List {
            ForEach(flow.board?.columns ?? [], id: \.id.rawValue) { column in
                Section {
                    ForEach(column.cards) { work in
                        NavigationLink {
                            WorkScreen(work: work, board: flow, conversations: conversations)
                        } label: {
                            card(work)
                        }
                    }
                    if column.total > column.cards.count {
                        Text(L10n.format("%lld more in this column", column.total - column.cards.count))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    LabeledContent(column.title) {
                        Text(column.total.formatted())
                    }
                }
            }
            if !extraWork.isEmpty {
                Section("More work") {
                    ForEach(extraWork) { work in
                        NavigationLink {
                            WorkScreen(work: work, board: flow, conversations: conversations)
                        } label: {
                            card(work)
                        }
                    }
                }
            }
            if flow.nextCursor != nil, case .ready = flow.phase {
                Section {
                    Button {
                        Task {
                            readingMore = true
                            await flow.loadMore()
                            readingMore = false
                        }
                    } label: {
                        HStack {
                            Text("Load more")
                            Spacer()
                            if readingMore { ProgressView() }
                        }
                    }
                    .disabled(readingMore)
                }
            }
        }
        .overlay {
            if flow.phase == .loading {
                ProgressView()
            } else if flow.phase == .ready, (flow.board?.columns ?? []).isEmpty, extraWork.isEmpty, flow.nextCursor == nil {
                ContentUnavailableView("Nothing on the board", systemImage: "rectangle.3.group", description: Text("Work the agent is asked for shows here."))
            } else if case .failed(let problem) = flow.phase {
                ContentUnavailableView {
                    Label("Could not read the board", systemImage: "exclamationmark.rectangle")
                } description: {
                    problem.message
                } actions: {
                    Button("Try again") { Task { await flow.load() } }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .navigationTitle("Board")
        .navigationBarTitleDisplayMode(.inline)
        .task { await flow.load() }
        .refreshable { await flow.load() }
    }

    /// A card: what it is, who is on it, and whether it waits on the person.
    private func card(_ work: Work) -> some View {
        let metadata = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(spacing: 6))
        return VStack(alignment: .leading, spacing: 5) {
            Text(work.title)
                .font(.headline)
            metadata {
                Text(TaskWords.status(work)).font(.caption).foregroundStyle(.secondary)
                if work.waitsOnMe {
                    Text("Waits on you")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.tint.opacity(0.15), in: Capsule())
                }
                if let agent = work.agentName {
                    Text(agent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let due = work.due {
                    Text(L10n.format("due %@", due))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let summary = work.summary, !summary.isEmpty {
                Text(summary)
                    .font(.subheadline)
                    .lineSpacing(2)
                    .foregroundStyle(.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 3)
            }
        }
    }
}

/// The installation's tasks (`INV-2700`): as a list — what the person owes first of all, or
/// everything, by an agent when one is named — or as the board, a column per state. The state is
/// the contract's six and what is owed is `waitsOnMe`; the page's stage, read from the two
/// together, is not worked out here.
struct TasksScreen: View {
    enum Shown: Hashable {
        case list
        case board
    }

    let flow: BoardFlow
    let conversations: ConversationsFlow
    /// The list or the board: the person's choice, kept while the tabs stand.
    @Binding var shown: Shown
    @State private var scope: TaskList.Scope = .owesMe
    /// Nil for every agent.
    @State private var agent: String?
    @State private var readingMore = false

    private var rows: [Work] { TaskList.shown(flow.work, scope: scope, agentId: agent) }

    /// The agents with work in the list, each once, in the order the work names them.
    /// Why no task could be read, when none were: the reading failed, or the board was read and
    /// the tasks were not.
    private var workProblem: InstallationProblem? {
        if case .failed(let problem) = flow.phase { return problem }
        return flow.lastProblem
    }

    private var agents: [(id: String, name: String)] {
        var seen: Set<String> = []
        return flow.work.compactMap { piece in
            guard let id = piece.agentId, !seen.contains(id) else { return nil }
            seen.insert(id)
            return (id, piece.agentName ?? id)
        }
    }

    var body: some View {
        Group {
            switch shown {
            case .list: list
            case .board: BoardScreen(flow: flow, conversations: conversations)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Picker("How tasks are shown", selection: $shown) {
                    Text("List").tag(Shown.list)
                    Text("Board").tag(Shown.board)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityIdentifier("tasks.shown")
            }
        }
    }

    private var list: some View {
        List {
            Section {
                Picker("Which tasks", selection: $scope) {
                    Text("Owes me").tag(TaskList.Scope.owesMe)
                    Text("All").tag(TaskList.Scope.all)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("tasks.scope")
                Menu {
                    Button("Every agent") { agent = nil }
                    ForEach(agents, id: \.id) { known in
                        Button(known.name) { agent = known.id }
                    }
                } label: {
                    LabeledContent("Agent") {
                        Text(agents.first { $0.id == agent }?.name ?? String(localized: "Every agent"))
                    }
                }
                .accessibilityIdentifier("tasks.agent")
            }
            ForEach(rows) { piece in
                NavigationLink {
                    WorkScreen(work: piece, board: flow, conversations: conversations)
                } label: {
                    TaskRow(work: piece)
                }
            }
            // What came before is on the next page — also when nothing on this one is shown.
            if flow.nextCursor != nil, flow.phase == .ready {
                Section {
                    Button {
                        Task {
                            readingMore = true
                            await flow.loadMore()
                            readingMore = false
                        }
                    } label: {
                        HStack {
                            Text("Load more")
                            Spacer()
                            if readingMore { ProgressView() }
                        }
                    }
                    .disabled(readingMore)
                } footer: {
                    if rows.isEmpty {
                        Text("Nothing on this page is shown. More may be on the next.")
                    } else {
                        Text("What came before is on the next page.")
                    }
                }
            }
        }
        .overlay {
            // Only once every page is in: nothing shown yet may be on the next.
            if rows.isEmpty, flow.nextCursor == nil {
                if flow.work.isEmpty, let problem = workProblem {
                    ContentUnavailableView {
                        Label("Could not read the tasks", systemImage: "exclamationmark.rectangle")
                    } description: {
                        problem.message
                    } actions: {
                        Button("Try again") { Task { await flow.load() } }
                            .buttonStyle(.borderedProminent)
                    }
                } else if flow.work.isEmpty, flow.phase != .ready {
                    ProgressView()
                } else {
                    ContentUnavailableView(
                        scope == .owesMe ? "No task waits on you." : "There are no tasks.",
                        systemImage: "checkmark.circle"
                    )
                }
            }
        }
        .navigationTitle("Tasks")
        .navigationBarTitleDisplayMode(.inline)
        .task { await flow.load() }
        .refreshable { await flow.load() }
    }
}

/// The contract's words for a task, in the person's language: its six states, and what the person
/// owes on it.
enum TaskWords {
    static func status(_ work: Work) -> String {
        switch work.displayState {
        case "proposal": String(localized: "Proposed")
        case "stopped": String(localized: "Stopped")
        case "doneStopped": String(localized: "Done · the rest was stopped")
        case "done": String(localized: "Done")
        case "paused": String(localized: "Paused")
        case "review": String(localized: "Ready for review")
        case "checking": String(localized: "Being checked")
        case "running": String(localized: "In progress")
        case "assigned": String(localized: "Assigned")
        case "unassigned": String(localized: "Unassigned")
        case "answered": String(localized: "Answered · queued")
        case "queued": String(localized: "Queued")
        case "handoff": String(localized: "Handoff blocked")
        case "noReply": String(localized: "No reply")
        case "stuck": String(localized: "Stuck")
        case "answer": String(localized: "Waiting for an answer")
        case "waiting": String(localized: "Waiting")
        case nil, "": state(work.state)
        case let label?: label
        }
    }

    static func state(_ state: OpenEnum<WorkState>) -> String {
        switch state {
        case .known(.open): String(localized: "Open")
        case .known(.doing): String(localized: "In progress")
        case .known(.blocked): String(localized: "Blocked")
        case .known(.review): String(localized: "In review")
        case .known(.done): String(localized: "Done")
        case .known(.dropped): String(localized: "Dropped")
        case .other(let raw): raw
        }
    }

    /// What the person owes, to follow "Owes you:"; nil when nothing is owed or the kind is one
    /// this app was not built with, whose name comes as it came.
    static func owed(_ kind: OpenEnum<Work.WaitKind>?) -> String? {
        guard let kind else { return nil }
        return switch kind {
        case .known(.question): String(localized: "an answer")
        case .known(.review): String(localized: "a review")
        case .known(.closeProposal): String(localized: "whether to finish")
        case .known(.reauthorize): String(localized: "authorization again")
        case .known(.flagged): String(localized: "a look")
        case .known(.nudged): String(localized: "an answer again")
        case .known(.waiting): String(localized: "you")
        case .other(let raw): raw
        }
    }

    static func owed(_ piece: Work) -> String? {
        piece.waitsOnMe ? owed(piece.waitKind) : nil
    }

    /// Where it stands (`Work.stage`, the page's own rule, read anew every time): whom it waits
    /// for and what it needs. The words are this app's; a stage it was not built with comes as it
    /// came.
    static func stage(_ stage: String) -> String {
        switch stage {
        case "person/delivery": String(localized: "A message for it was not delivered")
        case "person/answer": String(localized: "Waiting for an answer")
        case "person/review": String(localized: "Ready for review")
        case "review": String(localized: "Being reviewed")
        case "person/blocked": String(localized: "Blocked, with nothing to choose from")
        case "working/queued": String(localized: "Queued, not started")
        case "working": String(localized: "In progress")
        case "idle": String(localized: "Waiting for a message, a job or a wake")
        case "ended": String(localized: "Ended")
        default: stage
        }
    }

    /// Why it waits (`Work.waitReason`); what ends that (`Work.waitEndsWhen`); and how the newest
    /// wait on a person ended (`Work.settled`) — only `accepted` is an acceptance.
    static func waiting(on reason: String) -> String {
        switch reason {
        case "queue": String(localized: "its turn")
        case "interrupted": String(localized: "to be taken up again after an interruption")
        case "focus": String(localized: "to be taken up again, set aside for a newer request")
        case "capability": String(localized: "a tool to be available")
        case "confirmation": String(localized: "a confirmation")
        case "dependency": String(localized: "related work")
        case "plan": String(localized: "the steps left")
        case "execution": String(localized: "this round to be finished")
        case "empty_output": String(localized: "to be asked again, its last turn saying nothing")
        case "failed": String(localized: "a decision, its last turn having failed")
        case "model_auth_rejected": String(localized: "new credentials")
        case "scheduled": String(localized: "the scheduled date")
        case "handoff": String(localized: "a human decision")
        default: String(localized: "another condition")
        }
    }

    static func until(_ endsWhen: String) -> String {
        switch endsWhen {
        case "turn-comes": String(localized: "its turn comes")
        case "resumed": String(localized: "it is resumed")
        case "focus-returns": String(localized: "it is taken up again")
        case "tool-available": String(localized: "the tool is available")
        case "person-answers": String(localized: "you answer")
        case "result-arrives": String(localized: "the result arrives")
        case "next-slice": String(localized: "the next step")
        case "person-asks-again": String(localized: "you ask again")
        case "person-decides": String(localized: "you decide")
        case "credentials-replaced": String(localized: "the credentials are replaced")
        case "date-arrives": String(localized: "the scheduled date arrives")
        default: String(localized: "the condition is met")
        }
    }

    static func settled(_ settled: String) -> String {
        switch settled {
        case "accepted": String(localized: "Accepted")
        case "returned": String(localized: "Sent back")
        case "answered": String(localized: "Answered")
        case "dropped": String(localized: "Dropped")
        case "closed": String(localized: "Closed on delivery, with nobody's word")
        case "lapsed": String(localized: "Lapsed, nobody answering in time")
        default: settled
        }
    }
}

/// One task as a row: what it is, how it stands, whose it is, when it is due, and what the person
/// owes on it.
struct TaskRow: View {
    let work: Work

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(work.title)
                .font(.headline)
            HStack(spacing: 6) {
                Text(TaskWords.status(work))
                if let agent = work.agentName {
                    Text(agent)
                }
                if let due = work.due {
                    Label(due, systemImage: "clock")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let owed = TaskWords.owed(work) {
                Text(L10n.format("Owes you: %@", owed))
                    .font(.caption)
                    .foregroundStyle(.tint)
            }
        }
    }
}

/// A task on the stack of 事, named by its id: where a tapped banner about one goes (`INV-2687`).
struct TaskRoute: Hashable {
    let installationId: String
    let workId: String
}

/// One card of the board opened by its id — it may be behind the board's first page, or not on
/// the board at all: read first, then the work's page.
struct TaskOpeningScreen: View {
    let workId: String
    let board: BoardFlow
    let conversations: ConversationsFlow
    @State private var work: Work?
    @State private var problem: InstallationProblem?

    var body: some View {
        Group {
            if let work {
                WorkScreen(work: work, board: board, conversations: conversations)
            } else if let problem {
                ContentUnavailableView {
                    Label("Could not read the task", systemImage: "exclamationmark.rectangle")
                } description: {
                    problem.message
                } actions: {
                    Button("Try again") { Task { await read() } }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Task")
        .navigationBarTitleDisplayMode(.inline)
        .task { await read() }
    }

    private func read() async {
        problem = nil
        guard let read = await board.card(workId) else {
            problem = board.lastProblem ?? .unexpected
            return
        }
        work = read
    }
}

/// One card of the board: the request, what was done so far, and what it handed over.
struct WorkScreen: View {
    let work: Work
    let board: BoardFlow
    let conversations: ConversationsFlow
    @State private var current: Work?
    @State private var pendingAgents: Set<String> = []
    @State private var pendingInbox = false
    @State private var pendingHistory = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var opening: String?
    @State private var preview: PreparedPreviewFile?
    @State private var problem: InstallationProblem?
    /// The note said with a decision, and the decision under way: nil, a put-off with its time, or a stop being confirmed.
    @State private var note = ""
    @State private var puttingOff = false
    @State private var until = Date().addingTimeInterval(24 * 60 * 60)
    @State private var confirmingStop = false
    /// Why the last decision from here did not go through, and — taken all the same — why the
    /// task could not be read again after it.
    @State private var decisionProblem: InstallationProblem?
    @State private var refreshProblem: InstallationProblem?
    @Environment(\.dismiss) private var dismiss
    /// Where the conversation this task was asked in goes, when the roster has room beside it
    /// (`INV-2688`); nil where there is room only to push it on the page's own stack.
    @Environment(\.openTaskConversation) private var openTaskConversation
    /// The work made for this task's, nil until read or when it could not be (`familyFailed`).
    @State private var family: [Work]?
    /// Where the rest of it is, when the bound stopped the reading short of the end.
    @State private var familyMore: String?
    @State private var familyFailed = false
    @State private var readingMore = false
    @State private var familyMoreFailed = false
    /// The device's access was removed: nothing of the task is the person's to see while the page
    /// goes (`BoardFlow.emptied`).
    @State private var emptied = false
    @Environment(AppModel.self) private var model
    /// The background runs sent out for this task (`ForksFlow`, `INV-2996`); nil until the page
    /// finds the installation.
    @State private var runs: ForksFlow?

    private var shown: Work { current ?? work }
    private var deciding: Bool { board.deciding == work.id }

    var body: some View {
        List {
            if emptied {
                Text("This device no longer has access to the organisation.")
            } else {
                page
            }
        }
        .navigationTitle(emptied ? "" : shown.title)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $preview) { file in
            DeliverablePreviewSheet(file: file)
        }
        .onChange(of: board.phase, initial: true) { _, phase in
            // What this page holds — the task, what was made for it, what happened to it — is not
            // the person's to see any more: the board is emptied, and the page goes with it.
            if case .failed(.accessRemoved) = phase {
                family = nil
                emptied = true
                dismiss()
            }
        }
    }

    private var page: some View {
        Group {
            standing
            if case .known(let state) = shown.state, !state.isFinished, shown.activity != "ended" {
                decisions
            } else if decisionProblem != nil || refreshProblem != nil {
                // Finished — by the decision, or before it — and what did not go through is said
                // all the same: the server's refusal for one.
                Section {
                    problemsAfterTheDecision
                } footer: {
                    Text("A decision is final: a stopped task is dropped, and nothing is taken back.")
                }
            }
            if let summary = shown.summary, !summary.isEmpty {
                Section("What was done") {
                    Text(summary)
                        .readingText()
                        .textSelection(.enabled)
                }
            }
            if let description = shown.description, !description.isEmpty {
                Section("The request") {
                    Text(description)
                        .readingText()
                        .textSelection(.enabled)
                }
            }
            Section("Handed over") {
                ForEach(shown.deliverables ?? []) { deliverable in
                    Button {
                        Task { await open(deliverable) }
                    } label: {
                        HStack {
                            Image(systemName: "doc")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(deliverable.name)
                                if let note = deliverable.note {
                                    Text(note)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if opening == deliverable.id {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.up.forward.app")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(opening != nil)
                }
                if shown.deliverables?.isEmpty != false {
                    Text("Nothing yet.")
                        .foregroundStyle(.secondary)
                }
            }
            backgroundRuns
            breakdown
            history
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await followTask()
        }
        .task(id: shown.id) { await board.loadHistory(of: work.id) }
        .task(id: shown.id) { await readRuns() }
        .task(id: shown.topLevelId) { await readFamily() }
        // A stop drops the task and cannot be taken back: confirmed first.
        .confirmationDialog("Stop this task?", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop", role: .destructive) {
                Task { await decide(.stop) }
            }
        } message: {
            Text("It is dropped, and what runs for it is cancelled.")
        }
        .alert(
            "Could not open it",
            isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } }),
            presenting: problem
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { problem in
            problem.message
        }
    }

    /// How the task stands: its state, what the person owes on it, whose it is — a tap on the agent
    /// goes back to the conversation it was asked in — and when it is due.
    @ViewBuilder
    private var standing: some View {
        Section {
            LabeledContent("State") { Text(TaskWords.status(shown)) }
            if let owed = TaskWords.owed(shown) {
                Label(L10n.format("Owes you: %@", owed), systemImage: "hand.raised")
            }
            if let agent = shown.agentName {
                if let conversation = shown.conversationId {
                    if let openTaskConversation {
                        // Beside the roster (`INV-2688`), where this page may be the one pushed
                        // over that very conversation: choosing it anew shows it, and this page goes.
                        Button {
                            openTaskConversation(conversations.connectionId, conversation)
                        } label: {
                            LabeledContent("Agent") { Text(agent) }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("task.conversation")
                    } else {
                        NavigationLink {
                            ConversationScreen(flow: conversations.conversation(conversation), list: conversations)
                        } label: {
                            LabeledContent("Agent") { Text(agent) }
                        }
                        .accessibilityIdentifier("task.conversation")
                    }
                } else {
                    LabeledContent("Agent") { Text(agent) }
                }
            }
            if let due = shown.due {
                LabeledContent("Due") { Text(due) }
            }
            if let stage = shown.stage {
                LabeledContent("Stage") { Text(TaskWords.stage(stage)) }
            }
            if let reason = shown.waitReason {
                LabeledContent("Waiting on") { Text(TaskWords.waiting(on: reason)) }
            }
            if let endsWhen = shown.waitEndsWhen {
                LabeledContent("Until") { Text(TaskWords.until(endsWhen)) }
            }
            if let settled = shown.settled {
                LabeledContent("The last wait on you") { Text(TaskWords.settled(settled)) }
            }
        }
    }

    /// The background runs sent out for this task (`GET /work/{id}/forks`, `INV-2996`), each to its
    /// own page. A server without them — or one this sign-in may not read them of — shows none of
    /// this; what could not be read is said, with the way to read it again.
    @ViewBuilder
    private var backgroundRuns: some View {
        if let runs {
            if case .failed(let problem) = runs.phase {
                Section("Background runs") {
                    readProblem(problem)
                    Button("Try again") { Task { await runs.reload() } }
                }
            } else if !runs.runs.isEmpty {
                Section {
                    BackgroundRunsContent(runs: runs, conversations: conversations)
                } header: {
                    Text("Background runs")
                } footer: {
                    Text(L10n.format("%lld done · %lld still going", runs.done, runs.active))
                }
            }
        }
    }

    private func readRuns() async {
        guard let connection = model.installations.first(where: { $0.id == board.connectionId }) else { return }
        let flow = runs ?? model.backgroundRuns(for: connection)
        runs = flow
        await flow.load(.work(work.id))
    }

    /// What to do about it, decided here (`POST /work/{id}/decisions`): counted as done, kept
    /// open, put off until a time, or stopped. A stop is confirmed first: it drops the task, and
    /// there is no taking a decision back. The server's refusal is said as the server said it —
    /// `decision-refused` when something runs for it that cannot be stopped from here.
    @ViewBuilder
    private var decisions: some View {
        Section {
            TextField("A note, if any", text: $note, axis: .vertical)
                .lineLimit(1...3)
            Button {
                Task { await decide(.done) }
            } label: {
                Label("Count as done", systemImage: "checkmark.circle")
            }
            .disabled(deciding)
            Button {
                Task { await decide(.keepOpen) }
            } label: {
                Label("Keep open", systemImage: "arrow.uturn.backward")
            }
            .disabled(deciding)
            Button {
                puttingOff.toggle()
            } label: {
                Label("Put off…", systemImage: "clock")
            }
            .disabled(deciding)
            if puttingOff {
                DatePicker("Ask again", selection: $until, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                Button {
                    Task { await decide(.putOff) }
                } label: {
                    Label("Ask again then", systemImage: "clock.arrow.circlepath")
                }
                .disabled(deciding)
            }
            Button("Stop", role: .destructive) { confirmingStop = true }
                .disabled(deciding)
            if deciding {
                ProgressView()
            }
            problemsAfterTheDecision
        } footer: {
            Text("A decision is final: a stopped task is dropped, and nothing is taken back.")
        }
    }

    /// What did not go through with the last decision: the server's refusal, and — taken all the
    /// same — why the task could not be read again after it.
    @ViewBuilder
    private var problemsAfterTheDecision: some View {
        if let decisionProblem {
            decisionProblem.message
                .font(.footnote)
                .foregroundStyle(.red)
        }
        if let refreshProblem {
            Text("The task could not be read again after the decision.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            refreshProblem.message
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button("Try again") { Task { await readAgain() } }
                .disabled(deciding)
        }
    }

    /// What was made for the task (`GET /work?topLevelId=`), each under the work it was made for —
    /// and on a subtask's page the top-level task first, all under it (`WorkTree.shown`). When
    /// the reading was stopped at its bound, what is left out is said, and read on from here.
    @ViewBuilder
    private var breakdown: some View {
        if let family {
            let tree = family.first(where: { $0.id == shown.topLevelId }).map { WorkTree.of(root: $0, family: family) }
            if tree?.children.isEmpty == false || familyMore != nil {
                Section {
                    if let tree, !tree.children.isEmpty {
                        WorkTreeRows(nodes: WorkTree.shown(on: shown, tree: tree), depth: 0, board: board, conversations: conversations)
                    }
                    if familyMore != nil {
                        Text("Some of it is not shown yet.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if familyMoreFailed {
                            Text("Could not read the rest of what was made for this task.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Button("Read more") { Task { await readMoreFamily() } }
                            .disabled(readingMore)
                    }
                } header: {
                    // The page is the top-level task's own: what was made for it. A subtask's: the
                    // top-level task is the first row, all under it, and is named.
                    if let tree, !WorkTree.isTheTop(shown, of: tree) {
                        Text(L10n.format("Made for %@", tree.work.title))
                    } else {
                        Text("Made for this task")
                    }
                }
            }
        } else if familyFailed {
            Section {
                Text("Could not read what was made for this task.")
                    .foregroundStyle(.secondary)
                Button("Try again") { Task { await readFamily() } }
            }
        }
    }

    /// What happened to it, oldest first (`GET /work/{id}/history`).
    @ViewBuilder
    private var history: some View {
        Section("History") {
            if let changes = board.history[shown.id] {
                ForEach(Array(changes.enumerated()), id: \.offset) { _, change in
                    HistoryRow(change: change)
                }
                if changes.isEmpty {
                    Text("Nothing yet.")
                        .foregroundStyle(.secondary)
                }
                if board.historyCursor[shown.id] != nil {
                    // Oldest first: what is left out is the latest.
                    Text("The latest changes are not shown yet.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Read more") { Task { await board.loadMoreHistory(of: shown.id) } }
                }
                if let failure = board.historyProblems[shown.id] {
                    // What was read stays, and what did not is said beside it: the latest changes
                    // after a decision, or the pages behind the bound.
                    failure.message
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if board.historyCursor[shown.id] == nil {
                        Button("Try again") { Task { await board.loadHistory(of: shown.id) } }
                    }
                }
            } else if let failure = board.historyProblems[shown.id] {
                failure.message
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Try again") { Task { await board.loadHistory(of: shown.id) } }
            } else {
                ProgressView()
            }
        }
    }

    /// A desktop decision can end the wait without an answer in this conversation.
    private func followTask() async {
        var readTask = true
        repeat {
            if readTask, !deciding {
                let read = await board.refresh(work.id)
                guard !Task.isCancelled, !emptied else { return }
                if !deciding, let read {
                    let previous = shown
                    current = AgentWork.refreshed(previous, with: read)
                    refreshProblem = nil
                    if previous != shown {
                        pendingHistory = true
                        pendingAgents.formUnion([previous.agentId, shown.agentId].compactMap { $0 })
                        pendingInbox = pendingInbox || previous.waitsOnMe || shown.waitsOnMe
                    }
                } else if !deciding, board.lastRefreshProblem == .offline,
                          let cached = board.work.first(where: { $0.id == work.id }) {
                    current = AgentWork.reconciled(shown, with: cached)
                }
            }
            if pendingHistory {
                await board.loadHistory(of: work.id)
                pendingHistory = board.historyProblems[work.id] != nil
            }
            guard !Task.isCancelled, !emptied,
                  let connection = model.installations.first(where: { $0.id == board.connectionId }) else { return }
            for agent in pendingAgents {
                if await model.roster(for: connection).loadWork(agentId: agent) {
                    pendingAgents.remove(agent)
                }
            }
            if pendingInbox {
                let inbox = model.inbox(for: connection)
                await inbox.load()
                pendingInbox = inbox.lastReadProblem != nil
            }
            readTask = !AgentWork.isFinished(shown.state) && shown.activity != "ended" &&
                (shown.waitsOnMe || shown.activity == "blocked" || shown.state == .known(.blocked))
            guard readTask || pendingHistory || pendingInbox || !pendingAgents.isEmpty else { return }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        } while !Task.isCancelled
    }

    private func decide(_ decision: WorkDecision.Decision) async {
        let went = await board.decide(
            shown,
            decision,
            until: decision == .putOff ? until : nil,
            note: note.isEmpty ? nil : note
        )
        decisionProblem = board.lastDecisionProblem
        // What was held said the state before: the card was read again with the decision, and so
        // is what happened to it — whether the decision went through or was refused.
        current = await board.card(work.id)
        refreshProblem = board.lastRefreshProblem
        await board.loadHistory(of: work.id)
        if went {
            puttingOff = false
            ChatHaptics.success()
        } else {
            ChatHaptics.failure()
        }
    }

    /// The card once more, without the decision again: it may have been taken though the card
    /// could not be read after it.
    private func readAgain() async {
        if let read = await board.refresh(work.id) {
            current = AgentWork.refreshed(shown, with: read)
        }
        refreshProblem = board.lastRefreshProblem
    }

    private func readFamily() async {
        if let read = await board.family(of: shown) {
            family = read.work
            familyMore = read.more
            familyMoreFailed = false
            familyFailed = false
        } else {
            familyFailed = true
        }
    }

    /// The rest of it, from where the reading stopped: added to what is there, each once.
    private func readMoreFamily() async {
        guard let familyMore, !readingMore else { return }
        readingMore = true
        defer { readingMore = false }
        if let read = await board.family(of: shown, from: familyMore) {
            let known = Set(family?.map(\.id) ?? [])
            family = (family ?? []) + read.work.filter { !known.contains($0.id) }
            self.familyMore = read.more
            familyMoreFailed = false
        } else {
            familyMoreFailed = true
        }
    }

    /// A deliverable's record, then its bytes, written to a protected preview file before opening
    /// QuickLook so filesystem failures surface in the existing alert instead of a blank preview.
    private func open(_ deliverable: DeliverableRef) async {
        opening = deliverable.id
        defer { opening = nil }
        do {
            let record = try await board.deliverable(deliverable.id)
            let file = try await board.file(of: record)
            preview = try PreparedPreviewFile(file: file)
        } catch let installationProblem as InstallationProblem {
            problem = installationProblem
        } catch {
            problem = .unexpected
        }
    }
}

/// Tasks under the work that made them, each a row leading to its page, indented by its depth.
struct WorkTreeRows: View {
    let nodes: [WorkTree.Node]
    let depth: Int
    let board: BoardFlow
    let conversations: ConversationsFlow

    var body: some View {
        ForEach(nodes) { node in
            NavigationLink {
                WorkScreen(work: node.work, board: board, conversations: conversations)
            } label: {
                TaskRow(work: node.work)
            }
            .padding(.leading, CGFloat(depth) * 18)
            if !node.children.isEmpty {
                WorkTreeRows(nodes: node.children, depth: depth + 1, board: board, conversations: conversations)
            }
        }
    }
}

/// One line of a task's history: who changed it, when, and what changed.
struct HistoryRow: View {
    let change: WorkChange

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                Text(who)
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text(when)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let state = change.state {
                Text(L10n.format("Moved to %@", TaskWords.state(state)))
                    .font(.subheadline)
            }
            if change.agentId != nil {
                Text("Handed to another agent")
                    .font(.subheadline)
            }
            if let note = change.note, !note.isEmpty {
                Text(note)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Who: by name when the record has one, else by what they are.
    private var who: String {
        if let name = change.byName, !name.isEmpty { return name }
        return switch change.byKind {
        case .known(.person): String(localized: "Someone")
        case .known(.agent): String(localized: "An agent")
        case .known(.system), .other: String(localized: "The installation")
        }
    }

    private var when: String {
        guard let date = APITime.parse(change.at) else { return change.at }
        return date.formatted(.relative(presentation: .named))
    }
}

/// A deliverable's bytes prepared on disk under complete file protection for `QuickLookPreview`,
/// removing its temporary directory automatically once the preview closes.
final class PreparedPreviewFile: Identifiable {
    let id: String
    let directory: URL
    let url: URL

    let markdown: [MarkdownBlockParser.Block]?

    init(file: BoardFlow.File) throws {
        // Strip directory components and traversal segments; QuickLook goes by extension, so
        // add one from the MIME type when the name has none.
        let base = (file.name as NSString).lastPathComponent
        var name = (base.isEmpty || base == "." || base == "..") ? file.id : base
        name = name.replacingOccurrences(of: "/", with: "-")
        if (name as NSString).pathExtension.isEmpty, let ext = UTType(mimeType: file.mimeType)?.preferredFilenameExtension {
            name += "." + ext
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("previews", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(name)
        do {
            try file.data.write(to: target, options: .completeFileProtection)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            throw error
        }
        self.id = file.id
        self.directory = dir
        self.url = target
        let type = file.mimeType.split(separator: ";").first?.lowercased()
        let isMarkdown = ["md", "markdown"].contains(target.pathExtension.lowercased()) || type == "text/markdown"
        // Bound eager SwiftUI layout; Quick Look remains available for large or non-UTF8 files.
        if isMarkdown, file.data.count <= 512 * 1024, let text = String(data: file.data, encoding: .utf8) {
            markdown = MarkdownBlockParser.previewBlocks(text)
        } else {
            markdown = nil
        }
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// A deliverable's bytes in the system's preview (`QuickLook`), backed by `PreparedPreviewFile`.
struct QuickLookPreview: UIViewControllerRepresentable {
    let file: PreparedPreviewFile

    func makeCoordinator() -> Coordinator {
        Coordinator(file: file)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let file: PreparedPreviewFile

        init(file: PreparedPreviewFile) {
            self.file = file
            super.init()
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            file.url as NSURL
        }
    }
}
