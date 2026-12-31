import LumenBoxAuth
import LumenBoxContract
import LumenBoxStorage
import SwiftUI

/// One installation's inbox as the `Needs you` list shows it.
struct NeedsYouSource: Identifiable {
    let installation: InstallationConnection
    let flow: InboxFlow
    /// Pausing and resuming the installation's agents (`AgentControlFlow`): an item that ends an
    /// agent's pause is answered with it.
    let control: AgentControlFlow
    /// Nothing can be asked of the installation now — a personal Mac asleep or away: what it had
    /// is shown from this phone's copy, and nothing is answered from here.
    let readOnly: Bool

    var id: String { installation.id }
}

/// One installation's list of what waits as read with a filter (`InboxFilteredFlow`; `INV-2997`):
/// the installation shown's, for while a filter stands.
struct NeedsYouFiltered: Identifiable {
    let source: NeedsYouSource
    let flow: InboxFilteredFlow
    var id: String { source.id }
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
    /// The installation shown's list, read with a filter (`INV-2997`): what the filter asks for is
    /// looked for there, and answered where it waits.
    let filtered: NeedsYouFiltered?
    /// The installation shown's agents, to choose by.
    let agents: [Agent]
    /// What became of what waited in the installation shown (`ReceiptsScreen`).
    let receipts: InboxReceiptsFlow?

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
    /// The filter sheet is open; the filter that stands (`INV-2997`) — none is the list as it is.
    @State private var filterAsked = false
    @State private var filter = InboxFilter.none
    /// Choosing several to allow at once (`INV-2997`): the items chosen, by where they wait (an
    /// installation's and its id — two installations may have an item of one id), and whether a
    /// request about them is on its way.
    @State private var choosing = false
    @State private var chosen: Set<String> = []
    @State private var allowing = false
    /// Why the server did not allow one of several, by item: said on its card.
    @State private var refusals: [String: InboxBatchReport.Refusal] = [:]

    private var flows: [InboxFlow] { sources.map(\.flow) }
    /// A filter stands over the installation shown's list.
    private var sifting: Bool { !filter.isEmpty && filtered != nil }
    /// What the filtered list is read for: the filter, the installation shown and its pairing (a
    /// Mac paired again is a new list); no filter is none.
    private struct Sifting: Equatable {
        let filter: InboxFilter?
        let installation: String?
        let pairing: String?
    }
    /// What may be allowed together with others (`InboxBatch.eligible`), where it may be answered.
    private var eligible: [NeedsYouBox.Entry] {
        box.entries.filter { InboxBatch.eligible($0.item) && source(of: $0)?.readOnly == false }
    }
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

    private var scope: some View {
        VStack(spacing: 0) {
            if sources.count > 1 {
                let name = sifting ? filtered?.source.installation.displayName : nil
                Text(name ?? String(localized: "All connections"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            gone
        }
    }

    var body: some View {
        list
            .safeAreaInset(edge: .top, spacing: 0) { scope }
            .safeAreaInset(edge: .bottom, spacing: 0) { batchBar }
            .navigationTitle("Needs you")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .sheet(isPresented: $filterAsked) {
                InboxFilterSheet(filter: $filter, agents: agents)
            }
            // A filter standing is read, and read again when it changes or the installation shown does.
            .task(id: Sifting(filter: sifting ? filter : nil, installation: filtered?.id, pairing: filtered?.source.installation.connId)) {
                guard let filtered, sifting else { return }
                await filtered.flow.load(filter)
            }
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
            .refreshable {
                if let filtered, sifting { await filtered.flow.load(filter) }
                await load()
            }
            .onChange(of: locating) { _, _ in keepTheMark() }
            // A decision taken (`INV-2281`): a thump when the server took it, a warning one when it
            // was refused, a light tap when it waits on this phone to go with the next chance.
            .onChange(of: flows.map(\.lastOutcome)) { before, after in
                if zip(before, after).contains(where: { $0 != $1 && $1 != nil }) {
                    ChatHaptics.success()
                    // Answered where it waits: the filtered list is read again without it.
                    if let filtered, sifting { Task { await filtered.flow.load(filter) } }
                }
            }
            // What waits changed under the filter — something answered on this phone and kept to go,
            // or read anew: the filtered list follows, so nothing answered is answered twice.
            .onChange(of: flows.map { $0.items.map(\.id) }) { _, _ in
                guard let filtered, sifting else { return }
                Task { await filtered.flow.load(filter) }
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

    /// Over the list: what was handled, the filter, and the way to choose several — or, while
    /// several are chosen, the way out and the way to take them all.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if choosing {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { stopChoosing() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(chosen.count >= eligible.count ? "Choose none" : "Choose all") {
                    chosen = chosen.count >= eligible.count ? [] : Set(eligible.map(\.id))
                }
                .disabled(eligible.isEmpty)
            }
        } else {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let receipts {
                    NavigationLink {
                        ReceiptsScreen(flow: receipts)
                    } label: {
                        Label("Handled", systemImage: "clock.arrow.circlepath")
                    }
                    .accessibilityIdentifier("needsyou.handled")
                }
                Button {
                    filterAsked = true
                } label: {
                    Label(
                        "Filter",
                        systemImage: filter.isEmpty ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill"
                    )
                }
                .accessibilityIdentifier("needsyou.filter")
                if !eligible.isEmpty, !sifting {
                    Button("Select") {
                        refusals = [:]
                        choosing = true
                    }
                }
            }
        }
    }

