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

    @Test("Confirmation consumes the destination once and ignores a mismatched destination")
    func confirmationIsOneShot() throws {
        let offer = try OrganisationDiscoveryOffer.parse(
            "lumenbox://org#server=https%3A%2F%2Forg.example"
        )
        let otherOffer = try OrganisationDiscoveryOffer.parse(
            "lumenbox://org#server=https%3A%2F%2Fother.example"
        )
        var gate = OrganisationDiscoveryConfirmationGate()

        gate.offer(offer)
        #expect(gate.pendingOffer == offer)
        #expect(gate.continueToSignIn(otherOffer) == nil)
        #expect(gate.pendingOffer == offer)
        #expect(gate.continueToSignIn(offer) == offer)
        #expect(gate.pendingOffer == nil)
        #expect(gate.continueToSignIn(offer) == nil)
    }

    @Test("Cancel clears only the matching pending destination and permits an explicit rescan")
    func cancellationAllowsRescan() throws {
        let offer = try OrganisationDiscoveryOffer.parse(
            "lumenbox://org#server=https%3A%2F%2Forg.example"
        )
        let otherOffer = try OrganisationDiscoveryOffer.parse(
            "lumenbox://org#server=https%3A%2F%2Fother.example"
        )
        var gate = OrganisationDiscoveryConfirmationGate()

        gate.offer(offer)
        gate.cancel(otherOffer)
        #expect(gate.pendingOffer == offer)
        gate.cancel(offer)
        #expect(gate.pendingOffer == nil)
        #expect(gate.continueToSignIn(offer) == nil)

        let rescannedOffer = try OrganisationDiscoveryOffer.parse(
            "lumenbox://org#server=https%3A%2F%2Forg.example"
        )
        gate.offer(rescannedOffer)
        #expect(gate.continueToSignIn(rescannedOffer) == rescannedOffer)
    }

    @Test("App deep-link routing separates organisation discovery, organisation pairing, and personal Mac pairing (INV-2615)")
    func installationLinkRouting() throws {
        // 1. Credential-free organisation discovery QR routes to .organisationDiscovery regardless of personal Mac state.
        let discoveryURI = "lumenbox://org#server=https%3A%2F%2FOrg.Example:8443%2F"
        let expectedDiscovery = try OrganisationDiscoveryOffer.parse(discoveryURI)
        #expect(InstallationLinkRoute.parse(discoveryURI, hasPersonalMac: false) == .organisationDiscovery(expectedDiscovery))
        #expect(InstallationLinkRoute.parse(discoveryURI, hasPersonalMac: true) == .organisationDiscovery(expectedDiscovery))

        // 2. Invalid or credential-bearing lumenbox://org links are rejected and never fall through.
        #expect(InstallationLinkRoute.parse("lumenbox://org#server=https%3A%2F%2Forg.example&code=secret", hasPersonalMac: false) == nil)
        #expect(InstallationLinkRoute.parse("lumenbox://org#server=http%3A%2F%2Forg.example", hasPersonalMac: false) == nil)

        // 3. Credential-bearing organisation pairing QR stays routed to .organisationPairing.
        let orgPairURI = "lumenbox://pair#server=https%3A%2F%2Fbox.example.com&code=pair_code_123"
        let expectedOrgPair = try OrganisationPairingOffer.parse(orgPairURI)
        #expect(InstallationLinkRoute.parse(orgPairURI, hasPersonalMac: false) == .organisationPairing(expectedOrgPair))
        #expect(InstallationLinkRoute.parse(orgPairURI, hasPersonalMac: true) == .organisationPairing(expectedOrgPair))

        // 4. Personal Mac pairing QR routes only when no personal Mac is paired yet.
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
        #expect(InstallationLinkRoute.parse(macURI, hasPersonalMac: true) == nil)
    }
}
