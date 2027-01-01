import CryptoKit
import Foundation
import LumenBoxHealth
import LumenBoxContract
import LumenBoxRelay
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// What stands to be confirmed before a pairing code is spent (`INV-2523`): the Mac is named by the
/// relay it is reached through and by the fingerprint of its host public key, which is the key the
/// `Noise_NK` pairing puts trust in. Nothing is sent until the person says so.
public struct PairingConfirmation: Equatable, Sendable {
    /// The code as it was read; what `confirmPairing()` pairs with.
    public let offer: ParsedPairingOffer
    /// The relay's host and port, as a person reads it (`relay.example.net:8443`).
    public let relay: String
    /// The SHA-256 of the Mac's host public key: upper-case hex, eight characters to a group, as
    /// the Android app shows it.
    public let fingerprint: String

    public init(offer: ParsedPairingOffer) {
        self.offer = offer
        relay = Self.relayName(offer.relayURL)
        fingerprint = Self.fingerprint(of: offer.hostPublicKey)
    }

    public static func fingerprint(of hostPublicKey: Data) -> String {
        // SHA-256 is 32 bytes, so 64 characters and eight groups.
        let hex = SHA256.hash(data: hostPublicKey).map { String(format: "%02X", $0) }.joined()
        return (0..<8).map { group in
            let start = hex.index(hex.startIndex, offsetBy: group * 8)
            return String(hex[start..<hex.index(start, offsetBy: 8)])
        }.joined(separator: " ")
    }

    static func relayName(_ relayURL: String) -> String {
        guard let parts = URLComponents(string: relayURL), let host = parts.host else { return relayURL }
        return parts.port.map { "\(host):\($0)" } ?? host
    }
}

/// A personal Mac on this phone as the screens see it (`docs/110 §3`): pairing it by the QR code it
/// shows, the sessions kept open with it from then on, when it sleeps, and what it has waiting. The
/// views read `phase` and call the methods; nothing here touches SwiftUI, so the whole flow runs in
/// `swift test`.
@MainActor
@Observable
public final class PersonalMacFlow {
    public enum Phase: Equatable, Sendable {
        /// No personal Mac on this phone, and the camera is looking for its QR code; `problem` says
        /// what was wrong with the last one it read.
        case scanning(problem: Problem?)
        /// A QR code was read and stands to be confirmed: nothing is sent until `confirmPairing()`.
        case confirming(PairingConfirmation)
        /// A QR code was confirmed, and the `Noise_NK` pairing is under way.
        case pairing
        /// Paired, with no session open: one is opened again from here on, each time it closes.
        case reconnecting(lastSeenAt: String?)
        /// A session is open, over the direct path or the relay.
        case online(path: RelayPath)
        /// The Mac said it is going to sleep (`docs/110 §3.3`): nothing can be asked of it until it
        /// is back, and what it had waiting is read from the cache.
        case sleeping(lastSeenAt: String, reason: String)
    }

    /// What was wrong with the last code. What each one says to the person is the app's to say, in
    /// the person's language (`App/Localization.swift`).
    public enum Problem: Error, Equatable, Sendable {
        /// What the camera read is not a Mac's pairing link.
        case notAPairingCode
        /// The link carried its pairing secret in the query string, where it would reach logs.
        case leakedInQuery
        /// The link says its code is over; the Mac shows a new one.
        case expiredCode
        /// This Mac is already paired.
        case alreadyPaired
        /// The Mac refused the code: spent before, or out of its two minutes.
        case macRefused
        /// No Mac answered: not on this network, asleep, or its relay is not set up.
        case couldNotReach
        case unexpected
    }

    public private(set) var phase: Phase
    /// What the Mac has waiting, as the list shows it (`docs/95 §4`): only the count crosses to the
    /// list, never what it is.
    public private(set) var needsYouCount: Int
    /// What was wrong with the last code the camera read while a Mac stands paired: the session is
    /// left as it was, and the scanning sheet reads this.
    public private(set) var lastScanProblem: Problem?

    /// What was wrong with the last code the camera read, wherever it was kept.
    public var scanProblem: Problem? {
        if case .scanning(let problem) = phase, let problem { return problem }
        return lastScanProblem
    }

