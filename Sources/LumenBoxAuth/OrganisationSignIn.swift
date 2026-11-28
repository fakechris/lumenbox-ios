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

    private static func decode<T: Decodable>(_ type: T.Type, from response: TransportResponse) throws -> T {
        guard response.statusCode == 200 else {
            let refusal = try? JSONDecoder().decode(ApiErrorEnvelope.self, from: response.body)
            throw DeviceSessionError.refused(
                code: refusal?.code ?? "http-\(response.statusCode)",
                message: refusal?.error ?? ""
            )
        }
        do {
            return try JSONDecoder().decode(type, from: response.body)
        } catch {
            throw DeviceSessionError.unexpectedResponse(String(describing: type))
        }
    }
}

/// Every `/api/v1` call this device makes with its credential, and what to do when the server
/// refuses it (`docs/110 §4.3`): `401 access-removed` wipes the installation at once; an access
/// token that stopped is replaced once.
public struct DeviceAuthenticatedTransport: APITransport {
    public let session: DeviceSession
    private let base: any APITransport

    public init(session: DeviceSession, base: any APITransport) {
        self.session = session
        self.base = base
    }

    public func send(_ request: TransportRequest) async throws -> TransportResponse {
        var authorized = request
        authorized.headers["Authorization"] = "Bearer \(try await session.accessToken())"
        let response: TransportResponse
        do {
            response = try await base.send(authorized)
        } catch let envelope as ApiErrorEnvelope where envelope.isAccessRemoved {
            // A transport that wipes the installation itself says so by throwing the refusal.
            await session.handleAccessRemoved()
            throw envelope
        }
        guard response.statusCode == 401, let first = refusal(in: response) else { return response }

        switch first.code {
        case "access-removed":
            await session.handleAccessRemoved()
            throw first
        case "api-credential-expired", "api-credential-invalid":
            // The token stopped at the server before this device thought it would: one replacement.
            authorized.headers["Authorization"] = "Bearer \(try await session.forceRefresh())"
            let retried = try await base.send(authorized)
            if retried.statusCode == 401, let again = refusal(in: retried), again.code == "access-removed" {
                await session.handleAccessRemoved()
                throw again
            }
            return retried
        default:
            return response
        }
    }

    private func refusal(in response: TransportResponse) -> ApiErrorEnvelope? {
        try? JSONDecoder().decode(ApiErrorEnvelope.self, from: response.body)
    }
}
