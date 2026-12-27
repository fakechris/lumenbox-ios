import Foundation
import Testing
@testable import LumenBoxAuth
import LumenBoxContract
import LumenBoxTransport

struct MessageExportTests {
    private actor Host: APITransport {
        private(set) var requests: [TransportRequest] = []
        var response: TransportResponse?

        func answer(_ items: String, status: Int = 200) {
            response = TransportResponse(statusCode: status, body: Data("{\"items\":[\(items)]}".utf8))
        }

        func send(_ request: TransportRequest) throws -> TransportResponse {
            requests.append(request)
            guard let response else { throw URLError(.notConnectedToInternet) }
            return response
        }
    }

    private let path = "/api/v1/conversations/c"
    private let ids = ["m_b", "m_a"]
    private let first = #"{"id":"m_a","kind":"person","text":"Sam [hidden]"}"#
    private let second = #"{"id":"m_b","kind":"agent","text":"For SAM"}"#

    @Test func onlyVisibleText() async throws {
        let messages = [
            Message(id: "m_visible", conversationId: "c", kind: .known(.agent), text: "<think>private</think>Answer"),
            Message(id: "live-1", conversationId: "c", kind: .known(.agent), text: "Draft"),
            Message(id: "m_notice", conversationId: "c", kind: .known(.notice), text: "Notice"),
            Message(id: "m_space", conversationId: "c", kind: .known(.person), text: " ")
        ]
        #expect(MessageExport.choices(from: messages).map(\.text) == ["Answer"])
        let host = Host()
        await host.answer(second.replacingOccurrences(of: "For SAM", with: "<think>private</think>Answer"))
        var review = try await MessageExport.load(["m_b"], path: path, over: host)
        #expect(review.items.map(\.text) == ["Answer"])
        review.mask("Answer")
        try await review.verify(path: path, over: host)
        #expect(review.items.map(\.text) == ["•••"])
        await host.answer(second.replacingOccurrences(of: "For SAM", with: "<think>changed</think>Answer"))
        await #expect(throws: MessageExport.Failure.changed) { try await review.verify(path: path, over: host) }
        await host.answer(second.replacingOccurrences(of: "For SAM", with: String(repeating: "a", count: 64_001)))
        await #expect(throws: MessageExport.Failure.tooLarge) {
            try await MessageExport.load(["m_b"], path: path, over: host)
        }
    }

    @Test func reviewedExport() async throws {
        let host = Host()
        await host.answer(first + "," + second)
        var review = try await MessageExport.load(ids, path: path, over: host)
        review.mask("sam")
        #expect(review.items.map(\.text) == ["••• [hidden]", "For •••"])
        try await review.verify(path: path, over: host)
        let requests = await host.requests
        try #require(requests.count == 2)
        #expect(requests[0].idempotencyKey != requests[1].idempotencyKey)
        for request in requests {
            #expect(request.method == "POST" && request.path == path + "/message-export")
            #expect(request.requiresCredential)
            #expect(request.headers["cache-control"] == "no-cache, no-store")
            let data = try #require(request.body)
            #expect(try JSONDecoder().decode([String: [String]].self, from: data) == ["messageIds": ids])
        }
        for stale in [second + "," + first, first.replacingOccurrences(of: "Sam", with: "SAM") + "," + second,
                      first + "," + second.replacingOccurrences(of: "agent", with: "person")] {
            await host.answer(stale)
            await #expect(throws: MessageExport.Failure.changed) { try await review.verify(path: path, over: host) }
        }
        await host.answer(first + "," + second, status: 403)
        await #expect(throws: MessageExport.Failure.denied) { try await review.verify(path: path, over: host) }
        await #expect(throws: URLError.self) { try await review.verify(path: path, over: Host()) }
    }

    @Test func selectionAndResponseBoundaries() async throws {
        let host = Host()
        let full = (1...50).map { "m_\($0)" }
        for bad in [[], ["live-1"], ["m_a", "m_a"], full + ["m_extra"]] {
            await #expect(throws: MessageExport.Failure.invalid) {
                try await MessageExport.load(bad, path: path, over: host)
            }
        }
        #expect(await host.requests.isEmpty)
        await host.answer(full.map { first.replacingOccurrences(of: "m_a", with: $0) }.joined(separator: ","))
        let all = try await MessageExport.load(full, path: path, over: host)
        #expect(all.items.count == 50)
        for bad in ["", second, first + "," + first, first.replacingOccurrences(of: "person", with: "notice")] {
            await host.answer(bad)
            await #expect(throws: (any Error).self) {
                try await MessageExport.load(["m_a"], path: path, over: host)
            }
        }
    }
}
