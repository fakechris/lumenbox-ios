import Foundation
import LumenBoxPush
import LumenBoxStorage
import SwiftUI

struct PushPreferencesScreen: View {
    let connection: InstallationConnection
    let store: InstallationStore
    let pushDelegate: PushNotificationDelegate

    @State private var level: PushNotificationLevel = .needsYouAndCompletions
    @State private var quietHoursEnabled = false
    @State private var quietFrom = Date()
    @State private var quietUntil = Date()
    @State private var redactLockScreen = true
    @State private var loaded = false
    @State private var save = PushPreferencesSave()

    var body: some View {
        Form {
            Section(String(localized: "pref_level", table: "PushPreferences")) {
                Picker(String(localized: "pref_level", table: "PushPreferences"), selection: levelBinding) {
                    Text(String(localized: "pref_complete", table: "PushPreferences"))
                        .tag(PushNotificationLevel.needsYouAndCompletions)
                    Text(String(localized: "pref_needs_you", table: "PushPreferences"))
                        .tag(PushNotificationLevel.needsYouOnly)
                    Text(String(localized: "pref_off", table: "PushPreferences"))
                        .tag(PushNotificationLevel.off)
                }
                .accessibilityIdentifier("push-preferences.level")
            }
            Section {
                Toggle(String(localized: "pref_quiet_hours", table: "PushPreferences"), isOn: quietHoursEnabledBinding)
                    .accessibilityIdentifier("push-preferences.quiet-hours")
                if quietHoursEnabled {
                    DatePicker(
                        String(localized: "pref_from", table: "PushPreferences"),
                        selection: quietFromBinding,
                        displayedComponents: .hourAndMinute
                    )
                    .accessibilityIdentifier("push-preferences.quiet-from")
                    DatePicker(
                        String(localized: "pref_until", table: "PushPreferences"),
                        selection: quietUntilBinding,
                        displayedComponents: .hourAndMinute
                    )
                    .accessibilityIdentifier("push-preferences.quiet-until")
                }
            } footer: {
                Text(String(localized: "pref_timezone", table: "PushPreferences") + TimeZone.current.identifier)
            }
            Section {
                Toggle(String(localized: "pref_redact", table: "PushPreferences"), isOn: redactionBinding)
                    .accessibilityIdentifier("push-preferences.redact-lock-screen")
                Text(String(localized: "pref_redact_detail", table: "PushPreferences"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section {
                switch save.status {
                case .failed, .saved:
                    let message = save.status == .failed
                        ? String(localized: "pref_failed", table: "PushPreferences")
                        : String(localized: "pref_saved", table: "PushPreferences")
                    Label(message, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    Button("Try again") { saveAndSync() }
                        .accessibilityIdentifier("push-preferences.sync")
                default:
                    Button(String(localized: "pref_sync", table: "PushPreferences")) { saveAndSync() }
                        .disabled(!loaded || save.status == .saving)
                        .accessibilityIdentifier("push-preferences.sync")
                }
                if save.status == .saving {
                    ProgressView()
                } else if save.status == .synced {
                    Text(String(localized: "pref_synced", table: "PushPreferences"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(String(localized: "pref_navigation_title", table: "PushPreferences"))
        .task {
            let reloaded = store.reloadConnectionsFromDisk()
            let preferences = pushDelegate.preferences(for: connection)
            level = preferences.level
            if let quietHours = preferences.quietHours {
                quietHoursEnabled = true
                quietFrom = date(for: quietHours.startLocalTime)
                quietUntil = date(for: quietHours.endLocalTime)
            }
            redactLockScreen = reloaded
                ? (store.connection(byId: connection.id)?.redactLockScreenNotifications ?? true)
                : true
            loaded = true
        }
    }

    private var levelBinding: Binding<PushNotificationLevel> {
        Binding(get: { level }, set: { value in
            level = value
            if loaded { saveAndSync(changingLevel: value) }
        })
    }

    private var quietHoursEnabledBinding: Binding<Bool> {
        Binding(get: { quietHoursEnabled }, set: { value in
            quietHoursEnabled = value
            if loaded { saveAndSync() }
        })
    }

    private var quietFromBinding: Binding<Date> {
        Binding(get: { quietFrom }, set: { value in
            quietFrom = value
            if loaded { saveAndSync(debounced: true) }
        })
    }

    private var quietUntilBinding: Binding<Date> {
        Binding(get: { quietUntil }, set: { value in
            quietUntil = value
            if loaded { saveAndSync(debounced: true) }
        })
    }

    private var redactionBinding: Binding<Bool> {
        Binding(get: { redactLockScreen }, set: { enabled in
            redactLockScreen = enabled
            guard loaded else { return }
            do {
                try store.setLockScreenRedaction(enabled, forConnectionId: connection.id)
            } catch {
                redactLockScreen = !enabled
            }
        })
    }

    private func saveAndSync(debounced: Bool = false, changingLevel: PushNotificationLevel? = nil) {
        let quietHours = quietHoursEnabled
            ? QuietHoursPreference(
                startLocalTime: timeString(quietFrom),
                endLocalTime: timeString(quietUntil),
                timezone: TimeZone.current.identifier
            )
            : nil
        let preferences = ConnectionPushPreferences(level: changingLevel ?? level, quietHours: quietHours)
        save.submit(preferences, debounced: debounced) { preferences in
            let synced: Bool
            if changingLevel == nil {
                synced = try await pushDelegate.updatePreferences(
                    for: connection, preferences: preferences, preservingLevel: true
                )
            } else {
                synced = try await pushDelegate.updatePreferences(for: connection, preferences: preferences)
            }
            level = pushDelegate.preferences(for: connection).level
            return synced
        }
    }

    private func timeString(_ date: Date) -> String {
        let components = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
    }

    private func date(for time: String) -> Date {
        let values = time.split(separator: ":").compactMap { Int($0) }
        guard values.count == 2 else { return Date() }
        var components = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        components.hour = values[0]
        components.minute = values[1]
        return Calendar.current.date(from: components) ?? Date()
    }
}
