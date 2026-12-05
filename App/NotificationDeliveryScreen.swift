import LumenBoxAuth
import LumenBoxContract
import LumenBoxPush
import LumenBoxStorage
import SwiftUI
import UserNotifications

/// Why a banner may not have arrived for one installation (`INV-2701`): each link on its way —
/// the system's leave, this phone's registration, what the installation was told, its level, its
/// quiet hours, Focus, the last push to reach this phone, and whether the installation can be
/// asked now — passed, blocked, or one this app cannot see, with what to do where it does not
/// (`NotificationDeliveryDiagnosis`). The links the server owns are named here and waited for
/// there.
struct NotificationDeliveryScreen: View {
    let pushDelegate: PushNotificationDelegate

    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var chosenId: String?
    @State private var facts: DeliveryFacts?
    @State private var reading = false
    @State private var openingPreferences = false

    private var installation: InstallationConnection? {
        model.installations.first { $0.id == chosenId } ?? model.currentInstallation
    }

    var body: some View {
        List {
            if model.installations.count > 1 {
                Picker("The installation", selection: Binding(get: { installation?.id ?? "" }, set: { chosenId = $0 })) {
                    ForEach(model.installations) { installation in
                        Text(installation.displayName).tag(installation.id)
                    }
                }
            }
            if let facts {
                let reports = NotificationDeliveryDiagnosis.report(facts)
                Section {
                    switch NotificationDeliveryDiagnosis.stoppedAt(in: reports) {
                    case let link?:
                        Label {
                            LabeledContent("Stopped here") {
                                Text(LinkWords.name(link))
                            }
                        } icon: {
                            Image(systemName: "hand.raised")
                        }
                        .foregroundStyle(.orange)
                        Text("Everything before it passed; nothing after it was reached.")
                    case nil:
                        Label("Everything on this phone is in order.", systemImage: "checkmark.circle")
                        Text("What is left is the server's own: its last decision, and a test notification. Both wait for the server.")
                    }
                }
                Section {
                    ForEach(reports, id: \.link) { report in
                        row(report)
                    }
                }
            }
            Section {
                Button("Read again") { Task { await read() } }
                    .disabled(reading)
            }
        }
        .navigationTitle("Why didn't I get a notification?")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $openingPreferences) {
            if let installation {
                PushPreferencesScreen(connection: installation, store: model.store, pushDelegate: pushDelegate)
            }
        }
        .task(id: installation?.id) { await read() }
    }

    /// What the app can find out now, link by link: the system's leave, this phone's token, what
    /// the installation was told, and — asked for — whether it answers.
    private func read() async {
        guard let installation else {
            facts = nil
            return
        }
        reading = true
        defer { reading = false }
        let permission = await DeliveryFacts.Permission.now()
        let reachability: DeliveryFacts.Reachability
        if installation.kind == .personalMac {
            reachability = switch InstallationStanding.of(model.personal.phase) {
            case .connected: .reachable
            case .asleep: .asleep
            case .reconnecting, .signInExpired, .unreachable, nil: .unreachable
            }
        } else {
            let standing = await model.standing(of: installation)
            reachability = standing.isReachable ? .reachable : .unreachable
        }
        let preferences = pushDelegate.preferences(for: installation)
        facts = DeliveryFacts(
            permission: permission,
            hasPushToken: pushDelegate.hasPushToken,
            toldAt: pushDelegate.toldAt(installation),
            level: preferences.level,
            quietHours: preferences.quietHours,
            lastWake: pushDelegate.wakeRecords.last { $0.connId == installation.connId },
            reachability: reachability,
            now: Date()
        )
    }

    private func row(_ report: LinkReport) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text(LinkWords.name(report.link))
            } icon: {
                switch report.verdict {
                case .passed:
                    Image(systemName: "checkmark.circle").foregroundStyle(.green)
                case .blocked:
                    Image(systemName: "xmark.circle").foregroundStyle(.orange)
                case .cannotSee:
                    Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
                }
            }
            if let facts {
                Text(LinkWords.detail(report, facts: facts, macName: installation?.displayName ?? ""))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let fix = report.fix {
                Button(LinkWords.fix(fix)) { act(fix) }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
        }
        .padding(.vertical, 2)
    }

    private func act(_ fix: NotificationFix) {
        switch fix {
        case .askPermission:
            Task {
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
                await read()
            }
        case .openSettings:
            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
        case .registerAgain:
            #if !targetEnvironment(simulator)
            UIApplication.shared.registerForRemoteNotifications()
            #endif
            // The token comes back to the app's delegate; read again, which says whether it did.
            Task { await read() }
        case .tellInstallationAgain:
            Task {
                if let installation { await pushDelegate.tellAgain(installation) }
                await read()
            }
        case .changeLevel, .changeQuietHours:
            openingPreferences = true
        case .reconnect:
            Task {
                if installation?.kind == .personalMac { await model.personal.reconnectNow() }
                await read()
            }
        }
    }
}

