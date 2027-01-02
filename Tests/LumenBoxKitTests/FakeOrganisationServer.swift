import CryptoKit
import Foundation
import LumenBoxContract
import LumenBoxTransport
@testable import LumenBoxAuth

/// An organisation's `/api/v1` as the server built it (INV-2214 part 1), for tests: every rule the
/// client depends on is reproduced here, and nothing the server does not do.
final class FakeOrganisationServer: APITransport, @unchecked Sendable {
    struct Call: @unchecked Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: [String: Any]?
    }

    private struct DeviceRecord {
        let id: String
        let name: String
    }

    private struct Start {
        let provider: String
        let challenge: String
        let redirectUri: String
        let state: String?
    }

    private struct RefreshRecord {
        var spent = false
        var spentAt = Date.distantPast
        var key: String?
        var pairJSON: [String: Any] = [:]
    }

    static let origin = "https://org.example.test"

    private let lock = NSLock()
    private var recorded: [Call] = []
    private var starts: [String: Start] = [:]
    private var codes: [String: String] = [:]
    private var pairingCodes: Set<String> = ["pair-code-1"]
    private var usedPairingCodes: Set<String> = []
    private var expiredPairingCodes: Set<String> = []
    private var refreshTokens: [String: RefreshRecord] = [:]
    private var accessTokens: [String: Date] = [:]
    private var devices: [String: DeviceRecord] = [:]
    private var deviceEnded = false
    private var counter = 0

    var installationMode = "organisation"
    var installationName: String?
    /// API 1.36: the server says what a code is (`describePairingCode`). Off is a server from before.
    var describesCodes = false
    /// How long the server says a working code still has.
    var pairingCodeSeconds = 110
    /// Codes this server never showed count as sign-in tries; too many are refused.
    var tooManyTries = false
    /// Who the credential is issued to.
    var personId = "p_dee"
    /// `authenticated`, or `asked_to_join` for a person the organisation has not let in yet.
    var signInStatus = "authenticated"
    var askedToJoinMessage = "Your request is with the Admins."
    /// API 1.37: `asked_to_join` carries a wait, and `POST /auth/join/check` takes it. Off is a server from before.
    var offersWait = false
    /// The request is no longer waiting: every wait for it is over.
    var requestDismissed = false
    /// The server's word for it: `join-wait-over` from one before client API 1.38.
    var dismissedCode = "join-declined"
    /// How many questions about a wait get no answer, as on a phone off the network.
    var lostJoinChecks = 0
    /// What stands between the phone and the server answers instead, when set.
    var joinCheckStatus: Int?
    /// The server is in trouble, and says so itself to whoever looks it up.
    var metaStatus: Int?
    /// Holds the answers about a wait back, once the server has given them, until it is released.
    var joinAnswers: ChatGate?
    private var waitSpent = false
    var accessTokenLifetime: TimeInterval = 15 * 60
    var refreshTokenLifetime: TimeInterval = 30 * 24 * 3600
    /// The server's overlap window on a just-rotated token (`docs/110 §4.4`).
    var refreshGrace: TimeInterval = 30
    /// The person lost access: every authenticated call is refused, and the cache must go.
    var accessRemoved = false
    /// The refresh token no longer works (thirty days passed, or the sign-in is a year old).
    var refreshTokenExpired = false
    /// Refreshes the server answers but the phone never hears (a tunnel, a dropped socket).
    var lostRefreshResponses = 0
    /// The step-up key the device registered at its sign-in, as the server recorded it.
    private(set) var registeredStepUpKey: (id: String, publicKey: String)?

    /// Runs before the server handles the next refresh, outside its own lock.
    var willAnswerRefresh: (@Sendable () -> Void)?

    /// The refresh token of the pair a foreign presentation (below) received.
    private(set) var foreignRefreshToken: String?

    var calls: [Call] {
        lock.withLock { recorded }
    }

    /// Spends the device's current refresh token under another key, as a process that lost its
    /// attempt record would, without touching what the device keeps.
    func spendCurrentTokenUnderAnotherKey() {
        lock.lock()
        defer { lock.unlock() }
        guard let (token, _) = refreshTokens.first(where: { !$0.value.spent }) else { return }
        var spent = RefreshRecord()
        spent.spent = true
        spent.spentAt = Date()
        spent.key = "foreign-attempt-key"
        spent.pairJSON = issuePair().pairJSON
        foreignRefreshToken = (spent.pairJSON["refreshToken"] as? String)
        refreshTokens[token] = spent
    }

    /// The access token the device holds stops at the server now (an Admin ended the session).
    func expireCurrentAccessToken() {
        lock.lock()
        defer { lock.unlock() }
        for (token, _) in accessTokens where !token.isEmpty {
            accessTokens[token] = Date.distantPast
        }
    }

    func calls(_ method: String, _ path: String) -> [Call] {
        calls.filter { $0.method == method && $0.path.split(separator: "?").first.map(String.init) == path }
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        // Before the lock is taken, so that the hook may call the server itself.
        if request.method == "POST", request.path == "/api/v1/auth/refresh" { willAnswerRefresh?() }
        var headers = request.headers
        if let key = request.idempotencyKey { headers["Idempotency-Key"] = key }
        let response = try lock.withLock { try answer(request, headers: headers) }
        if request.path == "/api/v1/auth/join/check", let joinAnswers { await joinAnswers.wait() }
        return response
    }

    private func answer(_ request: TransportRequest, headers: [String: String]) throws -> TransportResponse {
        recorded.append(Call(method: request.method, path: request.path, headers: headers, body: request.body.flatMap(jsonObject)))
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path

        switch (request.method, path) {
        case ("GET", "/api/v1/meta"):
            if let metaStatus { return refused(metaStatus, code: "api-internal") }
            return ok([
                "api": "1.3", "server": "0.4.13",
                "installation": installationJSON,
                "capabilities": ["getMeta", "listAuthProviders", "startOAuth", "exchangeOAuthCode", "refreshDeviceToken", "listDevices"]
                    + (describesCodes ? ["describePairingCode"] : []),
                "preview": [],
            ])
        case ("GET", "/api/v1/auth/providers"):
            return ok(["items": [
                ["id": "dt-acme", "type": "dingtalk", "displayName": "Acme DingTalk"],
                ["id": "fs-acme", "type": "feishu", "displayName": "Acme Feishu"],
            ]])
        case ("POST", "/api/v1/auth/oauth/start"):
            return startOAuth(request)
        case ("POST", "/api/v1/auth/oauth/exchange"):
            return exchange(request)
        case ("POST", "/api/v1/auth/join/check") where offersWait:
            return try checkJoin(request)
        case ("POST", "/api/v1/auth/pair"):
            return pair(request)
        case ("POST", "/api/v1/auth/pair/describe") where describesCodes:
            return describe(request)
        case ("POST", "/api/v1/auth/refresh"):
            return try refresh(request)
        default:
            break
        }

        // Everything else is answered only to the device's working access token.
        guard let authorization = headers["Authorization"], authorization.hasPrefix("Bearer ") else {
            return refused(401, code: "api-credential-needed")
        }
        let accessToken = String(authorization.dropFirst(7))
        guard let expires = accessTokens[accessToken] else {
            return refused(401, code: "api-credential-invalid")
        }
        guard expires > Date() else {
            return refused(401, code: "api-credential-expired")
        }
        if accessRemoved || deviceEnded {
            return refused(401, code: "access-removed")
        }
        switch (request.method, path) {
        case ("GET", "/api/v1/me"):
            return ok(meJSON)
        case ("POST", "/api/v1/auth/logout"):
            deviceEnded = true
            return ok(["id": "dev_1", "endedAt": time(Date())])
        case ("GET", "/api/v1/devices"):
            return devicePage(request)
        case ("DELETE", let devicePath) where devicePath.hasPrefix("/api/v1/devices/"):
            return revokeDevice(String(devicePath.dropFirst("/api/v1/devices/".count)))
        default:
            return refused(404, code: "api-not-found")
        }
    }

    // MARK: - What the tests set up

    /// A device already signed in, as a finished exchange or an earlier launch left it.
    func seedSignedInDevice() {
        lock.lock()
        defer { lock.unlock() }
        _ = issuePair()
    }

    /// Three more of the person's devices, so `GET /api/v1/devices` has pages.
    func seedOtherDevices() {
        lock.lock()
        defer { lock.unlock() }
        for number in 2...5 { devices["dev_\(number)"] = DeviceRecord(id: "dev_\(number)", name: "Device \(number)") }
    }

    private static func startId(of authorizationURL: URL) -> String {
        URLComponents(url: authorizationURL, resolvingAgainstBaseURL: false)?.queryItems?
            .first { $0.name == "device" }?.value ?? ""
    }

    /// The browser's return with the vendor's refusal, and the `state` the sign-in started with.
    func refusalURL(for authorizationURL: URL, redirect: SignInRedirect, code: String, description: String) -> URL {
        let state = lock.withLock { starts[Self.startId(of: authorizationURL)]?.state }
        var components = URLComponents(string: redirect.uri)!
        var items = [
            URLQueryItem(name: "error", value: code),
            URLQueryItem(name: "error_description", value: description),
        ]
        if let state { items.append(URLQueryItem(name: "state", value: state)) }
        components.queryItems = items
        return components.url!
    }

    /// The browser's return to the app, with the `state` the sign-in started with.
    func callbackURL(for authorizationURL: URL, redirect: SignInRedirect) -> URL {
        callbackURL(for: authorizationURL, redirect: redirect, state: lock.withLock { starts[Self.startId(of: authorizationURL)]?.state })
    }

    /// The browser's return to the app, carrying the code the server gives a finished sign-in.
    func callbackURL(for authorizationURL: URL, redirect: SignInRedirect, state: String?) -> URL {
        lock.lock()
        let startId = Self.startId(of: authorizationURL)
        counter += 1
        let code = "code_\(counter)"
        codes[code] = startId
        lock.unlock()
        var components = URLComponents(string: redirect.uri)!
        var items = [URLQueryItem(name: "code", value: code)]
        if let state { items.append(URLQueryItem(name: "state", value: state)) }
        components.queryItems = items
        return components.url!
    }

    // MARK: - Sign-in

    private func startOAuth(_ request: TransportRequest) -> TransportResponse {
        guard let body = request.body.flatMap(jsonObject) else { return refused(400, code: "api-param-invalid") }
        // The server's `isAppRedirect`: the app's own scheme, or loopback for a desktop client; never
        // a fragment, and today never an https address.
        guard let redirect = body["redirectUri"] as? String, let url = URLComponents(string: redirect),
            url.fragment == nil, url.user == nil, url.password == nil,
            url.scheme == "lumenbox" || (url.scheme == "http" && ["127.0.0.1", "[::1]"].contains(url.host ?? "") && url.port != nil)
        else { return refused(400, code: "api-param-invalid") }
        guard let provider = body["provider"] as? String, ["dt-acme", "fs-acme"].contains(provider) else {
            return refused(400, code: "auth-provider-unknown")
        }
        guard let challenge = body["codeChallenge"] as? String, challenge.count == 43,
            body["codeChallengeMethod"] as? String == "S256"
        else { return refused(400, code: "api-param-invalid") }
        counter += 1
        let door = provider == "dt-acme" ? "dingtalk" : "feishu"
        starts["start_\(counter)"] = Start(provider: provider, challenge: challenge, redirectUri: redirect, state: body["state"] as? String)
        return ok([
            "authorizationUrl": "\(Self.origin)/auth/\(door)?device=start_\(counter)",
            "state": body["state"] as? String ?? "",
            "expiresAt": time(Date().addingTimeInterval(600)),
        ])
    }

    private func exchange(_ request: TransportRequest) -> TransportResponse {
        guard let body = request.body.flatMap(jsonObject), let code = body["code"] as? String, let startId = codes[code],
            let start = starts[startId]
        else { return refused(400, code: "auth-code-invalid") }
        codes[code] = nil
        // The code works once, for a minute, only with the verifier whose hash is the challenge, and
        // only when `redirectUri` is the one the sign-in started with (RFC 6749 §4.1.3).
        guard let verifier = body["codeVerifier"] as? String, let verifierBytes = verifier.data(using: .utf8),
            PKCECode.base64URL(Data(SHA256.hash(data: verifierBytes))) == start.challenge,
            body["redirectUri"] as? String == start.redirectUri,
            body["platform"] as? String == "ios"
        else { return refused(400, code: "auth-code-invalid") }
        return signIn(body)
    }

    private func pair(_ request: TransportRequest) -> TransportResponse {
        guard let body = request.body.flatMap(jsonObject), let code = body["code"] as? String, pairingCodes.remove(code) != nil else {
            return refused(400, code: "pairing-code-invalid")
        }
        usedPairingCodes.insert(code)
        return signIn(body)
    }

    private var installationJSON: [String: Any] {
        var installation: [String: Any] = ["mode": installationMode]
        if let installationName { installation["name"] = installationName }
        return installation
    }

    /// `pairingCodeOf` in `src/web/client-api/pairing-code.ts`: only a code that works names anything.
    private func describe(_ request: TransportRequest) -> TransportResponse {
        guard let code = request.body.flatMap(jsonObject)?["code"] as? String else { return refused(400, code: "api-param-invalid") }
        if pairingCodes.contains(code) {
            return ok([
                "status": "ready", "installation": installationJSON, "account": ["name": "Dee"],
                "expiresInSeconds": pairingCodeSeconds, "expiresAt": time(Date().addingTimeInterval(TimeInterval(pairingCodeSeconds))),
            ])
        }
        if usedPairingCodes.contains(code) { return ok(["status": "used"]) }
        if expiredPairingCodes.contains(code) { return ok(["status": "expired"]) }
        return tooManyTries ? refused(429, code: "sign-in-limited") : ok(["status": "unknown"])
    }

    /// The code's two minutes are over.
    func expirePairingCodes() {
        lock.withLock {
            expiredPairingCodes.formUnion(pairingCodes)
            pairingCodes.removeAll()
        }
    }

    /// The code was spent by another phone.
    func spendPairingCodes() {
        lock.withLock {
            usedPairingCodes.formUnion(pairingCodes)
            pairingCodes.removeAll()
        }
    }

    /// `Me.credential` is required by the contract; the tests read the person back as
    /// `FakeOrganisationServer.dee`.
    static let deeCredential = Credential(
        id: "tok_p_dee", kind: .known(.device), label: "Dee's iPhone",
        scopes: ["agents:read", "work:read", "work:decide", "chat:read", "chat:write"],
        createdAt: "2026-11-01T00:00:00Z", expiresAt: "2026-12-01T00:00:00Z"
    )

    /// `GET /me`, and the `me` of a sign-in.
    private var meJSON: [String: Any] {
        let data = (try? JSONEncoder().encode(Self.deeCredential)) ?? Data()
        let credential = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ["id": personId, "name": "Dee", "role": "driver", "homeAgentId": "a7", "credential": credential]
    }

    private func signIn(_ body: [String: Any]) -> TransportResponse {
        if let keyId = body["stepUpKeyId"] as? String, let publicKey = body["stepUpPublicKey"] as? String {
            guard (1...100).contains(keyId.count), !publicKey.isEmpty, publicKey.count <= 400,
                publicKey.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil
            else { return refused(400, code: "api-param-invalid") }
            registeredStepUpKey = (keyId, publicKey)
        }
        guard signInStatus == "authenticated" else {
            return ok(
                ["status": "asked_to_join", "message": askedToJoinMessage]
                    .merging(offersWait ? ["wait": ["token": "lbxw_wait", "checkAgainInSeconds": 1]] : [:]) { old, _ in old } as [String: Any]
            )
        }
        let pair = issuePair()
        return ok(["status": "authenticated", "tokens": pair.pairJSON, "me": meJSON])
    }

    /// The server's rule: asked again while the request waits, a sign-in once when the person is let in.
    private func checkJoin(_ request: TransportRequest) throws -> TransportResponse {
        if lostJoinChecks > 0 {
            lostJoinChecks -= 1
            throw URLError(.notConnectedToInternet)
        }
        if let joinCheckStatus {
            return TransportResponse(statusCode: joinCheckStatus, headers: ["content-type": "text/html"], body: Data("<html>".utf8))
        }
        let body = request.body.flatMap(jsonObject) ?? [:]
        if requestDismissed { return refused(400, code: dismissedCode) }
        guard body["waitToken"] as? String == "lbxw_wait", !waitSpent else {
            return refused(400, code: "join-wait-over")
        }
        if signInStatus == "authenticated" { waitSpent = true }
        return signIn(body)
    }

    // MARK: - Tokens

    private func issuePair() -> RefreshRecord {
        counter += 1
        accessTokens["lbxd_access_\(counter)"] = Date().addingTimeInterval(accessTokenLifetime)
        devices["dev_1"] = DeviceRecord(id: "dev_1", name: devices["dev_1"]?.name ?? "Dee's iPhone")
        var record = RefreshRecord()
        record.pairJSON = [
            "deviceId": "dev_1",
            "tokenType": "Bearer",
            "accessToken": "lbxd_access_\(counter)",
            "expiresInSeconds": Int(accessTokenLifetime),
            "accessTokenExpiresAt": time(Date().addingTimeInterval(accessTokenLifetime)),
            "refreshToken": "lbxr_refresh_\(counter)",
            "refreshTokenExpiresAt": time(Date().addingTimeInterval(refreshTokenLifetime)),
            "scopes": ["agents:read", "work:read", "devices:manage"],
        ]
        refreshTokens["lbxr_refresh_\(counter)"] = record
        return record
    }

    private func refresh(_ request: TransportRequest) throws -> TransportResponse {
        guard let body = request.body.flatMap(jsonObject), let token = body["refreshToken"] as? String else {
            return refused(400, code: "api-param-invalid")
        }
        let key = request.idempotencyKey
        if let key, !(8...128).contains(key.count) || key.range(of: "^[A-Za-z0-9_.:-]+$", options: .regularExpression) == nil {
            return refused(400, code: "api-idempotency-key-invalid")
        }
        if accessRemoved || deviceEnded, refreshTokens[token] != nil {
            return refused(401, code: "access-removed")
        }
        guard let record = refreshTokens[token], !refreshTokenExpired else {
            return refused(401, code: refreshTokenExpired ? "api-credential-expired" : "api-credential-invalid")
        }
        guard record.spent else {
            // First presentation: spend it and answer a new pair.
            var spent = record
            spent.spent = true
            spent.spentAt = Date()
            spent.key = key
            spent.pairJSON = issuePair().pairJSON
            refreshTokens[token] = spent
            if lostRefreshResponses > 0 {
                lostRefreshResponses -= 1
                throw URLError(.networkConnectionLost)
            }
            return ok(spent.pairJSON)
        }
        // Presented again: within thirty seconds nothing ends and the same key is answered the same
        // pair; a different key is told it was superseded; later than that the device is ended.
        if Date().timeIntervalSince(record.spentAt) <= refreshGrace {
            if let key, key == record.key {
                return ok(record.pairJSON)
            }
            return refused(409, code: "refresh-superseded")
        }
        deviceEnded = true
        return refused(401, code: "access-removed")
    }

    // MARK: - Devices

    private func devicePage(_ request: TransportRequest) -> TransportResponse {
        let cursor = URLComponents(string: request.path)?.queryItems?.first { $0.name == "cursor" }?.value
        let all = devices.values.sorted { $0.id < $1.id }
        let start = cursor.flatMap { Int($0) } ?? 0
        let window = all.dropFirst(start).prefix(2)
        var page: [String: Any] = ["items": window.map { device in
            [
                "id": device.id, "name": device.name, "platform": "ios", "signInMethod": "oauth",
                "scopes": ["work:read"], "createdAt": time(Date()), "current": device.id == "dev_1", "stepUpKey": true,
            ]
        }]
        if start + window.count < all.count { page["nextCursor"] = String(start + window.count) }
        return ok(page)
    }

    private func revokeDevice(_ id: String) -> TransportResponse {
        guard devices[id] != nil else { return refused(404, code: "api-not-found") }
        devices[id] = nil
        if id == "dev_1" { deviceEnded = true }
        return ok(["id": id, "endedAt": time(Date())])
    }

    // MARK: - Helpers

    private func ok(_ json: [String: Any], status: Int = 200) -> TransportResponse {
        TransportResponse(statusCode: status, headers: ["content-type": "application/json"], body: try! JSONSerialization.data(withJSONObject: json))
    }

    private func refused(_ status: Int, code: String) -> TransportResponse {
        ok(["code": code, "error": "\(code): the request was refused.", "requestId": "req_1"], status: status)
    }

    private func jsonObject(_ data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func time(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
