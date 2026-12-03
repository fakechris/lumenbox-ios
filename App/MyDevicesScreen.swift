import LumenBoxAuth
import LumenBoxContract
import LumenBoxStorage
import SwiftUI

/// One installation on this phone (`docs/110 §0.2`): what waits there, its devices, and leaving it.
struct InstallationScreen: View {
    let installation: InstallationConnection
    let pushDelegate: PushNotificationDelegate
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                NavigationLink {
                    NeedsYouScreen(flow: model.inbox(for: installation))
                } label: {
                    HStack {
                        Text("Needs you")
                        Spacer()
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
                NavigationLink("Conversations") {
                    ConversationsScreen(flow: model.conversations(for: installation))
                }
                NavigationLink("Board") {
                    BoardScreen(flow: model.board(for: installation), conversations: model.conversations(for: installation))
                }
                NavigationLink("Read-only desktop") {
                    DesktopScreen(flow: model.makeDesktopsFlow(for: installation), installationId: installation.id)
                }
                NavigationLink("My devices") {
                    MyDevicesScreen(installation: installation, pushDelegate: pushDelegate)
                }
            } footer: {
                Text(installation.serverOriginOrRelayURL)
            }
            Section {
                Button("Sign out", role: .destructive) {
                    Task {
                        await pushDelegate.prepareForRemoval(installation)
                        model.signOut(installation)
                    }
                }
            } footer: {
                Text("Signing out removes this installation and its data from this phone.")
            }
        }
        .navigationTitle(installation.displayName)
        .navigationBarTitleDisplayMode(.inline)
        // What waits is kept current from the installation's changes from here on, whichever screen
        // is shown — the list above follows its count (`INV-2664`).
        .task { await model.watchChanges(for: installation) }
        .onDisappear { model.unwatchChanges(for: installation) }
        .onChange(of: model.installations, initial: false) { _, installations in
            // `401 access-removed`, the device removed from elsewhere, signed out: back to the list.
            if !installations.contains(where: { $0.id == installation.id }) { dismiss() }
        }
    }
}

/// `GET /api/v1/devices` and `DELETE /api/v1/devices/{id}`: the person's signed-in devices, and
/// removing one. Removing this device ends its own session, and the screen with it.
struct MyDevicesScreen: View {
    let installation: InstallationConnection
    let pushDelegate: PushNotificationDelegate
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var devices: [Device] = []
    @State private var loading = true
    @State private var problem: String?
    @State private var revoking: Device?

    private var session: DeviceSession { model.session(for: installation) }

    var body: some View {
        List {
            if let problem {
                Section {
                    Text(problem)
                }
            }
            ForEach(devices) { device in
                row(device)
                    .swipeActions(edge: .trailing) {
                        Button("Remove", systemImage: "trash", role: .destructive) {
                            revoking = device
                        }
                    }
            }
        }
        .overlay {
            if loading {
                ProgressView()
            } else if devices.isEmpty, problem == nil {
                ContentUnavailableView("No devices", systemImage: "iphone", description: Text("Nothing is signed in."))
            }
        }
        .navigationTitle("My devices")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await load()
        }
        .refreshable {
            await load()
        }
        .onChange(of: model.installations, initial: false) { _, installations in
            // This device was removed, access was removed, the person signed out: back to the list.
            if !installations.contains(where: { $0.id == installation.id }) { dismiss() }
        }
        .confirmationDialog(
            revoking.map { L10n.format("Remove %@?", $0.name) } ?? "",
            isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
            titleVisibility: .visible
        ) {
            Button("Remove", role: .destructive) {
                if let device = revoking { Task { await revoke(device) } }
            }
            Button("Cancel", role: .cancel) { revoking = nil }
        } message: {
            Text(revoking?.current == true
                ? "This is this device. It signs out here and this installation's data is deleted."
                : "The device has to sign in again to see anything.")
        }
    }

    private func row(_ device: Device) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(device.name)
                if device.current {
                    Text("This device")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.fill.tertiary, in: Capsule())
                }
            }
            Text(detail(device))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func detail(_ device: Device) -> String {
        var parts = [device.platform]
        if let lastUsedAt = device.lastUsedAt, let date = APITime.parse(lastUsedAt) {
            parts.append(L10n.format("last used %@", date.formatted(.relative(presentation: .named))))
        }
        return parts.joined(separator: ", ")
    }

    private func load() async {
        do {
            devices = try await session.devices()
            problem = nil
        } catch let error as DeviceSessionError {
            problem = error.sentence
        } catch {
            problem = DeviceSessionError.unexpectedResponse("DevicePage").sentence
        }
        loading = false
    }

    private func revoke(_ device: Device) async {
        revoking = nil
        if device.current { await pushDelegate.prepareForRemoval(installation) }
        do {
            try await session.revokeDevice(device.id)
        } catch let error as DeviceSessionError {
            problem = error.sentence
        } catch {
            problem = DeviceSessionError.unexpectedResponse("DeviceEnded").sentence
        }
        await load()
    }
}
