import AuthenticationServices
import Foundation
import LumenBoxAuth
import LumenBoxContract
import LumenBoxDesktop
import LumenBoxRelay
import LumenBoxSecurity
import LumenBoxStorage
import LumenBoxTransport
import Network
import Observation
import UIKit
import UserNotifications

/// What the app keeps between its screens: the installations on this phone, each organisation's
/// device credential, and the personal Mac. One is made when the app starts and handed to the
/// views as the environment.
@MainActor
@Observable
final class AppModel {
    static let groupIdentifier = "group.com.lumenopen.lumenbox"
    private static let chosenInstallationKey = "chosen-installation"

    let store: InstallationStore
    let keychain: SystemKeychainStore
    private let container: URL
    private let webAuth: any WebAuthPresenter
    // The flows and sessions below are lookups, not state: a screen never shows them changing,
    // and the first screen asks for flows of every installation while it is drawn (`INV-2697`),
    // so they are kept out of what the screens observe.
    @ObservationIgnored private var sessions: [String: DeviceSession] = [:]
    /// What waits in each installation, and the answers: one per installation, kept.
    @ObservationIgnored private var inboxes: [String: InboxFlow] = [:]
    /// Each installation's conversations, and its board: kept the same way (`INV-2247`).
    @ObservationIgnored private var conversationLists: [String: ConversationsFlow] = [:]
    @ObservationIgnored private var boards: [String: BoardFlow] = [:]
    /// Each installation's agents and what each is doing, kept the same way (`INV-2697`).
    @ObservationIgnored private var rosters: [String: RosterFlow] = [:]
    /// Who is signed in to each installation, kept the same way (`INV-2995`).
    @ObservationIgnored private var identities: [String: IdentityFlow] = [:]
    /// Each installation's list of what waits as read with a filter, and what became of what
    /// waited there, kept the same way (`INV-2997`).
    @ObservationIgnored private var inboxFilters: [String: InboxFilteredFlow] = [:]
    @ObservationIgnored private var receipts: [String: InboxReceiptsFlow] = [:]
    /// Each installation's boxes, and the way to pause or resume its agents, kept the same way
    /// (`INV-2997`).
    @ObservationIgnored private var boxLists: [String: BoxesFlow] = [:]
    @ObservationIgnored private var agentControls: [String: AgentControlFlow] = [:]
    @ObservationIgnored private var pushLogs: [String: PushDiagnosticsFlow] = [:]
    /// Each installation's automations and their windows, kept the same way (`INV-2996`).
    @ObservationIgnored private var automationLists: [String: AutomationsFlow] = [:]
    /// What came for one automation, by installation, agent and routine, kept the same way.
    @ObservationIgnored private var automationLedgers: [String: AutomationEventsFlow] = [:]
    /// The two digits asked for on a phone with no screen lock, on the way to a proof for a personal
    /// Mac (`StepUpChallengePrompt`).
    private let stepUpChallenge = StepUpChallengePrompt()
    /// The device's step-up key, and how it is unlocked (`INV-2287`, `INV-2589`): biometry, then the
    /// system passcode, then — for a personal Mac on a phone with no screen lock — two digits typed.
    /// One key for every installation; each sign-in registers it, and each high-risk answer is signed
    /// with it (`inbox(for:)`).
    private let stepUpCoordinator: StepUpAuthPolicyCoordinator
    /// Sessions that ended with something still to destroy.
    @ObservationIgnored private var unfinished: [String: DeviceSession] = [:]
    @ObservationIgnored private var watchers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private let networkMonitor = NWPathMonitor()
    /// The installations on this phone, as the screens show them: one leaves the list when its
    /// session ends, which is how every screen learns of it.
    private(set) var installations: [InstallationConnection] = []
    /// The installation chosen last, while it is on this phone (`INV-2697`); kept between launches.
    private(set) var chosenInstallationId: String? = UserDefaults.standard.string(forKey: AppModel.chosenInstallationKey)
    @ObservationIgnored private var macs: [String: PersonalMacFlow] = [:]
    @ObservationIgnored private var pendingMac: PersonalMacFlow?
    /// What the person was writing in each conversation, kept while they are elsewhere — by
    /// installation and conversation, so one never shows in another (`ConversationDrafts`, `INV-2666`).
    let drafts = ConversationDrafts()
    /// The sign-in that waits for an Admin, from when it was asked for until the person is in, gives it
    /// up, or is told it is over — over launches too (`JoinWaitStore`).
    private(set) var joining: OrganisationSignInFlow?

#if DEBUG && targetEnvironment(simulator)
    @ObservationIgnored var coreUITransports: [String: CoreUITransport] = [:]
    /// Answers as any organisation's server before the sign-in, for the scanner's UI tests.
    @ObservationIgnored var coreUISignIn: (any APITransport)?
#endif

