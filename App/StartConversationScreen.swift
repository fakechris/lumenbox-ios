import LumenBoxAuth
import LumenBoxContract
import LumenBoxStorage
import SwiftUI

/// Starts an agent's `main` conversation (`POST /api/v1/conversations`) when the member has no
/// existing conversation with that agent yet, then transitions seamlessly into
/// `AgentConversationScreen` for live streaming and follow-up messages.
struct StartConversationScreen: View {
    let agent: Agent
    let list: ConversationsFlow
    var onOpenOthers: () -> Void = {}
    var onStarted: (Conversation) -> Void = { _ in }

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var draft = ""
    @State private var restoredDraft = false
    @State private var sending = false
    @State private var sendProblem: InstallationProblem?
    @State private var startedConversation: Conversation?

    private var installation: InstallationConnection? {
        model.installations.first { $0.id == list.connectionId }
    }

    private var identity: IdentityFlow? {
        installation.map { model.identity(for: $0) }
    }

    private var roster: RosterFlow? {
        installation.map { model.roster(for: $0) }
    }

    private var existingMain: Conversation? {
        if let startedConversation { return startedConversation }
        guard pending == nil else { return nil }
        return RosterPresentation.mainConversation(of: agent.id, in: list.conversations)
    }

    private var canWrite: Bool {
        guard let installation else { return false }
        guard installation.kind == .organisation else { return true }
        guard let me = identity?.me else { return true }
        return me.canWriteConversations
    }

    private var audience: ConversationAudience {
        guard let installation else { return .owner }
        return ConversationAudience.forStarting(
            installation: installation.kind,
            agent: agent,
            heldBoxIds: roster?.heldBoxIds
        )
    }

    private var pending: ConversationsFlow.PendingConversationStart? {
        list.pendingStart(for: agent.id)
    }

    private var draftKey: String {
        "start:" + agent.id
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Group {
            if let conversation = existingMain {
                AgentConversationScreen(
                    conversation: conversation,
                    list: list,
                    onOpenOthers: onOpenOthers
                )
            } else {
                startBody
            }
        }
        .onChange(of: model.installations.contains { $0.id == list.connectionId }, initial: false) { _, shown in
            if !shown { dismiss() }
        }
        .onChange(of: model.currentInstallation?.id, initial: false) { _, _ in
            dismiss()
        }
    }

    private var startBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                agentHeader

                if let pending {
                    pendingBubble(pending)
                } else {
                    emptyState
                }

