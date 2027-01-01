import CryptoKit
import Foundation
import LumenBoxHealth
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// The installation an organisation's server is on this phone.
public enum OrganisationInstallation {
    /// The same server is always the same installation, so a relaunch, a second sign-in or a
    /// pairing code finds the one already there with its cache.
    public static func connection(for server: OrganisationServer) -> InstallationConnection {
        let id = identity(of: server.origin)
        return InstallationConnection(
            id: id,
            connId: id,
            kind: .organisation,
            displayName: server.meta.installation.name ?? server.origin.host ?? server.origin.absoluteString,
            serverOriginOrRelayURL: server.origin.absoluteString
        )
    }

    /// The installation's id for a server's origin.
    public static func identity(of origin: URL) -> String {
        guard var parts = URLComponents(url: origin, resolvingAgainstBaseURL: false), let scheme = parts.scheme else {
            return "org-" + String(repeating: "0", count: 24)
        }
        // Host and scheme are not case-sensitive; the path is.
        parts.scheme = scheme.lowercased()
        parts.host = parts.host?.lowercased()
        while parts.path.hasSuffix("/") { parts.path.removeLast() }
        parts.query = nil
        parts.fragment = nil
        let digest = SHA256.hash(data: Data((parts.string ?? origin.absoluteString).utf8))
        return "org-" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }
}

/// Signing in to an organisation as the screens see it (`docs/110 §4.1`): the server's address,
/// its sign-in channels, the sign-in browser, and what came back. The views read `phase` and call
/// the methods; nothing here touches SwiftUI, so the whole flow runs in `swift test`.
@MainActor
@Observable
public final class OrganisationSignInFlow {
    public enum Method: Equatable, Sendable {
        case oauth(AuthProvider)
        /// The QR code a signed-in page showed.
        case pairingCode
    }

    /// What was wrong with the address the person typed.
    public enum AddressProblem: Equatable, Sendable {
        /// Not a server's address at all.
        case notAnAddress
    }

    public enum Phase: Equatable, Sendable {
        /// Typing the organisation's server address; `problem` says what was wrong with it.
        case address(problem: AddressProblem?)
        /// Reading `/api/v1/meta` and `/api/v1/auth/providers`.
        case discovering(address: String)
        /// The organisation is found; the person picks a channel.
        case chooseProvider
        /// Under way.
        case signingIn(Method)
        /// The person is not let in yet; an Admin has to say so. Nothing is kept. The message is the server's.
        case askedToJoin(message: String)
        /// Signed in; the installation is in the list.
        case signedIn(connectionId: String, me: Me?)
        case failed(Problem)

        /// The sign-in is in its browser, waiting to come back to the callback address: only then is
        /// such a callback the sign-in's own (`INV-2666`). At any other phase — the address step, the
        /// pairing code, a failure — a callback is stale, and is to be said, not taken.
        public var waitsForCallback: Bool {
            if case .signingIn(.oauth(_)) = self { return true }
            return false
        }
    }

    /// Why the sign-in did not go on. What each says to the person is the app's to say, in the
    /// person's language (`App/Localization.swift`); a refusal's own message is the server's.
    public enum Problem: Error, Equatable, Sendable {
        case notAnOrganisation(mode: String)
        /// The organisation set up no sign-in channel for phones.
        case noSignInChannel
        case accessRemoved
        /// The pairing code was shown by another organisation's server than the one being signed in to.
        case pairingCodeForAnotherServer
        /// `message` is the server's own, empty when it sent none.
        case refused(code: String, message: String)
        case couldNotReach
        case unexpected
    }

    public private(set) var phase: Phase = .address(problem: nil)
    public var address = ""
    /// The organisation found at `address`, once it answered.
    public private(set) var server: OrganisationServer?

    private let transport: (URL) -> any APITransport
    @ObservationIgnored var journeys = Journeys.shared
    private let webAuth: any WebAuthPresenter
    private let deviceName: String
    private let stepUp: StepUpKeyRegistration?
    private let makeSession: (OrganisationServer) -> DeviceSession

    /// - Parameters:
    ///   - transport: reaches an organisation's `/api/v1` without a credential.
    ///   - makeSession: the device credential of one organisation's installation.
    public init(
        transport: @escaping (URL) -> any APITransport,
        webAuth: any WebAuthPresenter,
        deviceName: String,
        stepUp: StepUpKeyRegistration?,
        makeSession: @escaping (OrganisationServer) -> DeviceSession
    ) {
        self.transport = transport
        self.webAuth = webAuth
        self.deviceName = deviceName
        self.stepUp = stepUp
        self.makeSession = makeSession
    }

    public var isBusy: Bool {
        switch phase {
        case .discovering, .signingIn: true
        default: false
        }
    }

    /// The channels to show, each by its vendor.
    public var providers: [AuthProvider] { server?.providers ?? [] }

    // MARK: - Address

    /// From the address screen: finds the organisation and its sign-in channels.
    public func submitAddress() async {
        guard case .address = phase else { return }
        let typed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let origin = OrganisationSignIn.serverOrigin(from: typed) else {
            phase = .address(problem: .notAnAddress)
            return
        }
        phase = .discovering(address: typed)
        await discover(origin, cancelled: { self.phase = .address(problem: nil) })
    }

