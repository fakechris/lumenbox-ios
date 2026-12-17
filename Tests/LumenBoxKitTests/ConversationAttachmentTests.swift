import CryptoKit
import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxStorage
@testable import LumenBoxTransport

struct AttachmentFixture: Sendable {
    let id: String
    var conversation = "c-1"
    var name = "picture.png"
    var bytes = Data([1, 2, 3])
    var size: Int64? = nil
    var path: String { "/api/v1/attachments/" + id.replacingOccurrences(of: "/", with: "%2F").replacingOccurrences(of: "?", with: "%3F") }
    var link: String { path + "/content?link=fixture" }

    func record() throws -> Data {
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return try JSONSerialization.data(withJSONObject: [
            "id": id, "conversationId": conversation, "name": name, "mimeType": "image/png",
            "sizeBytes": size ?? Int64(bytes.count), "sha256": digest,
            "url": link, "urlExpiresAt": "2026-12-01T11:05:00Z",
        ])
    }

    func card(deliverableId: String? = nil, unavailable: Bool? = nil) -> MessageAttachment {
        MessageAttachment(id: id, name: name, sizeBytes: size ?? Int64(bytes.count), mimeType: "image/png",
                          deliverableId: deliverableId, unavailable: unavailable, unavailableReason: nil)
    }
}

private actor AttachmentServer: APITransport {
    let replies: [String: TransportResponse]
    private(set) var requests: [TransportRequest] = []

    init(_ replies: [String: TransportResponse]) { self.replies = replies }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        requests.append(request)
        return replies[request.path] ?? TransportResponse(statusCode: 404)
    }
}

@Suite("Conversation attachments")
@MainActor
struct ConversationAttachmentTests {
    private func flow(_ world: World, over transport: any APITransport) -> BoardFlow {
        BoardFlow(connectionId: World.installation.id, store: world.store, transportProvider: { transport })
    }

    @Test("The same name opens the exact bytes over org HTTPS, with Bearer only on records")
    func organisationDownloads() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        try world.store.addConnection(World.installation)
        let first = AttachmentFixture(id: "at_a/b?")
        let second = AttachmentFixture(id: "at_b", bytes: Data([3, 2, 1]))
        let third = AttachmentFixture(id: "at_c", conversation: "c-2", bytes: Data([9]))
        let records = try Dictionary(uniqueKeysWithValues: [first, second, third].map { ("/proxy" + $0.path, try $0.record()) })
        let contents = Dictionary(uniqueKeysWithValues: [first, second, third].map { ("/proxy" + $0.link, $0.bytes) })
        let https = DirectHTTPSTransport(
            baseURL: try #require(URL(string: "https://org.example.test/proxy")),
            connectionId: World.installation.id, store: world.store,
            roundTrip: { request in
                let url = try #require(request.url)
                let target = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
                #expect(request.httpMethod == "GET")
                let bytes: Data
                if let record = records[target.percentEncodedPath], target.query == nil {
                    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-access")
                    bytes = record
                } else {
                    #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                    bytes = try #require(contents[target.percentEncodedPath + "?" + (target.percentEncodedQuery ?? "")])
                }
                return (bytes, try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
            }
        )
        let session = world.session(transport: https)
        try await session.adoptPairingTokens(DeviceTokens(
            deviceId: "fixture-device", tokenType: "Bearer", accessToken: "fixture-access", expiresInSeconds: 900,
            accessTokenExpiresAt: "", refreshToken: "fixture-refresh", refreshTokenExpiresAt: "", scopes: ["chat:read"]
        ))
        let loader = flow(world, over: DeviceAuthenticatedTransport(session: session))
        for fixture in [first, third, second, first] {
            let card = fixture.card()
            #expect(card.deliverableId == nil)
            #expect(AgentWork.showsInline(card))
            let file = try await loader.file(of: card, in: fixture.conversation)
            #expect(file.id == fixture.id)
            #expect(file.data == fixture.bytes)
            #expect(file.name == fixture.name)
            #expect(file.mimeType == "image/png")
        }
    }

