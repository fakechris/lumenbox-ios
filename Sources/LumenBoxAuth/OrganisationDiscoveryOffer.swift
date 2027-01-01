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

/// An organisation link, scanned or opened. Both kinds name a server, and neither signs in by being
/// read (`ScanFlow`, `INV-2615`, `INV-2662`): a code waits for the person's yes, and at an address
/// they choose how to sign in.
public enum OrganisationLink: Sendable, Equatable {
    /// Credential-free server discovery QR (`lumenbox://org#server=<origin>`).
    case discovery(OrganisationDiscoveryOffer)
    /// The QR a signed-in page shows (`lumenbox://pair#server=<origin>&code=<code>`).
    case pairing(OrganisationPairingOffer)

    /// The server it names.
    public var serverOrigin: URL {
        switch self {
        case .discovery(let offer): offer.serverOrigin
        case .pairing(let offer): offer.serverOrigin
        }
    }
}

/// What a `lumenbox://` deep link opened by the app resolves to (`INV-2615`, `INV-2662`).
public enum InstallationLinkRoute: Sendable, Equatable {
    /// An organisation link: a signed-in page's pairing QR (`lumenbox://pair#server=…&code=…`) or
    /// the credential-free discovery QR (`lumenbox://org#server=…`).
    case organisation(OrganisationLink)
    /// A personal Mac's own pairing QR (`lumenbox://pair#hostPub=…`).
    case personalMac(String)

    /// Whether a link the app was opened with is a code's, whole or not: one that cannot be read is
    /// said to be so, as it is in the scanner.
    public static func isScanned(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "lumenbox" && ["pair", "org"].contains(url.host?.lowercased() ?? "")
    }

    /// Parses a `lumenbox://` link without opening any network connection or auth flow.
    public static func parse(_ uriString: String, hasPersonalMac _: Bool = false) -> InstallationLinkRoute? {
        if let pairing = try? OrganisationPairingOffer.parse(uriString) {
            return .organisation(.pairing(pairing))
        }
        if let discovery = try? OrganisationDiscoveryOffer.parse(uriString) {
            return .organisation(.discovery(discovery))
        }
        if (try? ParsedPairingOffer.parse(uriString)) != nil {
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
