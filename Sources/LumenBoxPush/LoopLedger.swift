import Foundation

/// Something of loop ① done on this phone (`docs/110 §5`): woken by a banner, answered, gone. A tap
/// and an answer are kept as their times alone — never what was tapped, nor what was answered.
public struct LoopEvent: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Equatable, Sendable {
        /// A banner was tapped.
        case tap
        /// Something that waited was answered from this phone.
        case answer
    }

    public let at: Date
    public let kind: Kind

    public init(at: Date, kind: Kind) {
        self.at = at
        self.kind = kind
    }
}

/// The taps and answers of the last thirty days, as they happen (`INV-2701`), for the statistics
/// the diagnostics bundle carries.
public final class LoopLedger: @unchecked Sendable {
    public static let key = "loop.events"
    public static let keptDays = 30
    public static let limit = 2_000

    private let defaults: UserDefaults
    private let now: @Sendable () -> Date
    private let lock = NSLock()

    public init(defaults: UserDefaults, now: @escaping @Sendable () -> Date = { Date() }) {
        self.defaults = defaults
        self.now = now
    }

    public func note(_ kind: LoopEvent.Kind, at date: Date? = nil) {
        let date = date ?? now()
        lock.withLock {
            var events = Self.kept(Self.read(from: defaults) + [LoopEvent(at: date, kind: kind)], since: date)
            if events.count > Self.limit { events.removeFirst(events.count - Self.limit) }
            Self.write(events, to: defaults)
        }
    }

    /// The last thirty days, oldest first.
    public func events() -> [LoopEvent] {
        let date = now()
        return lock.withLock { Self.kept(Self.read(from: defaults), since: date) }
    }

    public func clear() {
        lock.withLock { defaults.removeObject(forKey: Self.key) }
    }

    private static func kept(_ events: [LoopEvent], since date: Date) -> [LoopEvent] {
        let since = date.addingTimeInterval(-TimeInterval(keptDays) * 86_400)
        return events.filter { $0.at >= since }
    }

    private static func read(from defaults: UserDefaults) -> [LoopEvent] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([LoopEvent].self, from: data)) ?? []
    }

    private static func write(_ events: [LoopEvent], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(events) else { return }
        defaults.set(data, forKey: key)
    }
}

/// Loop ① on this phone over a span of days, in counts and times (`INV-2701`): how often it was
/// woken, how many banners were tapped, how much was answered, and — of the taps an answer
/// followed — how long that took. Nothing in it says what any of it was about.
public struct LoopStatistics: Equatable, Sendable {
    /// An answer counts for a tap when it follows within this long: one visit, one answer.
    public static let answerWindow: TimeInterval = 600
    /// The budget a tap-to-answer is meant to fit (`docs/106`): counted apart.
    public static let budget: TimeInterval = 15

    public let days: Int
    public let wakes: Int
    public let taps: Int
    public let answers: Int
    /// The taps an answer followed, within `answerWindow`.
    public let answered: Int
    /// The middle of those times, tap to answer, in seconds; nil with none.
    public let medianSeconds: Double?
    /// How many of those fit the budget.
    public let withinBudget: Int

    /// From the wakes the extension recorded and the taps and answers the app did, those of the
    /// last `days` days before `now`. The newest tap is the one an answer counts for, as it is the
    /// newest tap that says where the app ended up (`INV-2687`).
    public static func make(wakes: [WakeRecord], events: [LoopEvent], now: Date, days: Int = 30) -> LoopStatistics {
        let since = now.addingTimeInterval(-TimeInterval(max(days, 1)) * 86_400)
        let span = events.filter { $0.at >= since && $0.at <= now }.sorted { $0.at < $1.at }
        var taps = 0
        var answers = 0
        var pending: Date?
        var times: [TimeInterval] = []
        for event in span {
            switch event.kind {
            case .tap:
                taps += 1
                pending = event.at
            case .answer:
                answers += 1
                if let tapped = pending, event.at.timeIntervalSince(tapped) <= answerWindow {
                    times.append(event.at.timeIntervalSince(tapped))
                    pending = nil
                }
            }
        }
        let sorted = times.sorted()
        let middle = sorted.isEmpty ? nil : (sorted.count.isMultiple(of: 2)
            ? (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
            : sorted[sorted.count / 2])
        return LoopStatistics(
            days: days,
            wakes: wakes.filter { $0.at >= since && $0.at <= now }.count,
            taps: taps,
            answers: answers,
            answered: sorted.count,
            medianSeconds: middle,
            withinBudget: sorted.filter { $0 <= budget }.count
        )
    }
}