    /// The pairing and its sessions, for the screens under this one.
    public let session: PersonalRelaySession
    private let store: InstallationStore
    private let deviceName: String
    /// What the Mac is listed under once paired, when nothing names it yet: the app's words, in the
    /// person's language.
    private let macDisplayName: String
    private let stepUp: StepUpKeyRegistration?
    private let reconnectDelay: @Sendable (Int) -> TimeInterval
    /// Which keeper stands: a new one starts with every pairing, and none with an unpairing, so a
    /// keeper of a pairing that is gone stops at its next step. Also what tells an answer that came
    /// late that the pairing it asked about is gone.
    private var run = 0
    private var unpairing = false
    /// A "reconnect" asked for from the page (`reconnectNow()`) is reaching for the Mac still: until
    /// the attempt it began ends, either way. Not throughout a backoff, which "reconnect" is there to
    /// bypass — so the page can hold the button only while an ask would truly overlap another.
    public private(set) var reachingNow = false
    /// The keeper whose first attempt is that of a "reconnect", while it is under way.
    private var reachingRun: Int?
    /// A scan under way from the camera to the code standing to be confirmed: one at a time.
    private var scanning = false
    @ObservationIgnored private var pairingJourney: UUID?
    /// The link whose code stands to be confirmed; what `confirmPairing()` pairs with.
    private var pendingPairingLink: String?
    private var keeper: Task<Void, Never>?
    private var sleepReader: Task<Void, Never>?

    /// - Parameters:
    ///   - macDisplayName: what the Mac is listed under once paired; the app's words for "Personal Mac".
    ///   - reconnectDelay: how long to wait before the `attempt`th reconnect in a row (from 1).
    ///   - stepUp: the phone's step-up key, registered with the Mac as the pairing signs it in.
    public init(
        session: PersonalRelaySession,
        store: InstallationStore,
        deviceName: String,
        stepUp: StepUpKeyRegistration?,
        macDisplayName: String = "Personal Mac",
        reconnectDelay: @escaping @Sendable (Int) -> TimeInterval = PersonalMacFlow.backoff
    ) {
        self.session = session
        self.store = store
        self.deviceName = deviceName
        self.macDisplayName = macDisplayName
        self.stepUp = stepUp
        self.reconnectDelay = reconnectDelay
        phase = .scanning(problem: nil)
        needsYouCount = 0
    }

    /// A second, two, four, eight… up to a minute, then a minute between attempts.
    public nonisolated static func backoff(attempt: Int) -> TimeInterval {
        min(60, pow(2, Double(max(0, min(attempt, 7) - 1))))
    }

    public var isBusy: Bool {
        if case .pairing = phase { return true }
        return false
    }

    /// The Mac's name as the list shows it, when it is paired.
    public var displayName: String? {
        store.connection(byId: session.connectionId)?.displayName
    }

    /// The session's `/api/v1` transport, for the screens under this one.
    public func transport() async throws -> any APITransport {
        try await session.transport()
    }

    /// What the Mac had waiting when it was last read, from the encrypted cache: what there is to
    /// browse while it sleeps or is away.
    public func cachedInbox() -> [InboxItem] {
        guard let offline = try? store.offlineStore(forConnectionId: session.connectionId) else { return [] }
        return (try? InboxCache.items(in: offline)) ?? []
    }

    // MARK: - From launch

    /// With a Mac paired, takes up its written-down status and keeps a session open with it from
    /// here on; with none, waits for its QR code.
    public func start() async {
        switch await session.state {
        case .unpaired:
            needsYouCount = 0
            phase = .scanning(problem: nil)
        case .disconnected, .online:
            needsYouCount = store.connection(byId: session.connectionId)?.needsYouCount ?? 0
            startReadingSleep()
            if let status = await session.recordedHostStatus(), status.sleeping {
                // Until a session says otherwise: the banner stays from where the app left off.
                phase = .sleeping(lastSeenAt: status.lastSeenAt, reason: status.reason)
            } else {
                phase = .reconnecting(lastSeenAt: await session.recordedHostStatus()?.lastSeenAt)
            }
            keepConnected()
        }
    }

    // MARK: - Pairing

    /// From the camera, a pasted link, or a link the app was opened with: what it reads. A code that
    /// reads stands to be confirmed (`confirming`); nothing is sent until `confirmPairing()`.
    public func scan(_ text: String, now: Date = Date()) async {
        // One code at a time: another read while the first is pairing would find no Mac yet.
        guard !scanning, !isPairing else { return }
        let journey = Journeys.shared.begin(.login)
        var failure: JourneyResult? = .invalid
        defer { if let failure { Journeys.shared.finish(journey, failure) } }
        scanning = true
        defer { scanning = false }
        let link = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let offer: ParsedPairingOffer
        do {
            offer = try ParsedPairingOffer.parse(link, now: now)
        } catch NoiseRelayError.expiredPairingOffer {
            report(.expiredCode)
            return
        } catch NoiseRelayError.invalidPairingURI(let message) {
            report(message.contains("query string") ? .leakedInQuery : .notAPairingCode)
            return
        } catch {
            report(.notAPairingCode)
            return
        }
        guard await session.state == .unpaired else {
            failure = .unavailable
            report(.alreadyPaired)
            return
        }
        // Confirmed from elsewhere while this one was being read: this one is dropped.
        guard !isPairing else { return }
        Journeys.shared.finish(pairingJourney, .abandoned)
        pairingJourney = journey
        failure = nil
        pendingPairingLink = link
        phase = .confirming(PairingConfirmation(offer: offer))
    }

