import LumenBoxAuth
import LumenBoxContract
import LumenBoxStorage
import SwiftUI

/// The first screen (`INV-2697`): the Mac's sidebar stood up. On top, what waits across every
/// installation on this phone — counted together, its tightest three shown; then, of the
/// installation named at the top, its agents one to a line, each saying how it stands. A line is
/// an agent, never a conversation: a tap opens the agent's own conversation, and its others are a
/// tap away from there.
///
/// Where there is room for both — an iPad in its regular width — the roster stands on the left and
/// the conversation opened on the right (`INV-2688`); on a phone it is pushed on the roster's stack.
struct RosterScreen: View {
    /// The scanner: an organisation's code or a personal Mac's, whichever it reads.
    let scan: () -> Void
    let signIn: () -> Void
    /// Changed when a scan or a sign-in went through: whatever was open here makes way for the list.
    let homecoming: Int
    /// A conversation opened from outside the roster — one a tapped banner named (`INV-2687`):
    /// shown here, and let go.
    @Binding var opening: ConversationRoute?
    /// The box was tapped, for an item no conversation here can hold: 事 opens on what waits,
    /// finding the item in the list.
    let openMatters: (NeedsYouBox.Entry?) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    /// Regular — an iPad's width, and not in Split View or Slide Over: the roster with a
    /// conversation beside it. Compact: the roster alone, a conversation pushed on it.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// The team the roster is narrowed to; empty for every team.
    @SceneStorage("roster.team") private var team = ""
    /// The installation whose changes are being read, while it is the one shown and the app is
    /// in front (`ConversationsFlow.watch()`).
    @State private var watching: String?
    /// The conversations opened from here on the stack, the one on top showing
    /// (`ConversationRoute`); compact width only.
    @State private var path: [ConversationRoute] = []
    /// The conversation beside the roster, and the one asked for and not had yet; regular width
    /// only (`ConversationSelection`).
    @State private var selection = ConversationSelection()
    /// An agent with no `main` conversation yet whose new-conversation screen is open.
    @State private var startingAgentId: String?
    /// Whether the roster's column stands beside the conversation's; the person may put it away.
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// An agent whose pause is being asked why for (`AgentControlFlow`, `INV-2997`), and a pause
    /// or a resume that did not go through.
    @State private var pausing: Pausing?
    @State private var changeProblem: InstallationProblem?

    private var installation: InstallationConnection? { model.currentInstallation }
    private var manyInstallations: Bool { model.installations.count > 1 }
    private var regular: Bool { horizontalSizeClass == .regular }
    private var list: ConversationsFlow? { installation.map { model.conversations(for: $0) } }
    /// The list as it stands, to know a conversation gone from it (`ConversationSelection.reconcile`).
    private var conversationIds: [String] { list?.conversations.map(\.id) ?? [] }

