import Foundation
import Testing
@testable import LumenBoxPush

/// What this phone keeps of being woken and of loop ① (`INV-2701`): times and counts, and never a
/// word of what any of it was about.
@Suite("The wakes and the loop kept on this phone")
struct PhoneLedgersTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// The time, moved by hand.
    private final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    /// A defaults of its own, gone with the test.
    private func defaults() -> (UserDefaults, String) {
        let name = "ledger-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (defaults, name)
    }

    @Test("A wake is kept with when, for which connection and how it ended: thirty days, oldest first, five hundred at most, and read back by whichever process asks")
    func wakes() {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let clock = Clock(Self.start)
        let ledger = WakeLedger(defaults: suite, now: { clock.now })
        #expect(ledger.records().isEmpty)

        ledger.note(connId: "c-1", outcome: .read)
        clock.now = Self.start.addingTimeInterval(60)
        ledger.note(connId: "c-2", outcome: .fallback)
        #expect(ledger.records().map(\.outcome) == [.read, .fallback])
        #expect(ledger.records().map(\.connId) == ["c-1", "c-2"])
        #expect(ledger.records().map(\.at) == [Self.start, Self.start.addingTimeInterval(60)])
        #expect(ledger.last(forConnId: "c-1") == WakeRecord(at: Self.start, connId: "c-1", outcome: .read))
        #expect(ledger.last(forConnId: "c-none") == nil)
        // The extension's and the app's: one ledger under them.
        #expect(WakeLedger(defaults: suite, now: { clock.now }).last(forConnId: "c-2")?.outcome == .fallback)

        // Thirty days on the line: both, the first standing exactly on it. A minute on: the first
        // is gone, the second on the line.
        clock.now = Self.start.addingTimeInterval(30 * 86_400)
        #expect(ledger.records().count == 2)
        clock.now = Self.start.addingTimeInterval(30 * 86_400 + 60)
        #expect(ledger.records().map(\.connId) == ["c-2"])

        for at in 1...520 {
            ledger.note(connId: "c", outcome: .read, at: clock.now.addingTimeInterval(TimeInterval(at)))
        }
        #expect(ledger.records().count == WakeLedger.limit)
        #expect(ledger.records().first?.at == clock.now.addingTimeInterval(21))
        #expect(WakeLedger(defaults: suite, now: { clock.now }).records().count == WakeLedger.limit)

        ledger.clear()
        #expect(ledger.records().isEmpty)
        #expect(suite.data(forKey: WakeLedger.key) == nil)
    }

    @Test("A tap and an answer are kept by their times alone, thirty days of them")
    func loopEvents() {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let clock = Clock(Self.start)
        let ledger = LoopLedger(defaults: suite, now: { clock.now })
        ledger.note(.tap)
        clock.now = Self.start.addingTimeInterval(12)
        ledger.note(.answer)
        #expect(ledger.events() == [LoopEvent(at: Self.start, kind: .tap), LoopEvent(at: Self.start.addingTimeInterval(12), kind: .answer)])
        clock.now = Self.start.addingTimeInterval(31 * 86_400)
        #expect(ledger.events().isEmpty)
        ledger.clear()
        #expect(suite.data(forKey: LoopLedger.key) == nil)
    }

    @Test("Loop ① in counts and times: the newest tap is the one an answer counts for, within ten minutes; the median and the budget apart")
    func statistics() {
        let now = Self.start.addingTimeInterval(30 * 86_400)
        func at(_ seconds: TimeInterval) -> Date { Self.start.addingTimeInterval(seconds) }
        let events: [LoopEvent] = [
            // A month less a second old: behind the span.
            LoopEvent(at: at(-1), kind: .tap),
            LoopEvent(at: at(-0.5), kind: .answer),
            // Tapped, answered in twelve seconds.
            LoopEvent(at: at(10), kind: .tap),
            LoopEvent(at: at(22), kind: .answer),
            // Tapped twice: the answer counts for the second tap, twenty seconds.
            LoopEvent(at: at(100), kind: .tap),
            LoopEvent(at: at(130), kind: .tap),
            LoopEvent(at: at(150), kind: .answer),
            // Answered with no tap before it.
            LoopEvent(at: at(1_000), kind: .answer),
            // Too long after the tap to be its answer.
            LoopEvent(at: at(5_000), kind: .tap),
            LoopEvent(at: at(5_601), kind: .answer),
            // Ahead of now: not yet.
            LoopEvent(at: at(30 * 86_400 + 1), kind: .answer),
        ]
        let wakes = [
            WakeRecord(at: at(-2), connId: "c", outcome: .read),
            WakeRecord(at: at(5), connId: "c", outcome: .read),
            WakeRecord(at: now, connId: "c", outcome: .fallback),
            WakeRecord(at: at(30 * 86_400 + 1), connId: "c", outcome: .read),
        ]
        let statistics = LoopStatistics.make(wakes: wakes, events: events.shuffled(), now: now)
        #expect(statistics == LoopStatistics(
            days: 30, wakes: 2, taps: 4, answers: 4, answered: 2, medianSeconds: 16, withinBudget: 1
        ))

        // The middle of an odd count is that one.
        let odd = LoopStatistics.make(wakes: [], events: [
            LoopEvent(at: at(10), kind: .tap), LoopEvent(at: at(25), kind: .answer),
            LoopEvent(at: at(30), kind: .tap), LoopEvent(at: at(40), kind: .answer),
            LoopEvent(at: at(50), kind: .tap), LoopEvent(at: at(85), kind: .answer),
        ], now: now)
        #expect(odd.medianSeconds == 15)
        #expect(odd.withinBudget == 2)

        // Nothing: no time, and zero elsewhere — never a NaN or a made-up number.
        let none = LoopStatistics.make(wakes: [], events: [], now: now)
        #expect(none == LoopStatistics(days: 30, wakes: 0, taps: 0, answers: 0, answered: 0, medianSeconds: nil, withinBudget: 0))

        // A shorter span counts what lies in it.
        let week = [LoopEvent(at: at(29 * 86_400), kind: .tap), LoopEvent(at: at(10), kind: .tap)]
        #expect(LoopStatistics.make(wakes: [], events: week, now: now, days: 7).taps == 1)
    }
}
