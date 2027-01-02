import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport

public enum DeviceSessionError: Error, Sendable, Equatable {
    /// No usable device credential is held: the person has to sign in.
    case signInRequired
    /// `401 access-removed`: the person lost access, or this device was removed or signed out.
    /// Everything stored for the installation was wiped.
    case accessRemoved
    /// The pairing code is for another organisation's server than this installation's.
    case pairingOfferForAnotherServer
    /// Another refusal from `/api/v1`, by its stable `code` (`Error.code`).
    case refused(code: String, message: String)
    /// A transient server refusal (`429` or `5xx`): the credential stands and callers may retry.
    case temporarilyUnavailable(status: Int, code: String, message: String)
    /// The answer was not shaped as the contract says.
    case unexpectedResponse(String)
}

// What a `DeviceSessionError` says to the person is the app's to say, in the person's language
// (`App/Localization.swift`); a refusal's own message is the server's.

public enum DeviceSessionState: Sendable, Equatable {
    case signedOut
    case signedIn(deviceId: String, me: Me?)
    /// The person asked to join and an Admin has to let them in; no credential was issued.
    case askedToJoin(message: String)
}

public enum DeviceSessionEvent: Sendable, Equatable {
    public enum Reason: Sendable, Equatable {
        case accessRemoved
        case signedOut
        case deviceRevoked
    }

    /// The app must leave this installation's screens: the person lost access, the device was
    /// removed, or they signed out. Nothing is stored for the installation any more, unless
    /// `wipeComplete` is false: something refused to be destroyed (a Keychain on a phone not yet
    /// unlocked after a restart), it is still to go, and `retryWipe()` tries again.
    case ended(reason: Reason, wipeComplete: Bool)
}

/// A sign-in started and waiting for the browser to come back (`docs/110 §4.1`).
public struct PendingOAuthSignIn: Sendable, Equatable {
    public let provider: AuthProvider
    public let redirect: SignInRedirect
    /// Checked on the way back: the callback's `state` must be this.
    public let state: String
    let pkce: PKCECode
    public let authorizationURL: URL
    public let expiresAt: Date?

    public var webAuthCallback: WebAuthCallback { redirect.webAuthCallback }
}

/// The refresh attempt in flight, written to the keychain before its request leaves: a retry with
/// the same `Idempotency-Key` within thirty seconds is answered the pair the first request got.
struct RefreshAttempt: Codable, Equatable {
    let refreshToken: String
    let idempotencyKey: String
}

