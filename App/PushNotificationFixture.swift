#if DEBUG
import Foundation
import LumenBoxPush
import LumenBoxStorage
import SwiftUI

struct PushNotificationFixture: View {
    static let launchArgument = "--push-notification-fixture"

    private static let installationID = "debug-push-fixture"
    static let connectionID = "c_debug_push_fixture"

    private enum Status {
        case starting
        case failed
        case removed

        var text: String {
            switch self {
            case .starting: String(localized: "push_fixture_starting", table: "PushPreferences")
            case .failed: String(localized: "push_fixture_failed", table: "PushPreferences")
            case .removed: String(localized: "push_fixture_removed", table: "PushPreferences")
            }
        }
    }

    let pushDelegate: PushNotificationDelegate

    @State private var store: InstallationStore?
    @State private var connection: InstallationConnection?
    @State private var presentingPreferences = false
    @State private var status = Status.starting
    @State private var savedLevel = ""
    @State private var redactLockScreen = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(String(localized: "push_fixture_description", table: "PushPreferences"))
                        .accessibilityIdentifier("push-fixture.description")
                    Text(Self.connectionID)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("push-fixture.connection-id")
                }
                if let connection {
                    Section {
                        Button(String(localized: "pref_title", table: "PushPreferences")) {
                            presentingPreferences = true
                        }
                        .accessibilityIdentifier("push-fixture.preferences")
                        Button(String(localized: "push_fixture_remove", table: "PushPreferences"), role: .destructive) {
                            removeConnection()
                        }
                        .accessibilityIdentifier("push-fixture.remove")
                    }
                    Section {
                        Text(String.localizedStringWithFormat(
                            String(localized: "push_fixture_saved_level_format", table: "PushPreferences"),
                            savedLevel
                        ))
                            .accessibilityIdentifier("push-fixture.saved-level")
                        Text(redactLockScreen
                            ? String(localized: "push_fixture_redacted", table: "PushPreferences")
                            : String(localized: "push_fixture_not_redacted", table: "PushPreferences"))
                            .accessibilityIdentifier("push-fixture.redaction")
                    }
                } else {
                    Text(status.text)
                        .accessibilityIdentifier("push-fixture.status")
                }
            }
            .navigationTitle(String(localized: "push_fixture_title", table: "PushPreferences"))
            .task {
                if store == nil { await setup() }
            }
            .sheet(isPresented: $presentingPreferences, onDismiss: refreshSnapshot) {
                if let store, let connection {
                    NavigationStack {
                        PushPreferencesScreen(connection: connection, store: store, pushDelegate: pushDelegate)
                    }
                }
            }
        }
    }

    @MainActor
    private func setup() async {
        guard store == nil else { return }
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
            let connection = InstallationConnection(
                id: Self.installationID,
                connId: Self.connectionID,
                kind: .organisation,
                displayName: String(localized: "push_fixture_connection_name", table: "PushPreferences"),
                serverOriginOrRelayURL: "https://push-fixture.invalid"
            )
            try store.addConnection(connection)
            self.store = store
            self.connection = connection
            await pushDelegate.updateConnections([connection], store: store, transports: [:])
            refreshSnapshot()
        } catch {
            status = .failed
        }
    }

    @MainActor
    private func refreshSnapshot() {
        guard let store,
              let connection = store.connection(byId: Self.installationID) else {
            self.connection = nil
            status = .removed
            return
        }
        self.connection = connection
        savedLevel = pushDelegate.preferences(for: connection).level.rawValue
        redactLockScreen = connection.redactLockScreenNotifications
    }

    @MainActor
    private func removeConnection() {
        guard let store, let connection else { return }
        Task {
            await pushDelegate.prepareForRemoval(connection)
            do {
                try store.wipeConnection(id: connection.id)
                await pushDelegate.updateConnections([], store: store, transports: [:])
                self.connection = nil
                status = .removed
            } catch {
                status = .failed
            }
        }
    }
}
#endif
