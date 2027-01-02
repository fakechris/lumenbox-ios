import Foundation
import LumenBoxContract
import LumenBoxTransport

public struct AuthProviderList: Decodable, Sendable, Equatable {
    public let items: [AuthProvider]
}

/// An organisation's server as a phone sees it before signing in.
public struct OrganisationServer: Sendable, Equatable {
    public let origin: URL
    public let meta: ServerMeta
    /// Empty when the organisation set up no sign-in channel.
    public let providers: [AuthProvider]

    public init(origin: URL, meta: ServerMeta, providers: [AuthProvider]) {
        self.origin = origin
        self.meta = meta
        self.providers = providers
    }
}

public enum OrganisationDiscoveryError: Error, Sendable, Equatable {
    case notAnAddress
    /// Not an organisation's server: a personal installation, or one this client does not know.
    case notAnOrganisation(mode: String)
}

/// The steps of signing in to an organisation (`docs/110 §4.1`), without any credential of their own.
public enum OrganisationSignIn {
    /// What a person typed, as an origin: `box.example.test` is `https://box.example.test`, and a
    /// path typed after the host is dropped. Plain `http` is kept only for this phone itself.
    public static func serverOrigin(from address: String) -> URL? {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard var parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(), var host = parts.host,
            !host.isEmpty, parts.user == nil, parts.password == nil
        else { return nil }
        let loopback = ["127.0.0.1", "[::1]", "::1", "localhost"].contains(host.lowercased())
        guard scheme == "https" || (scheme == "http" && loopback) else { return nil }
        host = host.lowercased()
        parts.scheme = scheme
        parts.host = host
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    /// `GET /api/v1/meta`, then `GET /api/v1/auth/providers`: the channels a device can sign in
    /// through here. Neither needs a credential.
    public static func discover(serverOrigin: URL, transport: any APITransport) async throws -> OrganisationServer {
        let metaResponse = try await transport.send(
            TransportRequest(method: "GET", path: "/api/v1/meta", headers: ["accept": "application/json"])
        )
        let meta = try decode(ServerMeta.self, from: metaResponse)
        guard meta.installation.mode == .known(.organisation) else {
            throw OrganisationDiscoveryError.notAnOrganisation(mode: meta.installation.mode.rawValue)
        }
        let providersResponse = try await transport.send(
            TransportRequest(method: "GET", path: "/api/v1/auth/providers", headers: ["accept": "application/json"])
        )
        let providers = try decode(AuthProviderList.self, from: providersResponse)
        return OrganisationServer(origin: serverOrigin, meta: meta, providers: providers.items)
    }

    /// The operation a server names in its `capabilities` when it can say what its codes are.
    static let describesCodes = "describePairingCode"

    /// `POST /api/v1/auth/pair/describe`: what a code this server showed is, without spending it. A
    /// server from before API 1.36 is not asked, and its code is confirmed without the account's name.
    static func describe(
        code: String, by server: OrganisationServer, transport: any APITransport
    ) async throws -> PairingCodeAnswer {
        let unsaid = PairingCodeAnswer.works(installation: server.meta.installation.name, account: nil, seconds: nil)
        guard server.meta.capabilities.contains(describesCodes) else { return unsaid }
        let response = try await transport.send(TransportRequest(
            method: "POST", path: "/api/v1/auth/pair/describe",
            headers: ["accept": "application/json", "content-type": "application/json"],
            body: try JSONEncoder().encode(PairingCodeDescriptionRequest(code: code))
        ))
        return PairingCodeAnswer(try decode(PairingCodeDescription.self, from: response))
    }

    private static func decode<T: Decodable>(_ type: T.Type, from response: TransportResponse) throws -> T {
        guard response.statusCode == 200 else {
            let refusal = try? JSONDecoder().decode(ApiErrorEnvelope.self, from: response.body)
            let code = refusal?.code ?? "http-\(response.statusCode)"
            let message = refusal?.error ?? ""
            // A server that is busy or in trouble refused nothing: the same question may be answered later.
            if response.statusCode == 429 || response.statusCode >= 500 {
                throw DeviceSessionError.temporarilyUnavailable(status: response.statusCode, code: code, message: message)
            }
            throw DeviceSessionError.refused(code: code, message: message)
        }
        do {
            return try JSONDecoder().decode(type, from: response.body)
        } catch {
            throw DeviceSessionError.unexpectedResponse(String(describing: type))
        }
    }
}

/// Every `/api/v1` call this device makes with its credential goes through its session
/// (`DeviceSession.sendAuthorized`): the Bearer, a stopped access token replaced once, and
/// `401 access-removed` ending the installation (`docs/110 §4.3`).
public struct DeviceAuthenticatedTransport: StreamingTransport {
    public let session: DeviceSession

    public init(session: DeviceSession) {
        self.session = session
    }

    /// A stream under the same rules as a request (`DeviceSession.openEvents`).
    public func openEvents(_ request: TransportRequest) async throws -> any ServerEventStream {
        try await session.openEvents(request)
    }

    public func send(_ request: TransportRequest) async throws -> TransportResponse {
        let response = try await session.sendAuthorized(request)
        // The installation is already wiped; the caller is told as the server said it.
        if response.statusCode == 401, let refusal = refusal(in: response), refusal.isAccessRemoved {
            throw refusal
        }
        return response
    }

    private func refusal(in response: TransportResponse) -> ApiErrorEnvelope? {
        try? JSONDecoder().decode(ApiErrorEnvelope.self, from: response.body)
    }
}
