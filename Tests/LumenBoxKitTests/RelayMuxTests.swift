import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxRelay
@testable import LumenBoxTransport

/// Thread-safe collector for callbacks fired from the mux actor.
private final class Collector<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Value] = []

    func append(_ value: Value) {
        lock.withLock { items.append(value) }
    }

    var all: [Value] {
        lock.withLock { items }
    }
}

private final class WireTap: @unchecked Sendable {
    private let lock = NSLock()
    private var captured: [Data] = []

    func append(_ wire: Data) {
        lock.withLock { captured.append(wire) }
    }

    var frames: [Data] {
        lock.withLock { captured }
    }
}

/// Order-preserving in-memory wire between two muxes. Unstructured `Task`s are not guaranteed to
/// run in creation order, and Noise records must arrive in send order, so frames go through one
/// `AsyncStream` with a single consumer instead.
private final class WirePipe: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<Data>.Continuation?
    private var buffered: [Data] = []

    func attach(sink: RelayMux) {
        var continuation: AsyncStream<Data>.Continuation!
        let stream = AsyncStream<Data> { continuation = $0 }
        let pending: [Data] = lock.withLock {
            self.continuation = continuation
            let pending = buffered
            buffered.removeAll()
            return pending
        }
        for wire in pending { continuation.yield(wire) }
        Task {
            for await wire in stream {
                await sink.receiveWire(wire)
            }
        }
    }

    func send(_ wire: Data) {
        let ready: AsyncStream<Data>.Continuation? = lock.withLock {
            guard let continuation else {
                buffered.append(wire)
                return nil
            }
            return continuation
        }
        ready?.yield(wire)
    }
}

private struct Boom: LocalizedError {
    var errorDescription: String? { "boom" }
}

@Suite("RelayMux mirrors src/mobile-relay/mux.ts", .timeLimit(.minutes(1)))
struct RelayMuxTests {
    @Test("An attachment record and its content link both travel through Relay")
    @MainActor
    func conversationAttachment() async throws {
        let world = try World.make()
        defer { world.cleanup() }
        let fixture = AttachmentFixture(id: "at_relay", bytes: Data(repeating: 0xab, count: 96 * 1_024))
        let record = try fixture.record()
        let requests = Collector<VirtualHttpRequest>()
        let pair = try makePair(hostHandlers: RelayMux.HostHandlers(onHttpRequest: { request, _ in
            requests.append(request)
            switch (request.method, request.path) {
            case ("GET", fixture.path): return HostHttpResponse(status: 200, body: .buffered(record))
            case ("GET", fixture.link): return HostHttpResponse(status: 200, body: .buffered(fixture.bytes))
            default: return HostHttpResponse(status: 404)
            }
        }))
        let loader = BoardFlow(connectionId: "personal-mac", store: world.store, transportProvider: {
            RelayMuxTransport(mux: pair.client)
        })
        let file = try await loader.file(of: fixture.card(), in: fixture.conversation)
        #expect(file.data == fixture.bytes)
        #expect(requests.all.map(\.path) == [fixture.path, fixture.link])
        #expect(requests.all.last?.headers.isEmpty == true)
        await pair.client.close()
        await pair.host.close()
    }

