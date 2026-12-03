import LumenBoxAuth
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

    init() {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        let isFixture = arguments.contains(Self.organizationQrFixtureArgument)
            || arguments.contains(PushNotificationFixture.launchArgument)
        _model = State(initialValue: isFixture ? nil : (try? AppModel()))
        #else
        _model = State(initialValue: try? AppModel())
        #endif
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains(PushNotificationFixture.launchArgument) {
                PushNotificationFixture(pushDelegate: pushDelegate)
            } else if ProcessInfo.processInfo.arguments.contains(Self.organizationQrFixtureArgument) {
                OrganisationQrConfirmationFixture()
            } else if let model {
                InstallationsRootView(pushDelegate: pushDelegate)
                    .environment(model)
            } else {
                unavailableStorage
            }
            #else
            if let model {
                InstallationsRootView(pushDelegate: pushDelegate)
                    .environment(model)
            } else {
                unavailableStorage
            }
            #endif
        }
    }

    private var unavailableStorage: some View {
        ContentUnavailableView(
            "LumenBox cannot open its storage",
            systemImage: "externaldrive.badge.exclamationmark",
            description: Text("Free up space, or reinstall the app.")
        )
    }
}

/// The installations on this phone (`docs/110 §0.2`, `docs/95 §4`): at most one personal Mac and
/// any number of organisations, each with its own credential and cache.
struct InstallationsRootView: View {
    let pushDelegate: PushNotificationDelegate

    @Environment(AppModel.self) private var model
    @State private var signInSheet: SignInSheet?
    @State private var pairingMac = false
    @State private var removing: InstallationConnection?
    /// A sign-in's callback arrived with no sign-in under way (`INV-2666`).
    @State private var staleSignIn = false
    @State private var pushPreferencesFor: InstallationConnection?
    @State private var linkGate = OrganisationLinkConfirmationGate()
    @State private var confirmingLink: LinkSheet?
    /// The link the person continued: sign-in opens with it once the confirmation sheet has gone.
    @State private var handedOff: OrganisationLink?

    private struct LinkSheet: Identifiable {
        let id = UUID()
        let link: OrganisationLink
    }

    private var hasPersonalMac: Bool {
        model.installations.contains { $0.kind == .personalMac }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.installations) { installation in
                        NavigationLink(value: installation) {
                            row(installation)
                        }
                        .swipeActions(edge: .leading, allowsFullSwipe: false) {
                            Button {
                                pushPreferencesFor = installation
                            } label: {
                                Label(String(localized: "pref_title", table: "PushPreferences"), systemImage: "bell.badge")
                            }
                            .tint(.blue)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                removing = installation
                            } label: {
                                Label("Remove", systemImage: "trash")
                            }
                        }
                    }
                    .onDelete { offsets in
                        removing = offsets.first.map { model.installations[$0] }
                    }
                } footer: {
                    Text("The number is what waits on you there; swipe left to remove an installation.")
                }
                Section {
                    if !hasPersonalMac {
                        Button {
                            pairingMac = true
                        } label: {
                            Label("Pair a personal Mac", systemImage: "desktopcomputer")
                        }
                    }
                    Button {
                        signInSheet = SignInSheet(flow: model.makeFlow())
                    } label: {
                        Label("Sign in to an organisation", systemImage: "building")
                    }
                } footer: {
                    Text("A personal Mac is added by scanning the QR code it shows.")
                }
            }
            .overlay {
                if model.installations.isEmpty {
                    ContentUnavailableView(
                        "Connect an Installation",
                        systemImage: "qrcode.viewfinder",
                        description: Text("Sign in to an organisation's server, or scan a personal Mac's pairing QR code.")
                    )
                }
            }
            .navigationTitle("LumenBox")
            .navigationDestination(for: InstallationConnection.self) { installation in
                switch installation.kind {
                case .personalMac:
                    PersonalMacScreen(pushDelegate: pushDelegate)
                case .organisation:
                    InstallationScreen(installation: installation, pushDelegate: pushDelegate)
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
            .sheet(item: $pushPreferencesFor) { connection in
                NavigationStack {
                    PushPreferencesScreen(connection: connection, store: model.store, pushDelegate: pushDelegate)
                }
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
            .confirmationDialog(
                removing.map { L10n.format("Remove %@?", $0.displayName) } ?? "",
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                titleVisibility: .visible
            ) {
                Button("Remove", role: .destructive) {
                    if let installation = removing {
                        Task {
                            await pushDelegate.prepareForRemoval(installation)
                            model.signOut(installation)
                        }
                    }
                }
                Button("Cancel", role: .cancel) { removing = nil }
            } message: {
                // What goes, named, by what the installation is (`INV-2666`): a Mac is forgotten
                // here and stays as it is; an organisation is signed out of.
                Text(removing.map(RemovalCopy.message(for:)) ?? "")
            }
            .onAppear {
                model.reload()
            }
            // The Mac is paired, gone, or what waits on it was read: the list follows.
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
            .task(id: model.installations.map { PushConnectionSyncIdentity($0) }) {
                await updatePushConnections()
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

    /// An installation as the list shows it (`docs/95 §4`, `docs/110 §0.2`): its name, how it is
    /// reached, and only the number of what waits there — never what.
    private func row(_ installation: InstallationConnection) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(installation.displayName)
                Text(status(installation))
                    .font(.caption)
                    .foregroundStyle(.secondary)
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
        }
    }

    private func status(_ installation: InstallationConnection) -> String {
        if installation.kind == .organisation {
            return installation.serverOriginOrRelayURL
        }
        switch model.personal.phase {
        case .online(let path):
            return path == .direct
                ? String(localized: "Personal Mac · connected on its network")
                : String(localized: "Personal Mac · connected through the relay")
        case .sleeping(let lastSeenAt, _):
            return L10n.format("Personal Mac · asleep, last seen %@", relative(lastSeenAt))
        case .reconnecting(let lastSeenAt):
            return lastSeenAt.map { L10n.format("Personal Mac · reaching it again, last seen %@", relative($0)) }
                ?? String(localized: "Personal Mac · reaching it again")
        case .scanning, .confirming, .pairing:
            return "Personal Mac"
        }
    }

    private func relative(_ iso: String) -> String {
        guard let date = APITime.parse(iso) else { return iso }
        return date.formatted(.relative(presentation: .named))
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
