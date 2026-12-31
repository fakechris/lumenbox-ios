import Foundation
import LumenBoxAuth
import Testing

@Suite("The organization discovery QR")
struct OrganisationDiscoveryOfferTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func fixtureCopy(_ key: String, language: String) throws -> String {
        let catalogURL = root.appendingPathComponent("App/OrganisationQrConfirmationFixture.xcstrings")
        let data = try Data(contentsOf: catalogURL)
        let catalog = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(catalog["strings"] as? [String: Any])
        let entry = try #require(strings[key] as? [String: Any])
        let localizations = try #require(entry["localizations"] as? [String: Any])
        let localization = try #require(localizations[language] as? [String: Any])
        let stringUnit = try #require(localization["stringUnit"] as? [String: Any])
        return try #require(stringUnit["value"] as? String)
    }

    @Test("Fixture copy labels its simulated confirmation and handoff")
    func fixtureCopyIsExplicitAndLocalized() throws {
        let keys = [
            "fixture.title",
            "fixture.confirmation.title",
            "fixture.confirmation.explanation",
            "fixture.confirm-destination",
            "fixture.cancelled.title",
            "fixture.cancelled.explanation",
            "fixture.handoff.title",
            "fixture.handoff.explanation",
            "fixture.rescan",
            "fixture.unavailable.title",
            "fixture.unavailable.explanation",
        ]

        for key in keys {
            #expect(!(try Self.fixtureCopy(key, language: "en")).isEmpty)
            #expect(!(try Self.fixtureCopy(key, language: "zh-Hans")).isEmpty)
        }

        #expect(try Self.fixtureCopy("fixture.title", language: "en") == "Isolated QR fixture")
        #expect(try Self.fixtureCopy("fixture.title", language: "zh-Hans") == "独立二维码测试界面")
        #expect(try Self.fixtureCopy("fixture.rescan", language: "en") == "Simulate QR rescan")
        #expect(try Self.fixtureCopy("fixture.rescan", language: "zh-Hans") == "模拟重新扫描二维码")

        let explanation = try Self.fixtureCopy("fixture.confirmation.explanation", language: "en")
        let cancelled = try Self.fixtureCopy("fixture.cancelled.explanation", language: "en")
        let handoffTitle = try Self.fixtureCopy("fixture.handoff.title", language: "en")
        let handoffExplanation = try Self.fixtureCopy("fixture.handoff.explanation", language: "en")
        #expect(explanation.contains("only a server address"))
        #expect(explanation.contains("grants no membership"))
        #expect(explanation.contains("When integrated"))
        #expect(explanation.contains("existing organisation sign-in"))
        #expect(cancelled.contains("No handoff occurred"))
        #expect(handoffTitle.contains("Simulated"))
        #expect(handoffExplanation.contains("simulated handoff preview"))
        #expect(handoffExplanation.contains("handed to the existing organisation sign-in"))
        #expect(handoffExplanation.contains("opens no authentication"))
    }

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

    /// The organisation link a `lumenbox://` URI reads as.
    private static func link(_ uri: String) throws -> OrganisationLink {
        let route = try #require(InstallationLinkRoute.parse(uri, hasPersonalMac: true))
        guard case .organisation(let link) = route else { throw OrganisationDiscoveryOfferError.malformed }
        return link
    }

    @Test("Confirmation consumes the destination once and ignores a mismatched destination")
    func confirmationIsOneShot() throws {
        let link = try Self.link("lumenbox://org#server=https%3A%2F%2Forg.example")
        let otherLink = try Self.link("lumenbox://org#server=https%3A%2F%2Fother.example")
        var gate = OrganisationLinkConfirmationGate()

        gate.offer(link)
        #expect(gate.pendingLink == link)
        #expect(gate.continueToSignIn(otherLink) == nil)
        #expect(gate.pendingLink == link)
        #expect(gate.continueToSignIn(link) == link)
        #expect(gate.pendingLink == nil)
        #expect(gate.continueToSignIn(link) == nil)
    }

    @Test("Cancel clears only the matching pending destination and permits an explicit rescan")
    func cancellationAllowsRescan() throws {
        let link = try Self.link("lumenbox://org#server=https%3A%2F%2Forg.example")
        let otherLink = try Self.link("lumenbox://org#server=https%3A%2F%2Fother.example")
        var gate = OrganisationLinkConfirmationGate()

        gate.offer(link)
        gate.cancel(otherLink)
        #expect(gate.pendingLink == link)
        gate.cancel(link)
        #expect(gate.pendingLink == nil)
        #expect(gate.continueToSignIn(link) == nil)

        let rescannedLink = try Self.link("lumenbox://org#server=https%3A%2F%2Forg.example")
        gate.offer(rescannedLink)
        #expect(gate.continueToSignIn(rescannedLink) == rescannedLink)
    }

    @Test("A pairing link passes the same gate: once, only as offered, and never on the server alone (INV-2662)")
    func pairingConfirmationIsOneShot() throws {
        let link = try Self.link("lumenbox://pair#server=https%3A%2F%2Forg.example&code=pair-code-1")
        let otherLink = try Self.link("lumenbox://pair#server=https%3A%2F%2Forg.example&code=pair-code-2")
        let discovery = try Self.link("lumenbox://org#server=https%3A%2F%2Forg.example")
        #expect(discovery.serverOrigin == link.serverOrigin)
        var gate = OrganisationLinkConfirmationGate()

        gate.offer(link)
        #expect(gate.continueToSignIn(otherLink) == nil)
        #expect(gate.pendingLink == link)
        gate.cancel(otherLink)
        #expect(gate.pendingLink == link)
        gate.cancel(link)
        #expect(gate.continueToSignIn(link) == nil)

        // A link offered while another waits replaces it: the earlier one no longer continues.
        gate.offer(link)
        gate.offer(otherLink)
        #expect(gate.continueToSignIn(link) == nil)
        guard case .pairing(let offer) = gate.continueToSignIn(otherLink) else {
            Issue.record("Continuing the offered pairing link hands it over")
            return
        }
        #expect(offer.code == "pair-code-2")

        // Confirming the server a discovery link names lets no code through.
        gate.offer(discovery)
        #expect(gate.continueToSignIn(link) == nil)
        #expect(gate.pendingLink == discovery)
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

    @Test("App deep-link routing separates organisation links, which wait for confirmation, from personal Mac pairing (INV-2615, INV-2662)")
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
}