                if let sendProblem {
                    problemBanner(sendProblem)
                }
            }
            .padding()
        }
        .navigationTitle(agent.name)
        .safeAreaInset(edge: .top, spacing: 0) { ConversationSource(connection: installation) }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !canWrite {
                ToolbarItem(placement: .topBarTrailing) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Read-only")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            composerBar
        }
        .task(id: list.connectionId) {
            if !restoredDraft {
                draft = model.drafts.draft(installation: list.connectionId, conversation: draftKey).text
                restoredDraft = true
            }
            _ = list.pendingStart(for: agent.id)
            recoverFailedStartIfNeeded()
            if let identity, identity.me == nil {
                await identity.load()
            }
        }
        .onChange(of: draft) { _, text in
            guard restoredDraft else { return }
            model.drafts.keep(
                ConversationDrafts.Draft(text: text, attachments: []),
                installation: list.connectionId,
                conversation: draftKey
            )
        }
        .onChange(of: list.failedStart(for: agent.id)) { _, _ in
            recoverFailedStartIfNeeded()
        }
    }

    private var agentHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(agent.name)
                    .font(.headline)
                if let title = agent.title, !title.isEmpty {
                    Text(title)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if agent.pause != nil {
                    Text("Paused")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.18), in: Capsule())
                        .foregroundStyle(.orange)
                }
            }
            if let pause = agent.pause {
                Text(
                    pause.reason.map { L10n.format("Paused by %@: %@", pause.by, $0) }
                        ?? L10n.format("Paused by %@", pause.by)
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if canWrite {
            ContentUnavailableView(
                "Start a conversation",
                systemImage: "bubble.left.and.text.bubble.right",
                description: Text(L10n.format("Send a message to %@ to start this conversation.", agent.name))
            )
            .frame(maxWidth: .infinity)
            .padding(.top, 24)
        } else {
            ContentUnavailableView(
                "Read-only access",
                systemImage: "lock.fill",
                description: Text("Your role has read-only access and cannot start a new conversation.")
            )
            .frame(maxWidth: .infinity)
            .padding(.top, 24)
        }
    }

    private func pendingBubble(_ item: ConversationsFlow.PendingConversationStart) -> some View {
        VStack(alignment: .trailing, spacing: 6) {
            HStack {
                Spacer(minLength: 40)
                Text(item.text)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 14))
            }
            HStack(spacing: 10) {
                Spacer()
                if item.state == .sending || sending {
                    ProgressView()
                        .controlSize(.small)
                    Text("Sending…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Waiting to reconnect")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Retry") {
                        Task { await retryPending() }
                    }
                    .font(.caption.weight(.semibold))
                    .disabled(sending)
                    Button("Discard", role: .destructive) {
                        list.discardPendingStart(for: agent.id)
                        sendProblem = nil
                    }
                    .font(.caption)
                    .disabled(sending)
                }
            }
        }
        .accessibilityIdentifier("startConversation.pending")
    }

    private func problemBanner(_ problem: InstallationProblem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            problem.message
                .font(.footnote)
                .foregroundStyle(.primary)
            HStack(spacing: 12) {
                if !InstallationProblem.isFinal(problem), pending != nil {
                    Button("Retry") {
                        Task { await retryPending() }
                    }
                    .font(.footnote.weight(.semibold))
                    .disabled(sending)
                }
                Button("Dismiss") {
                    sendProblem = nil
                }
                .font(.footnote)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityIdentifier("startConversation.problem")
    }

    private var composerBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let notice = audienceNotice {
                VStack(alignment: .leading, spacing: 2) {
                    if let ownBox = ownBoxNotice {
                        Text(ownBox)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Text(notice)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .accessibilityIdentifier("startConversation.audience")
            }

            if canWrite {
                if !sending, pending == nil, let roster, identity?.me?.credential.scopes.contains("agents:read") == true {
                    ComposerOptionsView(list: list, agentId: agent.id, roster: roster, showTemplates: true, draft: $draft)
                        .id(agent.id)
                }
                HStack(alignment: .bottom, spacing: 8) {
                    TextField("Message", text: $draft, axis: .vertical)
                        .lineLimit(1...6)
                        .textFieldStyle(.roundedBorder)
                        .disabled(sending || pending != nil)
                        .accessibilityIdentifier("startConversation.input")
                    Button {
                        Task { await submit() }
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title2)
                    }
                    .disabled(sending || trimmedDraft.isEmpty || pending != nil)
                    .accessibilityLabel("Send")
                    .accessibilityIdentifier("startConversation.send")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .font(.caption)
                    Text("Read-only access. You cannot send messages.")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .accessibilityIdentifier("startConversation.readOnly")
            }
        }
        .background(.bar)
    }

    private var ownBoxNotice: String? {
        guard case .membersWithAccess(let agentName, let inOwnBox) = audience, inOwnBox else { return nil }
        return L10n.format("To %@ in your sandbox", agentName)
    }

    private var audienceNotice: String? {
        guard case .membersWithAccess = audience else { return nil }
        if let name = identity?.me?.name, !name.isEmpty {
            return L10n.format("Sending as %@. Other members with access to this agent may see your messages.", name)
        }
        return String(localized: "Other members with access to this agent may see your messages.")
    }

    private func submit() async {
        guard !sending, canWrite else { return }
        let words = trimmedDraft
        guard !words.isEmpty else { return }
        sending = true
        sendProblem = nil
        defer { sending = false }

        let outcome = await list.startConversation(agentId: agent.id, text: words, canWrite: canWrite)
        handle(outcome, clearDraftOnQueueOrStart: true)
    }

    private func retryPending() async {
        guard !sending, canWrite else { return }
        let recovering = pending?.text
        sending = true
        sendProblem = nil
        defer { sending = false }

        if let outcome = await list.retryPendingStart(for: agent.id) {
            handle(outcome, clearDraftOnQueueOrStart: false, recoveringText: recovering)
        }
    }

    private func recoverFailedStartIfNeeded() {
        guard let failure = list.failedStart(for: agent.id) else { return }
        if trimmedDraft.isEmpty {
            draft = failure.text
        }
        sendProblem = failure.problem
        list.clearFailedStart(for: agent.id)
    }

    private func handle(
        _ outcome: ConversationsFlow.StartConversationOutcome,
        clearDraftOnQueueOrStart: Bool,
        recoveringText: String? = nil
    ) {
        switch outcome {
        case .started(let started):
            if clearDraftOnQueueOrStart { draft = "" }
            sendProblem = nil
            startedConversation = started.conversation
            onStarted(started.conversation)
        case .queued:
            if clearDraftOnQueueOrStart { draft = "" }
            sendProblem = list.lastProblem
        case .failed(let problem):
            if trimmedDraft.isEmpty, let recoveringText {
                draft = recoveringText
            }
            sendProblem = problem
            list.clearFailedStart(for: agent.id)
        }
    }
}
