import LumenBoxAuth
import LumenBoxContract
import SwiftUI

/// What the app calls an automation's window, where an event came from and how it was handled, in
/// the person's language. The contract's words (`RoutineRun.outcome`, `EventStep.how`,
/// `EventSource.kind`) are the server's; one this app was not built with comes as it came.
enum AutomationWords {
    /// How an automation stands, as its row says it: a run going now, paused — by its file or by
    /// the server —, or how it is allowed to act.
    static func state(_ routine: Routine, held: Bool) -> String {
        if routine.running { return String(localized: "Running") }
        if held || !routine.enabled { return String(localized: "Paused") }
        switch routine.mode {
        case "observe": return String(localized: "Observing")
        case "off": return String(localized: "Off")
        default: return String(localized: "On")
        }
    }

    /// How one window of an automation ended. `Done` says its run ended, not that its work was
    /// taken as good.
    static func outcome(_ outcome: String) -> String {
        switch outcome {
        case "done": String(localized: "Done")
        case "partial": String(localized: "Partly done")
        case "failed": String(localized: "Failed")
        case "running": String(localized: "Running")
        case "interrupted": String(localized: "Interrupted")
        case "skipped": String(localized: "Skipped")
        case "unchanged": String(localized: "Nothing new")
        case "ended": String(localized: "Ended")
        case "observed": String(localized: "Observed")
        default: outcome
        }
    }

    /// One thing done about an event.
    static func step(_ how: String) -> String {
        switch how {
        case "received": String(localized: "Received")
        case "answered": String(localized: "Answered")
        case "silent": String(localized: "Read, nothing said")
        case "accepted": String(localized: "Taken to the background")
        case "delivered": String(localized: "Result delivered")
        case "lost": String(localized: "Background work lost; the asker was told")
        case "raised": String(localized: "Raised as urgent")
        case "refused": String(localized: "Could not be taken")
        case "reported": String(localized: "Carried by the routine's report")
        case "failed": String(localized: "Failed")
        default: how
        }
    }

    /// Where an event came from.
    static func source(_ kind: String) -> String {
        switch kind {
        case "channel": String(localized: "Chat message")
        case "webhook": String(localized: "Webhook call")
        case "listener": String(localized: "Listener match")
        case "routine": String(localized: "Routine")
        default: kind
        }
    }

    /// Whether the background work an event waits on is still owed (`EventWork.state`).
    static func background(_ state: String) -> String {
        switch state {
        case "pending": String(localized: "Still owed")
        case "settled": String(localized: "Settled")
        default: state
        }
    }

    static func when(_ iso: String) -> String {
        guard let date = APITime.parse(iso) else { return iso }
        return date.formatted(.relative(presentation: .named))
    }
}

/// The 自动化 segment of the 事 tab (`INV-2996`): the installation's automations as the Mac's page
/// lists them, each to its own page.
struct AutomationsScreen: View {
    let flow: AutomationsFlow
    let conversations: ConversationsFlow

    var body: some View {
        List {
            if case .failed(let problem) = flow.phase {
                Section {
                    readProblem(problem)
                    if problem != .accessRemoved {
                        Button("Try again") { Task { await flow.reload() } }
                    }
                }
            }
            // What was read stays on screen while a reload fails; 404 and access removal already
            // emptied `routines`.
            if !flow.routines.isEmpty {
                ForEach(flow.routines, id: \.id) { routine in
                    NavigationLink {
                        AutomationScreen(routine: routine, automations: flow, conversations: conversations)
                    } label: {
                        AutomationRow(routine: routine)
                    }
                }
            } else {
                switch flow.phase {
                case .ready:
                    Text("No automations yet.")
                        .foregroundStyle(.secondary)
                case .none:
                    // A server without automations, or a sign-in that may not read them: nothing
                    // to show, and nothing the matter.
                    Text("No automations to show.")
                        .foregroundStyle(.secondary)
                case .idle, .loading, .failed:
                    EmptyView()
                }
            }
        }
        .overlay {
            if case .loading = flow.phase, flow.routines.isEmpty { ProgressView() }
        }
        .navigationTitle("Automations")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: conversations.connectionId) { await flow.load() }
        .refreshable { await flow.reload() }
    }
}

