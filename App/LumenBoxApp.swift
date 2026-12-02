import LumenBoxAuth
import LumenBoxStorage
import SwiftUI

@main
struct LumenBoxApp: App {
    private static let organizationQrFixtureArgument = "--org-qr-confirmation-fixture"

    @State private var model: AppModel?

    init() {
        #if DEBUG
        let isFixture = ProcessInfo.processInfo.arguments.contains(Self.organizationQrFixtureArgument)
        _model = State(initialValue: isFixture ? nil : (try? AppModel()))
        #else
        _model = State(initialValue: try? AppModel())
        #endif
    }

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains(Self.organizationQrFixtureArgument) {
                OrganisationQrConfirmationFixture()
            } else if let model {
                InstallationsRootView()
                    .environment(model)
            } else {
                unavailableStorage
            }
            #else
            if let model {
                InstallationsRootView()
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
    @Environment(AppModel.self) private var model
    @State private var signInSheet: SignInSheet?
    @State private var pairingMac = false
    @State private var removing: InstallationConnection?
    @State private var discoveryGate = OrganisationDiscoveryConfirmationGate()
    @State private var confirmingDiscovery: DiscoverySheet?
    @State private var handedOffOrigin: URL?

    private struct DiscoverySheet: Identifiable {
        let id = UUID()
        let offer: OrganisationDiscoveryOffer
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
                    PersonalMacScreen()
                case .organisation:
                    InstallationScreen(installation: installation)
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
            }
            .sheet(item: $confirmingDiscovery, onDismiss: {
                if let origin = handedOffOrigin {
                    handedOffOrigin = nil
                    signInSheet = SignInSheet(flow: model.makeFlow(initialAddress: origin.absoluteString))
                }
            }) { sheet in
                NavigationStack {
                    OrganisationDiscoveryConfirmSheet(
                        offer: sheet.offer,
                        onCancel: {
                            discoveryGate.cancel(sheet.offer)
                            confirmingDiscovery = nil
                        },
                        onContinue: {
                            if let confirmed = discoveryGate.continueToSignIn(sheet.offer) {
                                handedOffOrigin = confirmed.serverOrigin
                            }
                            confirmingDiscovery = nil
                        }
                    )
                    .onDisappear {
                        if handedOffOrigin == nil {
                            discoveryGate.cancel(sheet.offer)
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
                    if let installation = removing { model.signOut(installation) }
                }
                Button("Cancel", role: .cancel) { removing = nil }
            } message: {
                Text("The device signs out of it, and its data is deleted from this phone.")
            }
            .onAppear {
                model.reload()
            }
            // The Mac is paired, gone, or what waits on it was read: the list follows.
            .onChange(of: model.personal.phase) { _, _ in
                model.reload()
            }
            .onChange(of: model.personal.needsYouCount) { _, _ in
                model.reload()
            }
            .onOpenURL { url in
                // `lumenbox://pair#…` opens organisation pairing sign-in or personal Mac pairing
                // confirmation; `lumenbox://org#server=…` asks the person to confirm the HTTPS
                // destination before pre-filling the existing organisation sign-in screen.
                switch model.open(url) {
                case .organisation(let sheet):
                    signInSheet = sheet
                case .organisationDiscovery(let offer):
                    handedOffOrigin = nil
                    discoveryGate.offer(offer)
                    confirmingDiscovery = DiscoverySheet(offer: offer)
                case .personalMac(let link):
                    pairingMac = true
                    Task { await model.personal.scan(link) }
                case nil:
                    break
                }
            }
        }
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

/// One-shot confirmation for a credential-free organisation server discovery QR
/// (`lumenbox://org#server=<origin>`, `INV-2615`). Nothing is contacted until the person confirms
/// and then submits the pre-filled address in `OrganisationSignInScreen`.
private struct OrganisationDiscoveryConfirmSheet: View {
    let offer: OrganisationDiscoveryOffer
    let onCancel: () -> Void
    let onContinue: () -> Void

    var body: some View {
        Form {
            Section {
                Text(offer.serverOrigin.absoluteString)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                Text("This QR code carries only a server address and grants no access on its own. Continue to open organisation sign-in with this address pre-filled.")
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
}