    /// While several are chosen: out, and the way to allow them together — once each.
    @ViewBuilder
    private var batchBar: some View {
        if choosing {
            HStack {
                Button("Cancel") { stopChoosing() }
                Spacer()
                if allowing { ProgressView() }
                Button {
                    Task { await allowChosen() }
                } label: {
                    if chosen.isEmpty {
                        Text("Allow selected")
                    } else {
                        Text(L10n.format("Allow %lld selected", chosen.count))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(chosen.isEmpty || allowing || flows.contains { $0.answering != nil })
                .accessibilityIdentifier("needsyou.allow-together")
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }

    private func stopChoosing() {
        choosing = false
        chosen = []
    }

    /// Allows what was chosen, each installation's together (`InboxFlow.allowTogether`), and says
    /// what became of each: what was allowed leaves the list, what the server refused stays and
    /// says why on its card, and a request that did not go through says so.
    private func allowChosen() async {
        allowing = true
        defer { allowing = false }
        refusals = [:]
        // What was chosen when the button was pressed — where it waits, and as it then stood: a tap
        // on a card or a reading meanwhile changes nothing, and an approval changed since is not sent
        // as if it were the one chosen.
        let ids = chosen
        let picked: [(source: NeedsYouSource, items: [InboxItem])] = sources.compactMap { source in
            guard !source.readOnly else { return nil }
            let items = source.flow.items.filter { ids.contains(source.installation.id + "/" + $0.id) }
            return items.isEmpty ? nil : (source, items)
        }
        var allowed = 0
        var refused = 0
        var problem: InboxFlow.Problem?
        for (source, items) in picked {
            let report = await source.flow.allowTogether(items)
            allowed += report.allowed.count
            refused += report.refused.count
            for refusal in report.refused {
                refusals[source.installation.id + "/" + refusal.id] = refusal.reason
            }
            if problem == nil, let failure = report.problem { problem = failure }
        }
        stopChoosing()
        // Felt as one answer is (`INV-2281`): taken, or not.
        if let problem {
            failure = InboxFlow.AnswerProblem(itemId: "", problem: problem)
            problemShown = true
            ChatHaptics.failure()
        } else if refused > 0 {
            ChatHaptics.failure()
        } else if allowed > 0 {
            ChatHaptics.success()
        }
    }

    /// Ends an agent's pause from a card (`InboxItemCard.resume`): done, the list is read again;
    /// not — the proof not given, the server's refusal, another change on the way — said as
    /// "Not done", as the list's own buttons' failures are.
    private func resume(_ agentId: String, in source: NeedsYouSource) async {
        if let problem = await source.control.resume(agentId, prompt: String(localized: "Resume this agent")) {
            notDone(problem)
        } else {
            ChatHaptics.success()
            await source.flow.load()
        }
    }

    private func notDone(_ problem: InboxFlow.Problem) {
        failure = InboxFlow.AnswerProblem(itemId: "", problem: problem)
        problemShown = true
        ChatHaptics.failure()
    }

    /// The filter in a line: the installation's name when there are several, then what it asks for.
    private func filterLine(_ source: NeedsYouSource) -> String {
        var parts: [String] = []
        if one == nil { parts.append(source.installation.displayName) }
        if let agentId = filter.agentId, !agentId.isEmpty {
            parts.append(agents.first { $0.id == agentId }?.name ?? agentId)
        }
        if let kind = filter.kind, !kind.isEmpty { parts.append(InboxWords.kind(kind)) }
        if filter.onlyToRead { parts.append(String(localized: "Only what is to read")) }
        if !filter.sought.isEmpty { parts.append("“" + filter.sought + "”") }
        return parts.joined(separator: " · ")
    }

    /// Reads again what did not come through: the page behind, when one was on its way; else the
    /// list from its first page.
    private func readAgain(_ filtered: NeedsYouFiltered) async {
        if filtered.flow.nextCursor != nil, !filtered.flow.items.isEmpty {
            await filtered.flow.loadMore()
        } else {
            await filtered.flow.load(filter)
        }
    }

    /// The entry of an item read with a filter, where it waits.
    private func entry(_ item: InboxItem, in source: NeedsYouSource) -> NeedsYouBox.Entry {
        NeedsYouBox.Entry(installationId: source.installation.id, installationName: source.installation.displayName, item: item)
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
                choosingNote
                sift
                cards
                failures
                more
            }
            .overlay {
                if flows.contains(where: { !$0.approvalStatuses.isEmpty || $0.queued > 0 }) {
                    EmptyView()
                } else if let filtered, sifting {
                    if filtered.flow.items.filter({ filtered.source.flow.isVisible($0) }).isEmpty {
                        if case .loading = filtered.flow.phase {
                            ProgressView()
                        } else if case .ready = filtered.flow.phase {
                            ContentUnavailableView(
                                "Nothing is as filtered",
                                systemImage: "line.3.horizontal.decrease.circle",
                                description: Text("Nothing that waits is as the filter asks.")
                            )
                        } else if case .failed(let problem) = filtered.flow.phase {
                            ContentUnavailableView {
                                Label("Could not read what waits", systemImage: "exclamationmark.bubble")
                            } description: {
                                problem.message
                            } actions: {
                                Button("Try again") { Task { await readAgain(filtered) } }
                            }
                        }
                    }
                } else if box.entries.isEmpty {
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
        ForEach(sources) { source in
            if let status = source.flow.approvalStatuses.first {
                ApprovalReceiptLine(status: status, installation: source.installation.displayName)
            }
        }
        ForEach(sources.filter { $0.flow.queued > 0 }) { source in
            Section {
                Label(L10n.format("%lld answers wait to be sent", source.flow.queued), systemImage: "tray.and.arrow.up")
                    .foregroundStyle(.secondary)
            } header: {
                if one == nil { Text(source.installation.displayName) }
            }
        }
    }

    /// Choosing several: what may be chosen, and that each is allowed once.
    @ViewBuilder
    private var choosingNote: some View {
        if choosing {
            Section {
                Text("Only approvals that need no confirmation of who you are can be allowed together, and each is allowed once.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The filter that stands, in a line over the list, with the way to let go of it.
    @ViewBuilder
    private var sift: some View {
        if let filtered, sifting {
            Section {
                HStack {
                    Label(filterLine(filtered.source), systemImage: "line.3.horizontal.decrease.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                    Spacer(minLength: 8)
                    Button("Clear") { filter = .none }
                        .font(.footnote)
                }
            }
        }
    }

    @ViewBuilder
    private var cards: some View {
        if let filtered, sifting {
            sifted(filtered)
        } else {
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
                            installationName: one == nil || entry.item.approval != nil ? entry.installationName : nil,
                            readOnly: source.readOnly,
                            expanded: expanded.contains(entry.id),
                            selection: choosing && InboxBatch.eligible(entry.item) && !source.readOnly
                                ? .init(picked: chosen.contains(entry.id), pick: { pick(entry.id) })
                                : nil,
                            refusal: refusals[entry.id].map(InboxWords.refusal),
                            resume: { agentId in await resume(agentId, in: source) }
                        )
                        .id(entry.id)
                        .listRowBackground(located == entry.id ? Color.accentColor.opacity(0.14) : nil)
                    }
                }
            }
        }
    }

    private func pick(_ id: String) {
        if chosen.contains(id) {
            chosen.remove(id)
        } else {
            chosen.insert(id)
        }
    }

    /// The filtered list: each item as the card of the installation it waits in, in the server's
    /// order under the filter, answered where it waits.
    @ViewBuilder
    private func sifted(_ filtered: NeedsYouFiltered) -> some View {
        let source = filtered.source
        if one == nil {
            Section {
                Text(source.installation.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .listRowBackground(Color.clear)
                    .listSectionSeparator(.hidden)
            }
        }
        // A page behind that did not come through: said under what was read.
        if case .failed(let problem) = filtered.flow.phase, !filtered.flow.items.isEmpty {
            Section {
                problem.message
                Button("Try again") { Task { await readAgain(filtered) } }
            }
        }
        ForEach(filtered.flow.items.filter { source.flow.isVisible($0) }, id: \.id) { item in
            InboxItemCard(
                item: item,
                flow: source.flow,
                open: open,
                opening: NeedsYouOpening.of(item, in: conversations(source)),
                tap: { tap(entry(item, in: source), in: source) },
                installationName: item.approval == nil ? nil : source.installation.displayName,
                readOnly: source.readOnly,
                expanded: expanded.contains(source.id + "/" + item.id),
                refusal: refusals[source.id + "/" + item.id].map(InboxWords.refusal),
                resume: { agentId in await resume(agentId, in: source) }
            )
            .id(source.id + "/" + item.id)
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
        if let filtered = filtered, sifting, filtered.flow.nextCursor != nil, filtered.flow.phase == .ready {
            Section {
                Button {
                    Task {
                        readingMore = true
                        await filtered.flow.loadMore()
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
                Text("What came before is on the next page.")
            }
        } else if !behind.isEmpty {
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
    /// Choosing several to allow at once (`INV-2997`): whether this one is chosen, and a tap of
    /// its row chooses instead of opening. Its buttons are not shown meanwhile.
    var selection: Selection? = nil
    /// Why the server did not allow it when it was chosen with others: said under what it holds.
    var refusal: String? = nil
    /// Ends the pause of the agent an item is about (`actions` has `resume`): proven by the
    /// person, and what comes of it — the list read again, or the failure said — is the screen's.
    var resume: ((String) async -> Void)? = nil

    struct Selection {
        let picked: Bool
        let pick: () -> Void
    }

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
                if !readOnly && selection == nil { buttons }
            }
            if let refusal {
                Label(refusal, systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The row: what it asks, of what, and what is worth knowing before — the item's own words.
    private var firstRow: some View {
        Button(action: selection?.pick ?? tap) {
            HStack(alignment: .top, spacing: 8) {
                if selection != nil {
                    Image(systemName: selection?.picked == true ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(Color.accentColor)
                        .padding(.top, 3)
                        .accessibilityHidden(true)
                }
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
                    if case .known(let tier)? = item.approval?.tier {
                        Label(NeedDockView.tierWord(tier), systemImage: "shield.lefthalf.filled")
                            .font(.caption)
                    }
                    HStack(spacing: 8) {
                        if let agent = item.agentName ?? item.agentId {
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
        // Said to VoiceOver too: chosen, or not.
        .accessibilityAddTraits(selection?.picked == true ? .isSelected : [])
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
                if approval.description != item.detail {
                    Text(approval.description)
                }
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
        // An agent LumenBox paused — its spend line, its probes: the item ends the pause, and
        // resuming lets it spend again, so it is proven. What comes of it is the screen's.
        if item.allows(.resume), let agentId = item.agentId, let resume {
            Button {
                Task { await resume(agentId) }
            } label: {
                Label("Resume", systemImage: "faceid")
            }
            .disabled(busy)
        }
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
    /// The most the server takes, in Unicode scalars: over it the words stay here, unsent — they
    /// are sent as written, not cut.
    var limit: Int? = nil
    let send: (String?) async -> InboxFlow.Problem?
    @Environment(\.dismiss) private var dismiss
    @State private var words = ""
    @State private var problem: InboxFlow.Problem?
    @FocusState private var focused: Bool

    private var trimmed: String { words.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Over the limit, in what would be sent.
    private var over: Bool { limit.map { trimmed.unicodeScalars.count > $0 } ?? false }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(prompt, text: $words, axis: .vertical)
                        .lineLimit(3...8)
                        .focused($focused)
                } footer: {
                    if let limit, over {
                        Text(L10n.format("Up to %lld characters; make it shorter.", limit))
                    } else {
                        Text("It is sent as it is written here.")
                    }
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
                    .disabled((required && trimmed.isEmpty) || over)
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
