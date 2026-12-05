import Foundation
import LumenBoxPush
import LumenBoxStorage

/// What the diagnostics bundle holds (`INV-2701`): how each installation stands, its sync
/// watermark and its notifications, the wakes of the last thirty days, and loop ① in counts and
/// times — and nothing else. No credential, token, host name, installation name, connection id,
/// nor a word of anything said on an installation is in it; `DiagnosticsBundleTests` reads the
/// result back to be sure every word in it is the name of a state.
public enum DiagnosticsBundle {
    public static let format = "lumenbox-ios-diagnostics/1"

    /// One installation, as the bundle sees it: its kind and how it stands, never which.
    public struct Installation: Equatable, Sendable {
        public let kind: InstallationConnection.Kind
        /// `InstallationStanding.name`.
        public let standing: String
        /// The change ledger's position (`ConnectionOfflineStore.durableSeq`); nil with nothing read.
        public let sync: Int64?
        public let pushLevel: PushNotificationLevel
        public let quietHours: Bool
        /// When it last took this phone's push under its present pairing.
        public let toldAt: Date?

        public init(kind: InstallationConnection.Kind, standing: String, sync: Int64?, pushLevel: PushNotificationLevel, quietHours: Bool, toldAt: Date?) {
            self.kind = kind
            self.standing = standing
            self.sync = sync
            self.pushLevel = pushLevel
            self.quietHours = quietHours
            self.toldAt = toldAt
        }
    }

    public struct Input {
        public let madeAt: Date
        public let appVersion: String
        public let build: String
        public let systemVersion: String
        public let permission: DeliveryFacts.Permission
        public let hasPushToken: Bool
        public let installations: [Installation]
        public let wakes: [WakeRecord]
        public let loop: LoopStatistics

        public init(madeAt: Date, appVersion: String, build: String, systemVersion: String, permission: DeliveryFacts.Permission, hasPushToken: Bool, installations: [Installation], wakes: [WakeRecord], loop: LoopStatistics) {
            self.madeAt = madeAt
            self.appVersion = appVersion
            self.build = build
            self.systemVersion = systemVersion
            self.permission = permission
            self.hasPushToken = hasPushToken
            self.installations = installations
            self.wakes = wakes
            self.loop = loop
        }
    }

    /// The bundle as JSON with its keys in order.
    public static func make(_ input: Input) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(Document(input))
    }

    /// `lumenbox-diagnostics-20261204-2350.json`: when it was made, and nothing else.
    public static func name(for date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        return String(
            format: "lumenbox-diagnostics-%04d%02d%02d-%02d%02d.json",
            parts.year ?? 0, parts.month ?? 0, parts.day ?? 0, parts.hour ?? 0, parts.minute ?? 0
        )
    }

    // Written field by field, so nothing of the input reaches the bundle without being named here.
    private struct Document: Encodable {
        let format = DiagnosticsBundle.format
        let madeAt: String
        let app: App
        let notifications: Notifications
        let installations: [One]
        let wakes: [Wake]
        let loop: Loop

        init(_ input: Input) {
            madeAt = input.madeAt.formatted(.iso8601)
            app = App(version: input.appVersion, build: input.build, system: input.systemVersion)
            notifications = Notifications(permission: input.permission.name, pushToken: input.hasPushToken)
            installations = input.installations.map {
                One(kind: $0.kind.rawValue, standing: $0.standing, sync: $0.sync, pushLevel: $0.pushLevel.rawValue, quietHours: $0.quietHours, toldAt: $0.toldAt?.formatted(.iso8601))
            }
            // When and how each ended; not which connection it named.
            wakes = input.wakes.map { Wake(at: $0.at.formatted(.iso8601), outcome: $0.outcome.rawValue) }
            loop = Loop(input.loop)
        }

        struct App: Encodable {
            let version: String
            let build: String
            let system: String
        }

        struct Notifications: Encodable {
            let permission: String
            let pushToken: Bool
        }

        struct One: Encodable {
            let kind: String
            let standing: String
            let sync: Int64?
            let pushLevel: String
            let quietHours: Bool
            let toldAt: String?
        }

        struct Wake: Encodable {
            let at: String
            let outcome: String
        }

        struct Loop: Encodable {
            let days: Int
            let wakes: Int
            let taps: Int
            let answers: Int
            let answered: Int
            let medianSeconds: Double?
            let withinBudget: Int

            init(_ statistics: LoopStatistics) {
                days = statistics.days
                wakes = statistics.wakes
                taps = statistics.taps
                answers = statistics.answers
                answered = statistics.answered
                medianSeconds = statistics.medianSeconds
                withinBudget = statistics.withinBudget
            }
        }
    }
}

extension DeliveryFacts.Permission {
    /// Its name, for a diagnostics bundle.
    public var name: String {
        switch self {
        case .notDetermined: "notDetermined"
        case .allowed: "allowed"
        case .denied: "denied"
        }
    }
}
