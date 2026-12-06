import Foundation

/// A wake the notification extension was called for (`INV-2701`): when, for which connection, and
/// how it ended. No word of the notification is in it: the record says that a banner came, and
/// never what it said.
public struct WakeRecord: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Equatable, Sendable {
        /// The installation was asked, and the banner says what the wake was for.
        case read
        /// Nothing answered in time: the fallback banner, naming no item.
        case fallback
    }

    public let at: Date
    /// The connection the push named, when it named one this phone knows.
    public let connId: String?
    public let outcome: Outcome

    public init(at: Date, connId: String?, outcome: Outcome) {
        self.at = at
        self.connId = connId
        self.outcome = outcome
    }
}

/// The wakes of the last thirty days, written by the extension as each is handled and read by the
/// app to say when this phone was last woken (`INV-2701`). In the App Group's defaults: the one
/// place both processes reach.
public final class WakeLedger: @unchecked Sendable {
    public static let key = "push.wakes"
    public static let keptDays = 30
    /// No more are kept: a phone woken five hundred times in a month has said enough.
    public static let limit = 500

    private let defaults: UserDefaults
    private let now: @Sendable () -> Date
    private let lock = NSLock()

    public init(defaults: UserDefaults, now: @escaping @Sendable () -> Date = { Date() }) {
        self.defaults = defaults
        self.now = now
    }

    public func note(connId: String?, outcome: WakeRecord.Outcome, at date: Date? = nil) {
        let date = date ?? now()
        lock.withLock {
            var records = Self.kept(Self.read(from: defaults) + [WakeRecord(at: date, connId: connId, outcome: outcome)], since: date)
            if records.count > Self.limit { records.removeFirst(records.count - Self.limit) }
            Self.write(records, to: defaults)
        }
    }

    /// The last thirty days, oldest first.
    public func records() -> [WakeRecord] {
        let date = now()
        return lock.withLock { Self.kept(Self.read(from: defaults), since: date) }
    }

    /// The newest wake for a connection.
    public func last(forConnId connId: String) -> WakeRecord? {
        records().last { $0.connId == connId }
    }

    public func clear() {
        lock.withLock { defaults.removeObject(forKey: Self.key) }
    }

    private static func kept(_ records: [WakeRecord], since date: Date) -> [WakeRecord] {
        let since = date.addingTimeInterval(-TimeInterval(keptDays) * 86_400)
        return records.filter { $0.at >= since }
    }

    private static func read(from defaults: UserDefaults) -> [WakeRecord] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([WakeRecord].self, from: data)) ?? []
    }

    private static func write(_ records: [WakeRecord], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: key)
    }
}
