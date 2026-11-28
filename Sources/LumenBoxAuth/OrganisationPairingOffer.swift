import Foundation
import LumenBoxContract

public enum OrganisationPairingOfferError: Error, Sendable, Equatable {
    case malformed
    /// Not `https`: an organisation server is always reached over HTTPS (`docs/110 §4`).
    case notHTTPS
    /// The code a personal Mac shows for Noise pairing (`hostPub`, `pairSecret`), not this kind.
    case personalMacPairingCode
}

/// The QR code a signed-in page shows (Settings → Mine → Phones):
/// `lumenbox://pair#server=<origin>&code=<code>`. The code works once, for two minutes, and signs
/// the device in as the person who showed it (`POST /api/v1/auth/pair`).
public struct OrganisationPairingOffer: Sendable, Equatable {
    public let serverOrigin: URL
    public let code: String

    public init(serverOrigin: URL, code: String) {
        self.serverOrigin = serverOrigin
        self.code = code
    }

    public static func parse(_ uriString: String) throws -> OrganisationPairingOffer {
        guard let components = URLComponents(string: uriString),
            components.scheme == "lumenbox",
            components.host == "pair",
            let fragment = components.percentEncodedFragment,
            !fragment.isEmpty
        else { throw OrganisationPairingOfferError.malformed }
        if let query = components.queryItems, !query.isEmpty {
            throw OrganisationPairingOfferError.malformed
        }
        // The fragment is parsed as a query would be, still encoded, so an encoded `&` or `%` in a
        // value stays part of that value; the secret never was a query.
        var parser = URLComponents()
        parser.percentEncodedQuery = fragment
        var values: [String: String] = [:]
        for item in parser.queryItems ?? [] where values[item.name] == nil {
            values[item.name] = item.value ?? ""
        }
        guard values["hostPub"] == nil, values["pairSecret"] == nil else {
            throw OrganisationPairingOfferError.personalMacPairingCode
        }
        guard let server = values["server"], let code = values["code"], !code.isEmpty,
            let origin = URLComponents(string: server)
        else { throw OrganisationPairingOfferError.malformed }
        guard origin.scheme?.lowercased() == "https", let host = origin.host, !host.isEmpty,
            origin.user == nil, origin.password == nil, origin.query == nil, origin.fragment == nil,
            origin.path.isEmpty || origin.path == "/"
        else { throw OrganisationPairingOfferError.notHTTPS }
        var normalized = origin
        normalized.path = ""
        normalized.scheme = "https"
        guard let url = normalized.url else { throw OrganisationPairingOfferError.malformed }
        return OrganisationPairingOffer(serverOrigin: url, code: code)
    }
}

/// Timestamps as `/api/v1` writes them: RFC 3339, UTC, to the second. A fraction is accepted too.
public enum APITime {
    private static let seconds = Date.ISO8601FormatStyle()
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    public static func parse(_ string: String) -> Date? {
        // Only the style that asks for a fraction reads one; the other may take the string and
        // quietly drop it, depending on the Foundation. So the string decides which is asked.
        if string.contains("."), let date = try? Date(string, strategy: fractional) { return date }
        return try? Date(string, strategy: seconds)
    }
}
