import LumenBoxAuth
import LumenBoxContract
import QuickLook
import SwiftUI
import UIKit

/// An answer that needs words — a reason, other words, a value — typed into the card's own sheet
/// (`INV-2698`, rule ③): the editor, and the item it is for. The sheet takes the keyboard and half
/// the screen; a card and the composer under it never both ask for the keyboard.
struct DockEditing: Identifiable {
    enum Editor: String {
        case refuse, reject, answer, edit, provide
    }

    let editor: Editor
    let item: InboxItem
    var id: String { editor.rawValue }
}

/// What an answer made from the card came to, in a line (`NeedDockState.Receipt`): what was
/// decided, that it was decided here, and when — the receipt's own words, in the person's language.
enum DockReceiptCopy {
    /// What was decided. The server's word says `allowed` alone — not whether for this call or
    /// for the session — so the line says what the person chose.
    static func decided(_ answer: NeedDockState.Answer) -> String {
        switch answer {
        case .allowed(.once): String(localized: "Allowed once")
        case .allowed(.session): String(localized: "Allowed for this session")
        case .refused: String(localized: "Refused")
        case .answered: String(localized: "Answered")
        case .sent: String(localized: "Sent")
        case .edited: String(localized: "Edited and sent")
        case .rejected: String(localized: "Rejected")
        case .provided: String(localized: "Provided")
        case .dismissed: String(localized: "Dismissed")
        case .decided(.done): String(localized: "Counted as done")
        case .decided(.keepOpen): String(localized: "Kept open")
        case .decided(.putOff): String(localized: "Put off")
        case .decided(.stop): String(localized: "Stopped")
        }
    }

    /// `Allowed once · you · 14:32`; the last part says it still waits on this phone to go.
    static func line(_ receipt: NeedDockState.Receipt) -> String {
        let when = receipt.at.formatted(date: .omitted, time: .shortened)
        if receipt.yetToGo {
            return L10n.format("%@ · you · %@ · not sent yet", decided(receipt.answer), when)
        }
        return L10n.format("%@ · you · %@", decided(receipt.answer), when)
    }

    /// Whether the line's mark is a check or a return arrow: what was sent back is not a thing done.
    static func mark(_ receipt: NeedDockState.Receipt) -> String {
        switch receipt.answer {
        case .refused, .rejected: "arrow.uturn.backward"
        default: "checkmark"
        }
    }
}

/// The dock at the foot of a conversation (`INV-2698`): what the agent waits on the person for,
/// one card at a time, standing above the composer and outside what scrolls — a person must never
/// have to scroll to look for what waits (`docs/92`). On the Mac it is one entry above the box a
/// person types in (`next-dock-ui.ts`).
///
/// Its buttons follow the item's own `actions` (`NeedDock.offers`), never its kind: an item with
/// nothing to do from here is read, with its `detail`, and nothing says to go and do it elsewhere.
/// An answer made here is the installation's inbox's own (`InboxFlow`); taken, the next of the
/// agent's takes this one's place, and the last of them leaves one line where it was answered.
/// One the server refused stays where it was, with why, to be tried again.
///
/// The height rules are `NeedDockLayout`'s, as the screen resolves them: with the keyboard up the
/// dock is one line; folded it is two; open, it has the composer's lines and at most a share of the
/// height on show, and what does not fit scrolls inside the card.
struct NeedDockView: View {
    /// The agent's items, tightest first (`NeedDock.entries`).
    let entries: [InboxItem]
    /// Where the dock stands, kept by the screen from showing to showing.
    let state: NeedDockState
    /// The installation's inbox: the answers are its. Nil when the installation is gone from this
    /// phone — then nothing is answered, and what was read shows as it stands.
    let inbox: InboxFlow?
    let installationName: String?
    /// The keyboard is on screen.
    let keyboardUp: Bool
    /// The most an open card takes of the height on show (`NeedDockLayout.openAtMost`).
    let openAtMost: CGFloat
    /// Nothing can be asked of the installation now: shown as it stands, with nothing to answer.
    let readOnly: Bool
    /// The agent whose conversation holds this dock: used to match a receipt recorded from a
    /// notification banner (`INV-2699`).
    var agentId: String? = nil
    /// Re-opens sign-in for this installation when a failure needs a fresh sign-in (`INV-2699`).
    var signInAgain: (() -> Void)? = nil
    /// The item a box or a notification named: found and opened once it is among the entries. The
    /// screen is told when it is found, and lets it go.
    @Binding var toLocate: String?
    /// The card just found is marked for a moment, then is only a card again.
    @Binding var marked: Bool
    /// A card was opened by hand: the keyboard makes room for it (rule ②).
    let opened: () -> Void
    /// How many wait elsewhere, for the line a finished agent leaves.
    let waitingElsewhere: Int
    /// To the tightest of what waits elsewhere (`还有 n 条 ›`).
    let openOthers: () -> Void

