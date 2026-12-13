import LumenBoxAuth
import LumenBoxContract
import LumenBoxStorage
import SwiftUI

/// One installation's inbox as the `Needs you` list shows it.
struct NeedsYouSource: Identifiable {
    let installation: InstallationConnection
    let flow: InboxFlow
    /// Nothing can be asked of the installation now — a personal Mac asleep or away: what it had
    /// is shown from this phone's copy, and nothing is answered from here.
    let readOnly: Bool

    var id: String { installation.id }
}

/// What the list is to find and mark when it opens: an item that waits, in the installation it
/// waits in — one no conversation here can hold (`RosterScreen.open`), or one a tapped banner
/// named (`INV-2687`).
struct NeedsYouLocate: Equatable {
    let installationId: String
    /// Nil when the item is known not to be among what waits.
    let itemId: String?
    /// The list was read and the item is no longer in it: said above the list, as something that
    /// no longer needs the person — not as a failure.
    var gone: Bool = false
}

import LumenBoxAuth
import LumenBoxContract
import SwiftUI

/// What waits on the person, and their answers (`docs/106 §4.2`, `docs/110 §1`, `§4`): each item
/// as a card with what may be done with it from a phone, in the five groups the Mac's page reads
/// them in (`NeedsYouGroup`, `INV-2700`). One installation's inbox, or every installation's counted
/// together (`INV-2697`) — each item then says where it waits. The order is the one every list of
/// what waits reads (`NeedsYouOrdering`), the box on the first screen included. Everything shown
/// here is a flow's; what it says is `App/Localizable.xcstrings`.
struct NeedsYouScreen: View {
    /// One per installation when there are several; one otherwise.
    let sources: [NeedsYouSource]
    /// The item to find and mark, when one was named; let go once it has been marked.
    @Binding var locating: NeedsYouLocate?
    /// An installation's conversations, as this phone holds them: where an item's answer goes
    /// decides where its row goes (`NeedsYouOpening`).
    let conversations: (NeedsYouSource) -> [Conversation]
    /// The same, read first when they are not at hand. The list is every installation's, and only
    /// the installation shown has its conversations read by the first screen.
    let ensureConversations: (NeedsYouSource) async -> Void
    /// A row was tapped for an item settled in a conversation: the person is taken there, and the
    /// conversation's dock finds the item.
    let openConversation: (_ installationId: String, _ conversationId: String, _ itemId: String) -> Void
    /// A row was tapped for an item about a task with no conversation to stand in: the task's page
    /// is opened.
    let openTask: (_ installationId: String, _ workId: String) -> Void

    /// An editor, and the item and the inbox it is for.
    struct Editing: Identifiable {
        let editor: Editor
        let item: InboxItem
        let flow: InboxFlow
        var id: String { editor.rawValue }
    }

    enum Editor: String { case denyReason, reject, edit, answer, save, work }

    @Environment(\.signInAgain) private var signInAgain
    @State private var editing: Editing?
    /// The answer that did not go through, when the list's own buttons made it; an open editor
    /// says what went wrong itself.
    @State private var failure: InboxFlow.AnswerProblem?
    @State private var problemShown = false
    @State private var readingMore = false
    @State private var queuedFelt = 0
    /// The items opened in place — settled nowhere else, they show what they hold and their buttons
    /// once tapped.
    @State private var expanded: Set<String> = []
    /// When the mark goes. A later target of the mark cancels the time set for the one before.
    @State private var markTimer: Task<Void, Never>?

    private var flows: [InboxFlow] { sources.map(\.flow) }
    /// One installation's inbox: what waits there is said without naming where.
    private var one: NeedsYouSource? { sources.count == 1 ? sources.first : nil }
    private var box: NeedsYouBox {
        NeedsYouBox(shares: sources.map {
            $0.flow.share(installationId: $0.installation.id, installationName: $0.installation.displayName)
        })
    }
    private var behind: [InboxFlow] { flows.filter { $0.nextCursor != nil && $0.phase == .ready } }

    /// The item that was named, as its row is named.
    private var located: String? {
        locating.flatMap { target in
            box.entries.first { $0.item.id == target.itemId && $0.installationId == target.installationId }?.id
        }
    }

