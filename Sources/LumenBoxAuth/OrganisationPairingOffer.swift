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

    /// The link is read the way a discovery link is (`OrganisationLinkReading`, `INV-2662`): the
    /// server is an `https` origin and nothing else, and the fragment is exactly `server` and `code`.
    public static func parse(_ uriString: String) throws -> OrganisationPairingOffer {
        guard let fragment = OrganisationLinkReading.fragment(of: uriString, host: "pair") else {
            throw OrganisationPairingOfferError.malformed
        }
        if fragment.split(separator: "&", omittingEmptySubsequences: false)
            .contains(where: { $0.hasPrefix("hostPub=") || $0.hasPrefix("pairSecret=") })
        {
            throw OrganisationPairingOfferError.personalMacPairingCode
        }
        guard let values = OrganisationLinkReading.fields(of: fragment, allowing: ["server", "code"]),
            let server = values["server"], let code = values["code"]
        else { throw OrganisationPairingOfferError.malformed }
        switch OrganisationLinkReading.origin(server) {
        case .success(let serverOrigin):
            return OrganisationPairingOffer(serverOrigin: serverOrigin, code: code)
        case .failure(.notHTTPS):
            throw OrganisationPairingOfferError.notHTTPS
        case .failure(.notAnOrigin):
            throw OrganisationPairingOfferError.malformed
        }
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