    @State private var shown = NeedDockState.Shown(at: 0, total: 0, item: nil)
    @State private var editing: DockEditing?
    /// The answer that did not go through, when it was made from this card: an open editor says
    /// what went wrong itself.
    @State private var failure: InboxFlow.AnswerProblem?
    /// The height of what the open card holds, as it lays itself out.
    @State private var held: CGFloat = 0
    /// The work whose stopping was asked for, until it is confirmed or let go.
    @State private var stopping: InboxItem?

    private var layout: NeedDockLayout.Layout {
        NeedDockLayout.resolve(waiting: shown.total, opened: state.isOpen, keyboardUp: keyboardUp)
    }

    /// The item an answer is under way for, when one is: nothing else is tapped meanwhile.
    private var busy: String? { inbox?.answering }

    /// The receipt standing where the card was: one made from this card, or one recorded when the
    /// person answered this agent's approval from a notification banner (`INV-2699`).
    private var shownReceipt: NeedDockState.Receipt? {
        if let receipt = state.receipt { return receipt }
        if let banner = inbox?.lastBannerReceipt, banner.item.agentId == agentId { return banner }
        return nil
    }

    /// Why an answer for `item` did not go through — either made from this card or recorded when
    /// a notification button failed (`INV-2699`).
    private func shownFailure(for item: InboxItem) -> InboxFlow.AnswerProblem? {
        if let failure, failure.itemId == item.id { return failure }
        if let recorded = inbox?.lastAnswerProblem, recorded.itemId == item.id { return recorded }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            if let item = shown.item, inbox?.isVisible(item) == true {
                card(item)
            } else if let agentId, let status = inbox?.approvalStatuses.first(where: { $0.item.agentId == agentId }),
                      shownReceipt?.item.approval != nil || shownReceipt == nil {
                ApprovalReceiptLine(status: status, installation: installationName)
                    .padding(.horizontal)
                    .padding(.vertical, 6)
            } else if inbox?.accessRemoved == false, let receipt = shownReceipt, receipt.item.approval == nil {
                settledLine(receipt)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: layout.dock)
        // Any change to the items, not only to which there are: an item whose `actions` or
        // deadline changed is another card, and the one on is read again where it stands.
        .onChange(of: entries, initial: true) { _, _ in
            takeYourPlace(entries)
        }
        .sheet(item: $editing) { editing in
            editor(editing)
                .presentationDetents([.medium, .large])
        }
    }

    /// Where the dock stands on these (`NeedDockState.show`): the one paged to while it still
    /// waits, else the next in the place of the one that left. An item named from outside is on,
    /// its card open and marked for a moment.
    private func takeYourPlace(_ entries: [InboxItem]) {
        if let wanted = toLocate, state.locate(wanted, in: entries) {
            toLocate = nil
            marked = true
            Task {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled { marked = false }
            }
        }
        shown = state.show(entries)
    }

    // MARK: - The card