    /// What the code that stands to be confirmed is, as the Mac says it: nothing is spent, and
    /// `phase` stays as it was. Throws a `Problem`.
    public func describe() async throws -> PairingCodeAnswer {
        guard case .confirming = phase, let link = pendingPairingLink else { throw Problem.unexpected }
        return try await describe(link)
    }

    /// The same of a link that no longer stands: why a pairing with it was refused.
    public func describe(_ link: String) async throws -> PairingCodeAnswer {
        do {
            return try await session.describe(offerURI: link)
        } catch {
            throw Self.problem(from: error)
        }
    }

    /// Pairs with the code that stands confirmed. The code is spent on this pairing; one the Mac
    /// refuses leaves nothing half-paired (`PersonalRelaySession.pair`), and the camera looks again.
    public func confirmPairing(name: String? = nil) async {
        guard case .confirming = phase, !isPairing, let link = pendingPairingLink else { return }
        let journey = pairingJourney
        pairingJourney = nil
        phase = .pairing
        pendingPairingLink = nil
        do {
            try await session.pair(offerURI: link, displayName: name ?? macDisplayName, deviceName: deviceName, stepUp: stepUp)
        } catch {
            let problem = Self.problem(from: error)
            let result: JourneyResult = switch problem {
            case .expiredCode: .invalid
            case .macRefused: .auth
            default: .failure(error)
            }
            Journeys.shared.finish(journey, result)
            phase = .scanning(problem: problem)
            return
        }
        needsYouCount = 0
        Journeys.shared.finish(journey, .success)
        // Paired; the first session is opened from here, and again whenever one closes.
        phase = .reconnecting(lastSeenAt: nil)
        startReadingSleep()
        keepConnected()
    }

    /// From the confirmation: the code is not spent, and the camera looks again.
    public func cancelPairing() {
        guard case .confirming = phase else { return }
        Journeys.shared.finish(pairingJourney, .cancelled)
        pairingJourney = nil
        pendingPairingLink = nil
        phase = .scanning(problem: nil)
    }

    private var isPairing: Bool {
        if case .pairing = phase { return true }
        return false
    }

    /// From a problem with the last code: the camera looks again.
    public func retry() {
        lastScanProblem = nil
        if case .scanning = phase {
            phase = .scanning(problem: nil)
        }
    }

    /// Reaches for the Mac now, without waiting out the backoff (`INV-2666`): for someone at its
    /// page who sees it as asleep or out of reach and knows better. The keeper under way is let go
    /// and one begins that reaches at once; a session still open gives way to the one it opens, and
    /// a handshake the old one had begun closes its own session rather than taking its place
    /// (`PersonalRelaySession`). With no Mac paired, or one being paired, there is nothing to reach
    /// and nothing happens.
    public func reconnectNow() async {
        // One ask at a time, said before anything waits: a second while this one reads the state
        // below is dropped here, not allowed to cut across the first's handshake.
        guard !unpairing, !reachingNow else { return }
        reachingNow = true
        let asked = run
        guard await session.state != .unpaired else { reachingNow = false; return }
        // Stopped, or unpaired, while that was read: nothing is asked of a pairing that is gone.
        guard asked == run else { reachingNow = false; return }
        switch phase {
        case .scanning, .confirming, .pairing:
            reachingNow = false
            return
        case .online, .reconnecting, .sleeping:
            break
        }
        let lastSeenAt = await session.recordedHostStatus()?.lastSeenAt
        // Stopped, or unpaired, while that was read: the pairing's last word on its phase stands.
        guard asked == run else { reachingNow = false; return }
        phase = .reconnecting(lastSeenAt: lastSeenAt)
        keepConnected()
        reachingRun = run
    }

    /// With no Mac paired a problem with a code is the scanning screen's; with one paired the Mac's
    /// session stands as it was, and the problem is kept for the sheet that asked.
    private func report(_ problem: Problem) {
        if case .scanning = phase {
            phase = .scanning(problem: problem)
        } else {
            lastScanProblem = problem
        }
    }

    /// Stops keeping a session with the Mac and reading its notices; the pairing stays, and `start()`
    /// takes it up again.
    public func stop() {
        run += 1
        keeper?.cancel()
        keeper = nil
        reachingRun = nil
        reachingNow = false
        sleepReader?.cancel()
        sleepReader = nil
    }