    /// - Parameters:
    ///   - container: the App Group the app and its notification extension share; the refresh
    ///     lock and the installations' caches live there.
    init(
        container: URL? = nil,
        keychain: SystemKeychainStore = SystemKeychainStore(),
        webAuth: (any WebAuthPresenter)? = nil
    ) throws {
        // Locals until every property has its value: a computed property of `self` (`lockFileURL`)
        // cannot be read before then.
        let container = container
            ?? FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.groupIdentifier)
            ?? URL.applicationSupportDirectory
        self.container = container
        self.keychain = keychain
        self.webAuth = webAuth ?? ASWebAuthenticationSessionPresenter { Self.keyWindow }
        let coordinator = StepUpAuthPolicyCoordinator(
            keyStore: UserPresenceStepUpKeyProvider(keychain: keychain),
            authEvaluator: SystemLocalAuthGateEvaluator(),
            explicitPrompter: stepUpChallenge
        )
        stepUpCoordinator = coordinator
        store = try InstallationStore(
            keychain: keychain,
            rootDirectory: container.appendingPathComponent("installations", isDirectory: true)
        )
        // Re-probe Bonjour and Tailscale direct paths whenever network reachability changes
        // (for example, returning to Wi-Fi or enabling Tailscale while on a relay session).
        networkMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in
                guard let self else { return }
                for flow in self.macs.values { await flow.session.triggerDirectUpgrade() }
            }
        }
        networkMonitor.start(queue: DispatchQueue(label: "com.lumenopen.lumenbox.network-path"))
        reload()
        if let wait = joinWaits.load() { joining = makeFlow(resuming: wait) }
    }

    private var joinWaits: JoinWaitStore { JoinWaitStore(keychain: keychain) }

    /// A sign-in page was closed. One that waits for an Admin goes on waiting here; one that was the
    /// wait, and is no longer, is let go.
    func keepWaiting(_ flow: OrganisationSignInFlow?) {
        guard let flow else { return }
        if flow.wait != nil { joining = flow } else if joining === flow { joining = nil }
    }

    /// Asks about the wait with no page of it open, as the app comes to the front. Not while this phone is
    /// signed in to the same organisation as somebody else: the sign-in would take that account's place
    /// with nobody asked. The waiting page, once opened, does.
    func checkJoining() async {
        guard let joining, let wait = joining.wait, !installations.contains(where: { $0.id == wait.installationId }) else { return }
        await joining.checkWithAdmins()
    }

    /// Signed in to an account: a wait for the same one is over, however it was signed in to.
    func joined(_ installationId: String) {
        if joining?.wait?.installationId == installationId || joining?.signedInTo == installationId { joining = nil }
    }

    private func makeMac(id: String) -> PersonalMacFlow {
        PersonalMacFlow(
            session: PersonalRelaySession(
                store: store, keychain: keychain, connectionId: id,
                connector: WebSocketRelayConnector(lanDiscovery: NWBrowsingLanDiscovery()),
                lockFileURL: lockFileURL
            ),
            store: store, deviceName: UIDevice.current.name,
            stepUp: Self.stepUpRegistration(signer: stepUpCoordinator),
            macDisplayName: String(localized: "Personal Mac")
        )
    }

    var pairingFlow: PersonalMacFlow {
        if let pendingMac { return pendingMac }
        let flow = makeMac(id: "personal-mac-" + UUID().uuidString)
        pendingMac = flow
        return flow
    }

    func finishPairing() {
        guard let flow = pendingMac else { return }
        let id = flow.session.connectionId
        pendingMac = nil
        guard store.connection(byId: id) != nil else { return }
        macs[id] = flow
        reload()
        selectInstallation(id)
    }

    func personal(_ id: String) -> PersonalMacFlow {
        if let flow = macs[id] { return flow }
        if let pendingMac, pendingMac.session.connectionId == id { return pendingMac }
        let flow = makeMac(id: id)
        if store.connection(byId: id)?.kind == .personalMac {
            macs[id] = flow
#if DEBUG && targetEnvironment(simulator)
            if CoreUIFixture.mode != nil { return flow }
#endif
            Task { await flow.start() }
        }
        return flow
    }

    var macFlows: [PersonalMacFlow] {
        installations.filter { $0.kind == .personalMac }.map { personal($0.id) }
    }

    /// The window the sign-in browser is shown from.
    private static var keyWindow: ASPresentationAnchor {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow } ?? ASPresentationAnchor()
    }

    private var lockFileURL: URL {
        container.appendingPathComponent("device-refresh.lock")
    }

    /// Reaches an organisation's `/api/v1` over HTTPS, with the system's trust (an organisation's
    /// own root certificate installed by MDM is trusted the same way).
    private func transport(for connection: InstallationConnection) -> any APITransport {
#if DEBUG && targetEnvironment(simulator)
        if let server = coreUISignIn { return server }
#endif
        let origin = URL(string: connection.serverOriginOrRelayURL) ?? URL(string: "https://unreachable.invalid")!
        return DirectHTTPSTransport(
            baseURL: origin,
            connectionId: connection.id,
            store: store,
            installation: connection
        )
    }

    // MARK: - Installations

    func reload() {
        installations = store.topLevelNeedsYouProjection().compactMap { store.connection(byId: $0.installationId) }
        for installation in installations where installation.kind == .personalMac {
            _ = personal(installation.id)
        }
        for id in macs.keys where store.connection(byId: id) == nil {
            macs.removeValue(forKey: id)?.stop()
            forgetFlows(id)
        }
        if let currentInstallation { selectInstallation(currentInstallation.id) }
        // Whoever is gone from the list takes its drafts along, whatever way it went — signed out
        // of, forgotten, removed from the Mac, its access removed (`ConversationDrafts`, `INV-2666`).
        drafts.keepOnly(installations.map(\.id))
        retryUnfinishedWipes()
    }

    /// For what refused to be destroyed when a session ended, as a Keychain does on a phone that
    /// has not been unlocked since it restarted. Tried again whenever the list is read.
    private func retryUnfinishedWipes() {
        for (id, session) in unfinished {
            Task {
                if await session.retryWipe(), unfinished[id] === session { unfinished[id] = nil }
            }
        }
    }

    /// The device credential of one installation, the same for everyone who asks.
    func session(for connection: InstallationConnection) -> DeviceSession {
        if let session = sessions[connection.id],
           session.installationSessionID == connection.installationSessionID { return session }
        if sessions[connection.id] != nil { forgetFlows(connection.id) }
        let session = DeviceSession(
            connectionId: connection.id,
            transport: transport(for: connection),
            keychain: keychain,
            store: store,
            lockFileURL: lockFileURL,
            installation: connection
        )
        sessions[connection.id] = session
        watchers[connection.id] = Task {
            await session.restore()
            // The one reader of the session's events. `401 access-removed`, the device removed, or
            // the person signed out: the installation leaves the list and the screens follow.
            let events = await session.events()
            for await event in events {
                if case .ended(_, wipeComplete: false) = event {
                    unfinished[connection.id] = session
                }
                guard sessions[connection.id] === session else { continue }
                sessions[connection.id] = nil
                forgetFlows(connection.id)
                watchers[connection.id] = nil
                reload()
            }
        }
        return session
    }

    /// What waits in one installation, and the person's answers from here (`InboxFlow`). The step-up
    /// key is the one every sign-in on this phone registered (`stepUpCoordinator`), unlocked by
    /// biometry or the system passcode — or, for a personal Mac on a phone with no screen lock, by
    /// two digits typed, where an organisation's server asks for a screen lock instead; the device id
    /// is the credential's, which is the first line of every step-up text.
    func inbox(for connection: InstallationConnection) -> InboxFlow {
        // Keyed by the pairing too (`connId` changes with every pairing), so a Mac paired over
        // another never answers with the one before it — whichever way the old one was forgotten.
        let key = Self.inboxKey(connection)
        if let flow = inboxes[key] { return flow }
        forgetStaleFlows(for: connection, keeping: key)
        let signer: any StepUpSigning = connection.kind == .personalMac
            ? PolicyBoundStepUpSigning(coordinator: stepUpCoordinator, policy: .personalDefault)
            : stepUpCoordinator
        let flow: InboxFlow
#if DEBUG && targetEnvironment(simulator)
        if let coreUITransport = coreUITransports[connection.id] {
            let fixtureInbox = InboxFlow(
                connectionId: connection.id, store: store, transportProvider: { coreUITransport },
                deviceId: { "studio-device" }, signer: signer
            )
            return remember(fixtureInbox, for: connection, key: key)
        }
#endif
        if connection.kind == .personalMac {
            flow = InboxFlow(
                connectionId: connection.id,
                store: store,
                transportProvider: { @MainActor in try await self.personal(connection.id).transport() },
                deviceId: { @MainActor in await self.personal(connection.id).session.deviceId },
                signer: signer
            )
        } else {
            let session = self.session(for: connection)
            flow = InboxFlow(
                connectionId: connection.id,
                store: store,
                transportProvider: { DeviceAuthenticatedTransport(session: session) },
                deviceId: {
                    let state = await session.state
                    if case .signedIn(let deviceId, _) = state { return deviceId }
                    return nil
                },
                signer: signer
            )
        }
        return remember(flow, for: connection, key: key)
    }

    private func remember(_ flow: InboxFlow, for connection: InstallationConnection, key: String) -> InboxFlow {
        // The number what waits here comes to is the list of installations' too, from wherever the
        // list was read (`INV-2664`).
        let connectionId = connection.id
        flow.onCountChange = { [weak self] count in self?.needsYouCountChanged(connectionId, count) }
        flow.onAnswered = { [weak self] at in self?.answered?(at) }
        // Every inbox made here is counted across installations (`needsYouBox`), so it is read whole.
        flow.readsBehindFirstPage = true
        flow.follow(receipts(for: connection))
        inboxes[key] = flow
        return flow
    }

    /// Told, with the time, when an answer of the person's went through here — in `Needs you`, a
    /// conversation's dock, or a task's page — for the tabs to count loop ① on this phone (`INV-2701`).
    var answered: (@MainActor (_ at: Date) -> Void)?

    /// What waits in an installation changed count: the list of installations shows the new number,
    /// and the personal Mac's own word on it follows, so its screens do too.
    private func needsYouCountChanged(_ connectionId: String, _ count: Int) {
        macs[connectionId]?.adoptNeedsYouCount(count)
        reload()
    }

    private static func inboxKey(_ connection: InstallationConnection) -> String {
        connection.id + "@" + connection.connId
    }

    /// The conversations of one installation (`ConversationsFlow`, `INV-2247`): the list, brought
    /// up to date from the change ledger when it is read, kept current from the events stream
    /// while it is on screen, and each conversation's own flow.
    func conversations(for connection: InstallationConnection) -> ConversationsFlow {
        let key = Self.inboxKey(connection)
        if let flow = conversationLists[key] { return flow }
        forgetStaleFlows(for: connection, keeping: key)
        let flow = ConversationsFlow(connectionId: connection.id, store: store, transportProvider: streamingTransport(for: connection))
        // The installation's changes are this flow's to read; its inbox is kept current from them.
        flow.keepInboxCurrent(self.inbox(for: connection))
        conversationLists[key] = flow
        return flow
    }

    /// Reads the installation's changes (`GET /api/v1/events`) from the moment it is entered until it
    /// is left, whichever of its screens is shown (`INV-2664`): what waits and the list of
    /// conversations are kept current from them. The conversations screen watches the same stream;
    /// a second call changes nothing.
    func watchChanges(for connection: InstallationConnection) async {
        await conversations(for: connection).watch()
    }

    func unwatchChanges(for connection: InstallationConnection) {
        conversations(for: connection).unwatch()
    }

    /// By its id, so one already gone from the list is let go too.
    func unwatchChanges(installationId: String) {
        for (key, flow) in conversationLists where key.hasPrefix(installationId + "@") {
            flow.unwatch()
        }
    }

    /// The board and the work of one installation (`BoardFlow`), with each deliverable's bytes for
    /// a preview.
    func board(for connection: InstallationConnection) -> BoardFlow {
        let key = Self.inboxKey(connection)
        if let flow = boards[key] { return flow }
        forgetStaleFlows(for: connection, keeping: key)
        let flow = BoardFlow(connectionId: connection.id, store: store, transportProvider: streamingTransport(for: connection))
        flow.onDecided = { [weak self] at in self?.answered?(at) }
        boards[key] = flow
        return flow
    }

    /// The background runs one page shows (`ForksFlow`, `INV-2996`): of a conversation, of a piece
    /// of work, or one on its own. A flow of its own each time — each page keeps its own.
    func backgroundRuns(for connection: InstallationConnection) -> ForksFlow {
        ForksFlow(connectionId: connection.id, store: store, transportProvider: streamingTransport(for: connection))
    }

    /// The automations of one installation (`AutomationsFlow`, `INV-2996`): listed, and each one's
    /// windows with what stops it.
    func automations(for connection: InstallationConnection) -> AutomationsFlow {
        let key = Self.inboxKey(connection)
        if let flow = automationLists[key] { return flow }
        forgetStaleFlows(for: connection, keeping: key)
        let flow = AutomationsFlow(transportProvider: streamingTransport(for: connection))
        automationLists[key] = flow
        return flow
    }

    /// What came for one automation (`AutomationEventsFlow`, `INV-2996`). Its page is opened from
    /// the automations, whose lookup drops what an earlier pairing read — these among them.
    func automationEvents(
        for connection: InstallationConnection, agentId: String, routineId: String
    ) -> AutomationEventsFlow {
        _ = automations(for: connection)
        let key = Self.inboxKey(connection) + "|" + agentId + "|" + routineId
        if let flow = automationLedgers[key] { return flow }
        let flow = AutomationEventsFlow(
            agentId: agentId, routineId: routineId, transportProvider: streamingTransport(for: connection)
        )
        automationLedgers[key] = flow
        return flow
    }

    /// What became of the shares the sheet put in, not said yet (`INV-3048`): said once, then cleared.
    var sharesCame: ShareOutboxReport?

    /// One sending at a time — two would take the same waiting shares. One asked for while another
    /// is on its way is not started beside it: the one on its way makes one more round before it
    /// ends, so what the sheet put in meanwhile does not wait for the next time the app comes to
    /// the front.
    private var sendingShares = false
    private var sharesAskedAgain = false

    /// Sends the shares the sheet put in for each installation on this phone (`INV-3048`), and
    /// tells the system of the agents they went to, for its share sheet to offer them next time.
    /// What came of it is kept in `sharesCame`, to be said once.
    func sendShares() async {
        if sendingShares {
            sharesAskedAgain = true
            return
        }
        sendingShares = true
        defer { sendingShares = false }
        var came = ShareOutboxReport()
        repeat {
            sharesAskedAgain = false
            for connection in installations {
                let outbox = ShareOutboxFlow(
                    connectionId: connection.id,
                    store: store,
                    transportProvider: streamingTransport(for: connection),
                    openingWords: String(localized: "Take a look at these files")
                )
                if let report = await outbox.send() {
                    came.sent += report.sent
                    came.sentTo += report.sentTo
                    came.undelivered += report.undelivered
                }
            }
        } while sharesAskedAgain
        for target in came.sentTo {
            guard case .agent(let agentId, let name) = target else { continue }
            ShareSuggestions.note(ShareSuggestions.sent(toAgent: agentId, named: name))
        }
        guard came.happened else { return }
        // What came of the ones before, not said yet, is said with it.
        var kept = sharesCame ?? ShareOutboxReport()
        kept.sent += came.sent
        kept.undelivered += came.undelivered
        sharesCame = kept
    }

    /// How an organisation's server answers this phone now (`INV-2701`): its device list asked for,
    /// and what that ended in — nothing thrown is reached, nothing that reached anything is the
    /// network's, a credential no longer taken is the sign-in's (`InstallationStanding.of`).
    func standing(of connection: InstallationConnection) async -> InstallationStanding {
        do {
            _ = try await session(for: connection).devices()
            return .connected(.server)
        } catch {
            return InstallationStanding.of(error)
        }
    }

    /// Where the installation's changes were read to (`durableSeq`), kept for the next launch;
    /// nil with nothing read yet.
    func syncPosition(of connection: InstallationConnection) -> Int64? {
        guard let offline = try? store.offlineStore(forConnectionId: connection.id) else { return nil }
        return (try? offline.durableSeq()) ?? nil
    }

    /// The installation the screens show (`INV-2697`): the one chosen last, while it is still on
    /// this phone; otherwise the first.
    var currentInstallation: InstallationConnection? {
        if let id = chosenInstallationId, let chosen = installations.first(where: { $0.id == id }) {
            return chosen
        }
        return installations.first
    }

    /// Chosen from the switch at the top of the first screen, or named by a notification that knows
    /// where it is from: what every tab shows from here on, and at the next launch.
    func selectInstallation(_ id: String) {
        guard chosenInstallationId != id, installations.contains(where: { $0.id == id }) else { return }
        chosenInstallationId = id
        UserDefaults.standard.set(id, forKey: Self.chosenInstallationKey)
    }

    /// What waits across every installation on this phone (`NeedsYouBox`, `INV-2697`): each
    /// installation's inbox, read once, put together. Derived here and nowhere else — the box on
    /// the first screen, the badge on the icon and the `Needs you` list all read it.
    var needsYouBox: NeedsYouBox {
        NeedsYouBox(shares: installations.map { installation in
            if installation.kind == .personalMac, personal(installation.id).isAsleepOrAway {
                return NeedsYouShare(
                    installationId: installation.id, installationName: installation.displayName,
                    items: [], reach: .unreachable
                )
            }
            return inbox(for: installation).share(installationId: installation.id, installationName: installation.displayName)
        })
    }

    /// Every installation's inbox for the `Needs you` list (`INV-2697`): counted across installations,
    /// each item with where it waits. A personal Mac that is asleep or away has nothing asked of
    /// it, so what it had is shown from this phone's copy and nothing is answered from here.
    var needsYouSources: [NeedsYouSource] {
        installations.map { installation in
            NeedsYouSource(
                installation: installation,
                flow: inbox(for: installation),
                control: agentControl(for: installation),
                readOnly: installation.kind == .personalMac && personal(installation.id).isAsleepOrAway
            )
        }
    }

    /// Reads what the first screen stands on (`INV-2697`): every installation's inbox once, then —
    /// of the installation shown — its agents with their work, and its conversations.
    func refreshFirstScreen() async {
        await withTaskGroup(of: Void.self) { group in
            for installation in installations {
                group.addTask { @MainActor [inbox = inbox(for: installation)] in
                    await inbox.load()
                }
            }
        }
        guard let current = currentInstallation else { return }
        async let agents: Void = roster(for: current).load()
        async let conversations: Void = conversations(for: current).load()
        // And who is signed in there (`INV-2995`).
        async let who: Void = identity(for: current).load()
        _ = await (agents, conversations, who)
    }

    /// The badge on the app's icon is what waits across every installation, set anew whenever that
    /// changes while the app is open and whenever the app comes back (`INV-2697`). Closed, a push
    /// can only say its own installation's share (`NeedsYouBadgeShare`).
    func syncBadge() async {
        try? await UNUserNotificationCenter.current().setBadgeCount(needsYouBox.count)
    }

    /// An installation's agents and what each is doing (`RosterFlow`, `INV-2697`), read again from
    /// the installation's changes with its inbox and its conversations.
    func roster(for connection: InstallationConnection) -> RosterFlow {
        let key = Self.inboxKey(connection)
        if let flow = rosters[key] { return flow }
        forgetStaleFlows(for: connection, keeping: key)
        let flow = RosterFlow(connectionId: connection.id, store: store, transportProvider: streamingTransport(for: connection))
        conversations(for: connection).keepRosterCurrent(flow)
        rosters[key] = flow
        return flow
    }

    /// The installation's list of what waits as read with a filter (`InboxFilteredFlow`, `INV-2997`):
    /// kept the way its other flows are, though nothing of what it reads is.
    func inboxFilter(for connection: InstallationConnection) -> InboxFilteredFlow {
        let key = Self.inboxKey(connection)
        if let flow = inboxFilters[key] { return flow }
        forgetStaleFlows(for: connection, keeping: key)
        let flow = InboxFilteredFlow(connectionId: connection.id, store: store, transportProvider: streamingTransport(for: connection))
        inboxFilters[key] = flow
        return flow
    }

    /// What became of what waited in an installation (`InboxReceiptsFlow`, `INV-2997`), kept the
    /// same way: its place and what it read are the installation's own.
    func receipts(for connection: InstallationConnection) -> InboxReceiptsFlow {
        let key = Self.inboxKey(connection)
        if let flow = receipts[key] { return flow }
        forgetStaleFlows(for: connection, keeping: key)
        let flow = InboxReceiptsFlow(connectionId: connection.id, store: store, transportProvider: streamingTransport(for: connection))
        receipts[key] = flow
        return flow
    }

    /// The boxes the person holds in an installation (`BoxesFlow`, `INV-2997`), kept the same way.
    func boxes(for connection: InstallationConnection) -> BoxesFlow {
        let key = Self.inboxKey(connection)
        if let flow = boxLists[key] { return flow }
        forgetStaleFlows(for: connection, keeping: key)
        let flow = BoxesFlow(connectionId: connection.id, store: store, transportProvider: streamingTransport(for: connection))
        boxLists[key] = flow
        return flow
    }

    /// Pausing and resuming an installation's agents (`AgentControlFlow`, `INV-2997`): signed with
    /// the step-up key every answer of its inbox is, and with the same device id (`inbox(for:)`).
    func agentControl(for connection: InstallationConnection) -> AgentControlFlow {
        let key = Self.inboxKey(connection)
        if let flow = agentControls[key] { return flow }
        forgetStaleFlows(for: connection, keeping: key)
        let signer: any StepUpSigning = connection.kind == .personalMac
            ? PolicyBoundStepUpSigning(coordinator: stepUpCoordinator, policy: .personalDefault)
            : stepUpCoordinator
        let deviceId: @Sendable () async -> String?
        if connection.kind == .personalMac {
            deviceId = { @MainActor in await self.personal(connection.id).session.deviceId }
        } else {
            let session = self.session(for: connection)
            deviceId = {
                let state = await session.state
                if case .signedIn(let deviceId, _) = state { return deviceId }
                return nil
            }
        }
        let flow = AgentControlFlow(
            connectionId: connection.id,
            store: store,
            transportProvider: streamingTransport(for: connection),
            deviceId: deviceId,
            signer: signer
        )
        agentControls[key] = flow
        return flow
    }

    /// Why the server did or did not wake this device for an installation (`PushDiagnosticsFlow`,
    /// `INV-2998`), kept the same way. Asked with the installation's own credential: the log is
    /// this device's own there, and only a device's.
    func pushDiagnostics(for connection: InstallationConnection) -> PushDiagnosticsFlow {
        let key = Self.inboxKey(connection)
        if let flow = pushLogs[key] { return flow }
        forgetStaleFlows(for: connection, keeping: key)
        let flow = PushDiagnosticsFlow(
            connectionId: connection.id, store: store, transportProvider: streamingTransport(for: connection)
        )
        pushLogs[key] = flow
        return flow
    }

    /// Who is signed in to an installation (`IdentityFlow`, `INV-2995`), kept the way its other
    /// flows are. One to an installation: what 我 and a conversation's composer say of the person
    /// is the installation's own, never another's.
    func identity(for connection: InstallationConnection) -> IdentityFlow {
        let key = Self.inboxKey(connection)
        if let flow = identities[key] { return flow }
        forgetStaleFlows(for: connection, keeping: key)
        let flow = IdentityFlow(
            connectionId: connection.id, store: store, transportProvider: streamingTransport(for: connection)
        )
        identities[key] = flow
        return flow
    }

    /// The installation's `/api/v1` with its credential, for requests and streams alike.
    private func streamingTransport(for connection: InstallationConnection) -> @Sendable () async throws -> any StreamingTransport {
#if DEBUG && targetEnvironment(simulator)
        if let coreUITransport = coreUITransports[connection.id] { return { coreUITransport } }
#endif
        if connection.kind == .personalMac {
            return { @MainActor in PersonalSessionTransport(session: self.personal(connection.id).session) }
        }
        let session = self.session(for: connection)
        return { DeviceAuthenticatedTransport(session: session) }
    }

    /// Forgets flows made for an earlier pairing (`connId`) of the same installation while keeping
    /// sibling flows (`inbox`, `conversations`, `board`) for the active pairing intact.
    private func forgetStaleFlows(for connection: InstallationConnection, keeping activeKey: String) {
        let prefix = connection.id + "@"
        inboxes = inboxes.filter { !$0.key.hasPrefix(prefix) || $0.key == activeKey }
        for (key, flow) in conversationLists where key.hasPrefix(prefix) && key != activeKey {
            flow.unwatch()
        }
        conversationLists = conversationLists.filter { !$0.key.hasPrefix(prefix) || $0.key == activeKey }
        boards = boards.filter { !$0.key.hasPrefix(prefix) || $0.key == activeKey }
        rosters = rosters.filter { !$0.key.hasPrefix(prefix) || $0.key == activeKey }
        identities = identities.filter { !$0.key.hasPrefix(prefix) || $0.key == activeKey }
        inboxFilters = inboxFilters.filter { !$0.key.hasPrefix(prefix) || $0.key == activeKey }
        receipts = receipts.filter { !$0.key.hasPrefix(prefix) || $0.key == activeKey }
        boxLists = boxLists.filter { !$0.key.hasPrefix(prefix) || $0.key == activeKey }
        agentControls = agentControls.filter { !$0.key.hasPrefix(prefix) || $0.key == activeKey }
        pushLogs = pushLogs.filter { !$0.key.hasPrefix(prefix) || $0.key == activeKey }
        for (key, flow) in automationLists where key.hasPrefix(prefix) && key != activeKey {
            flow.invalidate()
        }
        automationLists = automationLists.filter { !$0.key.hasPrefix(prefix) || $0.key == activeKey }
        // An automation's events are named by the pairing's key too, and more after it.
        let activeLedgerPrefix = activeKey + "|"
        for (key, flow) in automationLedgers where key.hasPrefix(prefix) && !key.hasPrefix(activeLedgerPrefix) {
            flow.invalidate()
        }
        automationLedgers = automationLedgers.filter { !$0.key.hasPrefix(prefix) || $0.key.hasPrefix(activeLedgerPrefix) }
    }

    /// Forgets all of the installation's flows, whichever pairing they were made for — so nothing
    /// they read outlives the session or the pairing it was read under.
    private func forgetFlows(_ id: String) {
        let prefix = id + "@"
        drafts.forget(installation: id)
        inboxes = inboxes.filter { !$0.key.hasPrefix(prefix) }
        for (key, flow) in conversationLists where key.hasPrefix(prefix) {
            flow.unwatch()
        }
        conversationLists = conversationLists.filter { !$0.key.hasPrefix(prefix) }
        boards = boards.filter { !$0.key.hasPrefix(prefix) }
        rosters = rosters.filter { !$0.key.hasPrefix(prefix) }
        identities = identities.filter { !$0.key.hasPrefix(prefix) }
        inboxFilters = inboxFilters.filter { !$0.key.hasPrefix(prefix) }
        receipts = receipts.filter { !$0.key.hasPrefix(prefix) }
        boxLists = boxLists.filter { !$0.key.hasPrefix(prefix) }
        agentControls = agentControls.filter { !$0.key.hasPrefix(prefix) }
        pushLogs = pushLogs.filter { !$0.key.hasPrefix(prefix) }
        for (key, flow) in automationLists where key.hasPrefix(prefix) {
            flow.invalidate()
        }
        automationLists = automationLists.filter { !$0.key.hasPrefix(prefix) }
        for (key, flow) in automationLedgers where key.hasPrefix(prefix) {
            flow.invalidate()
        }
        automationLedgers = automationLedgers.filter { !$0.key.hasPrefix(prefix) }
    }

    func forgetPersonalMac(_ connection: InstallationConnection) async {
        guard store.isCurrentInstallation(connection) else { return }
        forgetFlows(connection.id)
        await personal(connection.id).unpair()
        reload()
    }

    /// Loads `/api/v1/agents` and opens read-only desktop streams for an installation (`INV-2614`):
    /// organisations go over `DeviceAuthenticatedTransport` + WSS, while a personal Mac resolves
    /// its live `PersonalRelaySession` transport and `RelayMux` binary stream on each request.
    func makeDesktopsFlow(for connection: InstallationConnection) -> ReadOnlyDesktopAgentsFlow {
        if connection.kind == .personalMac {
            return makePersonalDesktopsFlow(for: connection)
        }
        let session = self.session(for: connection)
        let transport = DeviceAuthenticatedTransport(session: session)
        let origin = URL(string: connection.serverOriginOrRelayURL) ?? URL(string: "https://unreachable.invalid")!
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .organization(origin: origin)
        )
        return ReadOnlyDesktopAgentsFlow(
            client: client,
            transportProvider: { transport },
            classifyError: Self.desktopProblem(from:)
        )
    }

    /// Loads `/api/v1/agents` and opens read-only desktop streams over the personal Mac's live
    /// `PersonalRelaySession` (`PersonalSessionTransport` + `RelayMux` binary sub-streams; `INV-2614`).
    private func makePersonalDesktopsFlow(for connection: InstallationConnection) -> ReadOnlyDesktopAgentsFlow {
        let personalSession = personal(connection.id).session
        let transport = PersonalSessionTransport(session: personalSession)
        let client = ReadOnlyDesktopClient(
            transport: transport,
            route: .personalRelay {
                try await personalSession.relayMux()
            }
        )
        return ReadOnlyDesktopAgentsFlow(
            client: client,
            transportProvider: { transport },
            classifyError: Self.desktopProblem(from:)
        )
    }

    private nonisolated static func desktopProblem(from error: Error) -> ReadOnlyDesktopAgentsFlow.Problem? {
        if let deviceError = error as? DeviceSessionError {
            switch deviceError {
            case .accessRemoved:
                return .accessRemoved
            case .signInRequired:
                return .notSignedIn
            case .refused(let code, let message), .temporarilyUnavailable(_, let code, let message):
                return .refused(code: code, message: message)
            case .pairingOfferForAnotherServer, .unexpectedResponse:
                return .unexpected
            }
        }
        if let relayError = error as? PersonalRelaySession.SessionError {
            switch relayError {
            case .disconnected, .notPaired, .endpointMissing, .pairingInProgress, .pairingSuperseded, .connectSuperseded:
                return .disconnected
            case .credentialLost:
                return .notSignedIn
            case .streamRefused(_, let code):
                return .refused(code: code ?? "stream_refused", message: "")
            case .alreadyPaired:
                return .unexpected
            }
        }
        return nil
    }

    /// How many things the person wrote for the installation have not left this phone, and go with it.
    func unsentWords(of connection: InstallationConnection) -> Int {
        UnsentWords.count(connectionId: connection.id, store: store, drafts: drafts)
    }

    /// `POST /api/v1/auth/logout`, then everything stored for the installation is removed.
    func signOut(_ connection: InstallationConnection) {
        if connection.kind == .personalMac {
            // There is no organisation to sign out of: the Mac is forgotten here, and nothing else.
            Task { await forgetPersonalMac(connection) }
            return
        }
        let session = self.session(for: connection)
        Task {
            try? await session.signOut()
        }
    }

    /// One scan, and the page whatever it reads leads to (`ScanFlow`).
    func makeScan() -> ScanFlow {
#if DEBUG && targetEnvironment(simulator)
        if let scan = CoreUIFixture.scan(makeSignIn: { self.makeFlow() }, makePairing: { self.pairingFlow }) { return scan }
#endif
        return ScanFlow(makeSignIn: { self.makeFlow() }, makePairing: { self.pairingFlow })
    }

    /// The screens of signing in to one more organisation.
    func makeFlow(initialAddress: String = "", resuming: JoinWait? = nil) -> OrganisationSignInFlow {
        let store = store
        let webAuth = webAuth
        let stepUp = Self.stepUpRegistration(signer: stepUpCoordinator)
        let flow = OrganisationSignInFlow(
            transport: { origin in
#if DEBUG && targetEnvironment(simulator)
                if let server = self.coreUISignIn { return server }
#endif
                let connectionId = OrganisationInstallation.identity(of: origin)
                return DirectHTTPSTransport(
                    baseURL: origin,
                    connectionId: connectionId,
                    store: store,
                    installation: try? store.currentConnection(byId: connectionId)
                )
            },
            webAuth: webAuth,
            deviceName: UIDevice.current.name,
            stepUp: stepUp,
            waits: joinWaits,
            resuming: resuming,
            installed: { try store.currentConnection(byId: $0) },
            makeSession: { server in
                self.session(for: OrganisationInstallation.connection(for: server))
            }
        )
        if resuming == nil { flow.address = initialAddress }
        return flow
    }

    /// The device's step-up key, registered with the credential so a high-risk approval can be
    /// signed later (`docs/110 §4.4`). Without one the sign-in still works; those approvals are refused.
    private static func stepUpRegistration(signer: any StepUpSigning) -> StepUpKeyRegistration? {
        try? StepUpKeyRegistration(signer: signer)
    }
}

/// The sign-in screens as they are presented: to an organisation's address.
struct SignInSheet: Identifiable {
    let id = UUID()
    let flow: OrganisationSignInFlow
}