    private func card(_ item: InboxItem) -> some View {
        Group {
            switch layout.dock {
            case .none:
                EmptyView()
            case .line:
                head(item, pager: false)
                    .frame(height: NeedDockLayout.lineAtMost)
                    .contentShape(Rectangle())
                    .onTapGesture { open() }
            case .folded:
                VStack(alignment: .leading, spacing: 2) {
                    head(item, pager: false)
                    factLine(item)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(maxHeight: NeedDockLayout.foldedAtMost)
                .contentShape(Rectangle())
                .onTapGesture { open() }
            case .open:
                openCard(item)
            }
        }
        .frame(maxWidth: .infinity)
        .background(marked ? Color.accentColor.opacity(0.16) : Color.clear)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("conversation.dock")
        // Stopping work drops it for good (`WorkDecision`): asked first, on the card that asked.
        .confirmationDialog(
            "Stop this work?",
            isPresented: Binding(get: { stopping?.id == item.id }, set: { if !$0 { stopping = nil } }),
            titleVisibility: .visible
        ) {
            Button("Stop", role: .destructive) {
                stopping = nil
                Task { await answer(.decide(.stop), item) }
            }
            Button("Cancel", role: .cancel) { stopping = nil }
        } message: {
            Text("It is stopped and dropped, and does not come back.")
        }
    }

    /// The card is opened by hand: it opens, and the keyboard makes room (rule ② — the room is
    /// the card's, and the composer under it is one line).
    private func open() {
        ChatHaptics.tap()
        state.open()
        opened()
    }

    /// The first line, as the dock is tall or short: what is asked, and of what. With a pager when
    /// more than one waits.
    private func head(_ item: InboxItem, pager: Bool) -> some View {
        HStack(spacing: 6) {
            Text(NeedsYouVerb.of(item))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.tint)
            Text(item.title)
                .font(.subheadline)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if shown.total > 1 {
                Text(shown.position)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if pager {
                    pageButton("chevron.left", label: String(localized: "Previous")) { state.page(entries, by: -1) }
                    pageButton("chevron.right", label: String(localized: "Next")) { state.page(entries, by: 1) }
                }
            }
            if state.isOpen, !keyboardUp {
                pageButton("chevron.down", label: String(localized: "Fold")) { state.close() }
            } else if !keyboardUp {
                Image(systemName: "chevron.up")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func pageButton(_ symbol: String, label: String, _ action: @escaping () -> Void) -> some View {
        Button {
            ChatHaptics.tap()
            action()
            shown = state.standing(entries)
        } label: {
            Image(systemName: symbol)
                .font(.caption.weight(.semibold))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel(label)
    }

    /// One thing worth knowing before answering, from the item's own fields (`NeedDock.facts`).
    @ViewBuilder
    private func factLine(_ item: InboxItem) -> some View {
        if let fact = NeedDock.facts(of: item).first {
            factView(fact)
        }
    }

    @ViewBuilder
    private func factView(_ fact: NeedDock.Fact) -> some View {
        switch fact {
        case .identity:
            Label("Asks that it is you", systemImage: "faceid")
        case .tier(let tier):
            Label(Self.tierWord(tier), systemImage: "shield.lefthalf.filled")
        case .deadline(let date):
            Label {
                Text(date, style: .relative)
            } icon: {
                Image(systemName: "clock")
            }
        }
    }

    /// What a class of action is, in a few words. A class this app was not built with is said as
    /// the server names it.
    static func tierWord(_ tier: InboxApproval.Tier) -> String {
        switch tier {
        case .reach: String(localized: "Leaves the sandbox")
        case .spend: String(localized: "Spends money")
        case .credential: String(localized: "Uses a credential")
        case .irreversible: String(localized: "Cannot be undone")
        case .runLater: String(localized: "Runs later")
        case .observe, .self: String(localized: "Stays in the sandbox")
        }
    }

    /// Opened in place: everything the card holds, inside a share of the height (`openAtMost`);
    /// what does not fit scrolls inside it, the first line staying where it is.
    private func openCard(_ item: InboxItem) -> some View {
        let headAtMost: CGFloat = 48
        return VStack(spacing: 0) {
            head(item, pager: true)
                .frame(height: headAtMost)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if item.approval != nil {
                        Text([installationName, item.agentName ?? item.agentId].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption.weight(.semibold))
                    }
                    factsRow(item)
                    // Always the one line a person can act on — all an item with nothing to do
                    // from here has, and worth reading before one that has.
                    if !item.detail.isEmpty {
                        Text(item.detail)
                    }
                    InboxItemBody(item: item)
                    if let failure = shownFailure(for: item) {
                        VStack(alignment: .leading, spacing: 6) {
                            failure.problem.message
                                .font(.footnote)
                                .foregroundStyle(.red)
                            if failure.problem.needsSignInAgain, let signInAgain {
                                Button("Sign in again", action: signInAgain)
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                            } else if let inbox,
                                      failure.problem == .offline || failure.problem == .unexpected {
                                Button("Try again") { Task { await inbox.load() } }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            }
                        }
                    }
                    offers(item)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: HeldHeightKey.self, value: geometry.size.height)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(held, max(0, openAtMost - headAtMost)))
        }
        .onPreferenceChange(HeldHeightKey.self) { height in
            // Handed to the main actor: the change arrives on a sendable closure.
            Task { @MainActor in held = height }
        }
    }

    @ViewBuilder
    private func factsRow(_ item: InboxItem) -> some View {
        let facts = NeedDock.facts(of: item)
        if !facts.isEmpty {
            HStack(spacing: 10) {
                ForEach(Array(facts.enumerated()), id: \.offset) { _, fact in
                    factView(fact)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    /// What may be done from here, each only when the item offers it (`NeedDock.offers`); an item
    /// that offers nothing is read, with its `detail`. Nothing can be asked of an installation
    /// that is asleep or away, or of a conversation this phone may not write in.
    @ViewBuilder
    private func offers(_ item: InboxItem) -> some View {
        let offers = readOnly ? [] : NeedDock.offers(of: item)
        if !readOnly, item.canPreviewReply, let inbox {
            ReplyPreviewButton(item: item, flow: inbox).buttonStyle(.bordered)
        }
        if !offers.isEmpty {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 132), spacing: 8)], alignment: .leading, spacing: 8) {
                ForEach(offers) { offer in
                    offerButton(offer)
                }
            }
            .buttonStyle(.bordered)
            .disabled(busy != nil)
        }
        if busy != nil {
            ProgressView()
                .controlSize(.small)
        }
    }

    private func offerButton(_ offer: NeedDock.Offer) -> some View {
        let item = shown.item
        return Button {
            perform(offer)
        } label: {
            offerLabel(offer, stepUp: item?.stepUpRequired == true)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
        }
        .tint(offer.isRefusal ? .red : nil)
        .accessibilityIdentifier("conversation.dock." + offer.id)
    }

    @ViewBuilder
    private func offerLabel(_ offer: NeedDock.Offer, stepUp: Bool) -> some View {
        switch offer {
        case .allow:
            Label(offer.word, systemImage: stepUp ? "faceid" : "checkmark.circle")
        case .refuse, .reject:
            Label(offer.word, systemImage: "xmark")
        case .provide, .send:
            Label(offer.word, systemImage: stepUp ? "faceid" : "arrow.up.circle")
        case .answer, .edit:
            Label(offer.word, systemImage: "pencil")
        default:
            Text(offer.word)
        }
    }

    // MARK: - The line an answer leaves

    /// Nothing of this agent waits any more: the one line where the last was answered, and the way
    /// to what waits elsewhere when something does.
    private func settledLine(_ receipt: NeedDockState.Receipt) -> some View {
        HStack(spacing: 8) {
            Image(systemName: DockReceiptCopy.mark(receipt))
                .foregroundStyle(.tint)
            Text(DockReceiptCopy.line(receipt))
                .font(.footnote)
                .lineLimit(1)
            Spacer(minLength: 0)
            if waitingElsewhere > 0 {
                Button(action: openOthers) {
                    HStack(spacing: 3) {
                        Text(L10n.format("And %lld more", waitingElsewhere))
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                    }
                    .font(.footnote)
                    .foregroundStyle(.tint)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("conversation.dock.others")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    // MARK: - Answering

    private func perform(_ offer: NeedDock.Offer) {
        guard let item = shown.item, busy == nil else { return }
        switch offer {
        case .refuse: editing = DockEditing(editor: .refuse, item: item)
        case .answer: editing = DockEditing(editor: .answer, item: item)
        case .edit: editing = DockEditing(editor: .edit, item: item)
        case .reject: editing = DockEditing(editor: .reject, item: item)
        case .provide: editing = DockEditing(editor: .provide, item: item)
        // Stopping work drops it: asked first, on the card (`confirmationDialog`).
        case .decide(.stop): stopping = item
        default:
            Task { await answer(offer, item) }
        }
    }

    /// The answer made from the card (`InboxFlow`), and what came of it where the card stands.
    private func answer(_ offer: NeedDock.Offer, _ item: InboxItem) async {
        guard let inbox else { return }
        let before = inbox.lastOutcome
        var problem: InboxFlow.Problem?
        var made = NeedDockState.Answer.answered
        switch offer {
        case .allow(let scope):
            made = .allowed(scope)
            problem = await inbox.allow(item, scope: scope, prompt: String(localized: "Allow this action"))
        case .option(let option):
            made = .answered
            problem = await inbox.answer(item, with: option)
        case .send:
            made = .sent
            problem = await inbox.sendDraft(item, prompt: String(localized: "Send this message"))
        case .dismiss:
            made = .dismissed
            problem = await inbox.dismissSecret(item)
        case .decide(let decision):
            made = .decided(decision)
            problem = await inbox.decideWork(item, decision)
        case .refuse, .answer, .edit, .reject, .provide:
            // Typed in the card's own sheet.
            return
        }
        settled(item, as: made, problem: problem, before: before)
    }

    /// What came of an answer made from the card: refused for good, the card stays on it with why
    /// (`InboxFlow` keeps the item); taken or kept to go, the line or the next card takes its place.
    private func settled(_ item: InboxItem, as made: NeedDockState.Answer, problem: InboxFlow.Problem?, before: DecisionAck?) {
        if let problem {
            failure = InboxFlow.AnswerProblem(itemId: item.id, problem: problem)
            ChatHaptics.failure()
            return
        }
        failure = nil
        ChatHaptics.success()
        // The server's word on this answer: not one left over from an earlier answer's.
        let acknowledged = inbox?.lastOutcome.flatMap { $0 != before ? $0 : nil }
        state.answered(item, as: made, acknowledgedBy: acknowledged, now: Date())
        shown = state.show(NeedDock.entries(for: item.agentId, of: inbox?.items ?? []))
    }

    /// What the open editor is: a reason, words of one's own, a secret, or a decision about work.
    @ViewBuilder
    private func editor(_ editing: DockEditing) -> some View {
        let item = editing.item
        switch editing.editor {
        case .refuse:
            ReasonEditor(title: "Refuse this action", prompt: "What the agent is told (optional)", confirm: "Refuse") { reason in
                await self.made(.refused, for: item) { inbox in
                    await inbox.deny(item, reason: reason)
                }
            }
        case .reject:
            ReasonEditor(title: "Reject this draft", prompt: "Why it is not sent", confirm: "Reject", required: true) { reason in
                await self.made(.rejected, for: item) { inbox in
                    await inbox.rejectDraft(item, reason: reason ?? "")
                }
            }
        case .edit:
            WordsEditor(title: "Edit the draft", prompt: "The words to send instead", initial: item.draft?.body ?? "", confirm: "Send") { words in
                await self.made(.edited, for: item) { inbox in
                    await inbox.sendDraft(item, editedTo: words, prompt: String(localized: "Send this message"))
                }
            }
        case .answer:
            WordsEditor(title: "Answer", prompt: "Your answer", initial: "", confirm: "Send") { words in
                await self.made(.answered, for: item) { inbox in
                    await inbox.answer(item, with: words)
                }
            }
        case .provide:
            SecretEditor(item: item) { value in
                await self.made(.provided, for: item) { inbox in
                    await inbox.saveSecret(item, value: value, prompt: String(localized: "Save this secret"))
                }
            }
        }
    }

    /// An editor's answer, and what came of it where the card stands. The editor stays open, as
    /// written, when it did not go through.
    private func made(
        _ made: NeedDockState.Answer,
        for item: InboxItem,
        _ send: (InboxFlow) async -> InboxFlow.Problem?
    ) async -> InboxFlow.Problem? {
        guard let inbox else { return .unexpected }
        let before = inbox.lastOutcome
        let problem = await send(inbox)
        settled(item, as: made, problem: problem, before: before)
        return problem
    }
}

extension NeedDock.Offer {
    /// Whether this sends the thing back rather than letting it go.
    var isRefusal: Bool {
        switch self {
        case .refuse, .reject: true
        default: false
        }
    }

    /// What the button says: the words the `Needs you` list uses for the same thing.
    var word: String {
        switch self {
        case .allow(.once): String(localized: "Allow once")
        case .allow(.session): String(localized: "Allow for this session")
        case .refuse: String(localized: "Refuse…")
        case .option(let option): option
        case .answer: String(localized: "Answer…")
        case .send: String(localized: "Send")
        case .edit: String(localized: "Edit…")
        case .reject: String(localized: "Reject…")
        case .provide: String(localized: "Provide…")
        case .dismiss: String(localized: "Dismiss")
        case .decide(.done): String(localized: "Count as done")
        case .decide(.keepOpen): String(localized: "Keep open")
        case .decide(.putOff): String(localized: "Put off until tomorrow")
        case .decide(.stop): String(localized: "Stop")
        }
    }
}

/// The height of what the open card holds, as it lays itself out unconstrained.
struct HeldHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The bar at the top of a conversation (`INV-2698`): how much the agent has not finished and, of
/// that, what waits on the person — opened, the work itself, each to its detail. Put away while
/// the keyboard is up (`NeedDockLayout`): the words have the room.
struct AgentWorkBar: View {
    let snapshot: WorkPage
    let hidden: Bool
    let opened: () -> Void

    var body: some View {
        if !hidden, !AgentWork.unfinished(snapshot.items).isEmpty {
            Button(action: opened) {
                HStack(spacing: 6) {
                    Image(systemName: "list.bullet")
                    Text(title)
                        .lineLimit(2)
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
            .accessibilityIdentifier("conversation.work")
        }
    }

    private var title: String {
        guard let counts = snapshot.counts else { return String(localized: "Open tasks") }
        var parts: [String] = []
        if counts.waitsOnMe > 0 { parts.append(L10n.format("%lld waiting on you", counts.waitsOnMe)) }
        if counts.running > 0 { parts.append(L10n.format("%lld in progress", counts.running)) }
        if counts.blocked > 0 { parts.append(L10n.format("%lld blocked", counts.blocked)) }
        if counts.queued > 0 { parts.append(L10n.format("%lld queued", counts.queued)) }
        if counts.waiting > 0 { parts.append(L10n.format("%lld waiting", counts.waiting)) }
        if counts.unknown > 0 { parts.append(L10n.format("%lld status unknown", counts.unknown)) }
        return parts.isEmpty ? String(localized: "Open tasks") : parts.joined(separator: " · ")
    }
}

/// The work the agent has not finished, each to its own page (`WorkScreen`).
struct AgentWorkScreen: View {
    let work: [Work]
    let board: BoardFlow
    let conversations: ConversationsFlow

    var body: some View {
        List {
            ForEach(AgentWork.unfinished(work)) { card in
                NavigationLink {
                    WorkScreen(work: card, board: board, conversations: conversations)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.title)
                        HStack(spacing: 6) {
                            if card.waitsOnMe {
                                Text("Waits on you")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.tint)
                            }
                            Text(TaskWords.status(card))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let due = card.due {
                                Text(L10n.format("due %@", due))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Open tasks")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// A rendered report or Quick Look preview, with the way to keep it: the share sheet
/// offers Files, among others. The bytes stay under complete file protection until the preview
/// closes (`PreparedPreviewFile`).
struct DeliverablePreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let file: PreparedPreviewFile

    var body: some View {
        Group {
            if let markdown = file.markdown, !markdown.isEmpty {
                ScrollView {
                    ConversationMarkdownView(blocks: markdown)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .presentationDragIndicator(.visible)
            } else {
                QuickLookPreview(file: file)
                    .ignoresSafeArea()
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 8) {
                Text(file.url.lastPathComponent)
                    .font(.footnote)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                ShareLink(item: file.url) {
                    Label("Save or share…", systemImage: "square.and.arrow.down")
                }
                .accessibilityIdentifier("deliverable.saveOrShare")
                if file.markdown?.isEmpty == false {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("deliverable.done")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.bar)
        }
    }
}

/// An image drawn as itself in the stream, with a thumbnail rather than a full decode.
struct InlineImageCard: View {
    let attachment: MessageAttachment
    let load: () async throws -> BoardFlow.File
    let open: () -> Void

    @State private var thumbnail: Thumbnail = .loading

    private enum Thumbnail {
        case loading
        case ready(UIImage)
        case failed
    }

    var body: some View {
        Button(action: open) {
            Group {
                switch thumbnail {
                case .ready(let image):
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 260)
                case .loading:
                    AttachmentCardShape(name: attachment.name, sizeBytes: attachment.sizeBytes)
                case .failed:
                    VStack(alignment: .leading, spacing: 4) {
                        AttachmentCardShape(name: attachment.name, sizeBytes: attachment.sizeBytes)
                        Label("Could not load image preview", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: attachment.id) {
            thumbnail = .loading
            let file = try? await load()
            guard !Task.isCancelled else { return }
            if let file, let drawn = ImageThumbnail.make(from: file.data) {
                thumbnail = .ready(UIImage(cgImage: drawn))
            } else {
                thumbnail = .failed
            }
        }
    }
}
