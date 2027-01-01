import Foundation
import LumenBoxHealth
import LumenBoxRelay
import Observation

/// One scan, from the camera to the home screen: whatever code is read — an organisation's sign-in
/// code, an organisation's address, a personal Mac's code — goes to its own page, and one
/// confirmation is all it asks. What the code is, and whether it still works, is the server's or the
/// Mac's to say (`PairingCodeAnswer`); this only holds which page shows it.
///
/// A code works for a short time, and what it names is shown for no longer: when its time is over the
/// names are dropped from here, not only from the screen.
@MainActor
@Observable
public final class ScanFlow {
    /// What the one confirmation page says. Nil parts were not said by the server or the Mac.
    public struct Confirmation: Equatable, Sendable {
        public enum Target: Equatable, Sendable {
            /// The server the code belongs to, as a person reads it (`box.example.com`).
            case organisation(server: String)
            /// For "Connection details" only: a fingerprint is not something to confirm by.
            case personalMac(relay: String, fingerprint: String)
        }

        public let target: Target
        /// The organisation's name, or the Mac's.
        public let name: String?
        /// Whose account the code signs in to; an organisation's only.
        public let account: String?

        public init(target: Target, name: String?, account: String? = nil) {
            self.target = target
            self.name = name
            self.account = account
        }
    }

    /// Why a code led nowhere. Every one of them ends in "Keep scanning"; what each says is the app's
    /// (`App/Localization.swift`), and none names an organisation, an account or a Mac.
    public enum Problem: Equatable, Sendable {
        /// Some other QR code, or a link that is not one of LumenBox's.
        case notOurs
        /// The picture chosen has no QR code in it.
        case nothingInPicture
        case expired
        case used
        /// Not a code its server knows.
        case unknown
        /// The person has to be let in first; the message is the server's.
        case waitingForAdmins(message: String)
        /// The organisation's server did not take it, or did not answer.
        case organisation(OrganisationSignInFlow.Problem)
        case personalMac(PersonalMacFlow.Problem)
    }

    public enum Arrival: Equatable, Sendable {
        case organisation(installationId: String)
        case personalMac
    }

    public enum Phase: Equatable, Sendable {
        /// The camera is looking.
        case scanning
        /// A code was read, and its server or Mac is being asked what it is.
        case checking
        case confirming(Confirmation)
        /// Confirmed, and under way.
        case connecting
        /// An organisation's address, with no code: the person signs in there (`signIn`).
        case signingIn
        case problem(Problem)
        /// Done: the app goes to its home screen.
        case arrived(Arrival)
    }

    public private(set) var phase: Phase
    /// The sign-in at an address that was scanned or typed, while `phase` is `signingIn`.
    public private(set) var signIn: OrganisationSignInFlow?

    /// What stands to be confirmed.
    private enum Pending {
        case organisation(OrganisationPairingOffer, OrganisationSignInFlow)
        case personalMac(link: String, PersonalMacFlow)
    }

    private var pending: Pending?
    /// When what is being confirmed stops working. Counted on a clock that no one sets and that runs
    /// while the phone sleeps.
    private var deadline: ContinuousClock.Instant?
    private var timer: Task<Void, Never>?
    /// Changed by every code, cancel and confirmation: an answer to an earlier one changes nothing.
    private var turn = 0
    /// The scanner was closed: a photo still being read then leads nowhere.
    private var closed = false
    /// A Mac's code being read by `PersonalMacFlow`, which reads one at a time: the next one waits.
    @ObservationIgnored private var reading: Task<Void, Never>?
    /// The camera still points at the code that just failed for a moment after "Keep scanning".
    private var lastRead: (text: String, until: ContinuousClock.Instant)?
    @ObservationIgnored private var lastText: String?
    @ObservationIgnored private var journey: UUID?
    @ObservationIgnored var journeys = Journeys.shared
    private let makeSignIn: () -> OrganisationSignInFlow
    private let makePairing: () -> PersonalMacFlow
    /// How long a code is taken to work where nothing said so. Codes have always lasted two minutes,
    /// so no name from one is shown for longer than that.
    private static let unsaidLifetime = Duration.seconds(120)
    private let clock = ContinuousClock()
    /// For a test to let time pass: how far ahead of the clock this flow is.
    @ObservationIgnored var ahead: Duration = .zero
    private var now: ContinuousClock.Instant { clock.now.advanced(by: ahead) }

    /// - Parameters:
    ///   - makeSignIn: a sign-in to one more organisation.
    ///   - makePairing: the personal Mac being added; the same one until it is paired.
    public init(
        makeSignIn: @escaping () -> OrganisationSignInFlow,
        makePairing: @escaping () -> PersonalMacFlow
    ) {
        self.makeSignIn = makeSignIn
        self.makePairing = makePairing
        phase = .scanning
    }

    #if DEBUG
    /// One page on its own, for the simulator's pictures and UI tests.
    public init(showing phase: Phase, makeSignIn: @escaping () -> OrganisationSignInFlow, makePairing: @escaping () -> PersonalMacFlow) {
        self.makeSignIn = makeSignIn
        self.makePairing = makePairing
        self.phase = phase
    }
    #endif

