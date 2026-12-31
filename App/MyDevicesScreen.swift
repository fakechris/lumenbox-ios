import LumenBoxAuth
import LumenBoxContract
import LumenBoxStorage
import SwiftUI

/// One installation on this phone, as 我 shows it (`docs/110 §0.2`, `INV-2697`): how it stands, its
/// read-only desktop, and leaving it. Its notifications and its devices are parts of 我 themselves
/// (`INV-2701`). What waits in it, its conversations and its work are the other tabs' own.
struct InstallationScreen: View {
    let installation: InstallationConnection
    let pushDelegate: PushNotificationDelegate
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingForget = false
    @State private var confirmingSignOut = false

    private var isPersonalMac: Bool { installation.kind == .personalMac }
    private var flow: PersonalMacFlow { model.personal(installation.id) }
    /// The Mac's name as it is shown, when it is paired; the app's words otherwise.
    private var macName: String { flow.displayName ?? String(localized: "Personal Mac") }

    var body: some View {
        List {
            if model.currentInstallation?.id != installation.id {
                Button("Switch to this connection") {
                    model.selectInstallation(installation.id)
                    dismiss()
                }
            }
            if isPersonalMac {
                Section { standing }
            }
            Section {
                NavigationLink("Read-only desktop") {
                    DesktopScreen(
                        flow: model.makeDesktopsFlow(for: installation),
                        installationId: installation.id
                    )
                }
                .disabled(isPersonalMac && flow.isAsleepOrAway)
            } footer: {
                if isPersonalMac {
                    Text(flow.isAsleepOrAway
                        ? "Read-only desktop is available while the Mac is connected."
                        : "Watch an agent's desktop in read-only mode without sending clicks or keystrokes.")
                } else {
                    Text(installation.serverOriginOrRelayURL)
                }
            }
            Section {
                if isPersonalMac {
                    Button("Forget this Mac", role: .destructive) {
                        confirmingForget = true
                    }
                } else {
                    Button("Sign out", role: .destructive) {
                        confirmingSignOut = true
                    }
                    .accessibilityIdentifier("installation.sign-out")
                }
            } footer: {
                Text(isPersonalMac
                    ? "The Mac stays as it is; this phone pairs again to reach it."
                    : "Signing out removes this installation and its data from this phone.")
            }
        }
        .navigationTitle(installation.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .task { if isPersonalMac { await flow.refresh() } }
        .refreshable { if isPersonalMac { await flow.refresh() } }
        .onChange(of: model.installations, initial: false) { _, installations in
            // `401 access-removed`, the device removed, signed out, the Mac forgotten: back out.
            if !installations.contains(where: { $0.id == installation.id }) { dismiss() }
        }
        // Asked first here as it is in 我: signing out deletes what this phone holds.
        .alert(
            L10n.format("Sign out of %@?", installation.displayName),
            isPresented: $confirmingSignOut
        ) {
            Button("Sign out", role: .destructive) {
                Task {
                    await pushDelegate.prepareForRemoval(installation)
                    model.signOut(installation)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(RemovalCopy.message(for: installation))
        }
        // Names the Mac, and says what goes (`INV-2666`).
        .confirmationDialog(
            L10n.format("Forget %@?", macName),
            isPresented: Binding(get: { confirmingForget }, set: { if !$0 { confirmingForget = false } }),
            titleVisibility: .visible
        ) {
            Button("Forget", role: .destructive) {
                Task {
                    await pushDelegate.prepareForRemoval(installation)
                    await model.forgetPersonalMac(installation)
                }
            }
            Button("Cancel", role: .cancel) { confirmingForget = false }
        } message: {
            Text(RemovalCopy.personalMac(named: macName))
        }
    }

    /// The personal Mac's banner (`docs/110 §3.3`): asleep since it was last seen, reaching it
    /// again, or connected.
    @ViewBuilder
    private var standing: some View {
        switch flow.phase {
        case .sleeping(let lastSeenAt, _):
            Label {
                LabeledContent("The Mac is asleep") {
                    Text(L10n.format("last seen %@", Self.when(lastSeenAt)))
                }
            } icon: {
                Image(systemName: "moon.zzz")
            }
            reconnect
        case .reconnecting(let lastSeenAt):
            Label {
                LabeledContent("Reaching the Mac…") {
                    if let lastSeenAt {
                        Text(L10n.format("last seen %@", Self.when(lastSeenAt)))
                    }
                }
            } icon: {
                Image(systemName: "arrow.triangle.2.circlepath")
            }
            reconnect
        case .online(let path):
            Label {
                LabeledContent("Connected") {
                    Text(path == .direct ? "on its network" : "through the relay")
                }
            } icon: {
                Image(systemName: "checkmark.circle")
            }
        case .scanning(let problem):
            if flow.displayName != nil {
                Label("Not connected", systemImage: "wifi.slash")
            } else {
                Label(problem?.message ?? "Not paired", systemImage: "questionmark.circle")
            }
        case .confirming:
            Label("Not paired", systemImage: "questionmark.circle")
        case .pairing:
            Label("Pairing…", systemImage: "person.crop.rectangle.badge.plus")
        }
    }

    /// Asks for the Mac now, not when the backoff says (`PersonalMacFlow.reconnectNow`,
    /// `INV-2666`), while it is out of reach or asleep.
    private var reconnect: some View {
        Button("Reconnect") { Task { await flow.reconnectNow() } }
            // Held only while the ask is still reaching, so a second one cannot cut across the
            // first's handshake; not through a backoff, which this is here to bypass.
            .disabled(flow.reachingNow)
    }

    private static func when(_ iso: String) -> String {
        guard let date = APITime.parse(iso) else { return iso }
        return date.formatted(.relative(presentation: .named))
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
