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
        guard let uri = URLComponents(string: uriString),
            uri.scheme == "lumenbox",
            uri.host == "org",
            uri.user == nil,
            uri.password == nil,
            uri.port == nil,
            uri.path.isEmpty,
            uri.percentEncodedQuery == nil,
            let fragment = uri.percentEncodedFragment,
            !fragment.isEmpty
        else { throw OrganisationDiscoveryOfferError.malformed }

        let fields = fragment.split(separator: "&", omittingEmptySubsequences: false)
        guard fields.count == 1,
            let separator = fields[0].firstIndex(of: "="),
            fields[0][..<separator] == "server",
            let encodedServer = String(fields[0][fields[0].index(after: separator)...]).removingPercentEncoding,
            !encodedServer.isEmpty,
            var origin = URLComponents(string: encodedServer),
            origin.scheme?.lowercased() == "https",
            let host = origin.host,
            !host.isEmpty,
            origin.user == nil,
            origin.password == nil,
            origin.query == nil,
            origin.fragment == nil,
            origin.percentEncodedPath.isEmpty || origin.percentEncodedPath == "/"
        else { throw OrganisationDiscoveryOfferError.invalidServerOrigin }

        if let port = origin.port, !(1...65_535).contains(port) {
            throw OrganisationDiscoveryOfferError.invalidServerOrigin
        }

        origin.scheme = "https"
        origin.host = host.lowercased()
        origin.path = ""
        origin.query = nil
        origin.fragment = nil
        guard let serverOrigin = origin.url else {
            throw OrganisationDiscoveryOfferError.invalidServerOrigin
        }
        return OrganisationDiscoveryOffer(serverOrigin: serverOrigin)
    }
}

/// A destination may reach the existing organization sign-in only once after an explicit choice.
public struct OrganisationDiscoveryConfirmationGate: Sendable, Equatable {
    public private(set) var pendingOffer: OrganisationDiscoveryOffer?

    public init() {}

    public mutating func offer(_ offer: OrganisationDiscoveryOffer) {
        pendingOffer = offer
    }

    public mutating func continueToSignIn(_ offer: OrganisationDiscoveryOffer) -> OrganisationDiscoveryOffer? {
        guard pendingOffer == offer else { return nil }
        pendingOffer = nil
        return offer
    }

    public mutating func cancel(_ offer: OrganisationDiscoveryOffer) {
        guard pendingOffer == offer else { return }
        pendingOffer = nil
    }
}

/// What a `lumenbox://` deep link opened by the app resolves to (`INV-2615`).
public enum InstallationLinkRoute: Sendable, Equatable {
    /// Credential-bearing pairing QR shown on a signed-in organisation page (`lumenbox://pair#server=…&code=…`).
    case organisationPairing(OrganisationPairingOffer)
    /// Credential-free organisation server discovery QR (`lumenbox://org#server=…`); must pass
    /// through `OrganisationDiscoveryConfirmationGate` before pre-filling sign-in.
    case organisationDiscovery(OrganisationDiscoveryOffer)
    /// A personal Mac's own pairing QR (`lumenbox://pair#hostPub=…`), only when no personal Mac
    /// is paired yet; the pairing screen holds it for confirmation before connecting.
    case personalMac(String)

    /// Parses a `lumenbox://` link without opening any network connection or auth flow.
    public static func parse(_ uriString: String, hasPersonalMac: Bool) -> InstallationLinkRoute? {
        if let pairing = try? OrganisationPairingOffer.parse(uriString) {
            return .organisationPairing(pairing)
        }
        if let discovery = try? OrganisationDiscoveryOffer.parse(uriString) {
            return .organisationDiscovery(discovery)
        }
        if !hasPersonalMac, (try? ParsedPairingOffer.parse(uriString)) != nil {
            return .personalMac(uriString)
        }
        return nil
    }
}