/// The words of each link, of what to do about it, and of how it stands (`NotificationDeliveryScreen`).
private enum LinkWords {
    static func name(_ link: NotificationLink) -> String {
        switch link {
        case .permission: String(localized: "The system's leave")
        case .pushToken: String(localized: "This phone's registration")
        case .toldInstallation: String(localized: "What the installation was told")
        case .level: String(localized: "The installation's level")
        case .quietHours: String(localized: "Quiet hours")
        case .focus: String(localized: "Focus")
        case .lastWake: String(localized: "The last push to reach this phone")
        case .reachable: String(localized: "The installation now")
        }
    }

    static func fix(_ fix: NotificationFix) -> String {
        switch fix {
        case .askPermission: String(localized: "Ask the system")
        case .openSettings: String(localized: "Open Settings")
        case .registerAgain: String(localized: "Register again")
        case .tellInstallationAgain: String(localized: "Tell it again")
        case .changeLevel: String(localized: "Change the level")
        case .changeQuietHours: String(localized: "Change quiet hours")
        case .reconnect: String(localized: "Reconnect")
        }
    }

    /// How a link stands, in a sentence: what is so, with the time where there is one.
    static func detail(_ report: LinkReport, facts: DeliveryFacts, macName: String) -> String {
        switch report.verdict {
        case .cannotSee:
            return String(localized: "This app cannot see whether a Focus holds its notifications. Look in Control Center.")
        case .passed:
            switch report.link {
            case .permission: return String(localized: "Allowed.")
            case .pushToken: return String(localized: "Registered with the push gateway.")
            case .toldInstallation: return L10n.format("Told %@", when(facts.toldAt))
            case .level: return String(localized: "On.")
            case .quietHours: return String(localized: "Outside them now.")
            case .focus: return ""
            case .lastWake:
                let outcome = facts.lastWake?.outcome == .fallback
                    ? String(localized: "not read out")
                    : String(localized: "read out")
                return L10n.format("%@ · %@", when(facts.lastWake?.at), outcome)
            case .reachable: return String(localized: "It can be asked what a wake was for.")
            }
        case .blocked(let block):
            switch block {
            case .permissionNotAsked: return String(localized: "The system was not asked yet.")
            case .permissionDenied: return String(localized: "Notifications are off for this app in Settings.")
            case .noPushToken: return String(localized: "No token from the push gateway: nothing can wake this phone.")
            case .notTold: return String(localized: "Not told under this pairing.")
            case .off: return String(localized: "Off for this installation.")
            case .quietUntil(let until): return L10n.format("Quiet until %@", until.formatted(date: .omitted, time: .shortened))
            case .neverWoken: return String(localized: "No push for this installation has reached this phone.")
            case .asleep: return L10n.format("%@ is asleep: a banner says only that something needs you.", macName)
            case .unreachable: return String(localized: "It cannot be reached: a banner says only that something needs you.")
            }
        }
    }

    /// A time as the person reads it: how long ago, or that it never was.
    private static func when(_ date: Date?) -> String {
        guard let date else { return String(localized: "Never") }
        return date.formatted(.relative(presentation: .named))
    }
}
