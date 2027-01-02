import LumenBoxAuth
import LumenBoxContract
import LumenBoxPush
import LumenBoxStorage
import SwiftUI
import UserNotifications

/// The 我 tab (`INV-2697`, `INV-2701`), in seven parts: the accounts on this phone — the
/// installations it reaches (`docs/95 §4`, `docs/110 §0.2`), a tap on one shows it — with how each
/// stands; their notifications, and why a banner may
/// not have arrived; what troubleshooting keeps, and the diagnostics bundle; appearance; the app's
/// own lock; the devices; and leaving the account shown. Only what can be done on a phone is here —
/// the Mac's settings keep the rest for a keyboard and a second window. What waits in an
/// installation, its conversations and its work are the other tabs' own.
struct MeScreen: View {
    let pushDelegate: PushNotificationDelegate
    /// The scanner, opened from here.
    let scan: () -> Void
    /// Sign-in to one more organisation, opened from here.
    let signIn: () -> Void
    /// Sign-in to an organisation already on this phone whose sign-in ran out: opened with its address.
    let signInAgain: (String) -> Void
    /// The sign-in that waits for an Admin, opened from its row.
    let openWait: (OrganisationSignInFlow) -> Void

    @Environment(AppModel.self) private var model
    @Environment(AppLock.self) private var appLock
    @Environment(\.openURL) private var openURL
    @State private var pushPreferencesFor: InstallationConnection?
    /// The account asked to be left, and the one whose own page is open.
    @State private var leaving: InstallationConnection?
    @State private var opened: InstallationConnection?
    /// Organisation status from the last refresh. Personal status comes directly from the flow.
    @State private var standings: [String: InstallationStanding] = [:]
    @State private var standingsRefresh = 0
    /// Where each installation's changes were read to, as it stood when 我 was last refreshed.
    @State private var positions: [String: Int64?] = [:]
    @State private var pushOn = false
    @State private var switchingPush = false
    @State private var loop: LoopStatistics?
    @State private var export: DiagnosticsExport?
    @State private var exportFailed = false
    @State private var noScreenLock = false
    @AppStorage(Appearance.schemeKey) private var scheme = Appearance.Scheme.system.rawValue
    @AppStorage(Appearance.textSizeKey) private var textSize = Appearance.TextSize.standard.rawValue

    private var organisations: [InstallationConnection] {
        model.installations.filter { $0.kind == .organisation }
    }

    var body: some View {
        List {
            installations
            notifications
            troubleshooting
            Section { HealthControls() }
            appearance
            security
            Section {
                ForEach(organisations) { installation in
                    NavigationLink {
                        MyDevicesScreen(installation: installation, pushDelegate: pushDelegate)
                    } label: {
                        Text(installation.displayName)
                    }
                }
                if organisations.isEmpty {
                    Text("No organisation on this phone.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Devices")
            } footer: {
                Text("The devices signed in to each organisation, and removing one.")
            }
            account
        }
        .navigationTitle("Me")
        .navigationBarTitleDisplayMode(.inline)
        .task { await refresh() }
        .onChange(of: model.installations) { _, installations in
            // The page of an account that went goes with it.
            if let page = opened, !installations.contains(where: { $0.id == page.id }) { opened = nil }
            Task { await refresh() }
        }
        // A level changed on an installation's own page does not touch `installations`: the one
        // switch is read again as each change is saved, whenever the page that made it closes.
        .onChange(of: pushDelegate.preferencesChanges) { _, _ in
            pushOn = pushDelegate.pushIsOn
        }
        .sheet(item: $pushPreferencesFor) { connection in
            NavigationStack {
                PushPreferencesScreen(connection: connection, store: model.store, pushDelegate: pushDelegate)
            }
        }
        .sheet(item: $export) { export in
            ActivityView(url: export.url)
        }
        .alert("The diagnostics bundle could not be written", isPresented: $exportFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Free up space, or reinstall the app.")
        }
        .alert("This phone has no screen lock", isPresented: $noScreenLock) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Set a screen lock in the system's settings, then turn this on.")
        }
        .navigationDestination(item: $opened) { installation in
            InstallationScreen(installation: installation, pushDelegate: pushDelegate)
        }
        .asksToLeave($leaving, pushDelegate: pushDelegate)
    }