    var body: some View {
        Group {
            if regular {
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    roster
                } detail: {
                    beside
                }
            } else {
                NavigationStack(path: pushed) {
                    roster
                        .navigationDestination(for: ConversationRoute.self) { route in
                            destination(route)
                        }
                        .navigationDestination(item: $startingAgentId) { agentId in
                            startDestination(agentId)
                        }
                }
            }
        }
        // Named before this screen stood — a tap that launched the app — or after: either way
        // the conversation it named is the one shown.
        .onChange(of: opening, initial: true) { _, route in
            guard let route else { return }
            show(route)
            opening = nil
        }
        .onChange(of: homecoming) { _, _ in
            path = []
            startingAgentId = nil
            selection.unask()
            selection.clear()
        }
        // The width changed under the person — an iPad's window made narrower or wider: the
        // conversation they were in is the one they stay in.
        .onChange(of: regular) { _, regular in
            if regular {
                if let top = path.last { selection.select(top.conversationId, locating: top.locate) }
                path = []
            } else {
                if let choice = selection.choice {
                    path = [ConversationRoute(conversationId: choice.conversationId, locate: choice.locating)]
                }
                selection.clear()
            }
        }
        // Another installation is the one shown: what stood beside the roster, and what was asked
        // for, was the one before's.
        .onChange(of: installation?.id) { _, id in selection.installationChanged(to: id) }
        .onChange(of: installation?.id) { _, _ in
            team = ""
            startingAgentId = nil
        }
        // A conversation gone from the list — archived, or beyond the page's end — stands beside
        // the roster no longer.
        .onChange(of: conversationIds) { _, ids in selection.reconcile(with: ids) }
        // A task's page named a conversation the list has not read: the list is read on for it.
        .task(id: selection.asked) { await readWhatWasAsked() }
        // Pausing an agent asks why; one that did not go through, or a resume, is said.
        .sheet(item: $pausing) { ask in
            ReasonEditor(
                title: "Pause this agent", prompt: "Why (optional)", confirm: "Pause",
                limit: AgentControlFlow.reasonAtMost
            ) { reason in
                let problem = await ask.control.pause(ask.agent.id, reason: reason)
                // Read again either way: a pause that went through whose answer was lost is in the
                // roster, and so is one that did not.
                if let installation { await model.roster(for: installation).load() }
                return problem
            }
        }
        .alert(
            "Not done",
            isPresented: Binding(get: { changeProblem != nil }, set: { if !$0 { changeProblem = nil } }),
            presenting: changeProblem
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { problem in
            problem.message
        }
    }

    /// The stack of the compact width, where a conversation is pushed (`path`). Pushed onto — a
    /// line tapped (`NavigationLink`) — it asks for nothing first (`ConversationSelection.unask`):
    /// a conversation asked for and not had yet would stand in that one's place were it found
    /// after. Let go from — a page going back — asks as before, and so does a change of width,
    /// which sets `path` itself.
    private var pushed: Binding<[ConversationRoute]> {
        Binding(
            get: { path },
            set: { routes in
                if routes.count >= path.count, routes.last != path.last { selection.unask() }
                path = routes
            }
        )
    }

