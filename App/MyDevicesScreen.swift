import LumenBoxAuth
import LumenBoxContract
import LumenBoxStorage
import SwiftUI

/// One installation on this phone (`docs/110 §0.2`): its devices, and leaving it.
struct InstallationScreen: View {
    let installation: InstallationConnection
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                NavigationLink("My devices") {
                    MyDevicesScreen(session: model.session(for: installation))
                }
            } footer: {
                Text(installation.serverOriginOrRelayURL)
            }
            Section {
                Button("Sign out", role: .destructive) {
                    model.signOut(installation)
                }
            } footer: {
                Text("Signing out removes this installation and its data from this phone.")
            }
        }
        .navigationTitle(installation.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // `401 access-removed`, the device removed from elsewhere, signed out: back to the list.
            for await event in model.session(for: installation).events {
                if case .ended = event {
                    dismiss()
                    return
                }
            }
        }
    }
}

/// `GET /api/v1/devices` and `DELETE /api/v1/devices/{id}`: the person's signed-in devices, and
/// removing one. Removing this device ends its own session.
struct MyDevicesScreen: View {
    let session: DeviceSession
    @Environment(\.dismiss) private var dismiss

    @State private var devices: [Device] = []
    @State private var loading = true
    @State private var problem: String?
    @State private var revoking: Device?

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
            await leaveWhenEnded()
        }
        .refreshable {
            await load()
        }
        .confirmationDialog(
            revoking.map { "Remove \($0.name)?" } ?? "",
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
            parts.append("last used " + date.formatted(.relative(presentation: .named)))
        }
        return parts.joined(separator: ", ")
    }

    private func load() async {
        do {
            devices = try await session.devices()
            problem = nil
        } catch let error as DeviceSessionError {
            problem = error.message
        } catch {
            problem = DeviceSessionError.unexpectedResponse("DevicePage").message
        }
        loading = false
    }

    private func revoke(_ device: Device) async {
        revoking = nil
        do {
            try await session.revokeDevice(device.id)
        } catch let error as DeviceSessionError {
            problem = error.message
        } catch {
            problem = DeviceSessionError.unexpectedResponse("DeviceEnded").message
        }
        await load()
    }

    private func leaveWhenEnded() async {
        for await event in session.events {
            if case .ended = event {
                dismiss()
                return
            }
        }
    }
}
