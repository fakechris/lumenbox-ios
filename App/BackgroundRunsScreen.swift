import LumenBoxAuth
import LumenBoxContract
import SwiftUI

/// What the app calls a background run's standing and each of its steps, in the person's language.
/// The contract's words (`Fork.status`, `ForkStep.event`) are the server's; one this app was not
/// built with comes as it came.
enum BackgroundRunWords {
    static func status(_ status: String) -> String {
        switch status {
        case "running": String(localized: "In progress")
        case "waiting": String(localized: "Waiting")
        case "done": String(localized: "Done")
        case "stuck": String(localized: "Stuck")
        case "fenced": String(localized: "Fenced off")
        case "cancelled": String(localized: "Stopped")
        case "dropped": String(localized: "Dropped")
        default: status
        }
    }

    /// One step of it, oldest first: what happened.
    static func step(_ event: String) -> String {
        switch event {
        case "spawned": String(localized: "Sent out")
        case "started": String(localized: "Started")
        case "waiting": String(localized: "Waiting")
        case "resumed": String(localized: "Went on")
        case "steered": String(localized: "Steered")
        case "cancelled": String(localized: "Stopped")
        case "fenced": String(localized: "Fenced off")
        case "reported": String(localized: "Reported back")
        case "merged": String(localized: "Merged")
        case "dropped": String(localized: "Dropped")
        default: event
        }
    }
}

/// Why something on these pages could not be read, said for a read: nothing is kept here to be
/// sent later, so the sentence an answer gets does not fit.
func readProblem(_ problem: InstallationProblem) -> Text {
    problem == .offline ? Text("Could not reach the server. Try again.") : problem.message
}

/// Why a stop did not go through, said for a stop. Nothing is kept to be sent later — and what
/// could not be reached may have reached the server all the same, so whether it was stopped is
/// not this phone's to say.
private func stopProblem(_ problem: InstallationProblem) -> Text {
    problem == .offline
        ? Text("Could not reach the server. Whether it was stopped is not confirmed: look at how it stands now, and stop it again if it still goes.")
        : problem.message
}

/// One background run as a row: what it is, how it stands, and what it is doing or waits on.
struct BackgroundRunRow: View {
    let run: Fork

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(run.title)
                .font(.headline)
            HStack(spacing: 6) {
                Text(BackgroundRunWords.status(run.status))
                if let agent = run.agentName {
                    Text(agent)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if let doing = run.activity, !doing.isEmpty {
                Text(doing)
                    .font(.caption)
                    .lineLimit(2)
            } else if let waits = run.waitingFor, !waits.isEmpty {
                Text(L10n.format("Waits on %@", waits))
                    .font(.caption)
                    .foregroundStyle(.tint)
            }
        }
    }
}

/// The rows of a list of runs (`ForksFlow`), each to its own page. Nothing is said of a page still
/// loading or with nothing to show (`Phase.none`): who shows these says whether to show them at all.
struct BackgroundRunsContent: View {
    let runs: ForksFlow
    let conversations: ConversationsFlow

    var body: some View {
        switch runs.phase {
        case .failed(let problem):
            Section {
                readProblem(problem)
                Button("Try again") { Task { await runs.reload() } }
            }
        case .ready where runs.runs.isEmpty:
            Text("No background runs yet.")
                .foregroundStyle(.secondary)
        case .ready, .loading:
            ForEach(runs.runs, id: \.id) { run in
                NavigationLink {
                    BackgroundRunScreen(id: run.id, listed: run, conversations: conversations) {
                        Task { await runs.reload() }
                    }
                } label: {
                    BackgroundRunRow(run: run)
                }
            }
        case .idle, .none:
            EmptyView()
        }
    }
}

/// The runs a conversation sent out, opened from the bar at the top of it (`INV-2996`).
struct BackgroundRunsSheet: View {
    let runs: ForksFlow
    let conversations: ConversationsFlow

    var body: some View {
        NavigationStack {
            List {
                BackgroundRunsContent(runs: runs, conversations: conversations)
            }
            .navigationTitle("Background runs")
            .navigationBarTitleDisplayMode(.inline)
            .refreshable { await runs.reload() }
        }
    }
}

/// The line at the top of a conversation (`INV-2996`): how many background runs it sent out still
/// go. Put away while the keyboard is up (`NeedDockLayout`), as the work's bar above it is.
struct BackgroundRunsBar: View {
    let active: Int
    let hidden: Bool
    let opened: () -> Void

    var body: some View {
        if !hidden, active > 0 {
            Button(action: opened) {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.branch")
                    Text(L10n.format("%lld background runs", active))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .font(.caption)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(.bar)
            .accessibilityIdentifier("conversation.backgroundRuns")
        }
    }
}

/// One background run (`INV-2996`): how it stands, what it was handed, its steps, and the two
/// conversations it joins — its own, and the one that sent it out. Where it is stopped too: its
/// turn and its jobs end, so that is confirmed first. Opened from a list, which holds the run, or
/// by its id alone, as an event that waits on one opens it.
struct BackgroundRunScreen: View {
    /// The run's id, as `GET /forks/{id}` names it.
    let id: String
    /// The run as the list held it, where a list opened this page: shown until it is read on its
    /// own — and, with what went wrong said below, where it could not be.
    var listed: Fork?
    let conversations: ConversationsFlow
    /// Told once a stop was asked of the server: the list this page was opened from reads again.
    let stopped: () -> Void
    @Environment(AppModel.self) private var model
    /// The run as read on its own (`GET /forks/{id}`), with its steps; and where it is stopped.
    @State private var detail: ForksFlow?
    @State private var confirmingStop = false

