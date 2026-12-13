import LumenBoxAuth
import LumenBoxContract
import LumenBoxPush
import LumenBoxStorage
import LumenBoxTransport
import SwiftUI

@main
struct LumenBoxApp: App {
#if DEBUG
    private static let organizationQrFixtureArgument = "--org-qr-confirmation-fixture"
#endif

    @UIApplicationDelegateAdaptor(PushNotificationDelegate.self) private var pushDelegate
    @State private var model: AppModel?
    /// The app's own lock (`INV-2701`).
    @State private var appLock: AppLock
    @AppStorage(Appearance.schemeKey) private var scheme = Appearance.Scheme.system.rawValue
    @AppStorage(Appearance.textSizeKey) private var textSize = Appearance.TextSize.standard.rawValue

    init() {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        let isFixture = arguments.contains(Self.organizationQrFixtureArgument)
            || arguments.contains(PushNotificationFixture.launchArgument)
        _model = State(initialValue: isFixture ? nil : (try? AppModel()))
        #else
        _model = State(initialValue: try? AppModel())
        #endif
        _appLock = State(initialValue: AppLock.system())
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains(PushNotificationFixture.launchArgument) {
                PushNotificationFixture(pushDelegate: pushDelegate)
            } else if ProcessInfo.processInfo.arguments.contains(Self.organizationQrFixtureArgument) {
                OrganisationQrConfirmationFixture()
            } else if let model {
                tabs
            } else {
                unavailableStorage
            }
            #else
            if let model {
                tabs
            } else {
                unavailableStorage
            }
            #endif
        }
    }

    /// The tabs with what stands over them: the model, the app's own lock, and the person's
    /// choices about how the app looks (`Appearance`, `INV-2701`).
    private var tabs: some View {
        MainTabsView(pushDelegate: pushDelegate)
            .environment(model)
            .environment(appLock)
            .preferredColorScheme(Appearance.Scheme(rawValue: scheme)?.color)
            .dynamicTypeSize(Appearance.TextSize(rawValue: textSize)?.range ?? Appearance.TextSize.standard.range)
            .background(AppLockWindowKeeper(appLock: appLock))
    }

    private var unavailableStorage: some View {
        ContentUnavailableView(
            "LumenBox cannot open its storage",
            systemImage: "externaldrive.badge.exclamationmark",
            description: Text("Free up space, or reinstall the app.")
        )
    }
}

/// The three tabs (`INV-2697`): conversations — the first screen, the roster of the installation
/// shown —, matters (what waits on the person across every installation, and the installation's
/// tasks), and me (the installations on this phone, `docs/110 §0.2`, `docs/95 §4`). What is
/// presented from wherever the person is — signing in, pairing a Mac, a link the app was opened
/// with, the badge — is this view's.
struct MainTabsView: View {
    let pushDelegate: PushNotificationDelegate

    @Environment(AppModel.self) private var model
    @Environment(AppLock.self) private var appLock
    @Environment(\.scenePhase) private var scenePhase
    /// Where a task's page sends its conversation (`INV-2688`): beside the roster in the regular
    /// width, pushed on the page's own stack in the compact.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var tab: Tab = .conversations
    @State private var matters: MattersScreen.Segment = .needsYou
    /// What the matters tab is to find when it opens: an item the box on the first screen named,
    /// or one a tapped banner named (`INV-2687`).
    @State private var locating: NeedsYouLocate?
    /// A conversation a tapped banner goes to, pushed onto the first screen's stack there.
    @State private var conversationOpening: ConversationRoute?
    /// A task a tapped banner goes to, pushed onto the matters stack.
    @State private var taskOpening: TaskRoute?
    /// The tasks as the list or as the board: the person's choice, kept while the tabs stand.
    @State private var tasksShown: TasksScreen.Shown = .list
    /// The tab was turned to 事 for a tapped banner to land: its own rule — what waits, when it is
    /// turned to — does not apply to that turn.
    @State private var tabTurnedForARoute = false
    /// The last banner tapped. A tap whose item takes a reading is still under way when a later
    /// one lands; where the app ends up is the latest tap's to say.
    @State private var latestTap = 0
    @State private var signInSheet: SignInSheet?
    @State private var pairingMac = false
    /// A sign-in's callback arrived with no sign-in under way (`INV-2666`).
    @State private var staleSignIn = false
    @State private var linkGate = OrganisationLinkConfirmationGate()
    @State private var confirmingLink: LinkSheet?
    /// The link the person continued: sign-in opens with it once the confirmation sheet has gone.
    @State private var handedOff: OrganisationLink?

    enum Tab: Hashable {
        case conversations
        case matters
        case me
    }

