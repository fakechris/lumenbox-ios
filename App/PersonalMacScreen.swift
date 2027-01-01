import LumenBoxAuth

extension PersonalMacFlow {
    /// The Mac said it is going to sleep, as against merely being out of reach.
    var isAsleep: Bool {
        if case .sleeping = phase { return true }
        return false
    }

    /// Nothing can be asked of the Mac right now, so what it had is read from the cache.
    var isAsleepOrAway: Bool {
        switch phase {
        case .sleeping, .reconnecting: true
        case .scanning, .confirming, .pairing, .online: false
        }
    }
}