    /// Something is under way that a new code must not cut across, and that closing would lose.
    public var isBusy: Bool {
        switch phase {
        case .connecting, .arrived: true
        case .signingIn: signIn?.isBusy == true
        case .scanning, .checking, .confirming, .problem: false
        }
    }

    // MARK: - Reading

    /// From the camera, which reads the same code many times a second: only while it is looking.
    public func seen(_ text: String) {
        guard case .scanning = phase else { return }
        if let lastRead, lastRead.text == text, now < lastRead.until { return }
        open(text)
    }

    /// From a picture, a pasted link, or a link the app was opened with. The page changes at once.
    public func open(_ text: String) {
        guard let mine = start() else { return }
        Task { await check(text, mine) }
    }

    /// The same, waited for.
    public func read(_ text: String) async {
        guard let mine = start() else { return }
        await check(text, mine)
    }

    /// From the field for a phone with no camera: a link, or an organisation's address.
    public func enter(_ text: String) async {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.lowercased().hasPrefix("lumenbox:"), let origin = OrganisationSignIn.serverOrigin(from: typed) {
            guard start() != nil else { return }
            await signIn(at: origin)
        } else {
            await read(typed)
        }
    }

    public func pictureHadNoCode() {
        guard start() != nil else { return }
        fail(.nothingInPicture)
    }

    /// "Keep scanning", or "Cancel" on the way: what was read is let go, and nothing was spent.
    public func scanAgain() {
        guard !isBusy else { return }
        letGo(.cancelled)
        signIn = nil
        if let lastText { lastRead = (lastText, now.advanced(by: .milliseconds(1500))) }
        phase = .scanning
    }

    /// The scanner was closed, for good.
    public func close() {
        closed = true
        letGo(.cancelled)
        signIn = nil
    }

    private func start() -> Int? {
        guard !closed, !isBusy else { return nil }
        letGo(.abandoned)
        signIn = nil
        phase = .checking
        return turn
    }

    private func check(_ text: String, _ mine: Int) async {
        guard mine == turn else { return }
        let link = text.trimmingCharacters(in: .whitespacesAndNewlines)
        lastText = text
        switch InstallationLinkRoute.parse(link) {
        case .organisation(.pairing(let offer)):
            await ask(offer, mine)
        case .organisation(.discovery(let offer)):
            await signIn(at: offer.serverOrigin)
        case .personalMac(let link):
            await ask(link, mine)
        case nil:
            // A Mac's link that says its own time is over is one of ours all the same.
            do {
                _ = try ParsedPairingOffer.parse(link)
                fail(.notOurs)
            } catch NoiseRelayError.expiredPairingOffer {
                fail(.expired)
            } catch {
                fail(.notOurs)
            }
        }
    }

    // MARK: - What it is

    private func ask(_ offer: OrganisationPairingOffer, _ mine: Int) async {
        let flow = makeSignIn()
        journey = journeys.begin(.login)
        // Counted from before the question, so the names go no later than the code does.
        let asked = now
        do {
            let answer = try await flow.describe(offer)
            guard mine == turn else { return }
            pending = .organisation(offer, flow)
            show(answer, asked: asked) { installation, account in
                Confirmation(
                    target: .organisation(server: Self.server(offer.serverOrigin)), name: installation, account: account
                )
            }
        } catch {
            guard mine == turn else { return }
            guard let problem = error as? OrganisationSignInFlow.Problem else { return scanAgain() }
            letGo(problem == .couldNotReach ? .network : .invalid)
            phase = .problem(.organisation(problem))
        }
    }

    private func ask(_ link: String, _ mine: Int) async {
        let flow = makePairing()
        let asked = now
        let before = reading
        let reading = Task {
            await before?.value
            guard mine == turn else { return }
            flow.cancelPairing()
            flow.retry()
            await flow.scan(link)
            // Another code was read meanwhile: this one does not stay behind in its place.
            if mine != turn { flow.cancelPairing() }
        }
        self.reading = reading
        await reading.value
        guard mine == turn else { return }
        guard case .confirming(let standing) = flow.phase else {
            return fail(Self.problem(flow.scanProblem ?? .unexpected))
        }
        pending = .personalMac(link: link, flow)
        do {
            let answer = try await flow.describe()
            guard mine == turn else { return }
            show(answer, asked: asked) { installation, _ in
                Confirmation(
                    target: .personalMac(relay: standing.relay, fingerprint: standing.fingerprint), name: installation
                )
            }
        } catch {
            guard mine == turn else { return }
            fail(Self.problem(error as? PersonalMacFlow.Problem ?? .unexpected))
        }
    }

