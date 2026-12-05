import Foundation

/// A link on the way of a banner to this phone (`INV-2701`), in its order: from the system's leave
/// down to the installation being reachable. The links the server owns — its last decision, a
/// test notification it sends — are not among them: they wait for the server.
public enum NotificationLink: String, CaseIterable, Codable, Sendable {
    /// The system's leave to show notifications.
    case permission
    /// This phone is registered for pushes.
    case pushToken
    /// The installation was told this phone's push.
    case toldInstallation
    /// Notifications are on for the installation.
    case level
    /// It is not the installation's quiet hours.
    case quietHours
    /// A Focus is not holding the app's notifications.
    case focus
    /// The extension was called for a push of this installation.
    case lastWake
    /// The installation can be asked what the wake was for.
    case reachable
}

/// Why a link is blocked.
public enum NotificationBlock: Equatable, Sendable {
    /// The system was not asked yet.
    case permissionNotAsked
    /// The person said no to the system, or the app's alerts are off in its settings.
    case permissionDenied
    /// No token from the push gateway: this phone is registered with none of the installations.
    case noPushToken
    /// Not under the installation's present pairing.
    case notTold
    /// Off for this installation.
    case off
    /// Quiet hours now, over at the time.
    case quietUntil(Date)
    /// No push of this installation ever reached this phone's extension.
    case neverWoken
    /// A personal Mac asleep: a banner says only its fallback, naming no item.
    case asleep
    /// Nothing answered: the same.
    case unreachable
}

/// What to do about a blocked link.
public enum NotificationFix: Equatable, Sendable {
    case askPermission
    case openSettings
    case registerAgain
    case tellInstallationAgain
    case changeLevel
    case changeQuietHours
    case reconnect
}

public enum LinkVerdict: Equatable, Sendable {
    case passed
    case blocked(NotificationBlock)
    /// This app cannot see the link: the person looks for themselves.
    case cannotSee
}

/// One link: how it stands, and what to do where it does not.
public struct LinkReport: Equatable, Sendable {
    public let link: NotificationLink
    public let verdict: LinkVerdict
    public let fix: NotificationFix?

    public init(link: NotificationLink, verdict: LinkVerdict, fix: NotificationFix?) {
        self.link = link
        self.verdict = verdict
        self.fix = fix
    }

    public var isBlocked: Bool {
        if case .blocked = verdict { return true }
        return false
    }
}

/// What the app found about one installation, as `NotificationDeliveryDiagnosis` reads it: the
/// system's settings, this phone's registration, what was told the installation and when, and
/// when its last push reached this phone.
public struct DeliveryFacts: Equatable, Sendable {
    public enum Permission: Equatable, Sendable {
        case notDetermined
        case allowed
        case denied
    }

    public enum Reachability: Equatable, Sendable {
        /// Not asked.
        case notChecked
        case reachable
        case asleep
        case unreachable
    }

    public var permission: Permission
    /// A token from the push gateway is held, so one was had from the system.
    public var hasPushToken: Bool
    /// When the installation last took this phone's push under its present pairing.
    public var toldAt: Date?
    public var level: PushNotificationLevel
    public var quietHours: QuietHoursPreference?
    public var lastWake: WakeRecord?
    public var reachability: Reachability
    public var now: Date

    public init(
        permission: Permission,
        hasPushToken: Bool,
        toldAt: Date?,
        level: PushNotificationLevel,
        quietHours: QuietHoursPreference?,
        lastWake: WakeRecord?,
        reachability: Reachability,
        now: Date
    ) {
        self.permission = permission
        self.hasPushToken = hasPushToken
        self.toldAt = toldAt
        self.level = level
        self.quietHours = quietHours
        self.lastWake = lastWake
        self.reachability = reachability
        self.now = now
    }
}

/// Says, link by link, where a banner stops on its way to this phone.
public enum NotificationDeliveryDiagnosis {
    /// Every link in its order, each with how it stands and what to do where it does not.
    public static func report(_ facts: DeliveryFacts) -> [LinkReport] {
        let permission: LinkVerdict = switch facts.permission {
        case .allowed: .passed
        case .notDetermined: .blocked(.permissionNotAsked)
        case .denied: .blocked(.permissionDenied)
        }
        let permissionFix: NotificationFix? = switch facts.permission {
        case .allowed: nil
        case .notDetermined: .askPermission
        case .denied: .openSettings
        }
        let quiet = facts.quietHours.flatMap { quietUntil($0, now: facts.now) }
        let reach: LinkVerdict = switch facts.reachability {
        case .notChecked, .reachable: .passed
        case .asleep: .blocked(.asleep)
        case .unreachable: .blocked(.unreachable)
        }
        return [
            LinkReport(link: .permission, verdict: permission, fix: permissionFix),
            LinkReport(link: .pushToken, verdict: facts.hasPushToken ? .passed : .blocked(.noPushToken), fix: facts.hasPushToken ? nil : .registerAgain),
            LinkReport(link: .toldInstallation, verdict: facts.toldAt == nil ? .blocked(.notTold) : .passed, fix: facts.toldAt == nil ? .tellInstallationAgain : nil),
            LinkReport(link: .level, verdict: facts.level == .off ? .blocked(.off) : .passed, fix: facts.level == .off ? .changeLevel : nil),
            LinkReport(link: .quietHours, verdict: quiet.map { .blocked(.quietUntil($0)) } ?? .passed, fix: quiet == nil ? nil : .changeQuietHours),
            // No API says whether a Focus is on: the person looks, in Control Center.
            LinkReport(link: .focus, verdict: .cannotSee, fix: .openSettings),
            LinkReport(link: .lastWake, verdict: facts.lastWake == nil ? .blocked(.neverWoken) : .passed, fix: nil),
            LinkReport(link: .reachable, verdict: reach, fix: reach.isBlocked ? .reconnect : nil),
        ]
    }

    /// Where a banner stops: the first link blocked. A link this app cannot see stops nothing it
    /// can know of, so it is not the answer; the row says the person looks.
    public static func stoppedAt(in reports: [LinkReport]) -> NotificationLink? {
        reports.first(where: \.isBlocked)?.link
    }

    /// Whether it is the installation's quiet hours at `now`, and until when: its own times, in its
    /// own time zone, across midnight where they cross it.
    public static func quietUntil(_ hours: QuietHoursPreference, now: Date) -> Date? {
        guard let zone = TimeZone(identifier: hours.timezone),
              let start = clock(hours.startLocalTime), let end = clock(hours.endLocalTime), start != end else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let today = calendar.startOfDay(for: now)
        let startToday = today.addingTimeInterval(start)
        let endToday = today.addingTimeInterval(end)
        if start < end {
            return now >= startToday && now < endToday ? endToday : nil
        }
        // Across midnight: the evening's part, or the morning's.
        if now >= startToday { return endToday.addingTimeInterval(86_400) }
        if now < endToday { return endToday }
        return nil
    }

    /// `HH:MM` as seconds from midnight.
    private static func clock(_ time: String) -> TimeInterval? {
        let parts = time.split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return TimeInterval(hour * 3_600 + minute * 60)
    }
}

private extension LinkVerdict {
    var isBlocked: Bool {
        if case .blocked = self { return true }
        return false
    }
}