/// One organisation installation's device credential (`docs/110 §4`).
///
/// The access token lives in memory only. The refresh token lives in the installation's own
/// keychain namespace, and every refresh rotates it inside the App Group file lock: the main app
/// and the notification extension each re-read the token under the lock, so neither spends one the
/// other already replaced. A refresh carries an `Idempotency-Key` kept for the attempt; a retry
/// with it is answered the same pair, and only `401 access-removed` wipes what is stored.
///
/// A session ends once (`events()`), and stays ended: nothing that was still under way when it
/// ended is kept afterwards.
public actor DeviceSession {
    public let connectionId: String
    public nonisolated let installationSessionID: UUID?
    public private(set) var state: DeviceSessionState = .signedOut
    /// Something stored for the installation refused to be destroyed when the session ended.
    public private(set) var hasPendingWipe = false

    private let transport: any APITransport
    private let keychain: any KeychainStoreProtocol
    private let store: InstallationStore
    private let lockFileURL: URL
    private let now: @Sendable () -> Date
    private let refreshMargin: TimeInterval
    private let installation: InstallationConnection
    private var heldToken: AccessToken?
    private var ended: DeviceSessionEvent?
    private var listeners: [UUID: AsyncStream<DeviceSessionEvent>.Continuation] = [:]

    private struct AccessToken: Sendable {
        let value: String
        let expiresAt: Date
        let refreshToken: String
    }

    private enum Keys {
        // The entry `InstallationStore.readRefreshToken(forConnectionId:)` reads.
        static let refreshToken = "refreshToken"
        static let deviceId = "deviceId"
        static let refreshTokenExpiresAt = "refreshTokenExpiresAt"
        static let refreshAttempt = "refreshAttempt"
        /// Whose cache this installation holds, so another person signing in here gets none of it.
        static let personId = "personId"
    }

    private static let deadAccessTokenCodes = ["api-credential-expired", "api-credential-invalid"]

    /// - Parameters:
    ///   - transport: reaches this installation's `/api/v1` without a credential (`/auth/*`, `/meta`).
    ///   - keychain: the same store `store` holds, so a wipe takes the tokens too.
    ///   - lockFileURL: in the App Group container, shared by the app and its extension.
    ///   - installation: added to `store` once a sign-in succeeds.
    public init(
        connectionId: String,
        transport: any APITransport,
        keychain: any KeychainStoreProtocol,
        store: InstallationStore,
        lockFileURL: URL,
        installation: InstallationConnection,
        now: @escaping @Sendable () -> Date = Date.init,
        refreshMargin: TimeInterval = 30
    ) {
        self.connectionId = connectionId
        self.transport = transport
        self.keychain = keychain
        self.store = store
        self.lockFileURL = lockFileURL
        self.now = now
        self.refreshMargin = refreshMargin
        self.installation = installation
        installationSessionID = installation.installationSessionID
    }

    /// What happens to this installation: `.ended` when the app must leave its screens.
    ///
    /// Every call gives a stream of its own, so every reader is told, and one reader stopping ends
    /// nothing. A session that already ended says so at once.
    public func events() -> AsyncStream<DeviceSessionEvent> {
        AsyncStream { continuation in
            if let ended {
                continuation.yield(ended)
                continuation.finish()
                return
            }
            let id = UUID()
            listeners[id] = continuation
            continuation.onTermination = { _ in
                Task { await self.stopListening(id) }
            }
        }
    }

    private func stopListening(_ id: UUID) {
        listeners[id] = nil
    }

    // MARK: - Launch

    /// Whether a refresh token is still held, in which case the installation stays signed in and
    /// the next request simply refreshes.
    @discardableResult
    public func restore() -> Bool {
        guard ended == nil else { return false }
        guard store.isCurrentInstallation(installation) else {
            heldToken = nil
            state = .signedOut
            return false
        }
        let deviceId = (try? readString(Keys.deviceId)) ?? nil
        let hasRefreshToken = ((try? readString(Keys.refreshToken)) ?? nil) != nil
        guard let deviceId, hasRefreshToken else {
            heldToken = nil
            state = .signedOut
            return false
        }
        state = .signedIn(deviceId: deviceId, me: nil)
        return true
    }

    // MARK: - Sign-in through a channel

    /// `POST /api/v1/auth/oauth/start`: begins a sign-in. Open `authorizationURL` in the system's
    /// authentication browser and give its return address to `finishOAuth`.
    public func startOAuth(provider: AuthProvider, redirect: SignInRedirect = .default) async throws -> PendingOAuthSignIn {
        try ensureLive()
        try redirect.validate()
        let pkce = PKCECode.generate()
        let state = Self.newIdempotencyKey()
        let response = try await post(
            "/api/v1/auth/oauth/start",
            OAuthStartRequest(provider: provider.id, pkce: pkce, redirectUri: redirect.uri, state: state)
        )
        let started = try decode(OAuthStarted.self, from: response)
        guard let url = URL(string: started.authorizationUrl), Self.isServerAddress(url) else {
            throw DeviceSessionError.unexpectedResponse("OAuthStarted.authorizationUrl")
        }
        return PendingOAuthSignIn(
            provider: provider,
            redirect: redirect,
            state: state,
            pkce: pkce,
            authorizationURL: url,
            expiresAt: APITime.parse(started.expiresAt)
        )
    }

    /// The browser came back to `callback`: `POST /api/v1/auth/oauth/exchange`. An activated person
    /// is signed in; one not let in yet is `asked_to_join`.
    public func finishOAuth(
        _ pending: PendingOAuthSignIn,
        callback: URL,
        deviceName: String,
        stepUp: StepUpKeyRegistration?
    ) async throws -> DeviceSignIn {
        let signIn = try await exchange(
            "/api/v1/auth/oauth/exchange",
            OAuthExchangeRequest(
                code: try authorizationCode(from: callback, pending: pending),
                pkce: pending.pkce,
                provider: pending.provider.id,
                redirectUri: pending.redirect.uri,
                deviceName: deviceName,
                stepUp: stepUp
            )
        )
        return signIn
    }

    /// The code on the way back from the browser, after checking it is this sign-in's.
    private func authorizationCode(from callback: URL, pending: PendingOAuthSignIn) throws -> String {
        switch try SignInCallbackParser.parse(callback, to: pending.redirect, expectedState: pending.state) {
        case .code(let code):
            return code
        case .refused(let code, let description):
            throw DeviceSessionError.refused(code: code, message: description ?? "")
        }
    }

    /// `POST /api/v1/auth/pair`: signs in with the code a signed-in page showed.
    public func completePairing(
        _ offer: OrganisationPairingOffer,
        deviceName: String,
        stepUp: StepUpKeyRegistration?
    ) async throws -> DeviceSignIn {
        // The code opens one organisation. It is not shown to another organisation's server, which
        // would otherwise receive it even if it could do nothing with it.
        guard let own = URL(string: installation.serverOriginOrRelayURL),
            OrganisationInstallation.identity(of: own) == OrganisationInstallation.identity(of: offer.serverOrigin)
        else { throw DeviceSessionError.pairingOfferForAnotherServer }
        return try await exchange(
            "/api/v1/auth/pair",
            DevicePairingRequest(code: offer.code, deviceName: deviceName, stepUp: stepUp)
        )
    }

    /// `POST /api/v1/auth/join/check`: whether an Admin let the person in since. If so the sign-in is
    /// finished as any other; if not it is `asked_to_join` again. A question whose answer was lost is
    /// asked again with the same `key` and answered the same.
    public func checkJoin(
        token: String, key: String, deviceName: String, stepUp: StepUpKeyRegistration?,
        since starting: InstallationConnection?
    ) async throws -> DeviceSignIn {
        try await exchange(
            "/api/v1/auth/join/check",
            JoinCheckRequest(waitToken: token, deviceName: deviceName, stepUp: stepUp),
            idempotencyKey: key, since: .some(starting)
        )
    }

    // MARK: - Tokens

    /// A working access token, refreshing first when the one held is about to stop.
    public func accessToken() async throws -> String {
        try ensureLive()
        if let token = heldToken, token.expiresAt.timeIntervalSince(now()) > refreshMargin {
            return token.value
        }
        return try await refreshNow()
    }

    /// Spends the refresh token now, whatever is held: for when the server answers
    /// `401 api-credential-expired` to a token this device still believed valid.
    public func forceRefresh() async throws -> String {
        try ensureLive()
        return try await refreshNow()
    }

    private func refreshNow() async throws -> String {
        let lock = try await CrossProcessFileLock.lock(at: lockFileURL)
        defer { lock.unlock() }
        try ensureLive()

        // Whoever rotated last wrote the newest refresh token here; it may not be the one this
        // process spent its last pair with.
        guard var stored = try readString(Keys.refreshToken) else {
            clearCredentials()
            throw DeviceSessionError.signInRequired
        }

        var presentations = 0
        while true {
            presentations += 1
            let attempt = try refreshAttempt(for: stored)
            guard try store.withCurrentInstallation(installation, perform: {
                try keychain.write(namespace: namespace, key: Keys.refreshAttempt, data: JSONEncoder().encode(attempt))
                return ()
            }) != nil else { throw DeviceSessionError.signInRequired }
            // The key is on disk before the request leaves, so a retry of this attempt — a lost
            // answer, or a relaunch — carries it and is answered the same pair.
            let request = try TransportRequest(
                method: "POST",
                path: "/api/v1/auth/refresh",
                headers: ["content-type": "application/json", "accept": "application/json"],
                body: JSONEncoder().encode(TokenRefreshRequest(refreshToken: stored)),
                idempotencyKey: attempt.idempotencyKey
            )
            let response = try await send(request)
            // The session may have ended while the request was out; the pair it was answered is
            // then not kept, in a namespace that was already destroyed.
            try ensureLive()
            guard response.statusCode == 409, envelope(response)?.code == "refresh-superseded" else {
                try check(response, status: 200)
                let tokens = try decode(DeviceTokens.self, from: response)
                try adopt(tokens)
                return tokens.accessToken
            }
            // Spent in the last thirty seconds under some other key, by a process that then could
            // not keep the pair; nothing ended. It is where this device keeps its tokens when it
            // was kept at all; when it was not, the device signs in again (`docs/110 §4.4`).
            guard presentations < 3, let newest = try readString(Keys.refreshToken), newest != stored else {
                clearCredentials()
                throw DeviceSessionError.signInRequired
            }
            stored = newest
        }
    }

    /// The key this refresh goes with: the one its first attempt carried, or a fresh one.
    private func refreshAttempt(for refreshToken: String) throws -> RefreshAttempt {
        if let data = try keychain.read(namespace: namespace, key: Keys.refreshAttempt), !data.isEmpty,
            let saved = try? JSONDecoder().decode(RefreshAttempt.self, from: data), saved.refreshToken == refreshToken
        {
            return saved
        }
        return RefreshAttempt(refreshToken: refreshToken, idempotencyKey: Self.newIdempotencyKey())
    }

    // MARK: - Session

    /// `POST /api/v1/auth/logout`, then everything stored for the installation is removed. The
    /// access token is replaced once if the server says it stopped, so the device is ended there
    /// too. When the server cannot be reached the device is still forgotten here; its refresh
    /// token then simply runs out, or the person removes the device from their devices on another one.
    public func signOut() async throws {
        guard ended == nil else { return }
        _ = try? await sendAuthorized(TransportRequest(method: "POST", path: "/api/v1/auth/logout"))
        end(.signedOut)
    }

    /// `401 access-removed` learned of by other means (a transport of its own): the installation's
    /// keychain entries and encrypted cache are destroyed at once, and the app returns to its list.
    public func handleAccessRemoved() {
        end(.accessRemoved)
    }

    // MARK: - Devices

    /// `GET /api/v1/devices`: the person's signed-in devices, newest first, every page.
    public func devices() async throws -> [Device] {
        try ensureLive()
        var devices: [Device] = []
        var cursor: String?
        repeat {
            var path = "/api/v1/devices"
            if let cursor {
                let query = URLQueryItem(name: "cursor", value: cursor)
                var components = URLComponents()
                components.queryItems = [query]
                path += "?" + (components.percentEncodedQuery ?? "")
            }
            let response = try await sendAuthorized(TransportRequest(method: "GET", path: path))
            let page = try decode(DevicePage.self, from: response)
            devices += page.items
            cursor = page.nextCursor
        } while cursor != nil
        return devices
    }

    /// `DELETE /api/v1/devices/{id}`. Removing this device ends its own session.
    public func revokeDevice(_ id: String) async throws {
        try ensureLive()
        let response = try await sendAuthorized(TransportRequest(method: "DELETE", path: "/api/v1/devices/\(id)"))
        _ = try decode(DeviceEnded.self, from: response)
        if case .signedIn(let deviceId, _) = state, deviceId == id {
            end(.deviceRevoked)
        }
    }

    /// For what every `/api/v1` call of this device goes through: `request` with the access token
    /// as a Bearer. An access token the server says stopped is replaced once and the request sent
    /// again; `401 access-removed` ends the installation.
    public func sendAuthorized(_ request: TransportRequest) async throws -> TransportResponse {
        try ensureLive()
        if !request.requiresCredential {
            let response = try await send(request)
            try ensureLive()
            return response
        }
        var first = request
        first.headers["Authorization"] = "Bearer \(try await accessToken())"
        let response = try endedIfRemoved(await send(first))
        if ended == nil { try ensureLive() }
        guard response.statusCode == 401, Self.deadAccessTokenCodes.contains(envelope(response)?.code ?? "") else {
            return response
        }
        var again = request
        again.headers["Authorization"] = "Bearer \(try await refreshNow())"
        let retried = try endedIfRemoved(await send(again))
        if ended == nil { try ensureLive() }
        return retried
    }

    /// A stream of a `GET`, as `sendAuthorized` sends a request: the access token as a Bearer, one
    /// the server says stopped replaced once and the stream opened again, and `401 access-removed`
    /// ending the installation. The transport has to open streams (`StreamingTransport`).
    public func openEvents(_ request: TransportRequest) async throws -> any ServerEventStream {
        try ensureLive()
        guard let streaming = transport as? any StreamingTransport else {
            throw DeviceSessionError.unexpectedResponse("stream")
        }
        do {
            let stream = try await streaming.openEvents(authorized(request, with: try await accessToken()))
            if ended == nil { try ensureLive() }
            return stream
        } catch let refusal as StreamRefusal {
            try endedIfRemoved(refusal)
            guard refusal.status == 401,
                  let envelope = refusalEnvelope(refusal),
                  Self.deadAccessTokenCodes.contains(envelope.code)
            else { throw refusal }
        }
        do {
            let stream = try await streaming.openEvents(authorized(request, with: try await refreshNow()))
            if ended == nil { try ensureLive() }
            return stream
        } catch let refusal as StreamRefusal {
            try endedIfRemoved(refusal)
            throw refusal
        }
    }

    private func authorized(_ request: TransportRequest, with token: String) -> TransportRequest {
        var authorized = request
        authorized.headers["Authorization"] = "Bearer \(token)"
        return authorized
    }

    /// A stream the server refused the way it refuses a request once the device is gone.
    private func endedIfRemoved(_ refusal: StreamRefusal) throws {
        guard refusal.status == 401, let envelope = refusalEnvelope(refusal), envelope.isAccessRemoved else { return }
        end(.accessRemoved)
        throw envelope
    }

    private func refusalEnvelope(_ refusal: StreamRefusal) -> ApiErrorEnvelope? {
        try? JSONDecoder().decode(ApiErrorEnvelope.self, from: Data(refusal.body.utf8))
    }


    // MARK: - Internals

    private var namespace: String { "conn.\(connectionId)" }

    /// The session ended, and stays ended: nothing is asked of it any more.
    private func ensureLive() throws {
        guard ended == nil else { throw DeviceSessionError.signInRequired }
        if case .signedIn = state {
            guard let current = try store.currentConnection(byId: connectionId),
                  current.installationSessionID == installationSessionID else {
                end(.signedOut)
                throw DeviceSessionError.signInRequired
            }
        }
    }

    private func exchange<Body: Encodable>(
        _ path: String, _ body: Body, idempotencyKey: String? = nil, since starting: InstallationConnection?? = .none
    ) async throws -> DeviceSignIn {
        try ensureLive()
        let startingInstallation: InstallationConnection? = try starting ?? store.currentConnection(byId: connectionId)
        let response = try await post(path, body, idempotencyKey: idempotencyKey)
        let signIn = try decode(DeviceSignIn.self, from: response)
        try ensureLive()
        // Given up while the answer was on its way: nothing of it is kept.
        try Task.checkCancellation()
        if let authenticated = signIn.authenticated {
            let sessionLock = try await CrossProcessFileLock.lock(at: lockFileURL)
            defer { sessionLock.unlock() }
            try Task.checkCancellation()
            let currentInstallation = try store.currentConnection(byId: connectionId)
            guard currentInstallation?.installationSessionID == startingInstallation?.installationSessionID,
                  (currentInstallation != nil) == (startingInstallation != nil) else {
                throw DeviceSessionError.signInRequired
            }
            // The cache belongs to the person who signed in last. Another person signing in on this
            // phone gets none of it: everything of the installation goes first, and starts over.
            if let previous = try readString(Keys.personId), previous != authenticated.me.id {
                guard try store.wipeConnection(id: connectionId, matchingInstallation: startingInstallation) else {
                    throw DeviceSessionError.signInRequired
                }
            }
            if let current = try store.currentConnection(byId: connectionId) {
                guard try store.replaceConnectionSession(
                    installation,
                    matchingSessionID: current.installationSessionID
                ) else { throw DeviceSessionError.signInRequired }
            } else {
                try store.addConnection(installation)
            }
            try adopt(authenticated.tokens)
            try write(authenticated.me.id, key: Keys.personId)
            state = .signedIn(deviceId: authenticated.tokens.deviceId, me: authenticated.me)
        } else if let message = signIn.askedToJoin {
            state = .askedToJoin(message: message)
        } else {
            throw DeviceSessionError.unexpectedResponse("DeviceSignIn.status")
        }
        return signIn
    }

    /// The device was signed in by the pairing of a personal installation (`docs/110 §3.2.1`): the
    /// pairing answer's token pair is its credential, kept as any sign-in's is.
    public func adoptPairingTokens(_ tokens: DeviceTokens) throws {
        try adopt(tokens)
    }

    /// Stores the new pair: the refresh token in the keychain, the access token in memory only.
    private func adopt(_ tokens: DeviceTokens) throws {
        try ensureLive()
        guard try store.withCurrentInstallation(installation, perform: {
            try keychain.write(namespace: namespace, key: Keys.refreshToken, data: Data(tokens.refreshToken.utf8))
            try keychain.write(namespace: namespace, key: Keys.deviceId, data: Data(tokens.deviceId.utf8))
            try keychain.write(
                namespace: namespace,
                key: Keys.refreshTokenExpiresAt,
                data: Data(tokens.refreshTokenExpiresAt.utf8)
            )
            try keychain.remove(namespace: namespace, key: Keys.refreshAttempt)
            return ()
        }) != nil else { throw DeviceSessionError.signInRequired }
        let expiresAt = APITime.parse(tokens.accessTokenExpiresAt)
            ?? now().addingTimeInterval(TimeInterval(tokens.expiresInSeconds))
        heldToken = AccessToken(value: tokens.accessToken, expiresAt: expiresAt, refreshToken: tokens.refreshToken)
        if case .signedIn(_, let me) = state {
            state = .signedIn(deviceId: tokens.deviceId, me: me)
        } else {
            state = .signedIn(deviceId: tokens.deviceId, me: nil)
        }
    }

    /// Forgets the tokens only; the encrypted cache stays, since the person keeps their access
    /// and the next sign-in finds it. Used when the refresh token itself no longer works.
    private func clearCredentials() {
        heldToken = nil
        _ = try? store.withCurrentInstallation(installation, perform: {
            for key in [Keys.refreshToken, Keys.deviceId, Keys.refreshTokenExpiresAt, Keys.refreshAttempt] {
                try keychain.remove(namespace: namespace, key: key)
            }
            return true
        })
        state = .signedOut
    }

    private func write(_ value: String, key: String) throws {
        guard try store.withCurrentInstallation(installation, perform: {
            try keychain.write(namespace: namespace, key: key, data: Data(value.utf8))
        }) != nil else { throw DeviceSessionError.signInRequired }
    }

    /// Ends the installation. Whatever refused to be destroyed stays to be destroyed (`wipe()`).
    private func end(_ reason: DeviceSessionEvent.Reason) {
        heldToken = nil
        state = .signedOut
        guard ended == nil else { return }
        let event = DeviceSessionEvent.ended(reason: reason, wipeComplete: wipe())
        ended = event
        for listener in listeners.values {
            listener.yield(event)
            listener.finish()
        }
        listeners.removeAll()
    }

    /// Destroys the installation's Keychain namespace (tokens, cache key), its encrypted cache and
    /// its entry in the installation list, every step attempted even if an earlier one fails.
    /// Returns whether nothing is left.
    private func wipe() -> Bool {
        var failure: Error?
        do {
            _ = try store.wipeConnection(id: connectionId, matchingInstallation: installation)
        } catch {
            failure = failure ?? error
        }
        hasPendingWipe = failure != nil
        return failure == nil
    }

    /// For what refused to be destroyed when the session ended. True once nothing is left.
    @discardableResult
    public func retryWipe() -> Bool {
        guard hasPendingWipe else { return true }
        return wipe()
    }

    /// The request, without a credential. A transport that wipes the installation itself says
    /// `access-removed` by throwing the refusal: that ends the session the same way.
    private func send(_ request: TransportRequest) async throws -> TransportResponse {
        do {
            return try await transport.send(request)
        } catch let envelope as ApiErrorEnvelope where envelope.isAccessRemoved {
            end(.accessRemoved)
            throw DeviceSessionError.accessRemoved
        }
    }

    private func endedIfRemoved(_ response: TransportResponse) -> TransportResponse {
        if response.statusCode == 401, envelope(response)?.code == "access-removed" {
            end(.accessRemoved)
        }
        return response
    }

    private func post<Body: Encodable>(
        _ path: String, _ body: Body, idempotencyKey: String? = nil
    ) async throws -> TransportResponse {
        try await send(
            TransportRequest(
                method: "POST",
                path: path,
                headers: ["content-type": "application/json", "accept": "application/json"],
                body: JSONEncoder().encode(body),
                idempotencyKey: idempotencyKey
            )
        )
    }

    /// A refusal by its status and code: `access-removed` wipes, a dead refresh token is a sign-in
    /// needed, anything else is reported.
    private func check(_ response: TransportResponse, status expected: Int) throws {
        guard response.statusCode != expected else { return }
        let refusal = envelope(response)
        let code = refusal?.code
        switch (response.statusCode, code) {
        case (401, "access-removed"?):
            end(.accessRemoved)
            throw DeviceSessionError.accessRemoved
        case (401, "api-credential-invalid"?), (401, "api-credential-expired"?):
            clearCredentials()
            throw DeviceSessionError.signInRequired
        case (429, _), (500...599, _):
            throw DeviceSessionError.temporarilyUnavailable(
                status: response.statusCode,
                code: code ?? "http-\(response.statusCode)",
                message: refusal?.error ?? ""
            )
        default:
            throw DeviceSessionError.refused(
                code: code ?? "http-\(response.statusCode)",
                message: refusal?.error ?? ""
            )
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, from response: TransportResponse) throws -> T {
        try check(response, status: 200)
        // A body that says it is something else is not parsed; one that says nothing still might be JSON.
        if let contentType = response.headers["content-type"], !contentType.lowercased().contains("json") {
            throw DeviceSessionError.unexpectedResponse(String(describing: type))
        }
        do {
            return try JSONDecoder().decode(type, from: response.body)
        } catch {
            throw DeviceSessionError.unexpectedResponse(String(describing: type))
        }
    }

    private func envelope(_ response: TransportResponse) -> ApiErrorEnvelope? {
        try? JSONDecoder().decode(ApiErrorEnvelope.self, from: response.body)
    }

    private func readString(_ key: String) throws -> String? {
        guard let data = try keychain.read(namespace: namespace, key: key), !data.isEmpty else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// `Idempotency-Key`: 8 to 128 of `A-Z a-z 0-9 _ . : -`.
    static func newIdempotencyKey() -> String {
        UUID().uuidString.lowercased()
    }

    /// An address on the installation this session talks to, or on this phone for a development server.
    static func isServerAddress(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if scheme == "https" { return true }
        return scheme == "http" && ["127.0.0.1", "[::1]", "::1", "localhost"].contains(url.host ?? "")
    }
}