    var body: some View {
        list
            .safeAreaInset(edge: .top, spacing: 0) { gone }
            .navigationTitle("Needs you")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                ChatHaptics.prepare()
                // What was queued before is not news.
                queuedFelt = flows.reduce(0) { $0 + $1.queued }
                await load()
                keepTheMark()
                // Where a row goes depends on it; nothing is waited on for the list itself. One
                // after another: the sources and the way to ask them are the main actor's own,
                // and do not cross to a task of their own (`swiftc -typecheck`, Swift 6).
                for source in sources {
                    await ensureConversations(source)
                }
            }
            .refreshable { await load() }
            .onChange(of: locating) { _, _ in keepTheMark() }
            // A decision taken (`INV-2281`): a thump when the server took it, a warning one when it
            // was refused, a light tap when it waits on this phone to go with the next chance.
            .onChange(of: flows.map(\.lastOutcome)) { before, after in
                if zip(before, after).contains(where: { $0 != $1 && $1 != nil }) { ChatHaptics.success() }
            }
            .onChange(of: flows.map(\.lastAnswerProblem)) { before, after in
                // A flow keeps its last failure until it is answered again, so what is shown and
                // felt is the one that just happened, not the last installation's that was kept.
                let fresh = zip(before, after).filter { $0 != $1 && $1 != nil }.map(\.1).compactMap { $0 }
                if let last = fresh.last {
                    failure = last
                    problemShown = true
                    ChatHaptics.failure()
                }
            }
            .onChange(of: flows.map(\.queued)) { _, queued in
                let total = queued.reduce(0, +)
                if total > queuedFelt { ChatHaptics.tap() }
                queuedFelt = total
            }
            .sheet(item: $editing, onDismiss: { problemShown = false }) { editing in
                editor(editing)
            }
            // An open editor says what went wrong itself; the alert is for the list's buttons.
            .alert(
                "Not done",
                isPresented: Binding(
                    get: { problemShown && editing == nil && failure != nil },
                    set: { if !$0 { problemShown = false } }
                ),
                presenting: failure
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { failure in
                failure.problem.message
            }
    }

    private func load() async {
        for flow in flows {
            await flow.load()
        }
    }

    private func open(_ editor: Editor, _ item: InboxItem, _ flow: InboxFlow) {
        editing = Editing(editor: editor, item: item, flow: flow)
    }

