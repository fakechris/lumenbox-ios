import LumenBoxAuth
import LumenBoxStorage
import SwiftUI

@main
struct LumenBoxApp: App {
    @State private var model: AppModel?

    init() {
        _model = State(initialValue: try? AppModel())
    }

    var body: some Scene {
        WindowGroup {
            if let model {
                InstallationsRootView()
                    .environment(model)
            } else {
                ContentUnavailableView(
                    "LumenBox cannot open its storage",
                    systemImage: "externaldrive.badge.exclamationmark",
                    description: Text("Free up space, or reinstall the app.")
                )
            }
        }
    }
}

/// The installations on this phone (`docs/110 §0.2`, `docs/95 §4`): at most one personal Mac and
/// any number of organisations, each with its own credential and cache.
struct InstallationsRootView: View {
    @Environment(AppModel.self) private var model
    @State private var signInSheet: SignInSheet?
    @State private var removing: InstallationConnection?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(model.installations) { installation in
                        NavigationLink(value: installation) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(installation.displayName)
                                Text(installation.kind == .personalMac ? "Personal Mac" : installation.serverOriginOrRelayURL)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { offsets in
                        removing = offsets.first.map { model.installations[$0] }
                    }
                } footer: {
                    Text("Swipe left to remove an installation.")
                }
                Section {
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
                InstallationScreen(installation: installation)
            }
            .sheet(item: $signInSheet) { sheet in
                NavigationStack {
                    OrganisationSignInScreen(flow: sheet.flow, pairing: sheet.pairing) {
                        model.reload()
                    }
                }
            }
            .confirmationDialog(
                removing.map { "Remove \($0.displayName)?" } ?? "",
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
            .onOpenURL { url in
                // `lumenbox://pair#…`: the QR code a signed-in page showed for this phone.
                signInSheet = model.open(url)
            }
        }
    }
}
