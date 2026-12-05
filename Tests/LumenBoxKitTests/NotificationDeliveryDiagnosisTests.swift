import Foundation
import Testing
@testable import LumenBoxPush

/// Why a banner did not arrive, said link by link (`INV-2701`): where it stops, and what to do
/// there.
@Suite("Why a banner did not arrive, link by link")
struct NotificationDeliveryDiagnosisTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Everything in order, for one link at a time to be made wrong.
    private func passed(
        permission: DeliveryFacts.Permission = .allowed,
        hasPushToken: Bool = true,
        toldAt: Date? = NotificationDeliveryDiagnosisTests.now,
        level: PushNotificationLevel = .needsYouOnly,
        quietHours: QuietHoursPreference? = nil,
        lastWake: WakeRecord? = WakeRecord(at: NotificationDeliveryDiagnosisTests.now, connId: "c", outcome: .read),
        reachability: DeliveryFacts.Reachability = .reachable,
        at now: Date = NotificationDeliveryDiagnosisTests.now
    ) -> DeliveryFacts {
        DeliveryFacts(
            permission: permission, hasPushToken: hasPushToken, toldAt: toldAt, level: level,
            quietHours: quietHours, lastWake: lastWake, reachability: reachability, now: now
        )
    }

    @Test("With everything in order every link stands passed — but Focus, which nothing tells this app — and nowhere is where it stops")
    func allPassed() {
        let reports = NotificationDeliveryDiagnosis.report(passed())
        #expect(reports.map(\.link) == NotificationLink.allCases)
        #expect(reports.map(\.verdict) == [.passed, .passed, .passed, .passed, .passed, .cannotSee, .passed, .passed])
        #expect(reports.filter { $0.fix != nil }.map(\.link) == [.focus])
        #expect(reports.first { $0.link == .focus }?.fix == .openSettings)
        #expect(NotificationDeliveryDiagnosis.stoppedAt(in: reports) == nil)
    }

    @Test("Each link wrong on its own says why it is blocked and what to do, and is where it stops")
    func eachAlone() {
        let notAsked = NotificationDeliveryDiagnosis.report(passed(permission: .notDetermined))
        #expect(notAsked[0] == LinkReport(link: .permission, verdict: .blocked(.permissionNotAsked), fix: .askPermission))
        #expect(NotificationDeliveryDiagnosis.stoppedAt(in: notAsked) == .permission)

        let denied = NotificationDeliveryDiagnosis.report(passed(permission: .denied))
        #expect(denied[0] == LinkReport(link: .permission, verdict: .blocked(.permissionDenied), fix: .openSettings))
        #expect(NotificationDeliveryDiagnosis.stoppedAt(in: denied) == .permission)

        let noToken = NotificationDeliveryDiagnosis.report(passed(hasPushToken: false))
        #expect(noToken[1] == LinkReport(link: .pushToken, verdict: .blocked(.noPushToken), fix: .registerAgain))
        #expect(NotificationDeliveryDiagnosis.stoppedAt(in: noToken) == .pushToken)

        let notTold = NotificationDeliveryDiagnosis.report(passed(toldAt: nil))
        #expect(notTold[2] == LinkReport(link: .toldInstallation, verdict: .blocked(.notTold), fix: .tellInstallationAgain))
        #expect(NotificationDeliveryDiagnosis.stoppedAt(in: notTold) == .toldInstallation)

        let off = NotificationDeliveryDiagnosis.report(passed(level: .off))
        #expect(off[3] == LinkReport(link: .level, verdict: .blocked(.off), fix: .changeLevel))
        #expect(NotificationDeliveryDiagnosis.stoppedAt(in: off) == .level)

        // Two in the afternoon, Shanghai.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let two = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 14))!
        let three = calendar.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 15))!
        let afternoon = QuietHoursPreference(startLocalTime: "13:00", endLocalTime: "15:00", timezone: "Asia/Shanghai")
        let quiet = NotificationDeliveryDiagnosis.report(passed(quietHours: afternoon, at: two))
        #expect(quiet[4] == LinkReport(link: .quietHours, verdict: .blocked(.quietUntil(three)), fix: .changeQuietHours))
        #expect(NotificationDeliveryDiagnosis.stoppedAt(in: quiet) == .quietHours)

        let neverWoken = NotificationDeliveryDiagnosis.report(passed(lastWake: nil))
        #expect(neverWoken[6] == LinkReport(link: .lastWake, verdict: .blocked(.neverWoken), fix: nil))
        #expect(NotificationDeliveryDiagnosis.stoppedAt(in: neverWoken) == .lastWake)

        let asleep = NotificationDeliveryDiagnosis.report(passed(reachability: .asleep))
        #expect(asleep[7] == LinkReport(link: .reachable, verdict: .blocked(.asleep), fix: .reconnect))
        #expect(NotificationDeliveryDiagnosis.stoppedAt(in: asleep) == .reachable)

        let away = NotificationDeliveryDiagnosis.report(passed(reachability: .unreachable))
        #expect(away[7] == LinkReport(link: .reachable, verdict: .blocked(.unreachable), fix: .reconnect))

        // Not asked yet is not a verdict: the link stands until it is.
        #expect(NotificationDeliveryDiagnosis.report(passed(reachability: .notChecked))[7].verdict == .passed)
    }

    @Test("Where it stops is the first link blocked, in the links' order")
    func firstBlocked() {
        let reports = NotificationDeliveryDiagnosis.report(passed(
            permission: .denied, hasPushToken: false, toldAt: nil, level: .off, lastWake: nil, reachability: .unreachable
        ))
        #expect(NotificationDeliveryDiagnosis.stoppedAt(in: reports) == .permission)
        #expect(reports.filter(\.isBlocked).map(\.link) == [.permission, .pushToken, .toldInstallation, .level, .lastWake, .reachable])
    }

    @Test("Quiet hours keep their own time zone and cross midnight; where none are set, or none can be read, there are none")
    func quietHours() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        func at(_ hour: Int, _ minute: Int = 0, day: Int = 4) -> Date {
            calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
        }

        let afternoon = QuietHoursPreference(startLocalTime: "13:00", endLocalTime: "15:00", timezone: "Asia/Shanghai")
        #expect(NotificationDeliveryDiagnosis.quietUntil(afternoon, now: at(14)) == at(15))
        #expect(NotificationDeliveryDiagnosis.quietUntil(afternoon, now: at(13)) == at(15), "on the line: in")
        #expect(NotificationDeliveryDiagnosis.quietUntil(afternoon, now: at(15)) == nil, "on the line: out")
        #expect(NotificationDeliveryDiagnosis.quietUntil(afternoon, now: at(16)) == nil)
        #expect(NotificationDeliveryDiagnosis.quietUntil(afternoon, now: at(2)) == nil)

        let night = QuietHoursPreference(startLocalTime: "22:00", endLocalTime: "07:00", timezone: "Asia/Shanghai")
        #expect(NotificationDeliveryDiagnosis.quietUntil(night, now: at(23)) == at(7, day: 5))
        #expect(NotificationDeliveryDiagnosis.quietUntil(night, now: at(22)) == at(7, day: 5))
        #expect(NotificationDeliveryDiagnosis.quietUntil(night, now: at(6)) == at(7))
        #expect(NotificationDeliveryDiagnosis.quietUntil(night, now: at(7)) == nil)
        #expect(NotificationDeliveryDiagnosis.quietUntil(night, now: at(12)) == nil)

        // It is the installation's clock that counts, not this phone's: two in the morning in
        // Shanghai is quiet whatever the phone says.
        #expect(NotificationDeliveryDiagnosis.report(passed(quietHours: night, at: at(2)))[4].verdict == .blocked(.quietUntil(at(7))))
        #expect(NotificationDeliveryDiagnosis.report(passed(quietHours: night, at: at(14)))[4].verdict == .passed)

        let empty = QuietHoursPreference(startLocalTime: "09:00", endLocalTime: "09:00", timezone: "Asia/Shanghai")
        #expect(NotificationDeliveryDiagnosis.quietUntil(empty, now: at(9)) == nil)
        let unreadable = QuietHoursPreference(startLocalTime: "9", endLocalTime: "07:00", timezone: "Asia/Shanghai")
        #expect(NotificationDeliveryDiagnosis.quietUntil(unreadable, now: at(2)) == nil)
        let nowhere = QuietHoursPreference(startLocalTime: "22:00", endLocalTime: "07:00", timezone: "Mars/Olympus")
        #expect(NotificationDeliveryDiagnosis.quietUntil(nowhere, now: at(2)) == nil)
    }
}
