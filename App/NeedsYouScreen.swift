import LumenBoxAuth
import LumenBoxContract
import SwiftUI

/// What waits on the person in one installation, and their answers (`docs/106 §4.2`, `docs/110 §1`,
/// `§4`): each item as a card with what may be done with it from a phone. Everything it shows is
/// the flow's; what it says is `App/Localizable.xcstrings`.
struct NeedsYouScreen: View {
    @Bindable var flow: InboxFlow
    @Environment(AppModel.self) private var model

    /// An editor, and the item it is for.
    struct Editing: Identifiable {
        let editor: Editor
        let item: InboxItem
        var id: String { editor.rawValue }
    }

    enum Editor: String { case denyReason, reject, edit, answer, save, work }

    @State private var editing: Editing?
    @State private var problemShown = false
    @State private var readingMore = false
    @State private var queuedFelt = 0

    var body: some View {
        list
            .navigationTitle("Needs you")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                ChatHaptics.prepare()
                // What was queued before is not news.
                queuedFelt = flow.queued
                await flow.load()
            }
            .refreshable { await flow.load() }
            .onChange(of: flow.items.count) { _, _ in model.reload() }
            // A decision taken (`INV-2281`): a thump when the server took it, a warning one when it
            // was refused, a light tap when it waits on this phone to go with the next chance.
            .onChange(of: flow.lastOutcome) { _, outcome in
                if outcome != nil { ChatHaptics.success() }
            }
            .onChange(of: flow.lastAnswerProblem) { _, failure in
                if failure != nil { ChatHaptics.failure() }
            }
            .onChange(of: flow.queued) { _, queued in
                if queued > queuedFelt { ChatHaptics.tap() }
                queuedFelt = queued
            }
    }

    private var list: some View {
        List {
            if flow.queued > 0 {
                Section {
                    Label(L10n.format("%lld answers wait to be sent", flow.queued), systemImage: "tray.and.arrow.up")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(flow.items) { item in
                InboxItemCard(item: item, flow: flow, open: open)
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
                    .disabled(readingMore || flow.answering != nil)
                } footer: {
                    Text("What came before is on the next page.")
                }
            }
        }
        .overlay {
            if flow.phase == .loading {
                ProgressView()
            } else if flow.phase == .ready, flow.items.isEmpty {
                ContentUnavailableView("Nothing is waiting", systemImage: "checkmark.circle", description: Text("You are caught up."))
            } else if case .failed(let problem) = flow.phase {
                ContentUnavailableView {
                    Label("Could not read what waits", systemImage: "exclamationmark.bubble")
                } description: {
                    problem.message
                } actions: {
                    Button("Try again") { Task { await flow.load() } }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .sheet(item: $editing, onDismiss: { problemShown = false }) { editing in
            editor(editing)
        }
        // An open editor says what went wrong itself; the alert is for the list's buttons.
        .alert(
            "Not done",
            isPresented: Binding(get: { flow.lastAnswerProblem != nil && problemShown && editing == nil }, set: { if !$0 { problemShown = false } }),
            presenting: flow.lastAnswerProblem
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { failure in
            failure.problem.message
        }
        .onChange(of: flow.lastAnswerProblem) { _, failure in
            if failure != nil { problemShown = true }
        }
    }

    private func open(_ editor: Editor, _ item: InboxItem) {
        editing = Editing(editor: editor, item: item)
    }

    /// What the open editor is: a reason, words of one's own, a secret, or a decision about work.
    @ViewBuilder
    private func editor(_ editing: Editing) -> some View {
        let item = editing.item
        switch editing.editor {
        case .denyReason:
            ReasonEditor(title: "Refuse this action", prompt: "What the agent is told (optional)", confirm: "Refuse") { reason in
                await flow.deny(item, reason: reason)
            }
        case .reject:
            ReasonEditor(title: "Reject this draft", prompt: "Why it is not sent", confirm: "Reject", required: true) { reason in
                await flow.rejectDraft(item, reason: reason ?? "")
            }
        case .edit:
            WordsEditor(title: "Edit the draft", prompt: "The words to send instead", initial: item.draft?.body ?? "", confirm: "Send") { words in
                await flow.sendDraft(item, editedTo: words, prompt: String(localized: "Send this message"))
            }
        case .answer:
            WordsEditor(title: "Answer", prompt: "Your answer", initial: "", confirm: "Send") { words in
                await flow.answer(item, with: words)
            }
        case .save:
            SecretEditor(item: item) { value in
                await flow.saveSecret(item, value: value, prompt: String(localized: "Save this secret"))
            }
        case .work:
            WorkDecisionEditor(item: item, flow: flow)
        }
    }
}

/// One item: what it is, and what may be done with it from here.
struct InboxItemCard: View {
    let item: InboxItem
    let flow: InboxFlow
    let open: (NeedsYouScreen.Editor, InboxItem) -> Void

    /// While any answer is under way: one at a time, so no other takes over its place.
    private var busy: Bool { flow.answering != nil }

    private var prompt: String { String(localized: "Allow this action") }
    private var sendPrompt: String { String(localized: "Send this message") }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                header
                body_
                if busy { ProgressView().padding(.top, 4) }
            }
            actions
        }
    }

    @ViewBuilder
    private var header: some View {
        Text(item.title)
            .font(.headline)
        Text(item.detail)
        if let agent = item.agentName {
            Text(L10n.format("Agent: %@", agent))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if let deadline = item.deadline {
            Label(L10n.format("Until %@", Self.when(deadline)), systemImage: "clock")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// What the item is about, by its kind.
    @ViewBuilder
    private var body_: some View {
        switch item.kind {
        case .known(.approval):
            if let approval = item.approval {
                if let action = approval.action, action != approval.description {
                    Text(action)
                }
                if let why = approval.why {
                    Text(L10n.format("Why: %@", why))
                }
            }
        case .known(.outbox):
            if let draft = item.draft {
                Text(L10n.format("To: %@", draft.target))
                Text(draft.body)
                    .textSelection(.enabled)
                if let background = draft.background {
                    Text(background)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        case .known(.secret):
            if let secret = item.secret {
                Text(secret.description)
            }
        case .known(.question):
            if let fallback = item.question?.fallback {
                Text(L10n.format("Without an answer: %@", fallback))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case .known(.closeProposal):
            if let proposal = item.closeProposal {
                Text(proposal.reason)
            }
        case .other:
            EmptyView()
        default:
            EmptyView()
        }
    }

    /// What may be done with it here, each only when the item offers it.
    @ViewBuilder
    private var actions: some View {
        approvalButtons
        if item.allows(.deny) {
            Button("Refuse…", role: .destructive) { open(.denyReason, item) }
                .disabled(busy)
        }
        answerButtons
        draftButtons
        secretButtons
        ForEach(workDecisions, id: \.self) { decision in
            Button(Self.title(of: decision)) { open(.work, item) }
                .disabled(busy)
        }
        guidance
    }

    @ViewBuilder
    private var approvalButtons: some View {
        if item.allows(.allow), let scopes = item.approval?.scopes {
            let symbol = item.stepUpRequired ? "faceid" : "checkmark.circle"
            if scopes.contains(.known(.once)) {
                Button {
                    Task { await flow.allow(item, scope: .once, prompt: prompt) }
                } label: {
                    Label("Allow once", systemImage: symbol)
                }
                .disabled(busy)
            }
            if scopes.contains(.known(.session)) {
                Button {
                    Task { await flow.allow(item, scope: .session, prompt: prompt) }
                } label: {
                    Label("Allow for this session", systemImage: symbol)
                }
                .disabled(busy)
            }
        }
    }

    @ViewBuilder
    private var answerButtons: some View {
        if item.allows(.answer) {
            ForEach(item.question?.options ?? [], id: \.self) { option in
                Button(option) {
                    Task { await flow.answer(item, with: option) }
                }
                .disabled(busy)
            }
            Button("Answer…") { open(.answer, item) }
                .disabled(busy)
        }
    }

    @ViewBuilder
    private var draftButtons: some View {
        if item.allows(.approve) {
            Button {
                Task { await flow.sendDraft(item, prompt: sendPrompt) }
            } label: {
                Label("Send", systemImage: "faceid")
            }
            .disabled(busy)
        }
        if item.allows(.edit) {
            Button("Edit…") { open(.edit, item) }
                .disabled(busy)
        }
        if item.allows(.reject) {
            Button("Reject…", role: .destructive) { open(.reject, item) }
                .disabled(busy)
        }
    }

    @ViewBuilder
    private var secretButtons: some View {
        if item.allows(.save) {
            Button {
                open(.save, item)
            } label: {
                Label("Provide…", systemImage: "faceid")
            }
            .disabled(busy)
        }
        if item.allows(.dismiss) {
            Button("Dismiss", role: .destructive) {
                Task { await flow.dismissSecret(item) }
            }
            .disabled(busy)
        }
    }

    /// A kind this app was not built with, or one with nothing to do from here: it is still
    /// shown, and handled where it lives.
    @ViewBuilder
    private var guidance: some View {
        if item.decision, workDecisions.isEmpty, !item.allows(.answer), !item.allows(.allow), !item.allows(.approve), !item.allows(.save) {
            Text(isOtherKind
                 ? "This kind of item is new to this app. Handle it where it lives: on the Mac, or in the browser."
                 : "This one is handled where it lives: on the Mac, or in the browser.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var isOtherKind: Bool {
        if case .other = item.kind { return true }
        return false
    }

    /// The decisions about the work this item offers, in the order the item lists them.
    private var workDecisions: [WorkDecision.Decision] {
        item.actions.compactMap { action in
            guard case .known(let action) = action else { return nil }
            switch action {
            case .done: return .done
            case .keepOpen: return .keepOpen
            case .putOff: return .putOff
            case .stop: return .stop
            default: return nil
            }
        }
    }

    private static func title(of decision: WorkDecision.Decision) -> String {
        switch decision {
        case .done: String(localized: "Count as done")
        case .keepOpen: String(localized: "Keep open")
        case .putOff: String(localized: "Put off…")
        case .stop: String(localized: "Stop")
        }
    }

    private static func when(_ iso: String) -> String {
        guard let date = APITime.parse(iso) else { return iso }
        return date.formatted(.relative(presentation: .named))
    }
}

/// A few words, or none: what the agent is told.
struct ReasonEditor: View {
    let title: LocalizedStringKey
    let prompt: LocalizedStringKey
    var confirm: LocalizedStringKey
    /// Whether the words are needed: a rejection has a reason; a refusal may go without one.
    var required = false
    let send: (String?) async -> InboxFlow.Problem?
    @Environment(\.dismiss) private var dismiss
    @State private var words = ""
    @State private var problem: InboxFlow.Problem?
    @FocusState private var focused: Bool

    private var trimmed: String { words.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(prompt, text: $words, axis: .vertical)
                        .lineLimit(3...8)
                        .focused($focused)
                } footer: {
                    Text("It is sent as it is written here.")
                }
                if let problem {
                    Section {
                        problem.message
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirm) {
                        Task {
                            // Kept open, as written, when it did not go through.
                            let failure = await send(trimmed.isEmpty ? nil : trimmed)
                            if let failure { problem = failure } else { dismiss() }
                        }
                    }
                    .disabled(required && trimmed.isEmpty)
                }
            }
            .onAppear { focused = true }
        }
    }
}

/// Words of the person's own.
struct WordsEditor: View {
    let title: LocalizedStringKey
    let prompt: LocalizedStringKey
    let initial: String
    var confirm: LocalizedStringKey = "Send"
    let send: (String) async -> InboxFlow.Problem?
    @Environment(\.dismiss) private var dismiss
    @State private var words: String
    @State private var problem: InboxFlow.Problem?
    @FocusState private var focused: Bool

    init(title: LocalizedStringKey, prompt: LocalizedStringKey, initial: String, confirm: LocalizedStringKey = "Send", send: @escaping (String) async -> InboxFlow.Problem?) {
        self.title = title
        self.prompt = prompt
        self.initial = initial
        self.confirm = confirm
        self.send = send
        _words = State(initialValue: initial)
    }

    private var trimmed: String { words.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(prompt, text: $words, axis: .vertical)
                        .lineLimit(4...12)
                        .focused($focused)
                }
                if let problem {
                    Section {
                        problem.message
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirm) {
                        Task {
                            // Kept open, as written, when it did not go through.
                            let failure = await send(words)
                            if let failure { problem = failure } else { dismiss() }
                        }
                    }
                    .disabled(trimmed.isEmpty)
                }
            }
            .onAppear { focused = true }
        }
    }
}

/// A secret's value (`AskSecret`, `docs/110 §4.4`): write-only — never shown, never suggested, never
/// copied from the clipboard — and sent to the vault, nowhere else.
struct SecretEditor: View {
    let item: InboxItem
    let send: (String) async -> InboxFlow.Problem?
    @Environment(\.dismiss) private var dismiss
    @State private var value = ""
    @State private var problem: InboxFlow.Problem?
    @FocusState private var focused: Bool

    private var trimmed: String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Value", text: $value)
                        .textContentType(.password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .privacySensitive()
                        .focused($focused)
                } header: {
                    Text(item.secret?.name ?? item.title)
                } footer: {
                    Text("It goes to the organisation's vault and nowhere on this phone. You will be asked to confirm it is you.")
                }
                if let problem {
                    Section {
                        problem.message
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Provide a secret")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            // Kept open, as typed, when it did not go through.
                            let failure = await send(value)
                            if let failure { problem = failure } else { dismiss() }
                        }
                    }
                    .disabled(trimmed.isEmpty)
                }
            }
            .onAppear { focused = true }
        }
    }
}