    @Test func sendTraceInsideEncryptedRequest() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = JourneyFixture(root)
        fixture.trace()
        let requests = Collector<VirtualHttpRequest>()
        let pair = try makePair(hostHandlers: RelayMux.HostHandlers(onHttpRequest: { request, _ in
            requests.append(request)
            return HostHttpResponse(status: 200)
        }))
        let transport = RelayMuxTransport(mux: pair.client)
        for key in ["first", "second"] {
            fixture.store.submitted(key)
            let request = TransportRequest(method: "POST", path: "/api/v1/conversations", idempotencyKey: key)
                .tracingSends(in: fixture.store)
            _ = try await transport.send(request)
            _ = try await transport.send(request)
        }
        let traces = requests.all.compactMap { $0.headers["x-lumenbox-send-trace"] }
        try #require(traces.count == 4)
        #expect(traces[0] == traces[1])
        #expect(traces[2] == traces[3])
        #expect(traces[0] != traces[2])
        await pair.client.close()
        await pair.host.close()
    }

    /// Two multiplexers wired in memory through a real `Noise_IK` session pair.
    private func makePair(
        hostHandlers: RelayMux.HostHandlers,
        clientWindow: Int = RelayMux.defaultInitialWindowBytes,
        hostWindow: Int = RelayMux.defaultInitialWindowBytes,
        onHostSleeping: (@Sendable (HostSleepingNotice) -> Void)? = nil
    ) throws -> (client: RelayMux, host: RelayMux) {
        let sessions = try LoopbackSessionPair()
        let clientToHost = WirePipe()
        let hostToClient = WirePipe()
        let client = RelayMux(
            role: .client,
            session: sessions.takeInitiator(),
            sendWire: { wire in clientToHost.send(wire) },
            initialWindowBytes: clientWindow,
            onHostSleeping: onHostSleeping
        )
        let host = RelayMux(
            role: .host,
            session: sessions.takeResponder(),
            sendWire: { wire in hostToClient.send(wire) },
            handlers: hostHandlers,
            deviceId: "dev_test",
            initialWindowBytes: hostWindow
        )
        clientToHost.attach(sink: host)
        hostToClient.attach(sink: client)
        return (client, host)
    }

    /// Decoded JSON of a control frame.
    private func encoded(_ frame: RelayControlFrame) -> NSDictionary? {
        json(frame.encode())
    }

    private func expected(_ text: String) -> NSDictionary? {
        json(Data(text.utf8))
    }

    private func json(_ data: Data) -> NSDictionary? {
        guard let object = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return NSDictionary(dictionary: object as? [String: Any] ?? [:])
    }

    private func decode(_ text: String) throws -> RelayControlFrame? {
        try RelayControlFrame.decode(Data(text.utf8))
    }

    private func neverEndingBody() -> HostHttpResponse {
        HostHttpResponse(status: 200, body: .streamed(AsyncThrowingStream { _ in }))
    }

    @Test("Control frames carry exactly the server's field names and value shapes")
    func controlFrameCodecMatchesServer() throws {
        // To the byte, as `JSON.stringify` writes them on the server: fields in order, `/` as it is,
        // header names sorted, and `"` `\` and the controls escaped.
        #expect(
            RelayControlFrame.httpRequest(streamId: 1, method: "GET", path: "/api/v1/meta", headers: ["accept": "application/json"], hasBody: false).encode()
                == Data(#"{"type":"http_request","streamId":1,"method":"GET","path":"/api/v1/meta","headers":{"accept":"application/json"},"hasBody":false}"#.utf8)
        )
        #expect(
            RelayControlFrame.httpRequest(streamId: 3, method: "POST", path: "/api/v1/x", headers: ["zeta": "1", "alpha": "2", "Beta": "3"], hasBody: true).encode()
                == Data(#"{"type":"http_request","streamId":3,"method":"POST","path":"/api/v1/x","headers":{"Beta":"3","alpha":"2","zeta":"1"},"hasBody":true}"#.utf8)
        )
        #expect(
            RelayControlFrame.streamReset(streamId: 7, error: "a \"quoted\" \\ path, a line\nbreak, a\ttab, a\u{01}control and 中文").encode()
                == Data(#"{"type":"stream_reset","streamId":7,"error":"a \"quoted\" \\ path, a line\nbreak, a\ttab, a\u0001control and 中文"}"#.utf8)
        )
        #expect(RelayControlFrame.hostSleeping(at: "2026-11-28T10:00:00.000Z", reason: "suspend").encode() == Data(#"{"type":"host_sleeping","at":"2026-11-28T10:00:00.000Z","reason":"suspend"}"#.utf8))

        #expect(
            encoded(.httpRequest(streamId: 1, method: "POST", path: "/api/v1/conversations/c1/stop", headers: ["idempotency-key": "idem-1"], hasBody: true))
                == expected(#"{"type":"http_request","streamId":1,"method":"POST","path":"/api/v1/conversations/c1/stop","headers":{"idempotency-key":"idem-1"},"hasBody":true}"#)
        )
        #expect(
            encoded(.httpResponse(streamId: 3, status: 200, headers: ["content-type": "application/json"], hasBody: false))
                == expected(#"{"type":"http_response","streamId":3,"status":200,"headers":{"content-type":"application/json"},"hasBody":false}"#)
        )
        #expect(
            encoded(.streamOpen(streamId: 5, target: "vnc-ro", path: "/desktop/0/websockify", headers: [:]))
                == expected(#"{"type":"stream_open","streamId":5,"target":"vnc-ro","path":"/desktop/0/websockify"}"#)
        )
        #expect(encoded(.streamEnd(streamId: 7)) == expected(#"{"type":"stream_end","streamId":7}"#))
        #expect(encoded(.streamReset(streamId: 7, error: "boom")) == expected(#"{"type":"stream_reset","streamId":7,"error":"boom"}"#))
        #expect(encoded(.streamOpened(streamId: 9)) == expected(#"{"type":"stream_opened","streamId":9}"#))
        #expect(encoded(.windowUpdate(streamId: 11, deltaBytes: 4096)) == expected(#"{"type":"window_update","streamId":11,"deltaBytes":4096}"#))
        #expect(
            encoded(.hostSleeping(at: "2026-11-27T12:00:00.000Z", reason: "suspend"))
                == expected(#"{"type":"host_sleeping","at":"2026-11-27T12:00:00.000Z","reason":"suspend"}"#)
        )

        // Frames the Node host sends decode into the same shapes; unknown fields are ignored.
        #expect(
            try decode(#"{"type":"http_response","streamId":1,"status":201,"headers":{"x":"y"},"hasBody":true,"futureField":1}"#)
                == .httpResponse(streamId: 1, status: 201, headers: ["x": "y"], hasBody: true)
        )
        #expect(try decode(#"{"type":"stream_end","streamId":1}"#) == .streamEnd(streamId: 1))
        #expect(
            try decode(#"{"type":"host_sleeping","at":"2026-11-27T12:00:00.000Z","reason":"suspend"}"#)
                == .hostSleeping(at: "2026-11-27T12:00:00.000Z", reason: "suspend")
        )
        #expect(try decode(#"{"type":"stream_reset","streamId":1}"#) == .streamReset(streamId: 1, error: "stream_reset"))
        // Unknown frame types and non-positive or fractional credits are ignored, as on the server.
        #expect(try decode(#"{"type":"future_frame","streamId":1}"#) == nil)
        #expect(try decode(#"{"type":"window_update","streamId":1,"deltaBytes":0}"#) == nil)
        #expect(try decode(#"{"type":"window_update","streamId":1,"deltaBytes":1.5}"#) == nil)
        // Malformed control payloads are protocol errors.
        #expect(throws: RelayMuxError.self) { try decode("[1,2]") }
        #expect(throws: RelayMuxError.self) { try decode("not json") }
        #expect(throws: RelayMuxError.self) { try decode(#"{"type":"stream_end"}"#) }
    }

    @Test("Client frames carry the kind, streamId, and JSON that mux.ts emits")
    func clientWireFormatMatchesServer() async throws {
        let sessions = try LoopbackSessionPair()
        let responder = sessions.takeResponder()
        let tap = WireTap()
        let client = RelayMux(role: .client, session: sessions.takeInitiator(), sendWire: { tap.append($0) })
        let request = Task {
            try await client.request(
                VirtualHttpRequest(method: "POST", path: "/api/v1/conversations/c1/stop", headers: ["idempotency-key": "idem-1"], body: Data("{}".utf8))
            )
        }
        // No host answers, so the call stays pending until the mux closes; its frames are already out.
        for _ in 0..<200 where tap.frames.count < 3 {
            try await Task.sleep(for: .milliseconds(10))
        }
        await client.close()
        _ = try? await request.value
        let frames = tap.frames
        try #require(frames.count == 3)

        let head = try RecordFramer.openRecord(cipher: responder.receive, wire: frames[0])
        #expect(head.kind == RecordFramer.kindControl)
        #expect(head.streamId == 0)
        #expect(
            json(head.payload) == expected(
                #"{"type":"http_request","streamId":1,"method":"POST","path":"/api/v1/conversations/c1/stop","headers":{"idempotency-key":"idem-1"},"hasBody":true}"#
            )
        )
        let body = try RecordFramer.openRecord(cipher: responder.receive, wire: frames[1])
        #expect(body.kind == RecordFramer.kindBinary)
        #expect(body.streamId == 1)
        #expect(body.payload == Data("{}".utf8))
        let tail = try RecordFramer.openRecord(cipher: responder.receive, wire: frames[2])
        #expect(tail.kind == RecordFramer.kindControl)
        #expect(tail.streamId == 0)
        #expect(json(tail.payload) == expected(#"{"type":"stream_end","streamId":1}"#))
    }

    @Test("Concurrent virtual requests, streamed bodies, and duplex streams round-trip on odd client stream ids")
    func requestsAndStreamsRoundTrip() async throws {
        let pair = try makePair(
            hostHandlers: RelayMux.HostHandlers(
                onHttpRequest: { request, context in
                    if request.path == "/api/v1/events" {
                        return HostHttpResponse(
                            status: 200,
                            body: .streamed(
                                AsyncThrowingStream { continuation in
                                    continuation.yield(Data("event: a\n\n".utf8))
                                    continuation.yield(Data("event: b\n\n".utf8))
                                    continuation.finish()
                                }
                            )
                        )
                    }
                    let echo = "\(request.method) \(request.path) \(request.body.map { String(decoding: $0, as: UTF8.self) } ?? "") \(context.deviceId ?? "-")"
                    return HostHttpResponse(status: 201, headers: ["content-type": "text/plain"], body: .buffered(Data(echo.utf8)))
                },
                onOpenStream: { _, stream, _ in
                    try await stream.send(Data("hello ".utf8), binary: false)
                    try await stream.send(Data([0x00, 0x01, 0x02]))
                    await stream.close()
                }
            )
        )

        let stream = try await pair.client.openStream(VirtualStreamRequest(target: .vncRO, path: "/desktop/0/websockify"))
        #expect(stream.streamId == 1)
        let first = Task { try await pair.client.request(VirtualHttpRequest(method: "GET", path: "/api/v1/meta")) }
        let second = Task { try await pair.client.request(VirtualHttpRequest(method: "POST", path: "/api/v1/inbox", body: Data("{}".utf8))) }
        let third = Task { try await pair.client.request(VirtualHttpRequest(method: "GET", path: "/api/v1/events")) }

        let meta = try await first.value
        #expect(meta == VirtualHttpResponse(status: 201, headers: ["content-type": "text/plain"], body: Data("GET /api/v1/meta  dev_test".utf8)))
        let inbox = try await second.value
        #expect(inbox.body == Data("POST /api/v1/inbox {} dev_test".utf8))
        let events = try await third.value
        #expect(events.body == Data("event: a\n\nevent: b\n\n".utf8))

        var received = Data()
        var binaries: [Bool] = []
        for await chunk in stream.chunks {
            received.append(chunk.data)
            binaries.append(chunk.binary)
        }
        #expect(received == Data("hello ".utf8) + Data([0x00, 0x01, 0x02]))
        #expect(binaries == [false, true])
        let outcome = await stream.onClose()
        #expect(outcome == StreamCloseOutcome.peerEnd)
        await pair.client.close()
        await pair.host.close()
    }

    @Test("A host without handlers answers 404 and refuses streams with streams_unsupported")
    func hostWithoutHandlers() async throws {
        let pair = try makePair(hostHandlers: RelayMux.HostHandlers())
        let response = try await pair.client.request(VirtualHttpRequest(method: "GET", path: "/api/v1/meta"))
        #expect(response == VirtualHttpResponse(status: 404, headers: ["content-type": "application/json"]))
        await #expect(throws: RelayMuxError.streamReset(streamId: 3, reason: "streams_unsupported")) {
            try await pair.client.openStream(VirtualStreamRequest(target: .events, path: "/api/v1/events"))
        }
        await pair.client.close()
        await pair.host.close()
    }

    @Test("A sender pauses at its window until the reader returns credit, then completes")
    func receiveWindowAppliesBackpressure() async throws {
        let sentAll = Gate()
        let payload = Data(repeating: 0xab, count: 32 * 1024)
        let pair = try makePair(
            hostHandlers: RelayMux.HostHandlers(
                onOpenStream: { _, stream, _ in
                    try await stream.send(payload)
                    sentAll.open()
                    await stream.close()
                }
            ),
            hostWindow: 4096
        )
        let stream = try await pair.client.openStream(VirtualStreamRequest(target: .vncRO, path: "/desktop/0/websockify"))

        // Nobody reads: the host can push at most one 4 KiB window.
        try await Task.sleep(for: .milliseconds(200))
        #expect(!sentAll.isOpen)
        #expect(stream.closeOutcome == nil)

        // Reading returns credit chunk by chunk, so the send finishes and the stream ends cleanly.
        var received = 0
        for await chunk in stream.chunks {
            received += chunk.data.count
        }
        #expect(received == payload.count)
        await sentAll.wait()
        let outcome = await stream.onClose()
        #expect(outcome == StreamCloseOutcome.peerEnd)
        // A drained stream reports nil from next() and never re-delivers.
        let drained = await stream.next()
        #expect(drained == nil)
        await pair.client.close()
        await pair.host.close()
    }

    @Test("Unauthenticated EOF truncates pending calls and open streams")
    func transportClosedTruncates() async throws {
        let pair = try makePair(
            hostHandlers: RelayMux.HostHandlers(
                onHttpRequest: { request, _ in
                    request.path == "/api/v1/slow" ? neverEndingBody() : HostHttpResponse(status: 200, body: .buffered(Data("ok".utf8)))
                },
                onOpenStream: { _, stream, _ in
                    try await stream.send(Data([0x01]))
                    // Deliberately no close(): the stream stays open.
                }
            )
        )
        let stream = try await pair.client.openStream(VirtualStreamRequest(target: .events, path: "/api/v1/events"))
        #expect(stream.streamId == 1)
        var chunks = stream.chunks.makeAsyncIterator()
        let first = await chunks.next()
        #expect(first?.data == Data([0x01]))
        let pending = Task { try await pair.client.request(VirtualHttpRequest(method: "GET", path: "/api/v1/slow")) }
        // Give the host a moment to accept the request before pulling the plug.
        try await Task.sleep(for: .milliseconds(150))

        await pair.client.transportClosed()

        await #expect(throws: RelayMuxError.streamTruncated(streamId: 3)) { try await pending.value }
        let outcome = await stream.onClose()
        #expect(outcome == StreamCloseOutcome.truncated)
        await #expect(throws: RelayMuxError.muxClosed) {
            try await pair.client.request(VirtualHttpRequest(method: "GET", path: "/api/v1/meta"))
        }
        await pair.host.close()
    }

    @Test("stream_reset fails the pending call, and host_sleeping reaches the callback")
    func resetAndHostSleeping() async throws {
        let notices = Collector<HostSleepingNotice>()
        let pair = try makePair(
            hostHandlers: RelayMux.HostHandlers(onHttpRequest: { _, _ in throw Boom() }),
            onHostSleeping: { notices.append($0) }
        )
        await #expect(throws: RelayMuxError.streamReset(streamId: 1, reason: "boom")) {
            try await pair.client.request(VirtualHttpRequest(method: "GET", path: "/api/v1/meta"))
        }
        await pair.host.notifyHostSleeping(reason: "suspend", at: "2026-11-27T12:00:00Z")
        for _ in 0..<200 where notices.all.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(notices.all == [HostSleepingNotice(at: "2026-11-27T12:00:00Z", reason: "suspend")])
        await pair.client.close()
        await pair.host.close()
    }

    @Test("Cancelling a request task fails that call without touching the mux")
    func cancellationFailsOnlyThatRequest() async throws {
        let pair = try makePair(
            hostHandlers: RelayMux.HostHandlers(
                onHttpRequest: { request, _ in
                    request.path == "/api/v1/slow" ? neverEndingBody() : HostHttpResponse(status: 200, body: .buffered(Data("ok".utf8)))
                }
            )
        )
        let slow = Task { try await pair.client.request(VirtualHttpRequest(method: "GET", path: "/api/v1/slow")) }
        try await Task.sleep(for: .milliseconds(100))
        slow.cancel()
        await #expect(throws: CancellationError.self) { try await slow.value }
        let quick = try await pair.client.request(VirtualHttpRequest(method: "GET", path: "/api/v1/meta"))
        #expect(quick.body == Data("ok".utf8))
        await pair.client.close()
        await pair.host.close()
    }

    @Test("A record that fails to authenticate closes the mux and reports the protocol error")
    func tamperedWireRecordClosesMux() async throws {
        let errors = Collector<String>()
        let sessions = try LoopbackSessionPair()
        let client = RelayMux(
            role: .client,
            session: sessions.takeInitiator(),
            sendWire: { _ in },
            onProtocolError: { errors.append(String(describing: $0)) }
        )
        let host = RelayMux(role: .host, session: sessions.takeResponder(), sendWire: { _ in })
        let pending = Task { try await client.request(VirtualHttpRequest(method: "GET", path: "/api/v1/meta")) }
        try await Task.sleep(for: .milliseconds(100))
        var forged = Data([0x00, 0x1a])
        forged.append(Data(repeating: 0xee, count: 0x1a))
        await client.receiveWire(forged)
        // The pending call fails with the AEAD failure itself, not as a mere truncation.
        await #expect(throws: NoiseRelayError.decryptionFailed) { try await pending.value }
        #expect(errors.all == [String(describing: NoiseRelayError.decryptionFailed)])
        await #expect(throws: RelayMuxError.muxClosed) {
            try await client.request(VirtualHttpRequest(method: "GET", path: "/api/v1/meta"))
        }
        await client.close()
        await host.close()
    }
}