    private struct LinkSheet: Identifiable {
        let id = UUID()
        let link: OrganisationLink
    }

    var body: some View {
        Group {
            if model.installations.isEmpty {
                ContentUnavailableView {
                    Label("Connect an Installation", systemImage: "qrcode.viewfinder")
                } description: {
                    Text("Sign in to an organisation's server, or scan a personal Mac's pairing QR code.")
                } actions: {
                    Button {
                        pairingMac = true
                    } label: {
                        Label("Pair a personal Mac", systemImage: "desktopcomputer")
                    }
                    Button(action: signIn) {
                        Label("Sign in to an organisation", systemImage: "building")
                    }
                }
            } else {
                tabs
            }
        }
        .sheet(isPresented: $pairingMac) {
            NavigationStack {
                PersonalMacPairingScreen(flow: model.personal) {
                    model.reload()
                }
            }
            .onDisappear { model.reload() }
        }
        .sheet(item: $signInSheet) { sheet in
            NavigationStack {
                OrganisationSignInScreen(flow: sheet.flow, pairing: sheet.pairing) {
                    model.reload()
                }
            }
            // A sheet's own: an alert of the view under a sheet is not shown while it is up,
            // and a stale callback can arrive while the sign-in is still on its address step.
            .staleSignInAlert($staleSignIn)
        }
        .sheet(item: $confirmingLink, onDismiss: {
            if let link = handedOff {
                handedOff = nil
                signInSheet = opening(link)
            }
        }) { sheet in
            NavigationStack {
                OrganisationLinkConfirmSheet(
                    link: sheet.link,
                    onCancel: {
                        linkGate.cancel(sheet.link)
                        confirmingLink = nil
                    },
                    onContinue: {
                        if let confirmed = linkGate.continueToSignIn(sheet.link) {
                            handedOff = confirmed
                        }
                        confirmingLink = nil
                    }
                )
                .onDisappear {
                    if handedOff == nil {
                        linkGate.cancel(sheet.link)
                    }
                }
            }
        }
        .onAppear {
            model.reload()
            pushDelegate.openNotification = { tap in await openPush(tap) }
            // A tapped banner's button is decided under the covering the tap arrived in (`INV-2283`).
            pushDelegate.coveringAtTap = { appLock.coverings }
        }
        // Loop ① on this phone (`INV-2701`): each answer is told from where it is made, and kept
        // where the taps on banners are.
        .task { model.answered = { pushDelegate.noteLoop(.answer, at: $0) } }
        .onDisappear { pushDelegate.openNotification = nil }
        // The Mac is paired, gone, or what waits on it was read: the tabs follow.
        .onChange(of: model.installations) { oldValue, newValue in
            for removed in oldValue where !newValue.contains(where: {
                $0.id == removed.id && $0.connId == removed.connId
            }) {
                Task { await pushDelegate.clearNotifications(connectionID: removed.connId) }
            }
        }
        .onChange(of: model.personal.phase) { _, _ in
            model.reload()
            Task { await updatePushConnections() }
        }
        .onChange(of: model.personal.needsYouCount) { _, _ in
            model.reload()
        }
        // With no sign-in sheet up, it is said from here.
        .staleSignInAlert(Binding(
            get: { staleSignIn && signInSheet == nil },
            set: { if !$0 { staleSignIn = false } }
        ))
        .onOpenURL { url in
            // `lumenbox://pair#server=…&code=…` and `lumenbox://org#server=…` are confirmed
            // once before sign-in opens with that server; `lumenbox://pair#hostPub=…` opens
            // personal Mac pairing, which asks on its own.
            // The sign-in's own address while no sign-in waits for its browser is what is left
            // of one that was given up: said, not ignored (`INV-2666`). While one waits, it is the
            // sign-in's own to take — and a sheet still open on the address step, or after a
            // failure, is not one waiting.
            let waiting = signInSheet?.flow.phase.waitsForCallback == true
            if SignInCallbackParser.arrival(of: url, signingIn: waiting) == .stale {
                staleSignIn = true
            }
            switch model.open(url) {
            case .organisation(let link):
                handedOff = nil
                linkGate.offer(link)
                confirmingLink = LinkSheet(link: link)
            case .personalMac(let link):
                pairingMac = true
                Task { await model.personal.scan(link) }
            case nil:
                break
            }
        }
        // Which sign-in each installation is in is noted first, before anything is awaited: a
        // banner delivered under the one before must not open under a new one (`INV-2687`).
        .task(id: model.installations.map { PushConnectionSyncIdentity($0) }) {
            pushDelegate.noteSessions(model.installations)
            await updatePushConnections()
        }
        // Resume pending decisions even when the user returns to a different tab.
        .background {
            if scenePhase == .active && appLock.state == .open {
                ForEach(model.needsYouSources) { source in
                    if !source.readOnly {
                        Color.clear
                            .id(ObjectIdentifier(source.flow))
                            .task(id: source.flow.queued > 0) {
                                await source.flow.retryWaiting(for: source.installation)
                            }
                    }
                }
            }
        }
        // The badge is what waits across every installation, while the app is open (`INV-2697`);
        // a push in the meantime could say only its own installation's share.
        .task(id: model.needsYouBox.count) { await model.syncBadge() }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // The app's own lock (`INV-2701`): asked for as it comes to the front from behind, and
            // covered — to be asked for on its return — as it leaves the front for the background.
            // In between is `.inactive` — the switcher's snapshot, Control Center, a prompt of the
            // app's own — which is not a leaving: the cover is up while it lasts
            // (`AppLockWindowKeeper`), and on coming back the app is uncovered without asking
            // again. To ask there would be to ask again after every answer, the system's prompt
            // making the app `.inactive` itself.
            if phase == .active {
                Task { await appLock.cameToFront(reason: AppLock.reason) }
                Task { await model.syncBadge() }
            } else if phase == .background {
                appLock.wentToBack()
            }
        }
        .alert(
            String(localized: "push_cleanup_title", table: "PushPreferences"),
            isPresented: Binding(
                get: { pushDelegate.cleanupWarningConnection != nil },
                set: { if !$0 { pushDelegate.cleanupWarningConnection = nil } }
            )
        ) {
            Button("OK", role: .cancel) { pushDelegate.cleanupWarningConnection = nil }
        } message: {
            Text(String(localized: "push_cleanup_message", table: "PushPreferences"))
        }
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            // The stack is the roster's own: it opens a conversation from the box, in place — and
            // one a tapped banner named.
            RosterScreen(opening: $conversationOpening) { entry in
                openMatters(on: entry)
            }
            .tabItem {
                Label("Conversations", systemImage: "bubble.left.and.bubble.right")
            }
            .tag(Tab.conversations)

