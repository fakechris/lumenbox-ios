import Foundation
import LumenBoxContract
@testable import LumenBoxDesktop
import LumenBoxRelay
import LumenBoxTransport
import Testing

/// The desktop clipboard (`POST /api/v1/desktops/{agentId}/clipboard`, `INV-2668`): text both ways
/// in one request each, one request at a time, and every refusal told apart.
@Suite("The desktop clipboard: text both ways, one request at a time", .timeLimit(.minutes(2)))
@MainActor
struct DesktopClipboardTests {
    // MARK: - What the tests stand on

    private static let clipboardPath = "/api/v1/desktops/agent-1/clipboard"

    /// Answers what a test scripts, in order, and keeps what was asked.
    private final class ScriptedTransport: APITransport, @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [(status: Int, body: Data)]
        private var asked: [TransportRequest] = []

        init(_ answers: (status: Int, body: Data)...) {
            self.answers = answers
        }

        var requests: [TransportRequest] { lock.withLock { asked } }

        func send(_ request: TransportRequest) async throws -> TransportResponse {
            let answer = lock.withLock {
                asked.append(request)
                return answers.isEmpty ? (500, Data(#"{"code":"api-internal"}"#.utf8)) : answers.removeFirst()
            }
            return TransportResponse(statusCode: answer.0, body: answer.1)
        }
    }

    /// Holds every answer until released, so a test can act while a request is under way.
    private final class HeldTransport: APITransport, @unchecked Sendable {
        let reached = Gate()
        let release = Gate()
        private let lock = NSLock()
        private var asked = 0

        var requests: Int { lock.withLock { asked } }

        func send(_ request: TransportRequest) async throws -> TransportResponse {
            lock.withLock { asked += 1 }
            reached.open()
            await release.wait()
            return TransportResponse(statusCode: 200, body: Data(#"{"text":"done","pasted":true}"#.utf8))
        }
    }

    /// The phone's clipboard as the app hands it in.
    @MainActor
    private final class PhoneClipboard {
        var text: String?
        var written: [String] = []

        init(_ text: String?) {
            self.text = text
        }
    }

    private func client(_ transport: some APITransport) -> DesktopClipboardClient {
        DesktopClipboardClient(transportProvider: { transport })
    }

    private func makeFlow(_ transport: some APITransport, phone: PhoneClipboard) -> DesktopClipboardFlow {
        DesktopClipboardFlow(
            client: client(transport),
            readPhoneClipboard: { phone.text },
            writePhoneClipboard: { phone.written.append($0) }
        )
    }

    private func refusal(_ status: Int, _ code: String) -> Data {
        Data(#"{"code":"\#(code)","error":"Refused."}"#.utf8)
    }

    private func me(role: String, scopes: [String]) -> Data {
        let list = scopes.map { #""\#($0)""# }.joined(separator: ",")
        return Data(#"""
            {"id":"p_dee","name":"Dee","role":"\#(role)","homeAgentId":"a7",
             "credential":{"id":"c_1","kind":"device","label":"Dee's iPhone","scopes":[\#(list)],
                           "createdAt":"2026-12-01T00:00:00Z","expiresAt":"2027-12-01T00:00:00Z"}}
            """#.utf8)
    }

    /// What a JSON object says, as something two of them can be compared.
    private func object(_ data: Data?) throws -> NSDictionary {
        NSDictionary(dictionary: try json(data))
    }

    private func json(_ data: Data?) throws -> [String: Any] {
        let data = try #require(data)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func body(_ request: TransportRequest) throws -> String {
        String(decoding: try #require(request.body), as: UTF8.self)
    }

    // MARK: - The requests

    @Test("Writing sends the text with its paste flag, reading sends an empty body, and each call has its own key")
    func requestBodies() async throws {
        let transport = ScriptedTransport(
            (200, Data(#"{"text":"hello","pasted":true}"#.utf8)),
            (200, Data(#"{"text":"from the desktop"}"#.utf8))
        )
        let client = client(transport)

        let written = try await client.write("hello", paste: true, agentID: "agent-1")
        let read = try await client.read(agentID: "agent-1")

        #expect(written == DesktopClipboardResult(text: "hello", pasted: true))
        #expect(read == DesktopClipboardResult(text: "from the desktop"))
        let requests = transport.requests
        #expect(requests.map(\.method) == ["POST", "POST"])
        #expect(requests.map(\.path) == [Self.clipboardPath, Self.clipboardPath])
        #expect(requests.map { $0.headers["content-type"] } == ["application/json", "application/json"])
        #expect(try object(requests[0].body) == ["text": "hello", "paste": true])
        #expect(try body(requests[1]) == "{}")

        // Every call is its own: a fresh `Idempotency-Key` the server would take, never one twice.
        let keys = requests.compactMap(\.idempotencyKey)
        #expect(keys.count == 2)
        #expect(Set(keys).count == 2)
        #expect(keys.allSatisfy { (8...128).contains($0.count) && $0.allSatisfy { $0.isLetter || $0.isNumber || "_.:-".contains($0) } })
    }

    @Test("An agent that is not one path segment is refused before anything is sent")
    func agentIDIsAPathSegment() async {
        let transport = ScriptedTransport()
        let client = client(transport)

        for agent in ["a/b", "..", "", "a b", "a?x"] {
            await #expect(throws: ReadOnlyRFBError.self, "\(agent)") { try await client.read(agentID: agent) }
        }
        #expect(transport.requests.isEmpty)
    }

    // MARK: - What a refusal says

    @Test("Every refusal is told apart by its status and the server's code")
    func refusalsAreToldApart() {
        let cases: [(status: Int, body: Data, problem: DesktopClipboardProblem)] = [
            (403, refusal(403, "api-scope-needed"), .scopeNeeded),
            (403, refusal(403, "desktop-clipboard-refused"), .driveRoleRequired),
            (409, refusal(409, "desktop-unavailable"), .desktopUnavailable),
            (404, refusal(404, "api-operation-unknown"), .serverTooOld),
            (404, Data("<html>Not found</html>".utf8), .serverTooOld),
            (404, refusal(404, "api-not-found"), .desktopNotFound),
            (502, refusal(502, "desktop-clipboard-failed"), .desktopFailed),
            (401, refusal(401, "access-removed"), .accessRemoved),
            (401, refusal(401, "api-credential-expired"), .notSignedIn),
            (500, refusal(500, "api-internal"), .unexpected),
        ]

        for refused in cases {
            #expect(
                DesktopClipboardProblem.of(TransportResponse(statusCode: refused.status, body: refused.body)) == refused.problem,
                "\(refused.status) \(String(decoding: refused.body, as: UTF8.self))"
            )
        }

        // The same codes as a transport throws them, and what not reaching the server says.
        #expect(DesktopClipboardProblem.of(ApiErrorEnvelope(code: "desktop-unavailable", error: "Refused.")) == .desktopUnavailable)
        #expect(DesktopClipboardProblem.of(URLError(.notConnectedToInternet)) == .offline)
        #expect(DesktopClipboardProblem.of(RelayMuxError.muxClosed) == .disconnected)
        #expect(DesktopClipboardProblem.of(CancellationError()) == .unexpected)
    }

    // MARK: - Whether the actions are offered

    @Test("The actions are offered to a driver or an Admin whose credential carries the scope, and to no one else")
    func permission() async throws {
        let transport = ScriptedTransport(
            (200, me(role: "driver", scopes: ["agents:read", "desktop:clipboard"])),
            (200, me(role: "viewer", scopes: ["agents:read", "desktop:clipboard"])),
            (200, me(role: "admin", scopes: ["agents:read"])),
            (200, me(role: "pilot", scopes: ["desktop:clipboard"]))
        )
        let client = client(transport)

        let driver = try await client.permission()
        #expect(driver.isAllowed)
        let viewer = try await client.permission()
        #expect(!viewer.isAllowed && viewer.hasScope)
        let admin = try await client.permission()
        #expect(!admin.isAllowed && admin.isDriverOrAdmin)
        // A role this build does not know is left to the server: offered, and refused there if not.
        #expect(try await client.permission().isAllowed)

        #expect(transport.requests.map(\.method) == ["GET", "GET", "GET", "GET"])
        #expect(transport.requests.map(\.path).allSatisfy { $0 == "/api/v1/me" })
        #expect(transport.requests.allSatisfy { $0.idempotencyKey == nil && $0.body == nil })
    }

    @Test("A reading that fails leaves it to the server: nothing is known, so the actions stay offered")
    func unknownPermissionIsOffered() async {
        let unreachable = ScriptedTransport((404, Data("<html></html>".utf8)))
        let unknown = makeFlow(unreachable, phone: PhoneClipboard(nil))
        await unknown.loadPermission()
        #expect(unknown.permission == nil)
        #expect(unknown.isOffered)

        let read = ScriptedTransport((200, me(role: "viewer", scopes: ["desktop:clipboard"])))
        let viewer = makeFlow(read, phone: PhoneClipboard(nil))
        await viewer.loadPermission()
        #expect(viewer.permission == DesktopClipboardPermission(role: .known(.viewer), scopes: ["desktop:clipboard"]))
        #expect(!viewer.isOffered)
    }

    // MARK: - The two actions

    @Test("Paste to desktop brings the phone's clipboard with a paste, and says whether it was pasted there")
    func pasteToDesktop() async throws {
        let pasted = ScriptedTransport((200, Data(#"{"text":"copied on the phone","pasted":true}"#.utf8)))
        let flow = makeFlow(pasted, phone: PhoneClipboard("copied on the phone"))
        await flow.pasteToDesktop(agentID: "agent-1")
        #expect(flow.word == .done(.pasted))
        #expect(try object(pasted.requests[0].body) == ["text": "copied on the phone", "paste": true])

        // The box there does not paste directly: the text is on its clipboard, and that is said.
        let notPasted = ScriptedTransport((200, Data(#"{"text":"copied on the phone"}"#.utf8)))
        let notPastedFlow = makeFlow(notPasted, phone: PhoneClipboard("copied on the phone"))
        await notPastedFlow.pasteToDesktop(agentID: "agent-1")
        #expect(notPastedFlow.word == .done(.copiedToDesktop))
    }

    @Test("An empty phone clipboard is said so, and nothing is sent")
    func emptyPhoneClipboard() async {
        for empty in [nil, ""] as [String?] {
            let transport = ScriptedTransport()
            let flow = makeFlow(transport, phone: PhoneClipboard(empty))
            await flow.pasteToDesktop(agentID: "agent-1")
            #expect(flow.word == .refused(.emptyClipboard), "\(String(describing: empty))")
            #expect(transport.requests.isEmpty)
        }
    }

    @Test("Copy from desktop puts the desktop's text on the phone as it is, once, and keeps no word of it")
    func copyFromDesktop() async throws {
        let transport = ScriptedTransport((200, Data(#"{"text":"a password from the desktop"}"#.utf8)))
        let phone = PhoneClipboard(nil)
        let flow = makeFlow(transport, phone: phone)

        await flow.copyFromDesktop(agentID: "agent-1")
        #expect(phone.written == ["a password from the desktop"])
        #expect(flow.word == .done(.copiedToPhone))
        #expect(transport.requests.map(\.path) == [Self.clipboardPath])
        #expect(try body(transport.requests[0]) == "{}")
    }

    @Test("An empty desktop clipboard puts nothing on the phone")
    func emptyDesktopClipboard() async {
        let transport = ScriptedTransport((200, Data(#"{"text":""}"#.utf8)))
        let phone = PhoneClipboard("still here")
        let flow = makeFlow(transport, phone: phone)

        await flow.copyFromDesktop(agentID: "agent-1")
        #expect(flow.word == .done(.desktopClipboardEmpty))
        #expect(phone.written.isEmpty)
        #expect(phone.text == "still here")
    }

    @Test("A refusal is the server's word for it, and the phone's clipboard is not touched")
    func refusalLeavesThePhoneAlone() async {
        let transport = ScriptedTransport(
            (403, refusal(403, "desktop-clipboard-refused")),
            (404, refusal(404, "api-operation-unknown"))
        )
        let phone = PhoneClipboard("still here")
        let flow = makeFlow(transport, phone: phone)

        await flow.pasteToDesktop(agentID: "agent-1")
        #expect(flow.word == .refused(.driveRoleRequired))
        await flow.copyFromDesktop(agentID: "agent-1")
        #expect(flow.word == .refused(.serverTooOld))
        #expect(phone.written.isEmpty)
        #expect(phone.text == "still here")
    }

    @Test("One request at a time: the second ask while one is under way is dropped, and the word of the one before is not kept")
    func oneAtATime() async {
        let transport = HeldTransport()
        let flow = makeFlow(transport, phone: PhoneClipboard("copied on the phone"))

        let first = Task { await flow.pasteToDesktop(agentID: "agent-1") }
        await transport.reached.wait()
        #expect(flow.isBusy)
        #expect(flow.word == nil)

        await flow.copyFromDesktop(agentID: "agent-1")
        #expect(transport.requests == 1)

        transport.release.open()
        await first.value
        #expect(!flow.isBusy)
        #expect(flow.word == .done(.pasted))
    }

    // MARK: - The screen

    @Test("The picture offers the actions for the desktop on the line, and takes them back when it ends")
    func offeredWhileWatching() async {
        let ticket = Data("""
            {"ticket":"view-token","path":"/desktop/box/agent-1/websockify?ticket=view-token","relayPath":"/vnc-ro/0/websockify?ticket=view-token","mode":"view","expiresInSeconds":60,"expiresAt":"2030-01-01T00:00:00Z"}
            """.utf8)
        let transport = ScriptedTransport((200, ticket))
        let origin = URL(string: "https://org.example")!
        let viewerClient = ReadOnlyDesktopClient(transport: transport, route: .organization(origin: origin), streamOpener: SilentOpener())
        let model = ReadOnlyDesktopViewerModel(
            client: viewerClient,
            agents: [ReadOnlyDesktopAgent(id: "agent-1", name: "Coder"), ReadOnlyDesktopAgent(id: "agent-2", name: "Writer")]
        )
        #expect(!model.isWatching)
        #expect(model.watchingAgentID == nil)

        await model.startWatching()
        #expect(model.isWatching)
        #expect(model.watchingAgentID == "agent-1")

        await model.disconnect()
        #expect(!model.isWatching)
        #expect(model.watchingAgentID == nil)

        // The screen builds with the actions and without them.
        _ = ReadOnlyDesktopViewerScreen(client: viewerClient, agents: [], clipboard: makeFlow(transport, phone: PhoneClipboard(nil)))
        _ = ReadOnlyDesktopViewerScreen(client: viewerClient, agents: [])
        _ = ReadOnlyDesktopViewerScreen.demoFixture
    }

    private struct SilentOpener: ReadOnlyDesktopStreamOpening {
        func open(ticket: DesktopTicket, route: ReadOnlyDesktopRoute) async throws -> any ReadOnlyDesktopByteStream {
            SilentStream()
        }
    }

    /// A stream that says nothing until it is closed.
    private struct SilentStream: ReadOnlyDesktopByteStream {
        func send(_ message: ReadOnlyRFBClientMessage) async throws {}

        func receive() async throws -> Data? {
            try await Task.sleep(for: .seconds(30))
            return nil
        }

        func close() async {}
    }
}
