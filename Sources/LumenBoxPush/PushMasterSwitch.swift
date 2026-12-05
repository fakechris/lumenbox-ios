import Foundation

/// Every installation's notifications at once (`INV-2701`): on while any installation is told to
/// wake this phone. Turning it off remembers each installation's level on the way — by its
/// pairing (`connId`), so one paired or signed in again since is not handed the one before's — and
/// turning it on gives them back; an installation nothing is remembered for has the default.
public final class PushMasterSwitch: @unchecked Sendable {
    public static let key = "push.master"

    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// On while one installation at least is not off; off with none.
    public static func isOn(levels: [PushNotificationLevel]) -> Bool {
        levels.contains { $0 != .off }
    }

    /// The level each installation goes to when everything is turned off — off, once its own is
    /// remembered — by connection id.
    public func turningOff(_ levels: [String: PushNotificationLevel]) -> [String: PushNotificationLevel] {
        lock.withLock {
            var remembered = Self.read(from: defaults)
            for (connId, level) in levels { remembered[connId] = level }
            Self.write(remembered, to: defaults)
        }
        return levels.mapValues { _ in .off }
    }

    /// The level each installation goes back to when everything is turned on: what it had, or the
    /// default where nothing is remembered. One that was off before stays off — unless that would
    /// leave everything off, for turning on must turn something on: then each has the default.
    public func turningOn(connIds: [String]) -> [String: PushNotificationLevel] {
        let remembered = lock.withLock { Self.read(from: defaults) }
        let restored = Dictionary(connIds.map { ($0, remembered[$0] ?? ConnectionPushPreferences().level) }, uniquingKeysWith: { first, _ in first })
        guard !Self.isOn(levels: Array(restored.values)) else { return restored }
        return restored.mapValues { _ in ConnectionPushPreferences().level }
    }

    /// Forgets what was remembered for connections no longer on the phone.
    public func forgetting(but connIds: [String]) {
        lock.withLock {
            let kept = Set(connIds)
            Self.write(Self.read(from: defaults).filter { kept.contains($0.key) }, to: defaults)
        }
    }

    private static func read(from defaults: UserDefaults) -> [String: PushNotificationLevel] {
        guard let data = defaults.data(forKey: key),
              let levels = try? JSONDecoder().decode([String: PushNotificationLevel].self, from: data) else { return [:] }
        return levels
    }

    private static func write(_ levels: [String: PushNotificationLevel], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(levels) else { return }
        defaults.set(data, forKey: key)
    }
}

/// When each connection last took this phone's push (`PUT /devices/self/push`, or its removal),
/// by its pairing (`connId`) — so 我 can say whether an installation was told, and when
/// (`INV-2701`). One paired or signed in again since starts untold.
public final class PushToldLedger: @unchecked Sendable {
    public static let key = "push.told"

    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public func note(connId: String, at date: Date) {
        lock.withLock {
            var told = Self.read(from: defaults)
            told[connId] = date
            Self.write(told, to: defaults)
        }
    }

    public func toldAt(connId: String) -> Date? {
        lock.withLock { Self.read(from: defaults)[connId] }
    }

    /// Forgets the connections no longer on the phone.
    public func forgetting(but connIds: [String]) {
        lock.withLock {
            let kept = Set(connIds)
            Self.write(Self.read(from: defaults).filter { kept.contains($0.key) }, to: defaults)
        }
    }

    private static func read(from defaults: UserDefaults) -> [String: Date] {
        guard let data = defaults.data(forKey: key),
              let told = try? JSONDecoder().decode([String: Date].self, from: data) else { return [:] }
        return told
    }

    private static func write(_ told: [String: Date], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(told) else { return }
        defaults.set(data, forKey: key)
    }
}