            NavigationStack {
                MattersScreen(
                    segment: $matters,
                    locating: $locating,
                    openingTask: $taskOpening,
                    tasksShown: $tasksShown,
                    openConversation: { installationId, conversationId, itemId in
                        land(.conversation(installationId: installationId, conversationId: conversationId, itemId: itemId))
                    },
                    pushDelegate: pushDelegate
                )
            }
            .tabItem {
                Label("Matters", systemImage: "tray.2")
            }
            .tag(Tab.matters)

            NavigationStack {
                MeScreen(
                    pushDelegate: pushDelegate,
                    pairingMac: $pairingMac,
                    signIn: signIn,
                    signInAgain: signInAgain
                )
            }
            .tabItem {
                Label("Me", systemImage: "person.crop.circle")
            }
            .tag(Tab.me)
        }
        .onChange(of: tab) { _, tab in
            if tabTurnedForARoute {
                tabTurnedForARoute = false
                return
            }
            // Something waits: the tab opens on it, as on the Mac it is one step away.
            if tab == .matters, model.needsYouBox.isWaiting { matters = .needsYou }
        }
        .environment(\.openTaskConversation, openTaskConversation)
    }

    /// Where a task's page sends the conversation its task was asked in (`INV-2688`): to the
    /// conversation beside the roster, where there is room for both. Nil on a phone — there it is
    /// pushed on the page's own stack.
    private var openTaskConversation: (@MainActor (_ installationId: String, _ conversationId: String) -> Void)? {
        guard horizontalSizeClass == .regular else { return nil }
        return { installationId, conversationId in
            showConversation(installationId, conversationId: conversationId, itemId: nil)
        }
    }

    /// The box on the first screen was tapped: 事 opens on what waits, finding the item when one
    /// was named — in the installation it waits in, which becomes the one shown.
    private func openMatters(on entry: NeedsYouBox.Entry?) {
        if let entry {
            model.selectInstallation(entry.installationId)
            locating = NeedsYouLocate(installationId: entry.installationId, itemId: entry.item.id)
        }
        matters = .needsYou
        tab = .matters
    }

    /// A banner was tapped (`INV-2687`). The installation it names is looked up now, and what
    /// waits there is read now: where the tap goes follows from that (`PushNotificationRouting`),
    /// not from anything the banner remembers.
    private func openPush(_ tap: PushNotificationTap) async {
        let store = model.store
        guard store.reloadConnectionsFromDisk(),
              let connection = store.connection(byConnId: tap.reference.connId) else { return }
        // Removed, or signed in again since the banner was delivered: nothing opens, and nothing
        // is asked of the installation.
        guard pushDelegate.sessions.isOfCurrentSession(connection, deliveredAt: tap.deliveredAt) else { return }
        latestTap += 1
        let generation = latestTap
        // A work that ended goes to the board, and a fallback banner — naming no item — to what
        // waits: neither is decided by a reading.
        if tap.reference.isWork || tap.reference.itemId == nil {
            land(decided(tap, connection: connection, inbox: .unreadable))
            return
        }
        let read = Task { await route(tap, for: connection) }
        // Where the item is takes a reading. Where nothing answers in a moment, what waits is
        // opened meanwhile — it says itself what went wrong — and the tap is followed from there.
        let meanwhile = Task { @MainActor in
            _ = try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled, generation == latestTap {
                land(.needsYou(installationId: connection.id, itemId: nil, gone: false))
            }
        }
        let destination = await read.value
        meanwhile.cancel()
        // A later tap came while this one was being read: where the app lands is that one's to say.
        guard generation == latestTap else { return }
        land(destination)
        // A button under the banner (`INV-2283`): what it comes to is decided from the list just
        // read, with the item on screen — and, where the app's own lock is on, once it is open.
        if let action = tap.action {
            await act(action, itemId: tap.reference.itemId, covering: tap.covering, on: connection)
        }
    }

    /// What a button under the banner came to (`NeedsYouQuickAction.decision(on:)`): allowed for
    /// this one call, or refused — or nothing, where the item no longer offers it, and then the
    /// person is simply brought to it. It is the app's own way of answering an approval that is
    /// asked (`InboxFlow`), so what could not go through is said on the item, and kept to go.
    /// - Parameter covering: the lock's coverings as the tap arrived (`PushNotificationTap.covering`).
    private func act(
        _ action: NeedsYouQuickAction,
        itemId: String?,
        covering: Int,
        on connection: InstallationConnection
    ) async {
        guard let itemId else { return }
        let flow = model.inbox(for: connection)
        await whenTheAppIsUnlocked(tappedUnder: covering) {
            // Only a list read now is decided on: what was kept from before says nothing of what
            // the item offers now, and where it could not be read the item is only opened.
            guard case .ready = flow.phase, let item = flow.items.first(where: { $0.id == itemId }) else { return }
            switch action.decision(on: item) {
            case .allowOnce:
                await flow.allow(item, scope: .once, prompt: String(localized: "Allow this action"))
            case .deny:
                await flow.deny(item, reason: nil)
            case .open:
                break
            }
        }
    }

    /// Runs `decide` once the app's own lock is open — at once where it is off — and not at all
    /// where the person left it covered since the tap: the prompt dismissed, or the app gone from
    /// the front (`AppLock.waiting(since:)`). The covering is the tap's own, from before anything
    /// was read: one dismissed while the list was being read drops the tap all the same.
    private func whenTheAppIsUnlocked(tappedUnder covering: Int, _ decide: @escaping @MainActor () async -> Void) async {
        while appLock.waiting(since: covering) == .waits {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                withObservationTracking {
                    _ = appLock.state
                    _ = appLock.enabled
                } onChange: {
                    continuation.resume()
                }
            }
        }
        guard appLock.waiting(since: covering) == .go else { return }
        await decide()
    }

    /// The tap's route: the installation's inbox read now, and its conversations when the item's
    /// answer goes into one — they may not be read yet, on a tap that launched the app.
    private func route(_ tap: PushNotificationTap, for connection: InstallationConnection) async -> PushNotificationRoute {
        let flow = model.inbox(for: connection)
        await flow.load()
        let inbox: InboxReading = if case .ready = flow.phase { .read(flow.items) } else { .unreadable }
        let list = model.conversations(for: connection)
        if let item = tap.reference.itemId.flatMap({ inbox.item($0) }),
           item.conversationId != nil || item.agentId != nil {
            await list.load()
        }
        return decided(tap, connection: connection, inbox: inbox, conversations: list.conversations)
    }

    private func decided(
        _ tap: PushNotificationTap,
        connection: InstallationConnection,
        inbox: InboxReading,
        conversations: [Conversation] = []
    ) -> PushNotificationRoute {
        PushNotificationRouting.route(
            tap.reference,
            connection: connection,
            deliveredAt: tap.deliveredAt,
            sessions: pushDelegate.sessions,
            conversations: conversations,
            inbox: inbox
        )
    }

    private func land(_ route: PushNotificationRoute) {
        // A task an earlier tap opened is not left on top of where this one goes.
        taskOpening = nil
        switch route {
        case .nowhere:
            break
        case .board(let installationId):
            model.selectInstallation(installationId)
            // A work that ended: the board, whatever the person last looked at.
            tasksShown = .board
            turnToMatters(.tasks)
        case .task(let installationId, let workId):
            model.selectInstallation(installationId)
            taskOpening = TaskRoute(installationId: installationId, workId: workId)
            tasksShown = .list
            turnToMatters(.tasks)
        case .conversation(let installationId, let conversationId, let itemId):
            showConversation(installationId, conversationId: conversationId, itemId: itemId)
        case .needsYou(let installationId, let itemId, let gone):
            model.selectInstallation(installationId)
            locating = NeedsYouLocate(installationId: installationId, itemId: itemId, gone: gone)
            turnToMatters(.needsYou)
        }
    }

    /// A conversation lands on the first screen (`INV-2688`): the installation it is in becomes
    /// the one shown, and it is shown there — beside the roster where there is room for both, else
    /// pushed on the roster's stack; its dock finds and opens the item when one was named.
    private func showConversation(_ installationId: String, conversationId: String, itemId: String?) {
        model.selectInstallation(installationId)
        conversationOpening = ConversationRoute(conversationId: conversationId, locate: itemId)
        tab = .conversations
    }

    /// 事 opens on the segment a tapped banner goes to — which may be the tasks, with something
    /// waiting elsewhere in the installation.
    private func turnToMatters(_ segment: MattersScreen.Segment) {
        if tab != .matters {
            tabTurnedForARoute = true
            tab = .matters
        }
        matters = segment
    }

    private func signIn() {
        signInSheet = SignInSheet(flow: model.makeFlow())
    }

    /// An organisation already on this phone whose sign-in ran out (`INV-2701`): signed in to
    /// again, with its address; the installation keeps its place on the phone.
    private func signInAgain(_ address: String) {
        signInSheet = SignInSheet(flow: model.makeFlow(initialAddress: address))
    }

    private func updatePushConnections() async {
        var transports: [String: any APITransport] = [:]
        for connection in model.installations {
            switch connection.kind {
            case .personalMac:
                if let transport = try? await model.personal.transport() {
                    transports[connection.id] = transport
                }
            case .organisation:
                transports[connection.id] = DeviceAuthenticatedTransport(session: model.session(for: connection))
            }
        }
        await pushDelegate.updateConnections(model.installations, store: model.store, transports: transports)
    }

    /// Sign-in as a confirmed link opens it: the server pre-filled, and the code to redeem if the
    /// link carries one. Nothing is contacted until the sign-in screen runs with it.
    private func opening(_ link: OrganisationLink) -> SignInSheet {
        var sheet = SignInSheet(flow: model.makeFlow(initialAddress: link.serverOrigin.absoluteString))
        if case .pairing(let offer) = link { sheet.pairing = offer }
        return sheet
    }
}

