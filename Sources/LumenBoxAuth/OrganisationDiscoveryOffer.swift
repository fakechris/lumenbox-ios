import Foundation
import LumenBoxRelay

public enum OrganisationDiscoveryOfferError: Error, Sendable, Equatable {
    case malformed
    case invalidServerOrigin
}

/// The credential-free organization server discovery QR code: `lumenbox://org#server=<origin>`.
public struct OrganisationDiscoveryOffer: Sendable, Equatable {
    public let serverOrigin: URL

    private init(serverOrigin: URL) {
        self.serverOrigin = serverOrigin
    }

    public static func parse(_ uriString: String) throws -> OrganisationDiscoveryOffer {
        guard let fragment = OrganisationLinkReading.fragment(of: uriString, host: "org") else {
            throw OrganisationDiscoveryOfferError.malformed
        }
        guard let server = OrganisationLinkReading.fields(of: fragment, allowing: ["server"])?["server"],
            case .success(let serverOrigin) = OrganisationLinkReading.origin(server)
        else { throw OrganisationDiscoveryOfferError.invalidServerOrigin }
        return OrganisationDiscoveryOffer(serverOrigin: serverOrigin)
    }
}

/// An organisation link the app was opened with. Both kinds name a server, and reach sign-in only
/// through `OrganisationLinkConfirmationGate` (`INV-2615`, `INV-2662`).
public enum OrganisationLink: Sendable, Equatable {
    /// Credential-free server discovery QR (`lumenbox://org#server=<origin>`).
    case discovery(OrganisationDiscoveryOffer)
    /// The QR a signed-in page shows (`lumenbox://pair#server=<origin>&code=<code>`).
    case pairing(OrganisationPairingOffer)

    /// The server it names, as the confirmation shows it.
    public var serverOrigin: URL {
        switch self {
        case .discovery(let offer): offer.serverOrigin
        case .pairing(let offer): offer.serverOrigin
        }
    }
}

/// A link may reach the existing organization sign-in only once after an explicit choice.
public struct OrganisationLinkConfirmationGate: Sendable, Equatable {
    public private(set) var pendingLink: OrganisationLink?

    public init() {}

    public mutating func offer(_ link: OrganisationLink) {
        pendingLink = link
    }

    /// The link to open sign-in with, the first time it is asked for this link and no other.
    public mutating func continueToSignIn(_ link: OrganisationLink) -> OrganisationLink? {
        guard pendingLink == link else { return nil }
        pendingLink = nil
        return link
    }

    public mutating func cancel(_ link: OrganisationLink) {
        guard pendingLink == link else { return }
        pendingLink = nil
    }
}

/// What a `lumenbox://` deep link opened by the app resolves to (`INV-2615`, `INV-2662`).
public enum InstallationLinkRoute: Sendable, Equatable {
    /// An organisation link: a signed-in page's pairing QR (`lumenbox://pair#server=…&code=…`) or
    /// the credential-free discovery QR (`lumenbox://org#server=…`). Both are confirmed once
    /// through `OrganisationLinkConfirmationGate` before sign-in opens with that server.
    case organisation(OrganisationLink)
    /// A personal Mac's own pairing QR (`lumenbox://pair#hostPub=…`), only when no personal Mac
    /// is paired yet; the pairing screen holds it for confirmation before connecting.
    case personalMac(String)

    /// Parses a `lumenbox://` link without opening any network connection or auth flow.
    public static func parse(_ uriString: String, hasPersonalMac: Bool) -> InstallationLinkRoute? {
        if let pairing = try? OrganisationPairingOffer.parse(uriString) {
            return .organisation(.pairing(pairing))
        }
        if let discovery = try? OrganisationDiscoveryOffer.parse(uriString) {
            return .organisation(.discovery(discovery))
        }
        if !hasPersonalMac, (try? ParsedPairingOffer.parse(uriString)) != nil {
            return .personalMac(uriString)
        }
        return nil
    }
}

/// How both organisation links are read (`INV-2615`, `INV-2662`): each refuses the same link the
/// other would, so neither is the looser way to the same server.
enum OrganisationLinkReading {
    /// The `#fragment` of `lumenbox://<host>` link that carries nothing else: no credentials, port,
    /// path or query. `nil` for any other link, or an empty fragment.
    static func fragment(of uriString: String, host: String) -> String? {
        guard let uri = URLComponents(string: uriString),
            uri.scheme == "lumenbox",
            uri.host == host,
            uri.user == nil,
            uri.password == nil,
            uri.port == nil,
            uri.path.isEmpty,
            uri.percentEncodedQuery == nil,
            let fragment = uri.percentEncodedFragment,
            !fragment.isEmpty
        else { return nil }
        return fragment
    }

    /// The fragment's `name=value` fields, split at `&` and at the first `=` before anything is
    /// decoded, so an encoded `&` or `%` stays in its value. `nil` unless the fields are exactly
    /// `allowed` — each once, in any order, none with an empty or undecodable value.
    static func fields(of fragment: String, allowing allowed: Set<String>) -> [String: String]? {
        var fields: [String: String] = [:]
        for field in fragment.split(separator: "&", omittingEmptySubsequences: false) {
            guard let separator = field.firstIndex(of: "=") else { return nil }
            let name = String(field[..<separator])
            guard allowed.contains(name),
                let value = String(field[field.index(after: separator)...]).removingPercentEncoding,
                !value.isEmpty,
                fields.updateValue(value, forKey: name) == nil
            else { return nil }
        }
        return fields.count == allowed.count ? fields : nil
    }

    enum Refusal: Error, Sendable, Equatable {
        /// Not `https`: an organisation server is always reached over HTTPS (`docs/110 §4`).
        case notHTTPS
        /// No origin at all: no host, credentials, a path, a query, a fragment, a port out of range.
        case notAnOrigin
    }

    /// The origin a `server` field names, lower-cased and without its `/`: `https` only, and
    /// nothing after the origin. `.notHTTPS` for any other scheme, `.notAnOrigin` for the rest.
    static func origin(_ encoded: String) -> Result<URL, Refusal> {
        guard !encoded.isEmpty, var origin = URLComponents(string: encoded) else {
            return .failure(.notAnOrigin)
        }
        guard origin.scheme?.lowercased() == "https" else { return .failure(.notHTTPS) }
        guard let host = origin.host, !host.isEmpty,
            origin.user == nil,
            origin.password == nil,
            origin.query == nil,
            origin.fragment == nil,
            origin.percentEncodedPath.isEmpty || origin.percentEncodedPath == "/"
        else { return .failure(.notAnOrigin) }
        if let port = origin.port, !(1...65_535).contains(port) {
            return .failure(.notAnOrigin)
        }

        origin.scheme = "https"
        origin.host = host.lowercased()
        origin.path = ""
        origin.query = nil
        origin.fragment = nil
        guard let url = origin.url else { return .failure(.notAnOrigin) }
        return .success(url)
    }
}
