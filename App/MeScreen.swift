import LumenBoxAuth
import LumenBoxContract
import LumenBoxStorage
import SwiftUI

/// The 我 tab (`INV-2697`): the installations on this phone (`docs/95 §4`, `docs/110 §0.2`) — how
/// each is reached and how many things wait there — how to add one, and, under each, its devices,
/// its notifications and leaving it. What waits in an installation, its conversations and its
/// work are the other tabs' own.
struct MeScreen: View {
    let pushDelegate: PushNotificationDelegate
    /// Pairing a personal Mac, opened from here.
    @Binding var pairingMac: Bool
    /// Sign-in to one more organisation, opened from here.
    let signIn: () -> Void

    @Environment(AppModel.self) private var model
    @State private var pushPreferencesFor: InstallationConnection?
    @State private var removing: InstallationConnection?

    private var hasPersonalMac: Bool {
        model.installations.contains { $0.kind == .personalMac }
    }

    var body: some View {
        List {
            Section {
                ForEach(model.installations) { installation in
                    NavigationLink {
                        InstallationScreen(installation: installation, pushDelegate: pushDelegate)
                    } label: {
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
            } header: {
                Text("Installations")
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
                Button(action: signIn) {
                    Label("Sign in to an organisation", systemImage: "building")
                }
            } footer: {
                Text("A personal Mac is added by scanning the QR code it shows.")
            }
        }
        .navigationTitle("Me")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $pushPreferencesFor) { connection in
            NavigationStack {
                PushPreferencesScreen(connection: connection, store: model.store, pushDelegate: pushDelegate)
            }
        }
        // What goes, named, by what the installation is (`INV-2666`): a Mac is forgotten here and
        // stays as it is; an organisation is signed out of.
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
            Text(removing.map(RemovalCopy.message(for:)) ?? "")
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
            return String(localized: "Personal Mac")
        }
    }

    private func relative(_ iso: String) -> String {
        guard let date = APITime.parse(iso) else { return iso }
        return date.formatted(.relative(presentation: .named))
    }
}