/// One-shot confirmation for an organisation link the app was opened with (`INV-2615`,
/// `INV-2662`): the server it names, and that continuing opens organisation sign-in there — with
/// the address pre-filled, or with the code the link carries. Nothing is contacted before that.
private struct OrganisationLinkConfirmSheet: View {
    let link: OrganisationLink
    let onCancel: () -> Void
    let onContinue: () -> Void

    var body: some View {
        Form {
            Section {
                Text(link.serverOrigin.absoluteString)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                explanation
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Organisation's server")
            }
            Section {
                Button("Continue to sign in", action: onContinue)
                Button("Cancel", role: .cancel, action: onCancel)
            }
        }
        .navigationTitle("Confirm organisation server")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: onCancel)
            }
        }
    }

    @ViewBuilder
    private var explanation: some View {
        switch link {
        case .discovery:
            Text("This QR code carries only a server address and grants no access on its own. Continue to open organisation sign-in with this address pre-filled.")
        case .pairing:
            Text("This QR code carries a server address and a pairing code. Continue to open organisation sign-in at this server and sign in with the code. It grants no membership on its own.")
        }
    }
}

/// "Sign-in request expired" (`INV-2666`): a sign-in's callback came back with no sign-in waiting
/// for it. Said from wherever the person is — the list, or the sign-in sheet still open.
struct StaleSignInAlert: ViewModifier {
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.alert("Sign-in request expired", isPresented: $isPresented) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("That sign-in is no longer under way. Please sign in again from the list of installations.")
        }
    }
}

extension View {
    func staleSignInAlert(_ isPresented: Binding<Bool>) -> some View {
        modifier(StaleSignInAlert(isPresented: isPresented))
    }
}