    private func discover(_ origin: URL, cancelled: @escaping () -> Void) async {
        do {
            let found = try await OrganisationSignIn.discover(serverOrigin: origin, transport: transport(origin))
            server = found
            phase = found.providers.isEmpty ? .failed(.noSignInChannel) : .chooseProvider
        } catch {
            fail(error, cancelled: cancelled)
        }
    }

    // MARK: - Through a channel

    /// `POST /api/v1/auth/oauth/start`, the sign-in browser, `POST /api/v1/auth/oauth/exchange`.
    public func signIn(through provider: AuthProvider) async {
        guard let server, case .chooseProvider = phase else { return }
        let journey = journeys.begin(.login)
        phase = .signingIn(.oauth(provider))
        let session = makeSession(server)
        do {
            let pending = try await session.startOAuth(provider: provider)
            let callback = try await webAuth.openSignIn(pending.authorizationURL, callback: pending.webAuthCallback)
            try await finish(pending, callback: callback, session: session)
            finishLogin(journey)
        } catch WebAuthError.cancelled {
            journeys.finish(journey, .cancelled)
            // The person closed the browser; they are back at the channels.
            phase = .chooseProvider
        } catch {
            journeys.finish(journey, .failure(error))
            fail(error, cancelled: { self.phase = .chooseProvider })
        }
    }

    private func finish(_ pending: PendingOAuthSignIn, callback: URL, session: DeviceSession) async throws {
        let signIn = try await session.finishOAuth(pending, callback: callback, deviceName: deviceName, stepUp: stepUp)
        phase = signIn.authenticated == nil
            ? .askedToJoin(message: signIn.askedToJoin ?? "")
            : .signedIn(connectionId: session.connectionId, me: signIn.me)
    }

    /// What a scanned code is, as its server says it, before the person confirms: nothing is spent,
    /// nothing is kept, and `phase` stays as it was. Throws a `Problem`, or `CancellationError`.
    public func describe(_ offer: OrganisationPairingOffer) async throws -> PairingCodeAnswer {
        let server = self.transport(offer.serverOrigin)
        do {
            let found = try await OrganisationSignIn.discover(serverOrigin: offer.serverOrigin, transport: server)
            return try await OrganisationSignIn.describe(code: offer.code, by: found, transport: server)
        } catch {
            if Self.wasCancelled(error) { throw CancellationError() }
            throw Self.problem(from: error)
        }
    }

    /// The QR code a signed-in page showed (`lumenbox://pair#…`): the code signs the device in,
    /// with no browser (`POST /api/v1/auth/pair`).
    public func signIn(with offer: OrganisationPairingOffer) async {
        await signIn(with: offer, journey: journeys.begin(.login))
    }

    public func signIn(with offer: OrganisationPairingOffer, journey: UUID?) async {
        phase = .discovering(address: offer.serverOrigin.host ?? offer.serverOrigin.absoluteString)
        do {
            let found = try await OrganisationSignIn.discover(serverOrigin: offer.serverOrigin, transport: transport(offer.serverOrigin))
            server = found
            phase = .signingIn(.pairingCode)
            let session = makeSession(found)
            let signIn = try await session.completePairing(offer, deviceName: deviceName, stepUp: stepUp)
            phase = signIn.authenticated == nil
                ? .askedToJoin(message: signIn.askedToJoin ?? "")
                : .signedIn(connectionId: session.connectionId, me: signIn.me)
            finishLogin(journey)
        } catch {
            journeys.finish(journey, .failure(error))
            fail(error, cancelled: { self.phase = .address(problem: nil) })
        }
    }

    private func finishLogin(_ id: UUID?) {
        if case .signedIn = phase { journeys.finish(id, .success) }
        else { journeys.finish(id, .auth) }
    }

    // MARK: - Again

    /// From a failure: the address again, or the channels when the organisation was found.
    public func retry() {
        guard case .failed = phase else { return }
        phase = server == nil ? .address(problem: nil) : .chooseProvider
    }

    /// Leaves the channels for the address.
    public func backToAddress() {
        server = nil
        phase = .address(problem: nil)
    }

    /// From the waiting page: the person may have been let in since.
    public func tryAgain() {
        phase = server == nil ? .address(problem: nil) : .chooseProvider
    }

    // MARK: - Failures

    private func fail(_ error: Error, cancelled: @escaping () -> Void) {
        if Self.wasCancelled(error) {
            // The screen went away; there is nothing to tell.
            cancelled()
            return
        }
        phase = .failed(Self.problem(from: error))
    }

    private static func wasCancelled(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError { return urlError.code == .cancelled }
        return false
    }

    private static func problem(from error: Error) -> Problem {
        switch error {
        case let error as OrganisationDiscoveryError:
            switch error {
            // The address is checked before anything is asked; this is the server's own word for it.
            case .notAnAddress: .refused(code: "address", message: "")
            case .notAnOrganisation(let mode): .notAnOrganisation(mode: mode)
            }
        case let error as DeviceSessionError:
            switch error {
            case .accessRemoved: .accessRemoved
            case .refused(let code, let message), .temporarilyUnavailable(_, let code, let message):
                .refused(code: code, message: message)
            case .pairingOfferForAnotherServer: .pairingCodeForAnotherServer
            case .signInRequired, .unexpectedResponse: .unexpected
            }
        case is WebAuthError, is SignInCallbackError:
            .unexpected
        case is URLError:
            .couldNotReach
        default:
            .unexpected
        }
    }
}
