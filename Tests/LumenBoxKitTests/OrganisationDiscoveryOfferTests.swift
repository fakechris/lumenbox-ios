import Foundation
import LumenBoxAuth
import Testing

@Suite("The organization discovery QR")
struct OrganisationDiscoveryOfferTests {
    @Test("It returns a canonical HTTPS origin")
    func canonicalOrigin() throws {
        let offer = try OrganisationDiscoveryOffer.parse(
            "lumenbox://org#server=https%3A%2F%2FOrg.Example:8443%2F"
        )

        #expect(offer.serverOrigin.absoluteString == "https://org.example:8443")
    }

    @Test("It rejects credentials, identity, invites, extra fields, and non-origins")
    func rejectsInvalidDiscoveryCodes() {
        let invalid = [
            "missing server": "lumenbox://org#invite=join-code",
            "empty fragment": "lumenbox://org#",
            "empty server field": "lumenbox://org#server=",
            "duplicate server": "lumenbox://org#server=https%3A%2F%2Forg.example&server=https%3A%2F%2Fother.example",
            "empty extra field": "lumenbox://org#server=https%3A%2F%2Forg.example&",
            "empty field between values": "lumenbox://org#server=https%3A%2F%2Forg.example&&invite=join-code",
            "empty extra key": "lumenbox://org#server=https%3A%2F%2Forg.example&=value",
            "empty extra value": "lumenbox://org#server=https%3A%2F%2Forg.example&identity=",
            "credential field": "lumenbox://org#server=https%3A%2F%2Forg.example&code=pairing-code",
            "identity field": "lumenbox://org#server=https%3A%2F%2Forg.example&identity=member-1",
            "invite field": "lumenbox://org#server=https%3A%2F%2Forg.example&invite=join-code",
            "HTTP": "lumenbox://org#server=http%3A%2F%2Forg.example",
            "userinfo": "lumenbox://org#server=https%3A%2F%2Fuser%3Asecret%40org.example",
            "path": "lumenbox://org#server=https%3A%2F%2Forg.example%2Fteam",
            "query": "lumenbox://org#server=https%3A%2F%2Forg.example%3Fcode%3Dpairing-code",
            "fragment": "lumenbox://org#server=https%3A%2F%2Forg.example%23invite",
            "invalid port": "lumenbox://org#server=https%3A%2F%2Forg.example%3A0",
            "invalid percent escape": "lumenbox://org#server=https%3A%2F%2Forg.example%XZ",
            "non-origin URL": "lumenbox://org#server=org.example",
            "outer query": "lumenbox://org?identity=member-1#server=https%3A%2F%2Forg.example",
            "outer path": "lumenbox://org/path#server=https%3A%2F%2Forg.example",
            "outer userinfo": "lumenbox://member@org#server=https%3A%2F%2Forg.example",
            "outer port": "lumenbox://org:443#server=https%3A%2F%2Forg.example",
            "wrong scheme": "https://org#server=https%3A%2F%2Forg.example",
            "wrong host": "lumenbox://pair#server=https%3A%2F%2Forg.example",
        ]

        for (reason, uri) in invalid {
            #expect(throws: OrganisationDiscoveryOfferError.self, "\(reason)") {
                _ = try OrganisationDiscoveryOffer.parse(uri)
            }
        }
    }

    @Test("Both organisation links refuse the same server, and read the same server alike (INV-2662)")
    func bothKindsReadTheServerAlike() throws {
        let refused = [
            "HTTP": "http%3A%2F%2Forg.example",
            "no scheme": "org.example",
            "userinfo": "https%3A%2F%2Fuser%3Asecret%40org.example",
            "path": "https%3A%2F%2Forg.example%2Fteam",
            "query": "https%3A%2F%2Forg.example%3Fcode%3Dpairing-code",
            "fragment": "https%3A%2F%2Forg.example%23invite",
            "port out of range": "https%3A%2F%2Forg.example%3A0",
            "invalid percent escape": "https%3A%2F%2Forg.example%XZ",
            "empty": "",
        ]

        for (reason, server) in refused {
            #expect(throws: OrganisationDiscoveryOfferError.self, "discovery: \(reason)") {
                _ = try OrganisationDiscoveryOffer.parse("lumenbox://org#server=\(server)")
            }
            #expect(throws: OrganisationPairingOfferError.self, "pairing: \(reason)") {
                _ = try OrganisationPairingOffer.parse("lumenbox://pair#server=\(server)&code=pair-code-1")
            }
        }

        let server = "https%3A%2F%2FOrg.Example%3A8443%2F"
        let asDiscovery = try OrganisationDiscoveryOffer.parse("lumenbox://org#server=\(server)")
        let asPairing = try OrganisationPairingOffer.parse("lumenbox://pair#server=\(server)&code=pair-code-1")
        #expect(asDiscovery.serverOrigin == asPairing.serverOrigin)
        #expect(asPairing.serverOrigin.absoluteString == "https://org.example:8443")
        #expect(OrganisationInstallation.identity(of: asDiscovery.serverOrigin) == OrganisationInstallation.identity(of: asPairing.serverOrigin))
    }

    @Test("App deep-link routing separates organisation links from personal Mac pairing (INV-2615, INV-2662)")
    func installationLinkRouting() throws {
        // 1. Credential-free organisation discovery QR routes to .organisation(.discovery) regardless of personal Mac state.
        let discoveryURI = "lumenbox://org#server=https%3A%2F%2FOrg.Example:8443%2F"
        let expectedDiscovery = try OrganisationDiscoveryOffer.parse(discoveryURI)
        #expect(InstallationLinkRoute.parse(discoveryURI, hasPersonalMac: false) == .organisation(.discovery(expectedDiscovery)))
        #expect(InstallationLinkRoute.parse(discoveryURI, hasPersonalMac: true) == .organisation(.discovery(expectedDiscovery)))

        // 2. Invalid or credential-bearing lumenbox://org links are rejected and never fall through.
        #expect(InstallationLinkRoute.parse("lumenbox://org#server=https%3A%2F%2Forg.example&code=secret", hasPersonalMac: false) == nil)
        #expect(InstallationLinkRoute.parse("lumenbox://org#server=http%3A%2F%2Forg.example", hasPersonalMac: false) == nil)

        // 3. The organisation pairing QR routes to .organisation(.pairing) too — to be confirmed, not redeemed.
        let orgPairURI = "lumenbox://pair#server=https%3A%2F%2Fbox.example.com&code=pair_code_123"
        let expectedOrgPair = try OrganisationPairingOffer.parse(orgPairURI)
        #expect(InstallationLinkRoute.parse(orgPairURI, hasPersonalMac: false) == .organisation(.pairing(expectedOrgPair)))
        #expect(InstallationLinkRoute.parse(orgPairURI, hasPersonalMac: true) == .organisation(.pairing(expectedOrgPair)))

        // 4. Personal Mac pairing QR also routes when another Mac is paired.
        let hostPub = Data(repeating: 0x11, count: 32).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let secret = Data(repeating: 0x22, count: 32).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let macURI = "lumenbox://pair#hostPub=\(hostPub)&relay=wss%3A%2F%2Frelay.example.com&route=host_1&pairSecret=\(secret)&exp=4102444800"
        #expect(InstallationLinkRoute.parse(macURI, hasPersonalMac: false) == .personalMac(macURI))
        #expect(InstallationLinkRoute.parse(macURI, hasPersonalMac: true) == .personalMac(macURI))
    }

    @Test("A link the app is opened with is a code's by what it is for, whole or not")
    func scannedLinks() throws {
        for code in ["lumenbox://pair#server=https%3A%2F%2Forg.example&code=c", "lumenbox://org#server=nonsense", "lumenbox://pair"] {
            #expect(InstallationLinkRoute.isScanned(try #require(URL(string: code))), "\(code)")
        }
        // The sign-in browser's way back, and anything else, is not.
        for other in ["lumenbox://oauth/callback?code=c", "https://pair.example/#server=x"] {
            #expect(!InstallationLinkRoute.isScanned(try #require(URL(string: other))), "\(other)")
        }
    }
}