/// One automation as a row: what it is, when it runs, how it stands, and when it runs next.
struct AutomationRow: View {
    let routine: Routine

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(routine.name)
                .font(.headline)
            Text(verbatim: routine.described)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Text(AutomationWords.state(routine, held: routine.hold != nil))
                    .foregroundStyle(routine.enabled || routine.running ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                if let agent = routine.agentName {
                    Text(agent)
                }
                if let next = routine.nextRunAt {
                    Text(L10n.format("Next %@", AutomationWords.when(next)))
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

/// One automation (`INV-2996`): when it runs and how it stands; what stops it — the server's pause
/// on it, and the windows it has not run, with what stands in the way and what ends that; its
/// latest windows, each to the conversation it ran in; and what came for it, each to its own.
struct AutomationScreen: View {
    let routine: Routine
    let automations: AutomationsFlow
    let conversations: ConversationsFlow
    @Environment(AppModel.self) private var model
    /// What came for it (`AutomationEventsFlow`); nil for an automation whose agent this sign-in
    /// is not told of, and until the page finds the installation.
    @State private var events: AutomationEventsFlow?

    /// The routine as the list last read it, or as it was when this page opened.
    private var shown: Routine { automations.routines.first { $0.id == routine.id } ?? routine }
    /// How the last reading of its windows went, and what was read of them.
    private var reading: AutomationsFlow.Reading { automations.readings[routine.id] ?? .idle }
    private var history: AutomationsFlow.History? { automations.histories[routine.id] }
    /// The server's pause on it: once its history is read, that word stands even when nil (turning
    /// the automation on elsewhere clears the hold); before then, the list's snapshot stands.
    private var hold: RoutineHold? {
        if let history { return history.hold }
        return shown.hold
    }

    /// Whether nothing of it is the person's to see: the device's access is gone — said by the
    /// list, its history or its events — and what was read of it was taken along.
    private var emptied: Bool {
        if case .failed(.accessRemoved) = automations.phase { return true }
        if case .failed(.accessRemoved) = events?.phase { return true }
        return false
    }

    var body: some View {
        List {
            if emptied {
                Text("This device no longer has access to the organisation.")
            } else {
                page
            }
        }
        // An automation not this sign-in's to see any more is not named either.
        .navigationTitle(emptied ? "" : shown.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await read() }
        .refreshable { await refresh() }
    }

    private var identity: IdentityFlow? {
        guard let connection = model.currentInstallation, connection.id == conversations.connectionId else { return nil }
        return model.identity(for: connection)
    }

    @ViewBuilder private var controls: some View {
        if let problem = automations.changeProblems[routine.id] {
            if problem == .offline || problem == .unexpected {
                Text("Change not confirmed. Refresh before trying again.")
            } else {
                readProblem(problem)
            }
            Button("Refresh") { Task { await refresh() } }
        } else if case .failed(let problem) = automations.phase {
            readProblem(problem)
            Button("Try again") { Task { await refresh() } }
        } else if AutomationsFlow.mayChange(identity?.me), automations.routines.contains(where: { $0.id == routine.id }) {
            let resume = !shown.enabled || hold != nil
            Button {
                Task { await automations.setEnabled(resume, for: routine.id, as: identity?.me) }
            } label: {
                if automations.changing == routine.id {
                    ProgressView()
                } else {
                    Label(resume ? "Resume automation" : "Pause automation", systemImage: resume ? "play" : "pause")
                }
            }
            .disabled(automations.changing != nil || automations.phase != .ready || reading == .loading)
        }
    }

    private func refresh() async {
        await automations.reload()
        if !emptied { await read() }
    }

    private var page: some View {
        Group {
            Section {
                LabeledContent("State") { Text(AutomationWords.state(shown, held: hold != nil)) }
                LabeledContent("When") { Text(verbatim: shown.described) }
                if let agent = shown.agentName {
                    LabeledContent("Agent") { Text(agent) }
                }
                if let next = shown.nextRunAt {
                    LabeledContent("Next run") { Text(AutomationWords.when(next)) }
                }
                if let last = shown.lastRunAt {
                    LabeledContent("Last run") { Text(AutomationWords.when(last)) }
                }
            }
            if let hold {
                Section("Paused") {
                    LabeledContent("Why") { Text(verbatim: hold.reason) }
                    LabeledContent("Since") { Text(AutomationWords.when(hold.at)) }
                }
            }
            Section { controls }
            if let stall = history?.stall {
                Section("Not running") {
                    LabeledContent("Windows skipped") {
                        Text(L10n.format("%lld, the first %@", stall.count, AutomationWords.when(stall.since)))
                    }
                    LabeledContent("Why") { Text(verbatim: stall.reason) }
                    if let card = stall.card, let title = card.title, !title.isEmpty {
                        LabeledContent("Waiting on") { Text(verbatim: title) }
                    }
                    if let by = stall.by, !by.isEmpty {
                        LabeledContent("By") { Text(by) }
                    }
                    LabeledContent("What ends it") { Text(verbatim: stall.wayOut) }
                }
            }
            runs
            eventsSection
        }
    }

    /// Its latest windows, newest first. What was read stays while a reading fails, with what went
    /// wrong and the way to read it again.
    private var runs: some View {
        Section {
            if let history {
                if history.hold == nil, history.failures > 0 {
                    Text(L10n.format("%lld failed in a row", history.failures))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(history.runs.enumerated()), id: \.offset) { _, run in
                    if let conversationId = run.conversationId {
                        NavigationLink {
                            ConversationScreen(flow: conversations.conversation(conversationId), list: conversations)
                        } label: {
                            AutomationRunRow(run: run)
                        }
                    } else {
                        AutomationRunRow(run: run)
                    }
                }
            }
            switch reading {
            case .idle, .loading:
                if history == nil { ProgressView() }
            case .failed(let problem):
                readProblem(problem)
                Button("Try again") { Task { await automations.loadHistory(of: routine.id) } }
            case .none, .ready:
                if history?.runs.isEmpty != false {
                    Text("No runs recorded yet.")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Runs")
        } footer: {
            if let means = history?.doneMeans, !means.isEmpty {
                Text(verbatim: means)
            }
        }
    }

    /// What came for it, newest first, with the rest behind a button. A page that did not come
    /// leaves what was read as it is; when the ledger moved on past where it stopped, the way on
    /// is reading from the start.
    @ViewBuilder
    private var eventsSection: some View {
        // A server without the ledger: nothing to show, and nothing the matter.
        if let events, events.phase != .none {
            Section {
                if case .loading = events.phase, events.events.isEmpty {
                    ProgressView()
                }
                ForEach(events.events, id: \.id) { event in
                    if let conversationId = event.conversationId {
                        NavigationLink {
                            ConversationScreen(flow: conversations.conversation(conversationId), list: conversations)
                        } label: {
                            AutomationEventRow(event: event)
                        }
                    } else {
                        AutomationEventRow(event: event)
                    }
                    // The background work it waits on: opened by its id alone, read on its own page.
                    ForEach(event.background, id: \.forkId) { work in
                        NavigationLink {
                            BackgroundRunScreen(id: work.forkId, conversations: conversations) {}
                        } label: {
                            Label(L10n.format("Its background run · %@", AutomationWords.background(work.state)), systemImage: "arrow.triangle.branch")
                        }
                    }
                }
                if case .ready = events.phase, events.events.isEmpty {
                    Text(events.nextCursor == nil ? "No events recorded yet." : "Nothing on this page is shown. More may be on the next.")
                        .foregroundStyle(.secondary)
                }
                if events.nextCursor != nil, case .ready = events.phase {
                    Button {
                        Task { await events.loadMore() }
                    } label: {
                        HStack {
                            Text("Load more")
                            Spacer()
                            if events.loadingMore { ProgressView() }
                        }
                    }
                    .disabled(events.loadingMore)
                }
                if let problem = events.lastProblem {
                    readProblem(problem)
                    Button("Try again") {
                        Task {
                            if case .failed = events.phase {
                                await events.load()
                            } else if events.nextCursor == nil {
                                await events.load()
                            } else {
                                await events.loadMore()
                            }
                        }
                    }
                }
            } header: {
                Text("Events")
            } footer: {
                Text("What came for it, newest first: where each came from, how it was handled and where the answer went.")
            }
        }
    }

    private func read() async {
        if let identity { await identity.load() }
        await automations.loadHistory(of: routine.id)
        if let events {
            await events.reload()
            return
        }
        guard let agentId = routine.agentId,
              let connection = model.installations.first(where: { $0.id == conversations.connectionId }) else { return }
        let flow = model.automationEvents(for: connection, agentId: agentId, routineId: routine.id)
        events = flow
        await flow.load()
    }
}

/// One window of an automation: how it ended, when, why, and what it reported.
struct AutomationRunRow: View {
    let run: RoutineRun

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(AutomationWords.outcome(run.outcome))
                    .font(.subheadline.weight(.medium))
                if run.manual == true {
                    Text("By hand")
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.fill.tertiary, in: Capsule())
                }
                if let retry = run.retry {
                    Text(L10n.format("Retry %lld", retry))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Text(AutomationWords.when(run.startedAt))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let reason = run.reason, !reason.isEmpty {
                Text(verbatim: reason)
                    .font(.caption)
            }
            if let output = run.output, !output.isEmpty, output != run.reason {
                Text(verbatim: output)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// One event that came for an automation: where from, its words, how it stands and where the
/// answer goes, and each thing done about it. The words came from outside: drawn as text.
struct AutomationEventRow: View {
    let event: LedgerEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                if event.urgency == "urgent" {
                    Text("Urgent")
                        .foregroundStyle(.tint)
                }
                Text(verbatim: L10n.format("%@ · %@", AutomationWords.source(event.source.kind), event.source.name))
                Spacer(minLength: 0)
                Text(AutomationWords.when(event.at))
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let words = event.words, !words.isEmpty {
                Text(verbatim: words)
                    .font(.subheadline)
            }
            Text(verbatim: standing)
                .font(.caption)
            ForEach(Array(event.steps.enumerated()), id: \.offset) { _, step in
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: L10n.format("%@ · %@", AutomationWords.step(step.how), AutomationWords.when(step.at)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let detail = step.detail, !detail.isEmpty {
                        Text(verbatim: detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    /// How it stands — the last thing done about it, and whether something is still owed for it —
    /// and where an answer to it goes.
    private var standing: String {
        var said = AutomationWords.step(event.disposition)
        if event.open {
            said = L10n.format("%@ · %@", said, String(localized: "Still owed"))
        }
        if event.replyTo.kind == "chat", let chat = event.replyTo.chat, !chat.isEmpty {
            said = L10n.format("%@ · %@", said, L10n.format("Answers go to %@", chat))
        } else {
            said = L10n.format("%@ · %@", said, String(localized: "Answers go to its person"))
        }
        return said
    }
}