    private func show(
        _ answer: PairingCodeAnswer, asked: ContinuousClock.Instant,
        as confirmation: (_ installation: String?, _ account: String?) -> Confirmation
    ) {
        switch answer {
        case .works(let installation, let account, let seconds):
            let deadline = asked.advanced(by: seconds.map { Duration.seconds($0) } ?? Self.unsaidLifetime)
            self.deadline = deadline
            guard now < deadline else { return fail(.expired) }
            phase = .confirming(confirmation(installation, account))
            let mine = turn
            timer = Task { [weak self, clock] in
                try? await clock.sleep(until: deadline, tolerance: .zero)
                guard !Task.isCancelled, let self, mine == self.turn else { return }
                self.checkTime()
            }
        case .expired:
            fail(.expired)
        case .used:
            fail(.used)
        case .unknown:
            fail(.unknown)
        }
    }

    /// Drops the names of a code whose time is over. The timer calls it; so does the app as it comes
    /// back to the front, where a timer that could not run is late.
    public func checkTime() {
        guard case .confirming = phase, let deadline, now >= deadline else { return }
        fail(.expired)
    }

    // MARK: - An address

    private func signIn(at origin: URL) async {
        let flow = makeSignIn()
        flow.address = origin.absoluteString
        signIn = flow
        phase = .signingIn
        await flow.submitAddress()
    }

    /// The sign-in at an address went through.
    public func signedIn(installationId: String) {
        guard case .signingIn = phase else { return }
        phase = .arrived(.organisation(installationId: installationId))
    }

    // MARK: - Confirmed

    /// The one confirmation: the code is spent, and the phone is signed in or paired.
    /// - Parameter macName: what a personal Mac is listed under.
    public func confirm(macName: String? = nil) async {
        checkTime()
        guard case .confirming = phase, let pending else { return }
        stopTimer()
        self.pending = nil
        turn += 1
        phase = .connecting
        switch pending {
        case .organisation(let offer, let flow):
            let journey = journey
            self.journey = nil
            await flow.signIn(with: offer, journey: journey)
            await settle(offer, flow)
        case .personalMac(let link, let flow):
            await flow.confirmPairing(name: macName)
            await settle(link, flow)
        }
    }

    private func settle(_ offer: OrganisationPairingOffer, _ flow: OrganisationSignInFlow) async {
        switch flow.phase {
        case .signedIn(let id, _):
            phase = .arrived(.organisation(installationId: id))
        case .askedToJoin(let message):
            phase = .problem(.waitingForAdmins(message: message))
        case .failed(.refused(code: "pairing-code-invalid", let message)):
            // The pairing says only that the code does not work; which of the three it is, its
            // server says when it is asked what the code is.
            let refused = Problem.organisation(.refused(code: "pairing-code-invalid", message: message))
            let answer = try? await flow.describe(offer)
            phase = .problem(Self.over(answer) ?? refused)
        case .failed(let problem):
            phase = .problem(.organisation(problem))
        case .address, .discovering, .chooseProvider, .signingIn:
            // It was cancelled under way, which is nothing to tell.
            phase = .scanning
        }
    }

    private func settle(_ link: String, _ flow: PersonalMacFlow) async {
        switch flow.phase {
        case .reconnecting, .online, .sleeping:
            phase = .arrived(.personalMac)
        case .scanning(let problem):
            let why = problem ?? .unexpected
            if why == .macRefused {
                let answer = try? await flow.describe(link)
                phase = .problem(Self.over(answer) ?? .personalMac(why))
            } else {
                phase = .problem(Self.problem(why))
            }
        case .confirming, .pairing:
            phase = .problem(.personalMac(.unexpected))
        }
    }

    // MARK: - Words and ends

    private static func over(_ answer: PairingCodeAnswer?) -> Problem? {
        switch answer {
        case .expired: .expired
        case .used: .used
        case .unknown: .unknown
        case .works, nil: nil
        }
    }

    private static func problem(_ problem: PersonalMacFlow.Problem) -> Problem {
        switch problem {
        case .expiredCode: .expired
        case .notAPairingCode: .notOurs
        default: .personalMac(problem)
        }
    }

    private static func server(_ origin: URL) -> String {
        let host = origin.host ?? origin.absoluteString
        return origin.port.map { "\(host):\($0)" } ?? host
    }

    private func fail(_ problem: Problem) {
        letGo(.invalid)
        phase = .problem(problem)
    }

    /// Lets go of the code that stood: its names, its time, and the work begun for it.
    private func letGo(_ result: JourneyResult) {
        turn += 1
        stopTimer()
        if case .personalMac(_, let flow) = pending { flow.cancelPairing() }
        pending = nil
        journeys.finish(journey, result)
        journey = nil
    }

    private func stopTimer() {
        timer?.cancel()
        timer = nil
        deadline = nil
    }

    /// What a paired Mac is listed under: the name typed, else the one the Mac gave, else the app's
    /// own word — told apart from another of the same name by the start of its fingerprint.
    public nonisolated static func macName(
        typed: String, told: String?, fallback: String, fingerprint: String, taken: [String]
    ) -> String {
        let given = [typed, told ?? ""].lazy
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        let name = given.map { String($0.prefix(40)) } ?? fallback
        guard given == nil || taken.contains(name) else { return name }
        return name + " · " + String(fingerprint.prefix(8))
    }
}