/// What to do about the work an item is of.
struct WorkDecisionEditor: View {
    let item: InboxItem
    let flow: InboxFlow
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var problem: InboxFlow.Problem?

    /// The decisions the item offers.
    private var available: [WorkDecision.Decision] {
        [WorkDecision.Decision.done, .keepOpen, .putOff, .stop].filter { item.allows(InboxFlow.action(of: $0)) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("A note, if any", text: $note, axis: .vertical)
                        .lineLimit(1...4)
                } footer: {
                    Text("Put off asks again tomorrow.")
                }
                if let problem {
                    Section {
                        problem.message
                            .foregroundStyle(.red)
                    }
                }
                Section {
                    ForEach(available, id: \.self) { decision in
                        Button(label(of: decision)) {
                            Task {
                                // Kept open, with its note, when it did not go through.
                                let failure = await flow.decideWork(item, decision, note: note.isEmpty ? nil : note)
                                if let failure { problem = failure } else { dismiss() }
                            }
                        }
                    }
                }
            }
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    private func label(of decision: WorkDecision.Decision) -> String {
        switch decision {
        case .done: String(localized: "Count as done")
        case .keepOpen: String(localized: "Keep open")
        case .putOff: String(localized: "Put off until tomorrow")
        case .stop: String(localized: "Stop")
        }
    }
}