    /// What the open editor is: a reason, words of one's own, a secret, or a decision about work.
    @ViewBuilder
    private func editor(_ editing: Editing) -> some View {
        let item = editing.item
        let flow = editing.flow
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

    private var list: some View {
        ScrollViewReader { proxy in
            List {
                asleep
                queued
                cards
                failures
                more
            }
            .overlay {
                if box.entries.isEmpty {
                    if one?.readOnly == true {
                        ContentUnavailableView("Nothing was waiting when the Mac was last seen.", systemImage: "moon.zzz")
                    } else if one != nil, sources.allSatisfy({ $0.flow.phase == .loading }) {
                        ProgressView()
                    } else if let failure = sources.compactMap(\.flow.phase.failure).first, one != nil {
                        unreadable(failure)
                    } else if sources.allSatisfy({ $0.flow.phase == .ready }) {
                        ContentUnavailableView("Nothing is waiting", systemImage: "checkmark.circle", description: Text("You are caught up."))
                    }
                }
            }
            .onChange(of: located, initial: true) { _, target in
                guard let target else { return }
                proxy.scrollTo(target, anchor: .center)
            }
        }
    }

    /// What a tapped banner named is no longer waiting: said above the list — also over an
    /// empty one — and let go.
    @ViewBuilder
    private var gone: some View {
        if locating?.gone == true {
            Label("This no longer needs you.", systemImage: "checkmark.circle")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(.bar)
        }
    }

    /// A personal Mac asleep or away: what it had is this phone's copy, and nothing is asked of it.
    @ViewBuilder
    private var asleep: some View {
        ForEach(sources.filter(\.readOnly)) { _ in
            Section {
                Text("What was waiting when the Mac was last seen, from this phone's own encrypted copy.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Answers made on this phone that the server has not taken yet, per installation.
    @ViewBuilder
    private var queued: some View {
        ForEach(sources.filter { $0.flow.queued > 0 }) { source in
            Section {
                Label(L10n.format("%lld answers wait to be sent", source.flow.queued), systemImage: "tray.and.arrow.up")
                    .foregroundStyle(.secondary)
            } header: {
                if one == nil { Text(source.installation.displayName) }
            }
        }
    }

    @ViewBuilder
    private var cards: some View {
        ForEach(NeedsYouGroup.grouped(box.entries, item: \.item), id: \.group) { section in
            heading(section.group)
            ForEach(section.rows) { entry in
                if let source = source(of: entry) {
                    InboxItemCard(
                        item: entry.item,
                        flow: source.flow,
                        open: open,
                        opening: NeedsYouOpening.of(entry.item, in: conversations(source)),
                        tap: { tap(entry, in: source) },
                        installationName: one == nil ? entry.installationName : nil,
                        readOnly: source.readOnly,
                        expanded: expanded.contains(entry.id)
                    )
                    .id(entry.id)
                    .listRowBackground(located == entry.id ? Color.accentColor.opacity(0.14) : nil)
                }
            }
        }
    }

    /// The name of a group of what waits, as the Mac's page names it — the only thing between its
    /// rows and the last group's.
    private func heading(_ group: NeedsYouGroup) -> some View {
        Section {
            Text(Self.name(of: group))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .listRowBackground(Color.clear)
                .listSectionSeparator(.hidden)
        }
    }

    private static func name(of group: NeedsYouGroup) -> String {
        switch group {
        case .answer: String(localized: "Waiting for your answer")
        case .approve: String(localized: "Waiting for your approval")
        case .review: String(localized: "Ready for your review")
        case .stuck: String(localized: "Stuck")
        case .other: String(localized: "Other things to handle")
        }
    }

    /// A row was tapped: it goes where its item is settled (`NeedsYouOpening`), or opens where it
    /// lies when it is settled nowhere else. Where it is settled is asked once the installation's
    /// conversations are at hand — an item is not opened in its row for their not having been read.
    private func tap(_ entry: NeedsYouBox.Entry, in source: NeedsYouSource) {
        Task {
            await ensureConversations(source)
            open(entry, in: source)
        }
    }

    private func open(_ entry: NeedsYouBox.Entry, in source: NeedsYouSource) {
        switch NeedsYouOpening.of(entry.item, in: conversations(source)) {
        case .conversation(let conversationId):
            openConversation(entry.installationId, conversationId, entry.item.id)
        case .task(let workId):
            openTask(entry.installationId, workId)
        case .here:
            if expanded.contains(entry.id) {
                expanded.remove(entry.id)
            } else {
                expanded.insert(entry.id)
            }
        }
    }

    /// An installation that could not be asked says so where its items would be; the others still
    /// show. One installation alone with an empty cache is said over the whole list instead; when
    /// cached items keep the phase ready, its read failure (e.g. expired credentials) still surfaces
    /// recovery controls here (`INV-2699`).
    @ViewBuilder
    private var failures: some View {
        ForEach(sources.filter { failureToShow(for: $0) != nil }) { source in
            if let failure = failureToShow(for: source) {
                Section {
                    failure.message
                    if failure.needsSignInAgain,
                       source.installation.kind == .organisation,
                       let signInAgain {
                        Button("Sign in again") {
                            signInAgain(source.installation.serverOriginOrRelayURL)
                        }
                    }
                    Button("Try again") { Task { await source.flow.load() } }
                } header: {
                    if one == nil { Text(source.installation.displayName) }
                }
            }
        }
    }

    private func failureToShow(for source: NeedsYouSource) -> InstallationProblem? {
        if one != nil {
            guard !box.entries.isEmpty else { return nil }
            return source.flow.lastReadProblem
        }
        return source.flow.phase.failure ?? source.flow.lastReadProblem
    }

    @ViewBuilder
    private var more: some View {
        if !behind.isEmpty {
            Section {
                Button {
                    Task {
                        readingMore = true
                        for flow in behind { await flow.loadMore() }
                        readingMore = false
                    }
                } label: {
                    HStack {
                        Text("Load more")
                        Spacer()
                        if readingMore { ProgressView() }
                    }
                }
                .disabled(readingMore || flows.contains { $0.answering != nil })
            } footer: {
                Text("What came before is on the next page.")
            }
        }
    }

    /// The list alone, with nothing to read: said over the whole list.
    private func unreadable(_ problem: InstallationProblem) -> some View {
        ContentUnavailableView {
            Label("Could not read what waits", systemImage: "exclamationmark.bubble")
        } description: {
            problem.message
        } actions: {
            if problem.needsSignInAgain,
               let installation = one?.installation,
               installation.kind == .organisation,
               let signInAgain {
                Button("Sign in again") { signInAgain(installation.serverOriginOrRelayURL) }
                    .buttonStyle(.borderedProminent)
            }
            Button("Try again") { Task { await load() } }
                .buttonStyle(.borderedProminent)
        }
    }

    private func source(of entry: NeedsYouBox.Entry) -> NeedsYouSource? {
        sources.first { $0.installation.id == entry.installationId }
    }

    /// The item that was named stays marked for a moment, then is only a row again. That it is
    /// gone is said a little longer — for its own whole time, though a target it replaced was
    /// still being marked.
    private func keepTheMark() {
        markTimer?.cancel()
        guard let target = locating else { return }
        markTimer = Task {
            try? await Task.sleep(for: target.gone ? .seconds(8) : .seconds(3))
            if !Task.isCancelled { locating = nil }
        }
    }
}

extension InboxFlow.Phase {
    /// Why the last reading did not go through.
    var failure: InstallationProblem? {
        if case .failed(let problem) = self { return problem }
        return nil
    }
}

/// One item: what it is, and what may be done with it from here (`INV-2700`). Its first row goes
/// where the item is settled — the conversation whose dock holds it, or its task's page — or opens
/// the item in its place when it is settled nowhere else. What may be done is what the item offers
/// (`NeedDock.offers`), never what its kind alone would; offered nothing, there is nothing to
/// press, and the item says what its own `title` and `detail` say.
struct InboxItemCard: View {
    let item: InboxItem
    let flow: InboxFlow
    let open: (NeedsYouScreen.Editor, InboxItem, InboxFlow) -> Void
    /// Where the first row goes when tapped.
    let opening: NeedsYouOpening
    let tap: () -> Void
    /// Where it waits, when more than one installation's items are in the list.
    var installationName: String? = nil
    /// Nothing can be asked of the installation now: shown as it stands, with nothing to answer.
    var readOnly = false
    /// Opened in place: an item settled nowhere else shows what it holds and its buttons only once
    /// tapped.
    var expanded = false

    /// While any answer is under way: one at a time, so no other takes over its place.
    private var busy: Bool { flow.answering != nil }
    /// What may be done with it here, each only when the item offers it.
    private var offers: [NeedDock.Offer] { NeedDock.offers(of: item) }
    private var inPlace: Bool { opening == .here }
    /// What it holds and its buttons are shown; shut only for an item answered in its row, until tapped.
    private var opened: Bool { !inPlace || expanded }

    private var prompt: String { String(localized: "Allow this action") }
    private var sendPrompt: String { String(localized: "Send this message") }

    var body: some View {
        Section {
            firstRow
            if opened {
                InboxItemBody(item: item)
                if busy { ProgressView().padding(.top, 4) }
                if !readOnly { buttons }
            }
        }
    }

    /// The row: what it asks, of what, and what is worth knowing before — the item's own words.
    private var firstRow: some View {
        Button(action: tap) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if let asking = NeedsYouVerb.firstWords(of: item) {
                            Text(asking)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        Text(item.title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        if item.stepUpRequired {
                            Image(systemName: "lock")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Needs you to confirm it is you")
                        }
                    }
                    Text(item.detail)
                        .foregroundStyle(.primary)
                    HStack(spacing: 8) {
                        if let agent = item.agentName {
                            Text(L10n.format("Agent: %@", agent))
                        }
                        if let installationName {
                            Text(installationName)
                        }
                        if let deadline = item.deadline {
                            Label(L10n.format("Until %@", Self.when(deadline)), systemImage: "clock")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                // A way onward — or, for an item answered in its row, the way to open it. Something
                // only to know, offered nothing, has neither.
                if !inPlace || !offers.isEmpty || item.canPreviewReply {
                    Image(systemName: inPlace ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .padding(.top, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// What the item is about, by its kind: shown by the `Needs you` list's card and by the
/// conversation's dock alike (`INV-2698`).
struct InboxItemBody: View {
    let item: InboxItem

    var body: some View {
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
        case .other, .known:
            // The title and detail say it: the server's words, in the person's language.
            EmptyView()
        }
    }
}

extension InboxItemCard {
    /// What may be done with it here, each for what the item offers and in the order it offers it.
    @ViewBuilder
    private var buttons: some View {
        if item.canPreviewReply { ReplyPreviewButton(item: item, flow: flow).disabled(busy) }
        ForEach(offers) { offer in
            switch offer {
            case .allow(let scope):
                Button {
                    Task { await flow.allow(item, scope: scope, prompt: prompt) }
                } label: {
                    Label(Self.name(of: scope), systemImage: item.stepUpRequired ? "faceid" : "checkmark.circle")
                }
                .disabled(busy)
            case .refuse:
                Button("Refuse…", role: .destructive) { open(.denyReason, item, flow) }
                    .disabled(busy)
            case .option(let option):
                Button(option) {
                    Task { await flow.answer(item, with: option) }
                }
                .disabled(busy)
            case .answer:
                Button("Answer…") { open(.answer, item, flow) }
                    .disabled(busy)
            case .send:
                Button {
                    Task { await flow.sendDraft(item, prompt: sendPrompt) }
                } label: {
                    Label("Send", systemImage: "faceid")
                }
                .disabled(busy)
            case .edit:
                Button("Edit…") { open(.edit, item, flow) }
                    .disabled(busy)
            case .reject:
                Button("Reject…", role: .destructive) { open(.reject, item, flow) }
                    .disabled(busy)
            case .provide:
                Button {
                    open(.save, item, flow)
                } label: {
                    Label("Provide…", systemImage: "faceid")
                }
                .disabled(busy)
            case .dismiss:
                Button("Dismiss", role: .destructive) {
                    Task { await flow.dismissSecret(item) }
                }
                .disabled(busy)
            case .decide(let decision):
                Button(Self.title(of: decision)) { open(.work, item, flow) }
                    .disabled(busy)
            }
        }
    }

    private static func name(of scope: ApprovalGrantScope) -> String {
        switch scope {
        case .once: String(localized: "Allow once")
        case .session: String(localized: "Allow for this session")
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
