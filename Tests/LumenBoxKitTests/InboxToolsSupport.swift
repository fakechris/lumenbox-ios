import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Testing
@testable import LumenBoxAuth

/// Answers each request as the test says, after holding it as long as the test wants, and
/// remembers what was asked (`INV-2997`).
final class InboxToolsServer: APITransport, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [TransportRequest] = []
    private var handler: @Sendable (TransportRequest) throws -> TransportResponse
    private var held: @Sendable (TransportRequest) async -> Void = { _ in }

    init(_ handler: @escaping @Sendable (TransportRequest) throws -> TransportResponse) {
        self.handler = handler
    }

    var requests: [TransportRequest] { lock.withLock { kept } }

    /// What was asked, as `METHOD /path`.
    var paths: [String] { requests.map { "\($0.method) \($0.path)" } }

    func answer(_ handler: @escaping @Sendable (TransportRequest) throws -> TransportResponse) {
        lock.withLock { self.handler = handler }
    }

    /// What is done before each request is answered.
    func hold(_ held: @escaping @Sendable (TransportRequest) async -> Void) {
        lock.withLock { self.held = held }
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        let (answer, wait) = lock.withLock {
            kept.append(request)
            return (handler, held)
        }
        await wait(request)
        return try answer(request)
    }
}

enum InboxTools {
    static func json<T: Encodable>(_ value: T) -> TransportResponse {
        TransportResponse(statusCode: 200, body: (try? JSONEncoder().encode(value)) ?? Data())
    }

    static func body(_ json: String) -> TransportResponse {
        TransportResponse(statusCode: 200, body: Data(json.utf8))
    }

    static func refused(_ status: Int, _ code: String) -> TransportResponse {
        let body = (try? JSONSerialization.data(withJSONObject: ["code": code, "error": "Refused", "requestId": "r-1"])) ?? Data()
        return TransportResponse(statusCode: status, body: body)
    }

    static func decode<T: Decodable>(_ json: String, as type: T.Type) -> T {
        try! JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    /// An approval as the server lists it, with the fingerprint a batch names back unless told otherwise.
    static func approval(_ id: String, stepUp: Bool = false, actions: [String] = ["allow", "deny"]) -> InboxItem {
        approval(id, fingerprint: "fp-\(id)", stepUp: stepUp, actions: actions)
    }

    /// `fingerprint: nil`: listed without one.
    static func approval(_ id: String, fingerprint: String?, stepUp: Bool = false, actions: [String] = ["allow", "deny"]) -> InboxItem {
        var approval = "\"id\":\"\(id)\",\"description\":\"git push origin main\",\"scopes\":[\"once\",\"session\"],\"requestedAt\":\"2026-12-01T11:00:00Z\""
        if let fingerprint { approval += ",\"fingerprint\":\"\(fingerprint)\"" }
        return decode(
            "{\"id\":\"approval:\(id)\",\"kind\":\"approval\",\"title\":\"Allow git push\",\"detail\":\"git push origin main\","
                + "\"decision\":true,\"actions\":[\(actions.map { "\"\($0)\"" }.joined(separator: ","))],\"stepUpRequired\":\(stepUp),"
                + "\"approval\":{\(approval)}}",
            as: InboxItem.self
        )
    }

    static func approvals(_ ids: [String]) -> [InboxItem] {
        ids.map { approval($0) }
    }

    /// The list of what waits, as `GET /api/v1/inbox` answers it.
    static func page(_ items: [InboxItem], nextCursor: String? = nil) -> TransportResponse {
        json(InboxPage(items: items, nextCursor: nextCursor))
    }

    /// `POST /api/v1/inbox/allow`'s answer: one line per approval named, in the order named.
    static func allowed(_ results: [(id: String, outcome: String, refusal: String?)]) -> TransportResponse {
        let lines = results.map { result in
            var line = "{\"id\":\"\(result.id)\",\"outcome\":\"\(result.outcome)\""
            if let refusal = result.refusal { line += ",\"refusal\":\"\(refusal)\"" }
            return line + "}"
        }
        return body("{\"results\":[\(lines.joined(separator: ","))],\"at\":\"2026-12-15T12:00:00Z\"}")
    }

    static func allAllowed(_ ids: [String]) -> TransportResponse {
        allowed(ids.map { ($0, "allowed", nil) })
    }

    /// A receipt, as the server records it: allowed by this phone's person.
    static func receipt(_ id: String) -> String {
        "{\"id\":\"\(id)\",\"itemId\":\"item:\(id)\",\"kind\":\"approval\",\"outcome\":\"allowed\","
            + "\"at\":\"2026-12-14T10:00:00Z\",\"by\":{\"kind\":\"person\",\"name\":\"Ada\",\"you\":true,\"door\":\"phone\"}}"
    }

    /// `GET /api/v1/inbox/receipts`'s answer.
    static func receipts(_ ids: [String], durableSeq: Int64, hasMore: Bool, reset: Bool = false) -> TransportResponse {
        body("{\"items\":[\(ids.map(receipt).joined(separator: ","))],\"durableSeq\":\(durableSeq),\"hasMore\":\(hasMore),\"reset\":\(reset)}")
    }

    /// What pausing or resuming did, as the server says it.
    static func ack(_ outcome: String, paused: Bool) -> TransportResponse {
        body("{\"agentId\":\"agent-1\",\"outcome\":\"\(outcome)\",\"paused\":\(paused),\"pause\":{\"by\":\"Ada\"},\"at\":\"2026-12-15T12:00:00Z\"}")
    }
}

/// An installation store over its own directory, and the server its transport reaches.
struct InboxToolsWorld {
    let root: URL
    let store: InstallationStore
    let server: InboxToolsServer

    static func make(
        connections: [String] = ["org-acme"],
        _ handler: @escaping @Sendable (TransportRequest) throws -> TransportResponse = { _ in
            TransportResponse(statusCode: 404, body: Data())
        }
    ) throws -> InboxToolsWorld {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        for connection in connections {
            try store.addConnection(InstallationConnection(
                id: connection, connId: "conn-" + connection, kind: .organisation,
                displayName: connection, serverOriginOrRelayURL: "https://box.example.net"
            ))
        }
        return InboxToolsWorld(root: root, store: store, server: InboxToolsServer(handler))
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func offline(_ connection: String = "org-acme") throws -> ConnectionOfflineStore {
        try store.offlineStore(forConnectionId: connection)
    }
}

extension InboxTools {
    /// The installation's session is replaced, as signing in or pairing again does.
    static func replaceSession(in world: InboxToolsWorld) throws {
        let old = try #require(world.store.connection(byId: "org-acme"))
        let anew = InstallationConnection(
            id: old.id, connId: old.connId, kind: old.kind, displayName: old.displayName,
            serverOriginOrRelayURL: old.serverOriginOrRelayURL, installationSessionID: UUID()
        )
        #expect(try world.store.replaceConnectionSession(anew, matchingSessionID: old.installationSessionID))
    }
}

/// Holds those who come to it until the test opens it, and says how many came.
actor InboxToolsGate {
    private var held: [CheckedContinuation<Void, Never>] = []
    private var opened = false
    private var came = 0

    /// How many came to wait.
    var waited: Int { came }

    func wait() async {
        came += 1
        if opened { return }
        await withCheckedContinuation { held.append($0) }
    }

    func release() {
        opened = true
        held.forEach { $0.resume() }
        held = []
    }
}