    /// Why nothing of the run is shown, when nothing is.
    private enum Gone: Equatable {
        /// The device's access is gone: what was read is not the person's to see.
        case accessRemoved
        /// The server's 404: the run is gone, or was never this sign-in's to read.
        case notThereToRead
    }

    private var gone: Gone? {
        guard let detail else { return nil }
        switch detail.phase {
        case .none: return .notThereToRead
        case .failed(.accessRemoved): return .accessRemoved
        case .idle, .loading, .ready, .failed: return nil
        }
    }

    /// As read on its own, with its steps. Until that is in hand — and, with what went wrong said
    /// below, where it could not be — the run as the list held it; after a reading that leaves
    /// nothing to show, nothing.
    private var shown: Fork? {
        guard gone == nil else { return nil }
        return detail?.runs.first { $0.id == id } ?? listed
    }

    /// The run's name; a run gone, or not this sign-in's to see, or one not read yet, is not named.
    private var title: String {
        shown?.title ?? String(localized: "Background run")
    }

    var body: some View {
        List {
            if let gone {
                switch gone {
                case .accessRemoved:
                    Text("This device no longer has access to the organisation.")
                case .notThereToRead:
                    Text("This background run is no longer there to read.")
                }
            } else if let shown {
                Section {
                    // Why it was sent: said of every run, whatever it was handed.
                    Text(shown.brief)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    LabeledContent("State") { Text(BackgroundRunWords.status(shown.status)) }
                    if let doing = shown.activity, !doing.isEmpty {
                        LabeledContent("Doing") { Text(doing) }
                    }
                    if let waits = shown.waitingFor, !waits.isEmpty {
                        LabeledContent("Waits on") { Text(waits) }
                    }
                    if let reason = shown.reason, !reason.isEmpty {
                        LabeledContent("Why") { Text(reason) }
                    }
                    LabeledContent("Started") { Text(shown.startedAt) }
                }
                if let handover = shown.handover {
                    Section("What it was handed") {
                        if let words = handover.forwardedRequest, !words.isEmpty {
                            Text(words)
                                .textSelection(.enabled)
                        }
                        if let scope = handover.scope, !scope.isEmpty {
                            LabeledContent("Scope") { Text(scope) }
                        }
                        if let limits = handover.doNotTouch, !limits.isEmpty {
                            LabeledContent("Do not touch") { Text(limits.joined(separator: ", ")) }
                        }
                        if let doneWhen = handover.doneWhen, !doneWhen.isEmpty {
                            LabeledContent("Done when") { Text(doneWhen) }
                        }
                    }
                }
                if let steps = shown.steps, !steps.isEmpty {
                    Section("Steps") {
                        ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(BackgroundRunWords.step(step.event))
                                    .font(.subheadline.weight(.medium))
                                if let said = step.detail, !said.isEmpty {
                                    Text(said)
                                        .font(.caption)
                                }
                                Text(step.at)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("Conversations") {
                    // Its own conversation is read-only (`fork-read-only`), and its record does not say so.
                    NavigationLink {
                        ConversationScreen(flow: conversations.conversation(shown.conversationId, readOnly: true), list: conversations)
                    } label: {
                        Label("Its conversation", systemImage: "bubble.left")
                    }
                    NavigationLink {
                        ConversationScreen(flow: conversations.conversation(shown.parentConversationId), list: conversations)
                    } label: {
                        Label("The conversation that sent it", systemImage: "arrow.turn.up.left")
                    }
                }
                stopSection(shown)
            } else if detail?.lastProblem == nil {
                // Opened by its id alone, and not read yet.
                ProgressView()
            }
            // The run could not be read on its own: said, with the way to read it again.
            if let detail, let problem = detail.lastProblem {
                Section {
                    readProblem(problem)
                    Button("Try again") { Task { await detail.reload() } }
                }
            }
        }
        // A run gone, or not this sign-in's to see any more, is not named either.
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task { await read() }
        // A stop ends what the run is doing, and there is no taking it back: confirmed first.
        .confirmationDialog("Stop this background run?", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop", role: .destructive) {
                Task { await stop() }
            }
        } message: {
            Text("Its turn and its jobs end. What it did so far stays, and the other runs go on.")
        }
    }

    /// The stop, where the run can still be stopped; then what the server said of it.
    @ViewBuilder
    private func stopSection(_ shown: Fork) -> some View {
        Section {
            // Only of the run as read on its own: what the list held may say it still goes when it does not.
            if detail?.phase == .ready, ForksFlow.canStop(shown) {
                Button("Stop", role: .destructive) { confirmingStop = true }
                    .disabled(detail?.cancelling != nil)
            }
            switch detail?.lastStop {
            case .stopped: Text("Stopped")
            case .alreadyStopped: Text("It had been stopped already.")
            case nil: EmptyView()
            }
            if let problem = detail?.lastStopProblem {
                stopProblem(problem)
            }
        } footer: {
            Text("It does its work in its own conversation, and only the turn that started it steers it. Here it can be stopped.")
        }
    }

    private func read() async {
        guard detail == nil, let connection = model.installations.first(where: { $0.id == conversations.connectionId }) else { return }
        let flow = model.backgroundRuns(for: connection)
        detail = flow
        await flow.load(.run(id))
    }

    private func stop() async {
        guard let detail, let shown else { return }
        _ = await detail.stop(shown)
        stopped()
    }
}