    @Test("Missing and oversized files do not load; unauthorized files never fall back to a deliverable")
    func refusals() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let missing = AttachmentFixture(id: "at_missing")
        let denied = AttachmentFixture(id: "at_denied")
        let large = AttachmentFixture(id: "at_large", size: 25 * 1_024 * 1_024 + 1)
        let server = AttachmentServer([
            missing.path: TransportResponse(statusCode: 404, body: Data(#"{"code":"attachment-missing","error":"Gone"}"#.utf8)),
            denied.path: TransportResponse(statusCode: 404, body: Data(#"{"code":"api-not-found","error":"Not found"}"#.utf8)),
            large.path: TransportResponse(statusCode: 200, body: try large.record()),
        ])
        let loader = flow(world, over: server)
        #expect(!AgentWork.showsInline(missing.card(unavailable: true)))
        #expect(!AgentWork.showsInline(large.card()))
        await #expect(throws: InstallationProblem.refused(code: "attachment-missing", message: "", status: 404)) {
            try await loader.file(of: missing.card(unavailable: true), in: missing.conversation)
        }
        await #expect(throws: InstallationProblem.refused(code: "attachment-missing", message: "Gone", status: 404)) {
            try await loader.file(of: missing.card(), in: missing.conversation)
        }
        await #expect(throws: InstallationProblem.refused(code: "api-not-found", message: "Not found", status: 404)) {
            try await loader.file(of: denied.card(deliverableId: "dl_linked"), in: denied.conversation)
        }
        await #expect(throws: InstallationProblem.refused(code: "attachment-too-large", message: "", status: 413)) {
            try await loader.file(of: large.card(), in: large.conversation)
        }
        #expect(await server.requests.map(\.path) == [missing.path, denied.path, large.path])
    }

    @Test("The attachment takes priority over its deliverable; only a missing copy uses the explicit deliverable ID")
    func deliverableFallback() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let kept = AttachmentFixture(id: "at_kept")
        let missing = AttachmentFixture(id: "at_missing")
        let link = "/api/v1/deliverables/dl_linked/content?link=fixture"
        let bytes = Data("Delivered".utf8)
        let record = deliverable("dl_linked", name: kept.name, bytes: bytes, link: link)
        let server = AttachmentServer([
            kept.path: TransportResponse(statusCode: 200, body: try kept.record()),
            kept.link: TransportResponse(statusCode: 200, body: kept.bytes),
            missing.path: TransportResponse(statusCode: 404, body: Data(#"{"code":"attachment-missing","error":"Gone"}"#.utf8)),
            "/api/v1/deliverables/dl_linked": TransportResponse(statusCode: 200, body: try JSONEncoder().encode(record)),
            link: TransportResponse(statusCode: 200, body: bytes),
        ])
        let loader = flow(world, over: server)
        #expect(try await loader.file(of: kept.card(deliverableId: "dl_linked"), in: kept.conversation).data == kept.bytes)
        #expect(try await loader.file(of: missing.card(deliverableId: "dl_linked"), in: missing.conversation).data == bytes)
        #expect(try await loader.file(of: missing.card(deliverableId: "dl_linked", unavailable: true), in: missing.conversation).data == bytes)
        #expect(await server.requests.map(\.path) == [
            kept.path, kept.link, missing.path, "/api/v1/deliverables/dl_linked", link, "/api/v1/deliverables/dl_linked",
        ])
    }

    @Test("Malformed cards do not drop valid cards, a message's words, or adjacent messages")
    func badCards() throws {
        let page = try JSONDecoder().decode(MessagePage.self, from: Data("""
        {"at":"2026-12-01T11:00:00Z","items":[
          {"id":"m1","conversationId":"c","kind":"agent","aside":true,"steps":["Worked"],"attachments":[
            {"id":"at_1","name":"one.png","sizeBytes":32}, null, 42, {"id":42,"name":"bad"},
            {"id":"at_2","name":"two.png","sizeBytes":64}
          ]},
          {"id":"m2","conversationId":"c","kind":"card","card":{"a2ui":42}},
          {"id":"m3","conversationId":"c","kind":"agent","text":"Still here","attachments":false},
          {"id":"m4","conversationId":"c","kind":"agent","text":"Legacy","files":["legacy.png"]}
        ]}
        """.utf8))
        #expect(page.items.map(\.id) == ["m1", "m2", "m3", "m4"])
        #expect(page.items[0].attachments?.map(\.id) == ["at_1", "at_2"])
        #expect(page.items[1].card == nil)
        #expect(page.items[2].text == "Still here")
        #expect(page.items[2].attachments == nil)
        #expect(page.items[3].files == ["legacy.png"])
        #expect(page.items[3].attachments == nil)
        let timeline = ConversationTimeline.build(from: page.items)
        #expect(ConversationSearch.matches(query: "two.png", in: timeline).map(\.itemID) == ["msg:m1"])
        let roundTrip = try JSONDecoder().decode(MessagePage.self, from: JSONEncoder().encode(page))
        #expect(roundTrip.items == page.items)
    }

    @Test("Legacy file placeholders cover each missing card, including same-name duplicates")
    func legacyFilePlaceholders() {
        let names = ["lost.txt", "picture.png", "other.txt", "picture.png", "kept.png", "other.txt"]
        let attachments = [
            AttachmentFixture(id: "at_1").card(),
            AttachmentFixture(id: "at_2", name: "kept.png").card(),
        ]
        #expect(ConversationTimeline.unrepresentedFiles(names, attachments: attachments) == [
            "lost.txt", "other.txt", "picture.png", "other.txt",
        ])
        #expect(ConversationTimeline.unrepresentedFiles(names, attachments: []) == names)
    }
}
