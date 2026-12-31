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
/// (`NotificationDeliveryDiagnosis`). The links the server owns — what became of its recent
/// wakes, and a test wake — are its own reading, below (`PushDiagnosticsFlow`).
struct NotificationDeliveryScreen: View {
    let pushDelegate: PushNotificationDelegate

    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL
    @State private var chosenId: String?
    /// What was read last, and for which installation: shown only while that one is the one
    /// chosen, so an installation's facts are never said of another.
    @State private var reading: Reading?
    @State private var isReading = false
    /// Counted with each reading begun: one that answers under an older count was passed over —
    /// the installation was changed, or it was asked again — and overwrites nothing.
    @State private var readingsBegun = 0
    @State private var openingPreferences = false

    private struct Reading {
        let installationID: String
        let facts: DeliveryFacts
    }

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
            if let reading, reading.installationID == installation?.id {
                let reports = NotificationDeliveryDiagnosis.report(reading.facts)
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
                        Text("Every link before it that this app can see passed; nothing after it was reached.")
                    case nil:
                        // Nothing blocked is not everything in order: Focus is never this app's to see.
                        Label("Nothing on this phone blocks a banner.", systemImage: "checkmark.circle")
                        Text("Focus is not this app's to see: check Control Center. What else is left is the server's own: below.")
                    }
                }
                Section {
                    ForEach(reports, id: \.link) { report in
                        row(report)
                    }
                }
            }
            if let installation {
                Section {
                    serverSide(model.pushDiagnostics(for: installation), installation: installation)
                } header: {
                    Text("On the server's side")
                } footer: {
                    Text("The server keeps twenty wakes for seven days, since it started. A test wake is never held back, and comes in quiet hours too.")
                }
            }
            Section {
                Button("Read again") {
                    Task {
                        await read()
                        if let installation { await model.pushDiagnostics(for: installation).load() }
                    }
                }
                .disabled(isReading)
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
        // Keyed to the flow, not the installation: a replacement sign-in evicts the flow under the
        // same installation, and the next one is read on its own.
        .task(id: installation.map { ObjectIdentifier(model.pushDiagnostics(for: $0)) }) {
            if let installation { await model.pushDiagnostics(for: installation).load() }
        }
    }

    /// The server's own links (`PushDiagnosticsFlow`, `INV-2998`): how it reads what this device
    /// asked for, what became of its recent wakes — its reason with each — and a test wake, which
    /// goes the way any wake goes and is the newest entry after.
    @ViewBuilder
    private func serverSide(_ log: PushDiagnosticsFlow, installation: InstallationConnection) -> some View {
        if let read = log.diagnostics {
            // A reading that did not go through since: said, above what was read before.
            if let problem = log.lastProblem {
                problem.message
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            standing(read, log: log, installation: installation)
            ForEach(Array(read.items.enumerated()), id: \.offset) { _, wake in
                wakeRow(wake)
            }
            if read.items.isEmpty {
                Text("No wake is kept from the last seven days.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            testWake(log)
        } else if case .failed(let problem) = log.phase {
            VStack(alignment: .leading, spacing: 6) {
                problem.message
                Button("Try again") { Task { await log.load() } }
                    .buttonStyle(.borderless)
            }
            testWake(log)
        } else {
            HStack(spacing: 8) {
                ProgressView()
                Text("Reading the server's log…")
            }
        }
    }

    /// How the server reads what this device asked for: whether it wakes phones at all, whether
    /// this device is registered there, for what, and whether quiet hours hold now.
    @ViewBuilder
    private func standing(_ read: PushDiagnostics, log: PushDiagnosticsFlow, installation: InstallationConnection) -> some View {
        verdict(read.pushOn, name: String(localized: "The server's push"), detail: read.pushOn
            ? String(localized: "It can wake phones.")
            : String(localized: "It has no push gateway: nothing can be woken."))
        verdict(read.registered, name: String(localized: "This device there"), detail: read.registered
            ? String(localized: "Registered.")
            : String(localized: "Not registered: nothing can wake it from here."))
        if !read.registered {
            Button("Tell it again") {
                Task {
                    await pushDelegate.tellAgain(installation)
                    await log.load()
                }
            }
            .buttonStyle(.borderless)
            .font(.caption)
        }
        if let level = read.level {
            LabeledContent("Woken for") {
                Text(PushWords.level(level))
            }
        }
        if let quiet = read.quietNow {
            verdict(!quiet, name: String(localized: "Quiet hours"), detail: quiet
                ? String(localized: "They hold now.")
                : String(localized: "Outside them now."))
        }
    }

    /// A link of the server's own, passed or not: its name, and how it stands in a sentence.
    private func verdict(_ passed: Bool, name: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label {
                Text(name)
            } icon: {
                Image(systemName: passed ? "checkmark.circle" : "xmark.circle")
                    .foregroundStyle(passed ? AnyShapeStyle(.green) : AnyShapeStyle(.orange))
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    /// One wake: whether it got through, what it was for and when, and the server's reason.
    private func wakeRow(_ wake: PushDispatch) -> some View {
        let fate = PushWords.fate(wake.outcome)
        let colour: AnyShapeStyle = switch fate {
        case .sent: AnyShapeStyle(.green)
        case .held: AnyShapeStyle(.orange)
        case .unknown: AnyShapeStyle(.secondary)
        }
        let symbol = switch fate {
        case .sent: "checkmark.circle"
        case .held: "xmark.circle"
        case .unknown: "questionmark.circle"
        }
        let when = APITime.parse(wake.at)?.formatted(.relative(presentation: .named)) ?? wake.at
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .foregroundStyle(colour)
                Text(PushWords.outcome(wake.outcome))
                Spacer()
                Text(PushWords.kind(wake.kind))
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            Text(wake.reason)
                .font(.caption)
            Text(wake.gatewayError.map { L10n.format("%@ · Code: %@", when, $0) } ?? when)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    /// A test wake — the way any wake goes — and what came of the last one when it did not go.
    @ViewBuilder
    private func testWake(_ log: PushDiagnosticsFlow) -> some View {
        if log.testing {
            HStack(spacing: 8) {
                ProgressView()
                Text("Waking this device as a test…")
            }
        } else {
            Button("Send a test notification") { Task { await log.testWake() } }
        }
        if let problem = log.testProblem {
            problem.message
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    /// What the app can find out now, link by link: the system's leave, this phone's token, what
    /// the installation was told, and — asked for — whether it answers. Kept only where it is
    /// still the reading of the installation chosen, and the latest asked for.
    private func read() async {
        guard let installation else {
            readingsBegun += 1
            reading = nil
            isReading = false
            return
        }
        readingsBegun += 1
        let begun = readingsBegun
        isReading = true
        let read = await facts(of: installation)
        guard begun == readingsBegun else { return }
        reading = Reading(installationID: installation.id, facts: read)
        isReading = false
    }

    private func facts(of installation: InstallationConnection) async -> DeliveryFacts {
        let permission = await DeliveryFacts.Permission.now()
        let reachability: DeliveryFacts.Reachability
        if installation.kind == .personalMac {
            reachability = switch InstallationStanding.of(model.personal(installation.id).phase) {
            case .connected: .reachable
            case .asleep: .asleep
            case .reconnecting, .signInExpired, .unreachable, nil: .unreachable
            }
        } else {
            let standing = await model.standing(of: installation)
            reachability = standing.isReachable ? .reachable : .unreachable
        }
        let preferences = pushDelegate.preferences(for: installation)
        return DeliveryFacts(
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
            if let reading {
                Text(LinkWords.detail(report, facts: reading.facts, macName: installation?.displayName ?? ""))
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
                if let installation, installation.kind == .personalMac { await model.personal(installation.id).reconnectNow() }
                await read()
            }
        }
    }
}

/// The words of a wake: whether it got through — in three classes the server's outcomes fall
/// in — what it was for, and for what this device is woken (`NotificationDeliveryScreen`).
private enum PushWords {
    enum Fate: Equatable {
        case sent, held, unknown
    }

    /// Whether a wake got through, was held, or is of an outcome this app was not built with.
    static func fate(_ outcome: String) -> Fate {
        switch outcome {
        case "sent": .sent
        case "level", "quiet-hours", "daily-allowance", "not-registered", "push-off",
            "device-not-registered", "gateway-refused", "gateway-unreachable": .held
        default: .unknown
        }
    }

    /// How a wake stands: the server's reason under it says why.
    static func outcome(_ outcome: String) -> String {
        switch outcome {
        case "sent": String(localized: "Sent")
        // Held before the gateway, or on the way to this phone.
        case "device-not-registered", "gateway-refused", "gateway-unreachable": String(localized: "Not delivered")
        case "level", "quiet-hours", "daily-allowance", "not-registered", "push-off": String(localized: "Not sent")
        default: outcome
        }
    }

    /// What a wake was for: a notification kind, in this app's words where it has them.
    static func kind(_ kind: String?) -> String {
        switch kind {
        case "test": String(localized: "Test")
        case "approval": String(localized: "An approval")
        case "work": String(localized: "Work completed")
        case let kind?: kind
        case nil: String(localized: "A wake")
        }
    }

    /// For what this device is woken.
    static func level(_ level: String) -> String {
        switch level {
        case "needs-you": String(localized: "What needs you")
        case "needs-you-and-completions": String(localized: "What needs you and completions")
        default: level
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
            switch report.link {
            // No record kept is not that none came: what the phone keeps is thirty days and five
            // hundred at most, and beyond it this app cannot say.
            case .lastWake:
                return String(localized: "No wake of this installation is kept: this phone keeps thirty days, five hundred at most. Whether one came before that, this app cannot say.")
            default:
                return String(localized: "This app cannot see whether a Focus holds its notifications. Look in Control Center.")
            }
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
            case .notTold: return String(localized: "Not told what this phone has set now.")
            case .off: return String(localized: "Off for this installation.")
            case .quietUntil(let until): return L10n.format("Quiet until %@", until.formatted(date: .omitted, time: .shortened))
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
