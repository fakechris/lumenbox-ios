import LumenBoxHealth
import LumenBoxAuth
import LumenBoxContract
import LumenBoxPush
import LumenBoxStorage
import LumenBoxTransport
import SwiftUI

@main
struct LumenBoxApp: App {
    @UIApplicationDelegateAdaptor(PushNotificationDelegate.self) private var pushDelegate
    @State private var model: AppModel?
    /// The app's own lock (`INV-2701`).
    @State private var appLock: AppLock
    @AppStorage(Appearance.schemeKey) private var scheme = Appearance.Scheme.system.rawValue
    @AppStorage(Appearance.textSizeKey) private var textSize = Appearance.TextSize.standard.rawValue

    init() {
        let health = LaunchHealth.shared
        _ = LaunchHealth.journeys
        let model: AppModel?
        if health.safeMode {
            model = nil
        } else {
            model = Self.openModel()
        }
        let appLock = AppLock.system()
        _model = State(initialValue: model)
        _appLock = State(initialValue: appLock)
        AppRuntime.model = model
        AppRuntime.appLock = appLock
    }

    private static func openModel() -> AppModel? {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        let isFixture = arguments.contains(PushNotificationFixture.launchArgument)
        #if targetEnvironment(simulator)
        if arguments.contains("--simulate-storage-failure") { return nil }
        if let mode = CoreUIFixture.mode { return try? CoreUIFixture.model(for: mode) }
        #endif
        if isFixture { return nil }
        #endif
        return try? AppModel()
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains(PushNotificationFixture.launchArgument) {
                PushNotificationFixture(pushDelegate: pushDelegate)
            } else {
                root
            }
            #else
            root
            #endif
        }
    }

    @State private var retryFailed = false

    @ViewBuilder private var root: some View {
        Group {
            if model != nil {
                tabs.onAppear {
                    let resumed = LaunchHealth.shared.recovering
                    LaunchHealth.shared.ready()
                    if resumed { pushDelegate.startNotifications() }
                }
            } else if LaunchHealth.shared.safeMode {
                ContentUnavailableView {
                    Label("Safe mode", systemImage: "shield")
                } description: {
                    Text("Two launches did not finish. Storage and connections are paused. Free up space if needed, then try again.")
                } actions: {
                    Button("Try normal launch") {
                        model = Self.openModel()
                        AppRuntime.model = model
                        retryFailed = model == nil
                        if retryFailed { LaunchHealth.shared.failed() }
                    }
                    if retryFailed { Text("Storage still unavailable. Check free space and retry.") }
                    HealthButton()
                }
            } else {
                unavailableStorage.onAppear { LaunchHealth.shared.failed() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in
            LaunchHealth.shared.terminating()
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)) { _ in
            LaunchHealth.shared.policyChanged()
            LaunchHealth.journeys.policyChanged()
        }
        .onReceive(NotificationCenter.default.publisher(for: Journeys.changed).receive(on: RunLoop.main)) { _ in
            LaunchHealth.journeys.reconcile()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            LaunchHealth.shared.policyChanged()
            LaunchHealth.journeys.reconcile(foreground: true)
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
    @State private var unavailableCompletionInstallation: String?
    /// The tab was turned to 事 for a tapped banner to land: its own rule — what waits, when it is
    /// turned to — does not apply to that turn.
    @State private var tabTurnedForARoute = false
    /// The last banner tapped. A tap whose item takes a reading is still under way when a later
    /// one lands; where the app ends up is the latest tap's to say.
    @State private var latestTap = 0
    @State private var signInSheet: SignInSheet?
    /// The sign-in of the sheet that is up, still at hand as the sheet goes.
    @State private var presentedSignIn: OrganisationSignInFlow?
    /// The scanner, and whatever a code leads to (`ScanFlow`).
    @State private var scanning: ScanSheet?
    /// A link the app was opened with while a sign-in was on screen: scanned once that has gone.
    @State private var linkToScan: String?
    /// How often a scan or a sign-in went through: each time the first screen shows its list.
    @State private var homecoming = 0
    /// A sign-in's callback arrived with no sign-in under way (`INV-2666`).
    @State private var staleSignIn = false

    enum Tab: Hashable {
        case conversations
        case matters
        case me
    }

    var body: some View {
        presenting
        .onAppear {
            model.reload()
            pushDelegate.openNotification = { tap in await openPush(tap) }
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
        .background {
            ForEach(model.macFlows, id: \.session.connectionId) { mac in
                Color.clear
                    .onChange(of: mac.phase) { _, phase in
                        model.reload()
                        Task { await updatePushConnections() }
                        if case .online = phase,
                           let connection = model.store.connection(byId: mac.session.connectionId) {
                            Task { await model.sendShares() }
                            Task { await model.inbox(for: connection).load() }
                        }
                    }
                    .onChange(of: mac.needsYouCount) { _, _ in model.reload() }
            }
        }
        // With no sign-in sheet up, it is said from here.
        .staleSignInAlert(Binding(
            get: { staleSignIn && signInSheet == nil && scanning == nil },
            set: { if !$0 { staleSignIn = false } }
        ))
        .onOpenURL(perform: opened)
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
                // An Admin may have let the person in while the app was away.
                Task { await model.checkJoining() }
                // What the share sheet put in while the app was not in front goes now, each
                // installation in its own queue's order.
                Task { await model.sendShares() }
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
        .alert(
            L10n.format("You can use %@ now", model.joining?.server.map { OrganisationInstallation.connection(for: $0).displayName } ?? ""),
            isPresented: letIn
        ) {
            Button("Switch to it") {
                if let id = model.joining?.signedInTo { arrived(.organisation(installationId: id)) }
            }
            Button("Not now", role: .cancel) {
                if let id = model.joining?.signedInTo { model.joined(id) }
                model.reload()
            }
        } message: {
            Text("An admin approved your request.")
        }
        // The shares the sheet put in were sent as the app came to the front (`INV-3048`): what
        // became of them is said here, once.
        .alert(
            model.sharesCame.map(ShareReportCopy.title) ?? "",
            isPresented: Binding(
                get: { model.sharesCame != nil },
                set: { if !$0 { model.sharesCame = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.sharesCame.map(ShareReportCopy.message) ?? "")
        }
    }

    /// Let in while another account was being used: it is added to the list, and the person is asked
    /// before anything they were doing is left.
    private var letIn: Binding<Bool> {
        Binding(
            get: { !model.installations.isEmpty && signInSheet == nil && scanning == nil && model.joining?.signedInTo != nil },
            set: { _ in }
        )
    }

    /// The first page or the tabs, with what is presented over either: the scanner, and signing in at
    /// an address.
    private var presenting: some View {
        Group {
            if model.installations.isEmpty, let joining = model.joining, signInSheet?.flow !== joining {
                // Nothing else is on this phone yet: the wait is what it opens on.
                NavigationStack {
                    OrganisationSignInScreen(flow: joining, closes: false, cancel: { model.keepWaiting(joining) }) {
                        guard let id = joining.signedInTo else { return }
                        // Another sign-in is open over the wait: it goes on, and once it is closed
                        // the person is asked whether to switch.
                        if scanning != nil || signInSheet != nil {
                            model.reload()
                        } else {
                            arrived(.organisation(installationId: id))
                        }
                    }
                }
            } else if model.installations.isEmpty {
                firstOpen
            } else {
                tabs
            }
        }
        .fullScreenCover(item: $scanning, onDismiss: model.finishPairing) { sheet in
            ScanScreen(flow: sheet.flow) { closeScan(sheet) }
                .onChange(of: sheet.flow.phase) { _, phase in
                    guard case .arrived(let arrival) = phase else { return }
                    arrived(arrival)
                }
                .staleSignInAlert($staleSignIn)
        }
        .sheet(item: $signInSheet, onDismiss: {
            model.keepWaiting(presentedSignIn)
            presentedSignIn = nil
            guard let link = linkToScan else { return }
            linkToScan = nil
            scan(link)
        }) { sheet in
            NavigationStack {
                OrganisationSignInScreen(flow: sheet.flow, cancel: { signInSheet = nil }) {
                    if case .signedIn(let id, _) = sheet.flow.phase { arrived(.organisation(installationId: id)) }
                }
            }
            // A sheet's own: an alert of the view under a sheet is not shown while it is up,
            // and a stale callback can arrive while the sign-in is still on its address step.
            .staleSignInAlert($staleSignIn)
        }
    }

    /// Nothing on this phone yet: one way in, which takes whatever code there is to scan.
    private var firstOpen: some View {
        ContentUnavailableView {
            Label("LumenBox", systemImage: "qrcode.viewfinder")
        } description: {
            Text("Open LumenBox on your computer, choose the QR code icon, then scan the code it shows.")
        } actions: {
            Button { scan() } label: {
                Label("Scan to sign in", systemImage: "qrcode.viewfinder")
                    .frame(maxWidth: 280)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .accessibilityIdentifier("first.scan")
            Button(action: signIn) { Text("Use an organisation's address") }
                .padding(.vertical, 8)
            HealthButton()
                .font(.footnote)
        }
    }

    private var tabs: some View {
        TabView(selection: $tab) {
            // The stack is the roster's own: it opens a conversation from the box, in place — and
            // one a tapped banner named.
            RosterScreen(scan: { scan() }, signIn: signIn, homecoming: homecoming, opening: $conversationOpening) { entry in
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
                    unavailableCompletionInstallation: $unavailableCompletionInstallation,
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
                    scan: { scan() },
                    signIn: signIn,
                    signInAgain: signInAgain,
                    openWait: present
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
        .environment(\.signInAgain, signInAgain)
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
        if tap.reference.isWork {
            let destination = decided(tap, connection: connection, inbox: .unreadable)
            if case .completedTask(let installationId, let workId) = destination {
                let work = await model.board(for: connection).refresh(workId)
                guard generation == latestTap,
                      store.isCurrentInstallation(connection),
                      pushDelegate.sessions.isOfCurrentSession(connection, deliveredAt: tap.deliveredAt) else { return }
                land(PushNotificationRouting.completionDestination(installationId: installationId, work: work))
            } else {
                land(destination)
            }
            return
        }
        if tap.reference.itemId == nil {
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
        // The page of a wait gives way; the wait itself goes on.
        if signInSheet?.flow.wait != nil { signInSheet = nil }
        if let sheet = scanning, sheet.flow.signIn?.wait != nil { closeScan(sheet) }
        // A task an earlier tap opened is not left on top of where this one goes.
        taskOpening = nil
        unavailableCompletionInstallation = nil
        switch route {
        case .nowhere, .completedTask:
            break
        case .board(let installationId):
            model.selectInstallation(installationId)
            unavailableCompletionInstallation = installationId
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
        present(model.makeFlow())
    }

    private func present(_ flow: OrganisationSignInFlow) {
        presentedSignIn = flow
        signInSheet = SignInSheet(flow: flow)
    }

    /// An organisation already on this phone whose sign-in ran out (`INV-2701`): signed in to
    /// again, with its address; the installation keeps its place on the phone.
    private func signInAgain(_ address: String) {
        present(model.makeFlow(initialAddress: address))
    }

    private func updatePushConnections() async {
        #if DEBUG && targetEnvironment(simulator)
        if CoreUIFixture.mode != nil { return }
        #endif
        var transports: [String: any APITransport] = [:]
        for connection in model.installations {
            switch connection.kind {
            case .personalMac:
                if let transport = try? await model.personal(connection.id).transport() {
                    transports[connection.id] = transport
                }
            case .organisation:
                transports[connection.id] = DeviceAuthenticatedTransport(session: model.session(for: connection))
            }
        }
        await pushDelegate.updateConnections(model.installations, store: model.store, transports: transports)
    }

    private func opened(_ url: URL) {
        // The system's camera read one of LumenBox's codes: it goes where the app's own scanner
        // would send it, to the one page that confirms it.
        // The sign-in's own address while no sign-in waits for its browser is what is left
        // of one that was given up: said, not ignored (`INV-2666`). While one waits, it is the
        // sign-in's own to take — and a sheet still open on the address step, or after a
        // failure, is not one waiting.
        let waiting = signInSheet?.flow.phase.waitsForCallback == true
            || scanning?.flow.signIn?.phase.waitsForCallback == true
        if SignInCallbackParser.arrival(of: url, signingIn: waiting) == .stale {
            staleSignIn = true
        }
        if InstallationLinkRoute.isScanned(url) { scan(url.absoluteString) }
    }

    /// Opens the scanner, or what a link names as if it had been scanned.
    private func scan(_ link: String? = nil) {
        if let sheet = scanning {
            if let link { sheet.flow.open(link) }
            return
        }
        if let sheet = signInSheet {
            // One thing is presented at a time. A sign-in under way is not cut off by a link.
            guard !sheet.flow.isBusy else { return }
            linkToScan = link
            signInSheet = nil
            return
        }
        let sheet = ScanSheet(flow: model.makeScan())
        if let link { sheet.flow.open(link) }
        scanning = sheet
    }

    private func closeScan(_ sheet: ScanSheet) {
        model.keepWaiting(sheet.flow.signIn)
        sheet.flow.close()
        if scanning?.id == sheet.id { scanning = nil }
    }

    /// Signed in, or paired: straight to the home screen, at what was added.
    private func arrived(_ arrival: ScanFlow.Arrival) {
        switch arrival {
        case .organisation(let id):
            model.joined(id)
            model.reload()
            model.selectInstallation(id)
        case .personalMac:
            model.finishPairing()
        }
        homecoming += 1
        tab = .conversations
        scanning = nil
        signInSheet = nil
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
            Text("That sign-in is no longer under way. Sign in again.")
        }
    }
}

extension View {
    func staleSignInAlert(_ isPresented: Binding<Bool>) -> some View {
        modifier(StaleSignInAlert(isPresented: isPresented))
    }
}

/// Opens organisation sign-in again for a given server address (`INV-2699`), so a dock card or
/// `Needs you` failure state can recover directly without navigating away to 我.
private struct SignInAgainKey: EnvironmentKey {
    static let defaultValue: (@MainActor (_ address: String) -> Void)? = nil
}

extension EnvironmentValues {
    var signInAgain: (@MainActor (_ address: String) -> Void)? {
        get { self[SignInAgainKey.self] }
        set { self[SignInAgainKey.self] = newValue }
    }
}