    /// Forgets the Mac on this phone, and stops keeping a session with it.
    public func unpair() async {
        guard !unpairing else { return }
        unpairing = true
        defer { unpairing = false }
        stop()
        pendingPairingLink = nil
        try? await session.unpair()
        needsYouCount = 0
        phase = .scanning(problem: nil)
    }

    // MARK: - Sessions

    /// The count as the Mac's inbox was just read by its own flow (`InboxFlow`, `INV-2664`): the
    /// same page's number, so the screens follow without a second reading.
    public func adoptNeedsYouCount(_ count: Int) {
        needsYouCount = count
    }

    /// Reads what the Mac has waiting now, and writes it down with the count the list shows.
    public func refresh() async {
        // The pairing this asks about: an answer that comes back after it was unpaired or replaced
        // is about a Mac that no longer stands here, and writes nothing.
        let pairing = run
        guard let transport = try? await session.transport() else { return }
        do {
            let response = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/inbox"))
            guard response.statusCode == 200 else { return }
            let page = try JSONDecoder().decode(InboxPage.self, from: response.body)
            guard pairing == run else { return }
            if let offline = try? store.offlineStore(forConnectionId: session.connectionId) {
                try InboxCache.write(page.items, to: offline)
            }
            try store.setNeedsYouCount(page.items.count, forConnectionId: session.connectionId)
            needsYouCount = page.items.count
        } catch is CancellationError {
            // The screen went away; the count stands as it was.
        } catch {
            // The count stays as it was: a refusal or a lost session says nothing about what waits.
        }
    }

    /// Opens a session whenever none is open, for as long as the pairing stands.
    private func keepSessions(of number: Int) async {
        var attempts = 0
        while number == run, !Task.isCancelled {
            do {
                let relay = try await session.connect()
                guard number == run else { return }
                reached(number)
                attempts = 0
                phase = .online(path: relay.path)
                await refresh()
                var current = relay
                let pathWatcher = Task { [weak self] in
                    guard let self else { return }
                    for await upgradedPath in await self.session.pathUpdates() {
                        guard number == self.run else { return }
                        if case .online = self.phase {
                            self.phase = .online(path: upgradedPath)
                        }
                    }
                }
                while number == run, !Task.isCancelled {
                    _ = await current.closed()
                    guard number == run else {
                        pathWatcher.cancel()
                        return
                    }
                    if let upgraded = await session.activeSession(), upgraded.id != current.id {
                        current = upgraded
                        phase = .online(path: current.path)
                        continue
                    }
                    break
                }
                pathWatcher.cancel()
                guard number == run else { return }
                attempts += 1
                if case .sleeping = phase {
                    // The Mac said it was going to sleep: the better account of why the session
                    // ended stands.
                } else {
                    phase = .reconnecting(lastSeenAt: await session.recordedHostStatus()?.lastSeenAt)
                }
            } catch {
                guard number == run else { return }
                reached(number)
                attempts += 1
                // The Mac removed this phone, or its credential is gone: nothing is left to keep.
                if await session.state == .unpaired {
                    needsYouCount = 0
                    phase = .scanning(problem: nil)
                    return
                }
                if case .online = phase {
                    phase = .reconnecting(lastSeenAt: await session.recordedHostStatus()?.lastSeenAt)
                }
            }
            let delay = reconnectDelay(attempts)
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    /// The first attempt of a "reconnect" has ended, online or not: another may be asked for.
    private func reached(_ number: Int) {
        guard reachingRun == number else { return }
        reachingRun = nil
        reachingNow = false
    }

    private func keepConnected() {
        run += 1
        keeper?.cancel()
        let number = run
        keeper = Task { await self.keepSessions(of: number) }
    }

    private func startReadingSleep() {
        sleepReader?.cancel()
        sleepReader = Task {
            // The stream is this flow's own, and ends with the task.
            for await notice in await session.hostSleeping() {
                if case .online = phase {
                    phase = .sleeping(lastSeenAt: notice.at, reason: notice.reason)
                }
            }
        }
    }

    // MARK: - Failures

    private static func problem(from error: Error) -> Problem {
        if let relayError = error as? NoiseRelayError, relayError == .expiredPairingOffer {
            // Stood to be confirmed past the code's time; the code was not spent.
            return .expiredCode
        }
        if let refused = error as? RelayConnectorError {
            return refused.isHostRefusal ? .macRefused : .couldNotReach
        }
        if let lost = error as? PersonalRelaySession.SessionError, lost == .alreadyPaired {
            return .alreadyPaired
        }
        if error is URLError {
            return .couldNotReach
        }
        return .unexpected
    }
}
