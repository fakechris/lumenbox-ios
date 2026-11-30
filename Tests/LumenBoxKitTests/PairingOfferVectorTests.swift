import Foundation
import Testing
@testable import LumenBoxRelay

/// Links minted by the server's own `PairingOfferManager.mintOffer` and read by its own
/// `parsePairingOfferUri` (`src/mobile-relay/pairing.ts`), taken into
/// Fixtures/pairing-offer-vectors.json by `Scripts/sync-pairing-vectors.sh` at the commit named in
/// the file. Hand-written links in `PairingOfferTests` show what this client is meant to do with each
/// part; these show it does it with what the server writes. When the server changes the link, the
/// script is run again and the difference in the file is what has to be followed here.
@Suite("The pairing link as the server mints it", .timeLimit(.minutes(1)))
struct PairingOfferVectorTests {
    private struct Vectors: Decodable {
        let serverCommit: String
        let vectors: [Vector]
    }

    private struct Vector: Decodable {
        let name: String
        /// What the Mac gave `mintOffer`; `directUrls` is absent when it gave none.
        let mint: Mint
        let uri: String
        /// What the server's own `parsePairingOfferUri` read from `uri`, keys and secrets as base64url.
        let expected: Expected

        struct Mint: Decodable {
            let directUrls: [String]?
        }

        struct Expected: Decodable {
            let hostPublicKey: String
            let relayUrl: String
            let routeId: String
            let pairSecret: String
            let directUrls: [String]
        }
    }

    private static func vectors() throws -> Vectors {
        let url = try #require(Bundle.module.url(forResource: "pairing-offer-vectors", withExtension: "json"))
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }

    private static func bytes(_ base64url: String) -> Data? {
        Data(base64URLEncoded: base64url)
    }

    @Test("Every link the server mints reads as the server reads it")
    func readsAsTheServerDoes() throws {
        let vectors = try Self.vectors().vectors
        #expect(!vectors.isEmpty)
        for vector in vectors {
            let offer: ParsedPairingOffer
            do {
                offer = try ParsedPairingOffer.parse(vector.uri)
            } catch {
                Issue.record("\(vector.name): the link does not read (\(error))")
                continue
            }
            #expect(offer.hostPublicKey == Self.bytes(vector.expected.hostPublicKey), "\(vector.name): host key")
            #expect(offer.relayURL == vector.expected.relayUrl, "\(vector.name): relay")
            #expect(offer.routeId == vector.expected.routeId, "\(vector.name): route")
            #expect(offer.pairSecret == Self.bytes(vector.expected.pairSecret), "\(vector.name): pairSecret")
            #expect(offer.directURLs == vector.expected.directUrls, "\(vector.name): direct addresses")
        }
    }

    @Test("The links carry what the Mac writes, so the vectors are of the real link")
    func theVectorsAreOfTheRealLink() throws {
        for vector in try Self.vectors().vectors {
            let secret = try #require(Self.bytes(vector.expected.pairSecret))
            // The offer's id (8 bytes, 11 characters in base64url), a colon, the 32-byte secret.
            #expect(secret.count == 44, "\(vector.name)")
            #expect(secret.firstIndex(of: 0x3A) == secret.index(secret.startIndex, offsetBy: 11), "\(vector.name)")
        }
    }

    @Test("The vectors cover each shape of the direct list")
    func theVectorsCoverEachDirectList() throws {
        let lists = try Self.vectors().vectors.map(\.mint.directUrls)
        #expect(lists.contains { $0 == nil }, "no list")
        #expect(lists.contains { $0?.isEmpty == false && $0?.count == 1 }, "one address")
        #expect(lists.contains { ($0?.count ?? 0) > 1 }, "several addresses")
        #expect(lists.contains { $0?.contains { !$0.hasPrefix("ws://") && !$0.hasPrefix("wss://") } == true }, "an address the phone drops")
        #expect(lists.contains { $0?.contains("") == true }, "an empty entry")
        #expect(lists.contains { $0?.contains { $0.contains(" ") } == true }, "an address with spaces around it")
        #expect(lists.contains { $0?.contains { $0.contains("?") && $0.contains("&") && $0.contains("%") } == true }, "an address with a query string of its own")
    }
}