    /// The list, and where it leads: an agent's conversation, with what the box named found.
    private var roster: some View {
        Group {
            if regular {
                // A line stands as chosen while the conversation beside the roster is one of its
                // agent's (`chosen`).
                List(selection: chosen) { rows }
            } else {
                List { rows }
            }
        }
        .navigationTitle("LumenBox")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { switcher }
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: scan) { Label("Scan a QR code", systemImage: "qrcode.viewfinder") }
                    .accessibilityIdentifier("roster.scan")
            }
        }
        .task(id: ScreenReading(installation: installation?.id, installations: model.installations.map(\.id))) {
            await model.refreshFirstScreen()
        }
        .task(id: ScreenWatching(installation: installation?.id, inFront: scenePhase == .active)) {
            await followChanges()
        }
        .refreshable { await model.refreshFirstScreen() }
        // Back from the background: read again, and caught up from the ledger first.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.refreshFirstScreen() } }
        }
    }

    @ViewBuilder
    private var rows: some View {
        if let installation {
            needsYou
            macAsleep
            agents(installation)
        }
    }

    /// The line chosen on the roster (`INV-2688`), by agent: while any of an agent's conversations
    /// stands beside the roster, its line is the one chosen. A line chosen stands the agent's own
    /// conversation there. The list choosing nothing — a line let go by its filter — is no choice
    /// of the person's: what stands, stands.
    private var chosen: Binding<String?> {
        Binding(
            get: {
                if let choice = selection.choice {
                    return list?.conversations.first { $0.id == choice.conversationId }?.agentId
                }
                return startingAgentId
            },
            set: { agentId in
                guard let agentId else { return }
                if let main = RosterPresentation.mainConversation(of: agentId, in: list?.conversations ?? []) {
                    startingAgentId = nil
                    selection.select(main.id)
                } else if let installation,
                          let agent = model.roster(for: installation).agents.first(where: { $0.id == agentId }) {
                    openNewConversation(for: agent)
                }
            }
        )
    }

    /// What stands beside the roster (`INV-2688`): what was asked for and not had yet says so
    /// (`ConversationSelection.asked`); else the conversation chosen — each choosing of it its own
    /// showing, keyed by which choosing it is (`ConversationSelection.Choice`), so what it holds is
    /// never another conversation's — on a stack of its own, where its title bar stands and what it
    /// pushes goes over this column alone, the roster still beside it. Another of the agent's
    /// conversations shown in its place is the same showing. Nothing chosen, or what was chosen
    /// gone from the list: where to choose from.
    @ViewBuilder
    private var beside: some View {
        if let asked = selection.asked {
            ContentUnavailableView(
                "Choose a conversation",
                systemImage: "bubble.left.and.bubble.right",
                description: askingWords(asked)
            )
        } else if let list, let choice = selection.choice,
                  let conversation = list.conversations.first(where: { $0.id == choice.conversationId }) {
            NavigationStack {
                AgentConversationScreen(
                    conversation: conversation,
                    list: list,
                    locate: choice.locating,
                    onOpenOthers: openOthers,
                    onSwitched: { id in selection.showInstead(id) }
                )
                .environment(\.rosterBeside, true)
            }
            .id(choice.serial)
        } else if let installation, let list, let agentId = startingAgentId,
                  let agent = model.roster(for: installation).agents.first(where: { $0.id == agentId }) {
            NavigationStack {
                StartConversationScreen(
                    agent: agent,
                    list: list,
                    onOpenOthers: openOthers,
                    onStarted: { conversation in
                        startingAgentId = nil
                        selection.select(conversation.id)
                    }
                )
                .environment(\.rosterBeside, true)
            }
            .id(agent.id)
        } else {
            ContentUnavailableView(
                "Choose a conversation",
                systemImage: "bubble.left.and.bubble.right",
                description: Text("Choose an agent on the left. Its conversation opens here.")
            )
        }
    }

    /// What is said for a conversation asked for and standing beside the roster not
    /// (`ConversationSelection.Asked`).
    private func askingWords(_ asked: ConversationSelection.Asked) -> Text {
        switch asked {
        case .reading: Text("Reading the list for the conversation you asked for.")
        case .missing: Text("That conversation is not in the list. It may have been archived.")
        case .unreadable: Text("The list could not be read further. Check the connection and try again.")
        }
    }

    /// A conversation opened from here (`INV-2688`): beside the roster where there is room for
    /// both, else pushed on the stack. Beside the roster it is of the installation shown, whichever
    /// it is now — a route from elsewhere may have made another installation the one shown in this
    /// very change (`showConversation`). And a task's page names its conversation by its id alone,
    /// which the list may not have read: there it is asked for (`ConversationSelection.ask`), and
    /// the list is read on for it. On the stack it takes the place of what was asked for before —
    /// the width having turned compact meanwhile — were that found after. What stood in the other
    /// width goes with it: a change of width landing in the same update as the opening
    /// (`regular`) carries what stood there over, and would carry it over this conversation.
    private func show(_ route: ConversationRoute) {
        startingAgentId = nil
        if regular {
            selection.installationChanged(to: installation?.id)
            selection.ask(route.conversationId, locating: route.locate, read: conversationIds, moreBehind: moreBehind)
            // Narrow again, and this conversation is the one pushed.
            path = []
        } else {
            selection.unask()
            // Widen again, and this conversation is the one beside the roster.
            selection.clear()
            path = [route]
        }
    }

    /// Whether the list may have a page behind what it shows: it has one, or its first page was not
    /// read in this run of the app, so whether it has is not known yet.
    private var moreBehind: Bool { list.map { $0.nextCursor != nil || $0.firstPageReads == 0 } ?? false }

    /// The list is read for the conversation asked for (`ConversationSelection.Asked.reading`):
    /// the list itself where its first page was not read in this run of the app, then asked again
    /// after every page, the last one too — once the list has the conversation it stands beside the
    /// roster, or, the width being compact by then, goes on the stack — until there is no page
    /// behind, or a page did not come. Asked for no longer meanwhile — a line tapped, the
    /// installation changed, another asked for, a conversation opened on the stack — the reading
    /// ends and says nothing. A read of the list that another superseded returns once that one has
    /// ended (`ConversationsFlow.load`): nothing is said to have not come while one is on its way.
    private func readWhatWasAsked() async {
        guard case .reading(let conversationId, let locating)? = selection.asked, let list else { return }
        if list.firstPageReads == 0 {
            // Whether there is a page behind what the list shows is the server's to say, and it has
            // not said yet.
            await list.load()
            // Nothing came of it: nothing to reach.
            if list.firstPageReads == 0 { selection.askingUnreadable() }
            guard list.firstPageReads > 0 else { return }
        }
        while !Task.isCancelled, case .reading(conversationId, _)? = selection.asked {
            switch selection.ask(conversationId, locating: locating, read: list.conversations.map(\.id), moreBehind: list.nextCursor != nil) {
            case .shown:
                // Compact width has no place beside the roster: the conversation found goes on the
                // stack.
                if !regular {
                    path = [ConversationRoute(conversationId: conversationId, locate: locating)]
                    selection.clear()
                }
                return
            case .missing:
                return
            case .readOn:
                let reads = list.firstPageReads
                let behind = list.nextCursor
                await list.loadMore()
                // The list was read whole meanwhile, and the page behind was let go: asked again
                // from where the list stands.
                if list.firstPageReads != reads { continue }
                // The page did not come: the cursor did not move, and asking again would ask for
                // the same page.
                if list.nextCursor == behind {
                    selection.askingUnreadable()
                    return
                }
            }
        }
    }

    /// A conversation opened from here on the stack: the agent's, with its dock finding the item
    /// when one was named (`INV-2698`).
    @ViewBuilder
    private func destination(_ route: ConversationRoute) -> some View {
        if let installation {
            let list = model.conversations(for: installation)
            if let conversation = list.conversations.first(where: { $0.id == route.conversationId }) {
                AgentConversationScreen(
                    conversation: conversation,
                    list: list,
                    locate: route.locate,
                    onOpenOthers: openOthers,
                    onSwitched: { id in
                        // The route pushed names the conversation the person is in from here on, so
                        // a change of width keeps it (`regular`).
                        guard path.last == route else { return }
                        path[path.count - 1] = ConversationRoute(conversationId: id, locate: nil)
                    }
                )
            }
        }
    }

    @ViewBuilder
    private func startDestination(_ agentId: String) -> some View {
        if let installation,
           let agent = model.roster(for: installation).agents.first(where: { $0.id == agentId }) {
            StartConversationScreen(
                agent: agent,
                list: model.conversations(for: installation),
                onOpenOthers: openOthers
            )
        }
    }

    private func openNewConversation(for agent: Agent) {
        selection.unask()
        if regular {
            selection.clear()
        }
        startingAgentId = agent.id
    }

    /// The box on the first screen was tapped (`INV-2697`, `INV-2698`): into the conversation whose
    /// dock holds the item, which finds and opens it — when it waits in the installation shown and
    /// the list has the conversation. Otherwise 事 opens on what waits, finding it in the list.
    private func open(_ entry: NeedsYouBox.Entry?) {
        guard let entry else {
            path = []
            openMatters(nil)
            return
        }
        if let installation, entry.installationId == installation.id,
           let conversation = NeedDock.conversation(for: entry.item, in: model.conversations(for: installation).conversations) {
            show(ConversationRoute(conversationId: conversation.id, locate: entry.item.id))
        } else {
            path = []
            openMatters(entry)
        }
    }

    /// 「还有 n 条 ›」on the line a finished agent leaves: to the tightest of what waits
    /// elsewhere, the way the box goes.
    private func openOthers() {
        open(model.needsYouBox.tightest.first)
    }

    // MARK: - The installation shown

    /// The installation the tabs show (`INV-2697`): its name and how it stands, and the others on
    /// this phone to change to. A notification names its own, so the person never has to choose
    /// first (`INV-2687`).
    private var switcher: some View {
        Menu {
            ForEach(model.installations) { installation in
                Button {
                    model.selectInstallation(installation.id)
                } label: {
                    HStack {
                        Label(installation.displayName, systemImage: model.currentInstallation?.id == installation.id
                              ? "checkmark" : (installation.kind == .personalMac ? "desktopcomputer" : "building"))
                        Spacer()
                        if installation.needsYouCount > 0 {
                            Text(installation.needsYouCount.formatted()).monospacedDigit()
                        }
                    }
                }
            }
            Divider()
            Button(action: scan) { Label("Scan a QR code", systemImage: "qrcode.viewfinder") }
            Button(action: signIn) { Label("Use an organisation's address", systemImage: "building") }
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(installation.map { standingColour($0) } ?? Color.secondary)
                    .frame(width: 8, height: 8)
                Text(installation?.displayName ?? "")
                    .font(.headline)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary)
        }
        .accessibilityLabel(installation?.displayName ?? "")
        .accessibilityIdentifier("roster.installation")
    }

    /// How the installation stands, as the dot beside its name says it. A personal Mac says it
    /// itself; an organisation is as good as its last reading went.
    private func standingColour(_ installation: InstallationConnection) -> Color {
        if installation.kind == .personalMac {
            switch model.personal(installation.id).phase {
            case .online:
                return .green
            case .sleeping:
                return Color.secondary.opacity(0.6)
            case .reconnecting:
                return .orange
            case .scanning, .confirming, .pairing:
                return .secondary
            }
        }
        if case .failed = model.inbox(for: installation).phase { return .red }
        return .green
    }

    /// The installation's changes are read while it is the one shown and the app is in front:
    /// what waits, the conversations and the roster stay current (`INV-2664`). The one before is
    /// let go.
    private func followChanges() async {
        let shown = scenePhase == .active ? installation : nil
        guard shown?.id != watching else { return }
        if let watching { model.unwatchChanges(installationId: watching) }
        watching = shown?.id
        if let shown { await model.watchChanges(for: shown) }
    }

    // MARK: - What waits

    /// The box (`INV-2697`, `RosterNeedsYouBox`): what waits across every installation.
    private var needsYou: some View {
        RosterNeedsYouBox(
            box: model.needsYouBox,
            namesInstallations: manyInstallations,
            open: open
        )
    }

    /// A personal Mac asleep or out of reach (`docs/110 §3.3`): said here, and asked for now.
    @ViewBuilder
    private var macAsleep: some View {
        if let installation, installation.kind == .personalMac, model.personal(installation.id).isAsleepOrAway {
            let mac = model.personal(installation.id)
            Section {
                HStack(spacing: 10) {
                    Image(systemName: "moon.zzz")
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        switch mac.phase {
                        case .sleeping:
                            Text("The Mac is asleep")
                        case .reconnecting:
                            Text("Reaching the Mac…")
                        default:
                            EmptyView()
                        }
                        if let lastSeenAt = lastSeen(mac) {
                            Text(L10n.format("last seen %@", relative(lastSeenAt)))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Reconnect") { Task { await mac.reconnectNow() } }
                        .disabled(mac.reachingNow)
                }
            }
        }
    }

    private func lastSeen(_ mac: PersonalMacFlow) -> String? {
        switch mac.phase {
        case .sleeping(let lastSeenAt, _): lastSeenAt
        case .reconnecting(let lastSeenAt): lastSeenAt
        default: nil
        }
    }

    // MARK: - The roster

    private func agents(_ installation: InstallationConnection) -> some View {
        let roster = model.roster(for: installation)
        let every = rosterRows(roster, of: installation)
        let rows = team.isEmpty ? every : every.filter { $0.agent.teams.contains(team) }
        return Section {
            switch roster.phase {
            case .failed(let problem):
                problem.message
                Button("Try again") { Task { await roster.load() } }
            case .idle, .loading:
                if rows.isEmpty { ProgressView() } else { ForEach(rows) { agentRow($0) } }
            case .ready:
                if every.isEmpty {
                    Text("There are no agents in this installation yet. Create one on the Mac.")
                        .foregroundStyle(.secondary)
                } else if rows.isEmpty {
                    Text("No agents on this team")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(rows) { agentRow($0) }
                }
            }
        } header: {
            teamFilter(of: every)
        }
    }

    /// The roster as it is laid out (`RosterPresentation`), from the installation's agents, its
    /// conversations, what waits in it and what is new.
    private func rosterRows(_ roster: RosterFlow, of installation: InstallationConnection) -> [RosterRow] {
        let list = model.conversations(for: installation)
        return RosterPresentation.rows(
            agents: roster.agents,
            conversations: list.conversations,
            inbox: model.inbox(for: installation).items,
            doing: roster.doing,
            news: Set(list.conversations.filter { list.hasNews($0) }.map(\.id))
        )
    }

    /// The teams on the roster (`INV-2697`), each a choice; the first is every team. With a team
    /// chosen it stays, though the roster has none to show for it: a choice can always be put back.
    @ViewBuilder
    private func teamFilter(of rows: [RosterRow]) -> some View {
        let teams = RosterPresentation.teams(of: rows)
        if !teams.isEmpty || !team.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    teamChip("", String(localized: "All teams"))
                    ForEach(teams, id: \.self) { name in
                        teamChip(name, name)
                    }
                }
            }
            .textCase(nil)
        }
    }

    private func teamChip(_ value: String, _ title: String) -> some View {
        Button {
            withAnimation { team = value }
        } label: {
            Text(title)
                .font(.caption)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(team == value ? Color.accentColor.opacity(0.22) : Color(.secondarySystemBackground), in: Capsule())
                .foregroundStyle(team == value ? Color.primary : Color.secondary)
        }
        .buttonStyle(.plain)
    }

    /// One agent: how it stands, its name and role, when its conversation was last written, a
    /// screen when there is one to watch — and, under that, a line saying how it stands rather
    /// than the last thing said.
    private func agentRow(_ row: RosterRow) -> some View {
        let content = HStack(alignment: .top, spacing: 10) {
            Circle()
                .fill(colour(of: row.presence))
                .frame(width: 8, height: 8)
                .padding(.top, 6)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(row.agent.name)
                        .font(.body.weight(.semibold))
                    if let title = row.agent.title, !title.isEmpty {
                        Text(title)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    if row.agent.pause != nil {
                        Text("Paused")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                    Spacer(minLength: 0)
                    if row.agent.hasDesktop == true {
                        Image(systemName: "desktopcomputer")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Has a desktop to watch")
                    }
                    if let updated = row.mainConversation?.updatedAt, let date = APITime.parse(updated) {
                        Text(when(date))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                Text(RosterStatusLine.text(row))
                    .font(.caption)
                    .foregroundStyle(row.presence == .waiting ? Color.primary : Color.secondary)
                if let pause = row.agent.pause {
                    // Who paused it, and why when a reason was given.
                    Text(
                        pause.reason.map { L10n.format("Paused by %@: %@", pause.by, $0) }
                            ?? L10n.format("Paused by %@", pause.by)
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(RosterStatusLine.text(row))
        .accessibilityIdentifier("roster.agent." + row.agent.id)
        return Group {
            if list?.pendingStart(for: row.agent.id) == nil, let conversation = row.mainConversation {
                if regular {
                    // A tap chooses the line (`chosen`): the agent's own conversation stands
                    // beside the roster. The line already chosen, choosing it again tells the
                    // list nothing — while its conversation's menu may be showing another of its
                    // conversations — so the tap is taken here too, and stands its own there anew.
                    Button {
                        selection.select(conversation.id)
                    } label: {
                        content
                    }
                    .buttonStyle(.plain)
                    .tag(row.agent.id)
                } else {
                    NavigationLink(value: ConversationRoute(conversationId: conversation.id, locate: nil)) {
                        content
                    }
                }
            } else {
                Button {
                    openNewConversation(for: row.agent)
                } label: {
                    HStack(spacing: 6) {
                        content
                        if !regular {
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .tag(row.agent.id)
            }
        }
        // Pausing and resuming, as the Mac's Settings → Team → Agents does.
        .contextMenu { pauseMenu(row) }
    }

    /// Pausing an agent — why is optional — or resuming a paused one, which the person proves
    /// (`AgentControlFlow`): the Mac's Pause and Resume. It takes an Admin, as there; what the
    /// server did is read again in the roster.
    @ViewBuilder
    private func pauseMenu(_ row: RosterRow) -> some View {
        if let installation {
            let control = model.agentControl(for: installation)
            if row.agent.pause == nil {
                Button("Pause…") { pausing = Pausing(agent: row.agent, control: control) }
            } else {
                Button("Resume") {
                    Task {
                        let problem = await control.resume(row.agent.id, prompt: String(localized: "Resume this agent"))
                        if let problem {
                            changeProblem = problem
                        } else {
                            ChatHaptics.success()
                        }
                        await model.roster(for: installation).load()
                    }
                }
            }
        }
    }

    /// The status dot: what the agent is to the person, the most demanding the warmest.
    private func colour(of presence: RosterRow.Presence) -> Color {
        switch presence {
        case .waiting: .orange
        case .working: Color.accentColor
        case .news: .green
        case .idle: .secondary.opacity(0.5)
        }
    }

    private func when(_ date: Date) -> String {
        if abs(Date().timeIntervalSince(date)) < 24 * 60 * 60 {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.month().day())
    }

    private func relative(_ iso: String) -> String {
        guard let date = APITime.parse(iso) else { return iso }
        return date.formatted(.relative(presentation: .named))
    }

    /// An agent being paused, and the installation's way to pause and resume (`AgentControlFlow`).
    private struct Pausing: Identifiable {
        let agent: Agent
        let control: AgentControlFlow
        var id: String { agent.id }
    }

    private struct ScreenReading: Equatable {
        let installation: String?
        let installations: [String]
    }

    private struct ScreenWatching: Equatable {
        let installation: String?
        let inFront: Bool
    }
}

/// The box on the first screen (`INV-2697`): what waits on the person across every installation
/// on this phone, its tightest three in the one order of what waits, and how many more there are
/// behind them. Nothing waits: one line says so. An installation that could not be asked is not
/// in the count, and says so under the box, by name.
struct RosterNeedsYouBox: View {
    let box: NeedsYouBox
    /// More than one installation on this phone: each line says where it waits.
    let namesInstallations: Bool
    /// The box was tapped: into the conversation whose dock holds the item, when there is one;
    /// else 事 opens on what waits. Nil: only the way to what waits (`RosterScreen.open`).
    let open: (NeedsYouBox.Entry?) -> Void

    var body: some View {
        Section {
            if box.isWaiting {
                ForEach(box.tightest) { entry in
                    Button {
                        open(entry)
                    } label: {
                        row(entry)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("roster.needs-you." + entry.id)
                }
                if box.overflow > 0 {
                    Button {
                        open(nil)
                    } label: {
                        Text(L10n.format("And %lld more", box.overflow))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("roster.needs-you.more")
                }
            } else if box.isConfirmedEmpty {
                Text("Nothing waits on you")
                    .foregroundStyle(.secondary)
            }
            ForEach(box.unreachable, id: \.self) { name in
                Text(L10n.format("%@ cannot be reached, so what waits there is not counted.", name))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack {
                if !box.isWaiting && !box.isConfirmedEmpty {
                    Text("Needs you")
                } else {
                    Text(box.isCountConfirmed
                        ? L10n.format("Needs you · %lld", box.count)
                        : L10n.format("Needs you · %lld+", box.count))
                }
                if namesInstallations {
                    Spacer()
                    Text("All connections").font(.caption)
                }
            }
        }
    }

    /// One of the tightest: what is asked of the person, what it is about, whose it is, and where
    /// it waits when that is more than one place.
    private func row(_ entry: NeedsYouBox.Entry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(NeedsYouVerb.of(entry.item))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.tint)
                Text(entry.item.title)
                    .font(.subheadline)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if let deadline = entry.item.deadline, let date = APITime.parse(deadline) {
                    Text(date, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 5) {
                if let agent = entry.item.agentName {
                    Text(agent)
                }
                if namesInstallations {
                    Text(entry.installationName)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// A conversation opened from the first screen: which, and the item its dock is to find when one
/// was named (`INV-2698`).
struct ConversationRoute: Hashable {
    let conversationId: String
    let locate: String?
}

/// Where a task's page sends the conversation its task was asked in (`INV-2688`). Where the roster
/// has room beside it — an iPad in its regular width — the tabs turn to 对话 and the conversation
/// stands there, in place of whatever the page had pushed over it; it takes the installation's id
/// and the conversation's. Nil where there is room only to push it on the page's own stack, as on
/// a phone — and in a sheet, which is its own place.
private struct TaskConversationOpeningKey: EnvironmentKey {
    static let defaultValue: (@MainActor (_ installationId: String, _ conversationId: String) -> Void)? = nil
}

extension EnvironmentValues {
    var openTaskConversation: (@MainActor (_ installationId: String, _ conversationId: String) -> Void)? {
        get { self[TaskConversationOpeningKey.self] }
        set { self[TaskConversationOpeningKey.self] = newValue }
    }
}

/// Whether the roster stands beside this conversation (`INV-2688`). Where it does, the screen is
/// the tabs' still: the tab bar stays, and what the conversation pushes goes over its column
/// alone. False everywhere else — pushed on a stack, or in a sheet.
private struct RosterBesideKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var rosterBeside: Bool {
        get { self[RosterBesideKey.self] }
        set { self[RosterBesideKey.self] = newValue }
    }
}

/// What the first of a line says it asks of the person, by the item's kind (`INV-2697`).
enum NeedsYouVerb {
    /// For a kind this app was not built with, one that asks nothing in particular.
    static func of(_ item: InboxItem) -> String {
        firstWords(of: item) ?? String(localized: "Please look")
    }

    /// The first words of an item's row: what its kind asks (`NeedsYouAsking`). Nil for a kind
    /// this app was not built with — its row says what the item's own title says.
    static func firstWords(of item: InboxItem) -> String? {
        NeedsYouAsking.of(item.kind).map(text)
    }

    private static func text(_ asking: NeedsYouAsking) -> String {
        switch asking {
        case .confirm: String(localized: "Please confirm")
        case .confirmSending: String(localized: "Please confirm sending")
        case .answer: String(localized: "Please answer")
        case .provide: String(localized: "Please provide")
        case .decideWhetherToEnd: String(localized: "Please decide whether to finish")
        case .accept: String(localized: "Please review")
        case .nudgedTwice: String(localized: "Nudged twice")
        case .authorizeAgain: String(localized: "Please authorize again")
        case .look: String(localized: "Please look")
        case .resume: String(localized: "Paused. Continue?")
        case .failed: String(localized: "Failed")
        case .undeliverable: String(localized: "Message not delivered")
        case .nobodyAnswered: String(localized: "Nobody answered")
        case .verify: String(localized: "Please verify")
        case .verifyOrgKnowledge: String(localized: "Please verify the organisation's knowledge")
        }
    }
}

/// The line under an agent's name (`INV-2697`): how it stands, in the person's language — from
/// its tightest item, the work it is doing, what is new in its conversation, or nothing.
enum RosterStatusLine {
    static func text(_ row: RosterRow) -> String {
        switch row.standing {
        case .waiting(let kind):
            switch kind {
            case .known(.approval): String(localized: "Waiting for your confirmation")
            case .known(.outbox): String(localized: "Waiting for you to confirm sending")
            case .known(.question): String(localized: "Waiting for your answer")
            case .known(.secret): String(localized: "Waiting for you to provide")
            case .known(.closeProposal): String(localized: "Waiting for your decision")
            case .known(.review): String(localized: "Waiting for your review")
            default: String(localized: "Waiting for you")
            }
        case .working(let count):
            count > 0 ? L10n.format("Working on %lld things", count) : String(localized: "Working")
        case .news:
            String(localized: "Something new")
        case .idle:
            row.mainConversation == nil ? String(localized: "No conversation yet") : String(localized: "Idle")
        }
    }
}
