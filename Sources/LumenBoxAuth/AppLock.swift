import Foundation

/// The app behind the device's own lock (`INV-2701`): with it on, the app is covered until the
/// person is recognised — Face ID or Touch ID, the system passcode where they are not — when it
/// comes to the front, and again whenever it leaves it, so nothing of it shows in the switcher. It
/// is a cover over the screens, not a lock on the keychain: the app's credentials are as they were.
@MainActor
@Observable
public final class AppLock {
    public enum State: Equatable, Sendable {
        /// The app shows.
        case open
        /// Covered, until the person is recognised.
        case locked
        /// The system is asking.
        case asking
    }

    public static let defaultsKey = "appLock.enabled"

    public private(set) var state: State = .open
    public private(set) var enabled: Bool
    /// Counts the coverings: the app going to the back, a prompt dismissed, and the lock turned
    /// on. A decision waiting behind the cover (`waiting(since:)`) belongs to one covering, and
    /// is dropped by the next.
    public private(set) var coverings = 0
    /// Whether the app asks when it next comes to the front: so after the launch, and after each
    /// time it left the front — not after a prompt the app itself raised, for one dismissed would
    /// raise another the moment the app was in front again.
    private var asksOnFront = true
    /// Counts the prompts: each one begun, and each time the lock was settled another way while
    /// one was under way — by the app leaving the front, or by the lock being turned off or on.
    /// An answer that comes back under an older count was settled over, and opens nothing.
    private var attempt = 0

    private let defaults: UserDefaults
    private let authenticate: @Sendable (_ reason: String) async throws -> Void

    /// Covered from the first frame when it is on: the app has not been to the front yet.
    public init(defaults: UserDefaults, authenticate: @escaping @Sendable (_ reason: String) async throws -> Void) {
        self.defaults = defaults
        self.authenticate = authenticate
        enabled = defaults.bool(forKey: Self.defaultsKey)
        if enabled { state = .locked }
    }

    /// On: covered at once, so the person sees what it will be like — and the view asks for them
    /// right after (`cameToFront`). Off: uncovered at once.
    public func setEnabled(_ on: Bool) {
        attempt += 1
        enabled = on
        defaults.set(on, forKey: Self.defaultsKey)
        state = on ? .locked : .open
        asksOnFront = on
        if on { coverings += 1 }
    }

    /// The app came to the front: ask at once when it is covered and this is a coming from
    /// behind (`wentToBack`), not the end of a prompt of its own. Dismissed or refused, it stays
    /// covered while the app stays in the front — until the person asks (`unlock`) — and is asked
    /// for again when the app next comes back from behind.
    public func cameToFront(reason: String) async {
        guard enabled, state == .locked, asksOnFront else { return }
        await unlock(reason: reason)
    }

    /// The app left the front: covered, so the system's snapshot of it shows nothing of it, and
    /// asked for when it is back.
    public func wentToBack() {
        guard enabled else { return }
        attempt += 1
        coverings += 1
        state = .locked
        asksOnFront = true
    }

    /// Asks for the person: what the cover's own way asks with.
    public func unlock(reason: String) async {
        guard state == .locked else { return }
        attempt += 1
        let asking = attempt
        asksOnFront = false
        state = .asking
        do {
            try await authenticate(reason)
            guard asking == attempt else { return }
            state = .open
        } catch {
            guard asking == attempt else { return }
            state = .locked
            coverings += 1
        }
    }
}

public extension AppLock {
    /// What a decision that waits for this lock does, as the lock stands now — a decision asked
    /// for from a notification's button (`INV-2283`), which is made where the person sees it,
    /// never behind the cover.
    enum Waiting: Equatable, Sendable {
        /// Still covered: it waits.
        case waits
        /// The person was recognised, or the lock is off: it is decided now.
        case go
        /// The app was covered again since the tap — it left the front, or the prompt was
        /// dismissed — and the tap is dropped: a decision made at a later unlock, unasked for
        /// since, is not what was tapped.
        case drop
    }

    /// For a decision that began to wait when the lock's coverings stood at `covering`.
    func waiting(since covering: Int) -> Waiting {
        guard enabled else { return .go }
        guard state == .open else { return covering == coverings ? .waits : .drop }
        return covering == coverings ? .go : .drop
    }
}