    /// How each organisation's server answers, and whether any installation is told to wake this
    /// phone — asked for when this is shown, when an installation is added or goes, and by the
    /// rows' own ways of asking again.
    private func refresh() async {
        pushOn = pushDelegate.pushIsOn
        loop = pushDelegate.loopStatistics()
        positions = Dictionary(model.installations.map { ($0.id, model.syncPosition(of: $0)) }, uniquingKeysWith: { first, _ in first })
        await refreshStandings()
    }

    private func refreshStandings() async {
        standingsRefresh += 1
        let refresh = standingsRefresh
        let model = model
        await InstallationStanding.refreshOrganisations(model.installations, read: { installation in
            await model.standing(of: installation)
        }) { installation, standing in
            guard refresh == standingsRefresh, model.store.isCurrentInstallation(installation) else { return }
            standings[installation.id] = standing
        }
    }

    // MARK: - Installations

    @ViewBuilder
    private var installations: some View {
        Section {
            ForEach(model.installations) { installation in
                row(installation)
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        Button {
                            pushPreferencesFor = installation
                        } label: {
                            Label(String(localized: "pref_title", table: "PushPreferences"), systemImage: "bell.badge")
                        }
                        .tint(.blue)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(LeavingCopy.action(installation.kind), role: .destructive) {
                            leaving = installation
                        }
                    }
            }
            if let joining = model.joining, joining.signedInTo == nil { waiting(joining) }
        } header: {
            Text("Accounts")
        } footer: {
            Text("Tap an account to switch to it. The number is what waits on you there.")
        }
        Section {
            Button(action: scan) {
                Label("Scan a QR code", systemImage: "qrcode.viewfinder")
            }
            Button(action: signIn) {
                Label("Use an organisation's address", systemImage: "building")
            }
        } footer: {
            Text("Scan to add an organisation or a personal Mac.")
        }
    }

    /// An account asked for and not approved yet, with the way to its page.
    private func waiting(_ joining: OrganisationSignInFlow) -> some View {
        Button { openWait(joining) } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(joining.wait?.name ?? joining.address)
                    .foregroundStyle(.primary)
                Text(standing(of: joining))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("me.joining")
    }

    private func standing(of joining: OrganisationSignInFlow) -> LocalizedStringKey {
        if joining.wait != nil { return "Waiting for an admin to approve" }
        return joining.phase == .failed(.joinDeclined) ? "Your request was declined" : "This wait is over"
    }

    /// An installation as the list shows it (`docs/95 §4`, `docs/110 §0.2`): its name, how it is
    /// reached, how it stands in one sentence that says what to do about it (`StandingLine`), and
    /// only the number of what waits there — never what. A tap on it shows it in every tab; its own
    /// page is behind the button at its end.
    private func row(_ installation: InstallationConnection) -> some View {
        let current = model.currentInstallation?.id == installation.id
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Button {
                    model.selectInstallation(installation.id)
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(installation.displayName)
                            Text(reached(installation))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if installation.kind == .organisation {
                                signedInAs(installation)
                            }
                        }
                        Spacer(minLength: 0)
                        if current {
                            Image(systemName: "checkmark")
                                .fontWeight(.semibold)
                                .foregroundStyle(.tint)
                                .accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(current ? .isSelected : [])
                .accessibilityIdentifier("me.account." + installation.id)
                if let standing = standing(for: installation) {
                    StandingLine(
                        standing: standing,
                        macName: installation.displayName,
                        reconnect: { Task { await model.personal(installation.id).reconnectNow() } },
                        signInAgain: { signInAgain(installation.serverOriginOrRelayURL) },
                        retry: { Task { await refreshStandings() } }
                    )
                } else if installation.kind == .personalMac {
                    Text("Not connected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if installation.needsYouCount > 0 {
                Text(installation.needsYouCount.formatted())
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(.fill.tertiary, in: Capsule())
                    .accessibilityLabel(L10n.format("%lld waiting", installation.needsYouCount))
            }
            Button {
                opened = installation
            } label: {
                Image(systemName: "info.circle")
                    .frame(minWidth: 32, minHeight: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(L10n.format("About %@", installation.displayName))
            .accessibilityIdentifier("me.account.about." + installation.id)
        }
        .task(id: installation.id) {
            if installation.kind == .organisation {
                await model.identity(for: installation).load()
            }
        }
    }

    private func standing(for installation: InstallationConnection) -> InstallationStanding? {
        installation.kind == .personalMac
            ? InstallationStanding.of(model.personal(installation.id).phase)
            : standings[installation.id]
    }

    /// Who is signed in to an organisation, as its server last said (`INV-2995`): one
    /// installation's member is never said of another. Until its server answered, nothing is said; when
    /// it answered nothing could be read, that is said.
    @ViewBuilder
    private func signedInAs(_ installation: InstallationConnection) -> some View {
        let identity = model.identity(for: installation)
        if let me = identity.me {
            Text(L10n.format("Signed in as %@", me.name))
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("me.signed-in-as")
        } else if case .failed = identity.phase {
            Text("Who is signed in is not confirmed yet.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func reached(_ installation: InstallationConnection) -> String {
        installation.kind == .personalMac
            ? String(localized: "Personal Mac")
            : L10n.format("Organisation · %@", installation.serverOriginOrRelayURL)
    }

    // MARK: - Notifications

    private var notifications: some View {
        Section {
            Toggle("All notifications", isOn: Binding(get: { pushOn }, set: setPush))
                .disabled(model.installations.isEmpty || switchingPush)
                .accessibilityIdentifier("me.notifications.all")
            ForEach(model.installations) { installation in
                NavigationLink {
                    PushPreferencesScreen(connection: installation, store: model.store, pushDelegate: pushDelegate)
                } label: {
                    LabeledContent(installation.displayName) {
                        Text(levelName(pushDelegate.preferences(for: installation).level))
                    }
                }
            }
            NavigationLink {
                NotificationDeliveryScreen(pushDelegate: pushDelegate)
            } label: {
                Label("Why didn't I get a notification?", systemImage: "questionmark.circle")
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("The switch is every account at once. Under it each keeps its own level, quiet hours and what the lock screen shows.")
        }
    }

    private func setPush(_ on: Bool) {
        pushOn = on
        switchingPush = true
        Task {
            await pushDelegate.setPush(on)
            pushOn = pushDelegate.pushIsOn
            switchingPush = false
        }
    }

    private func levelName(_ level: PushNotificationLevel) -> String {
        switch level {
        case .needsYouAndCompletions: String(localized: "pref_complete", table: "PushPreferences")
        case .needsYouOnly: String(localized: "pref_needs_you", table: "PushPreferences")
        case .off: String(localized: "pref_off", table: "PushPreferences")
        }
    }

    // MARK: - Troubleshooting

    private var troubleshooting: some View {
        Section {
            ForEach(model.installations) { installation in
                LabeledContent(installation.displayName) {
                    if let position = positions[installation.id] ?? nil {
                        Text(L10n.format("Synced to #%lld", position))
                    } else {
                        Text("Not synced yet")
                    }
                }
            }
            LabeledContent("From a banner to an answer, last 30 days") {
                Text(loopLine)
            }
            Button {
                Task { await exportDiagnostics() }
            } label: {
                Label("Export diagnostics", systemImage: "square.and.arrow.up")
            }
        } header: {
            Text("Troubleshooting")
        } footer: {
            Text("The bundle holds counts, positions, times and the names of states. No credential, token, host name, message, confirmed words or secret is in it.")
        }
    }

    private var loopLine: String {
        guard let loop else { return String(localized: "Reading…") }
        var parts = [
            L10n.format("woken %lld times", loop.wakes),
            L10n.format("tapped %lld", loop.taps),
            L10n.format("answered %lld", loop.answers),
        ]
        if let median = loop.medianSeconds {
            parts.append(L10n.format("tap to answer in %lld s", Int(median.rounded())))
        }
        return parts.joined(separator: ", ")
    }

    /// The bundle as it stands now, written to a file of its own for the system's share sheet.
    private func exportDiagnostics() async {
        let made = Date()
        let permission = await DeliveryFacts.Permission.now()
        let installations = model.installations.map { installation in
            let preferences = pushDelegate.preferences(for: installation)
            return DiagnosticsBundle.Installation(
                kind: installation.kind,
                // Not asked yet is said so, rather than given a standing it may not have.
                standing: standing(for: installation)?.name ?? "unknown",
                sync: positions[installation.id] ?? nil,
                pushLevel: preferences.level,
                quietHours: preferences.quietHours != nil,
                toldAt: pushDelegate.toldAt(installation)
            )
        }
        let info = Bundle.main.infoDictionary
        let input = DiagnosticsBundle.Input(
            madeAt: made,
            appVersion: info?["CFBundleShortVersionString"] as? String ?? "",
            build: info?["CFBundleVersion"] as? String ?? "",
            systemVersion: [UIDevice.current.systemName, UIDevice.current.systemVersion].joined(separator: " "),
            permission: permission,
            hasPushToken: pushDelegate.hasPushToken,
            installations: installations,
            wakes: pushDelegate.wakeRecords,
            loop: pushDelegate.loopStatistics(now: made)
        )
        do {
            let data = try DiagnosticsBundle.make(input)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(DiagnosticsBundle.name(for: made))
            try data.write(to: url, options: .atomic)
            export = DiagnosticsExport(url: url)
        } catch {
            exportFailed = true
        }
    }

    // MARK: - Appearance

    private var appearance: some View {
        Section {
            Picker("Appearance", selection: $scheme) {
                ForEach(Appearance.Scheme.allCases, id: \.rawValue) { scheme in
                    Text(Appearance.Scheme.title(scheme)).tag(scheme.rawValue)
                }
            }
            .accessibilityIdentifier("me.appearance.scheme")
            Picker("Text size", selection: $textSize) {
                ForEach(Appearance.TextSize.allCases, id: \.rawValue) { size in
                    Text(Appearance.TextSize.title(size)).tag(size.rawValue)
                }
            }
            .accessibilityIdentifier("me.appearance.text-size")
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            } label: {
                LabeledContent("Language") {
                    Text(Appearance.language)
                }
            }
        } header: {
            Text("Appearance")
        } footer: {
            Text("The language is the system's choice for this app, changed in its settings.")
        }
    }

    // MARK: - Security

    private var security: some View {
        Section {
            Toggle(AppLock.title, isOn: Binding(get: { appLock.enabled }, set: setLock))
                .accessibilityIdentifier("me.security.lock")
        } header: {
            Text("Security")
        } footer: {
            // Where the lock asks again is said plainly: a coming back from the background, not
            // Control Center over the app (`MainTabsView`).
            Text("The app is covered when it is opened and each time it comes back from the background, until the device is unlocked. Control Center pulled down over the app covers it only while it is down. Your sign-ins are kept in the system keychain, apart for each account, and what is stored on this phone is encrypted. Connections to your organisations and your Mac are encrypted too, and no one in between can read them. High-risk approvals are signed with a key that never leaves this phone.")
        }
    }

    private func setLock(_ on: Bool) {
        // With no screen lock there is nothing to recognise the person by: covering the app would
        // lock them out of it.
        if on, !AppLock.deviceCanBeUnlocked() {
            noScreenLock = true
            return
        }
        appLock.setEnabled(on)
        if on { Task { await appLock.cameToFront(reason: AppLock.reason) } }
    }

    // MARK: - Account

    /// Leaving the account every tab shows. Another is switched to first, or left from its own row.
    @ViewBuilder
    private var account: some View {
        if let current = model.currentInstallation {
            Section {
                Button(role: .destructive) {
                    leaving = current
                } label: {
                    Text(LeavingCopy.button(current))
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("me.sign-out")
            }
        }
    }
}

/// Asks once before an account is left, and leaves it: in 我, and on the account's own page.
private struct LeavingQuestion: ViewModifier {
    @Binding var leaving: InstallationConnection?
    let pushDelegate: PushNotificationDelegate
    let confirmed: () -> Void
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        content.alert(
            leaving.map(LeavingCopy.question) ?? "",
            isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }),
            presenting: leaving
        ) { installation in
            Button(LeavingCopy.action(installation.kind), role: .destructive) {
                confirmed()
                Task {
                    await pushDelegate.prepareForRemoval(installation)
                    model.signOut(installation)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { installation in
            Text(LeavingCopy.message(for: installation, unsent: model.unsentWords(of: installation)))
        }
    }
}

extension View {
    /// The question before leaving an account, while one is asked to be left (`LeavingQuestion`);
    /// `confirmed` is told of the yes, before anything is taken away.
    func asksToLeave(
        _ leaving: Binding<InstallationConnection?>, pushDelegate: PushNotificationDelegate, confirmed: @escaping () -> Void = {}
    ) -> some View {
        modifier(LeavingQuestion(leaving: leaving, pushDelegate: pushDelegate, confirmed: confirmed))
    }
}

/// A file ready for the system's share sheet.
private struct DiagnosticsExport: Identifiable {
    let id = UUID()
    let url: URL
}

/// The system's share sheet around one file.
private struct ActivityView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// How an installation stands, as one line that says what is so and, where something can be done,
/// the way to do it (`INV-2701`): never that a connection failed, which says neither what went
/// wrong nor what to do about it.
private struct StandingLine: View {
    let standing: InstallationStanding
    /// A personal Mac by its own name, as it is listed: the phone is another device.
    let macName: String
    let reconnect: () -> Void
    let signInAgain: () -> Void
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: standing.isReachable ? "checkmark.circle" : "exclamationmark.circle")
                .foregroundStyle(standing.isReachable ? Color.green : Color.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(StandingCopy.sentence(standing, macName: macName))
                if let lastSeen = StandingCopy.lastSeen(standing) {
                    Text(L10n.format("last seen %@", lastSeen))
                }
            }
            Spacer(minLength: 0)
            switch standing {
            case .reconnecting, .asleep:
                Button("Reconnect", action: reconnect)
                    .buttonStyle(.borderless)
                    .font(.caption)
            case .signInExpired:
                Button("Sign in again", action: signInAgain)
                    .buttonStyle(.borderless)
                    .font(.caption)
            case .unreachable:
                Button("Try again", action: retry)
                    .buttonStyle(.borderless)
                    .font(.caption)
            case .connected:
                EmptyView()
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

/// The words of each standing (`StandingLine`).
private enum StandingCopy {
    static func sentence(_ standing: InstallationStanding, macName: String) -> String {
        switch standing {
        case .connected(.ownNetwork): String(localized: "Connected directly")
        case .connected(.relay): String(localized: "Connected over the internet")
        case .connected(.server): String(localized: "Connected")
        case .reconnecting: String(localized: "Not connected · Reconnecting…")
        case .asleep: L10n.format("Not connected · %@ is asleep", macName)
        case .signInExpired: String(localized: "Your sign-in has expired. Sign in again.")
        case .unreachable: String(localized: "The server cannot be reached. Check the network.")
        }
    }

    /// When it was last seen, where that is part of how it stands.
    static func lastSeen(_ standing: InstallationStanding) -> String? {
        let iso: String?
        switch standing {
        case .reconnecting(let lastSeenAt): iso = lastSeenAt
        case .asleep(let lastSeenAt): iso = lastSeenAt
        case .connected, .signInExpired, .unreachable: iso = nil
        }
        guard let iso, let date = APITime.parse(iso) else { return iso }
        return date.formatted(.relative(presentation: .named))
    }
}
