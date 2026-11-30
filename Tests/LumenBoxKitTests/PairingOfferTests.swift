import Foundation
import Testing
@testable import LumenBoxRelay

/// The link the Mac shows (`lumenbox://pair#…`, `src/mobile-relay/pairing.ts`) as the phone reads it.
@Suite("The pairing link")
struct PairingOfferTests {
    /// The link as the Mac writes it, from its parts; `extra` is appended to the fragment as it is.
    private func link(pairSecret: Data, extra: String = "", direct: [String]? = nil) throws -> String {
        let hostPub = try X25519Keypair.generate().publicKey.base64URLEncodedString()
        var fragment = "hostPub=\(hostPub)&relay=wss%3A%2F%2Frelay.example.net%2Fws&route=host_kCam1&pairSecret=\(pairSecret.base64URLEncodedString())"
        if let direct { fragment += "&direct=\(direct.joined(separator: ","))" }
        return "lumenbox://pair#" + fragment + extra
    }

    /// What the Mac mints: an offer's id, a colon, and the 32-byte secret.
    private func macSecret(offerId: String = "Ab3dEf_Gh-", secret: Data = Data((1...32).map { UInt8($0) })) -> Data {
        Data(offerId.utf8) + Data([0x3A]) + secret
    }

    @Test("The link the Mac mints reads: the offer's id and its secret travel to the Mac as they came")
    func theMacsLinkReads() throws {
        let link = try link(pairSecret: macSecret(), direct: ["ws://studio-mac.local:8412/direct", "wss://mac.example.net:8412/direct"])
        let offer = try ParsedPairingOffer.parse(link)
        #expect(offer.pairSecret == macSecret())
        #expect(offer.routeId == "host_kCam1")
        #expect(offer.relayURL == "wss://relay.example.net/ws")
        #expect(offer.directURLs == ["ws://studio-mac.local:8412/direct", "wss://mac.example.net:8412/direct"])
        // Only the secret is 32 bytes; with the id before it there is more, and nothing is cut off
        // either end.
        #expect(offer.pairSecret.count == 43)
    }

    @Test("A bare 32-byte secret reads too, from a Mac that named no offer")
    func aBareSecretReads() throws {
        let secret = Data((1...32).map { UInt8($0) })
        #expect(try ParsedPairingOffer.parse(link(pairSecret: secret)).pairSecret == secret)
    }

    @Test("A pairSecret that is not the Mac's shape is refused before anything is sent")
    func otherSecretsAreRefused() throws {
        let cases: [(String, Data)] = [
            ("31 bytes", Data(repeating: 7, count: 31)),
            ("33 bytes", Data(repeating: 7, count: 33)),
            ("an id with 31 bytes after the colon", macSecret(secret: Data(repeating: 7, count: 31))),
            ("an id with 33 bytes after the colon", macSecret(secret: Data(repeating: 7, count: 33))),
            ("no id before the colon", Data([0x3A]) + Data(repeating: 7, count: 32)),
            ("empty", Data()),
            ("a colon alone", Data([0x3A])),
        ]
        for (name, secret) in cases {
            #expect(throws: NoiseRelayError.invalidPairingURI("Invalid hostPub, relay, route, or pairSecret"), "\(name)") {
                _ = try ParsedPairingOffer.parse(link(pairSecret: secret))
            }
        }
    }

    @Test("A link whose code is over is refused, in the seconds, the milliseconds or as an instant")
    func expiredCodesAreRefused() throws {
        let now = Date(timeIntervalSince1970: 1_795_856_400)
        let past = now.addingTimeInterval(-60)
        let pastSeconds = Int(past.timeIntervalSince1970)
        let pastMillis = Int(past.timeIntervalSince1970 * 1_000)
        let pastInstant = "2026-11-28T08:59:00Z"
        for extra in ["&exp=\(pastSeconds)", "&exp=\(pastMillis)", "&expiresAt=\(pastSeconds)", "&exp=\(pastInstant)"] {
            #expect(throws: NoiseRelayError.expiredPairingOffer, "\(extra)") {
                _ = try ParsedPairingOffer.parse(link(pairSecret: macSecret(), extra: extra), now: now)
            }
        }
        // One still in its time, and one that says nothing (the server's own), read.
        let futureSeconds = Int(now.addingTimeInterval(120).timeIntervalSince1970)
        var read = 0
        for stillGood in [try link(pairSecret: macSecret(), extra: "&exp=\(futureSeconds)"), try link(pairSecret: macSecret())] {
            _ = try ParsedPairingOffer.parse(stillGood, now: now)
            read += 1
        }
        #expect(read == 2)
    }

    @Test("The link's parameters are read from its fragment only")
    func onlyTheFragment() throws {
        let secret = macSecret().base64URLEncodedString()
        #expect(throws: NoiseRelayError.self) {
            _ = try ParsedPairingOffer.parse("lumenbox://pair?pairSecret=\(secret)#hostPub=x&relay=y&route=z")
        }
        #expect(throws: NoiseRelayError.self) {
            _ = try ParsedPairingOffer.parse("https://example.net/pair#pairSecret=\(secret)")
        }
        #expect(throws: NoiseRelayError.self) {
            _ = try ParsedPairingOffer.parse("lumenbox://pair")
        }
    }
}
