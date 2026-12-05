import Foundation
import LumenBoxStorage

/// An installation as what is kept for it is keyed (`INV-2701`): its pairing (`connId`) and, under
/// that, its sign-in (`installationSessionID`). An organisation keeps its `connId` from one sign-in
/// to the next, so what was kept for the one before must not be handed to the one after.
public struct PushPairing: Hashable, Codable, Sendable {
    public let connId: String
    public let sessionID: UUID?

    public init(connId: String, sessionID: UUID?) {
        self.connId = connId
        self.sessionID = sessionID
    }

    public init(_ connection: InstallationConnection) {
        self.init(connId: connection.connId, sessionID: connection.installationSessionID)
    }
}

/// Every installation's notifications at once (`INV-2701`): on while any installation is told to
/// wake this phone. Turning it off remembers each installation's level on the way — under its
/// pairing and its sign-in (`PushPairing`), so one signed in again since is not handed the one
/// before's — and turning it on gives them back; an installation nothing is remembered for has
/// the default.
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
    /// remembered — by pairing.
    public func turningOff(_ levels: [PushPairing: PushNotificationLevel]) -> [PushPairing: PushNotificationLevel] {
        lock.withLock {
            var remembered = Self.read(from: defaults)
            for (pairing, level) in levels { remembered[pairing] = level }
            Self.write(remembered, to: defaults)
        }
        return levels.mapValues { _ in .off }
    }

    /// The level each installation goes back to when everything is turned on: what it had under
    /// the sign-in it is in, or the default where nothing is remembered. One that was off before
    /// stays off — unless that would leave everything off, for turning on must turn something on:
    /// then each has the default.
    public func turningOn(pairings: [PushPairing]) -> [PushPairing: PushNotificationLevel] {
        let remembered = lock.withLock { Self.read(from: defaults) }
        let restored = Dictionary(
            pairings.map { ($0, remembered[$0] ?? ConnectionPushPreferences().level) },
            uniquingKeysWith: { first, _ in first }
        )
        guard !Self.isOn(levels: Array(restored.values)) else { return restored }
        return restored.mapValues { _ in ConnectionPushPreferences().level }
    }

    /// Forgets what was remembered for installations no longer on the phone — or signed in again
    /// since, which to what is remembered is another installation.
    public func forgetting(but pairings: [PushPairing]) {
        lock.withLock {
            let kept = Set(pairings)
            Self.write(Self.read(from: defaults).filter { kept.contains($0.key) }, to: defaults)
        }
    }

    private static func read(from defaults: UserDefaults) -> [PushPairing: PushNotificationLevel] {
        guard let data = defaults.data(forKey: key),
              let levels = try? JSONDecoder().decode([PushPairing: PushNotificationLevel].self, from: data) else { return [:] }
        return levels
    }

    private static func write(_ levels: [PushPairing: PushNotificationLevel], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(levels) else { return }
        defaults.set(data, forKey: key)
    }
}

/// When each installation last took this phone's push (`PUT /devices/self/push`, or its removal),
/// and what it took (`INV-2701`) — under its pairing and its sign-in (`PushPairing`) — so 我 can
/// say whether an installation was told, as it stands on this phone, and when. One signed in
/// again since starts untold; and a change made here since is not covered by what was taken
/// before it.
public final class PushToldLedger: @unchecked Sendable {
    public static let key = "push.told"

    /// One taking: when, and what the installation took.
    public struct Entry: Codable, Equatable, Sendable {
        public let at: Date
        public let preferences: ConnectionPushPreferences

        public init(at: Date, preferences: ConnectionPushPreferences) {
            self.at = at
            self.preferences = preferences
        }
    }

    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// The installation took this phone's push as `preferences` stand.
    public func note(_ pairing: PushPairing, took preferences: ConnectionPushPreferences, at date: Date) {
        lock.withLock {
            var told = Self.read(from: defaults)
            told[pairing] = Entry(at: date, preferences: preferences)
            Self.write(told, to: defaults)
        }
    }

    /// When the installation last took this phone's push as it stands here now: nil while what is
    /// set here was not yet taken there, or nothing was under its present sign-in.
    public func toldAt(_ pairing: PushPairing, preferences: ConnectionPushPreferences) -> Date? {
        lock.withLock {
            guard let entry = Self.read(from: defaults)[pairing], entry.preferences == preferences else { return nil }
            return entry.at
        }
    }

    /// The installation is being told something else: what it took before stands for nothing from
    /// here, until a sync succeeds and says what it took now. For one that fails on the way may
    /// have been taken all the same, and a change back to what was taken before must not find
    /// the old taking waiting.
    public func forget(_ pairing: PushPairing) {
        lock.withLock {
            var told = Self.read(from: defaults)
            told[pairing] = nil
            Self.write(told, to: defaults)
        }
    }

    /// Forgets the installations no longer on the phone, and the sign-ins they are no longer in.
    public func forgetting(but pairings: [PushPairing]) {
        lock.withLock {
            let kept = Set(pairings)
            Self.write(Self.read(from: defaults).filter { kept.contains($0.key) }, to: defaults)
        }
    }

    private static func read(from defaults: UserDefaults) -> [PushPairing: Entry] {
        guard let data = defaults.data(forKey: key),
              let told = try? JSONDecoder().decode([PushPairing: Entry].self, from: data) else { return [:] }
        return told
    }

    private static func write(_ told: [PushPairing: Entry], to defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(told) else { return }
        defaults.set(data, forKey: key)
    }
}
