import Foundation
import Network
import Testing
@testable import LumenBoxTransport

/// `text/event-stream` as the server sends it (`docs/110 §2`; `GET /events`,
/// `GET /conversations/{id}/stream`): parsed a line at a time, cut from the wire's bytes, and read
/// over a personal Mac's relay and over `URLSession` alike.
@Suite("text/event-stream", .timeLimit(.minutes(2)))
@MainActor
struct ServerSentEventsTests {
    private typealias Parser = ServerSentEvents.Parser

    private func data(_ text: String) -> Data { Data(text.utf8) }

    // MARK: - Parsing

    @Test("An event is its lines until a blank one: the name, the data lines joined, and the id")
    func parsing() throws {
        var parser = Parser()
        #expect(try parser.feed(": ping") == nil, "a comment")
        #expect(try parser.feed("event: text") == nil)
        #expect(try parser.feed("data: {\"kind\":\"text\",") == nil)
        #expect(try parser.feed("data: \"text\":{\"delta\":\"Hi\"}}") == nil)
        #expect(try parser.feed("id: 42") == nil)
        #expect(try parser.feed("") == ServerEvent(name: "text", data: "{\"kind\":\"text\",\n\"text\":{\"delta\":\"Hi\"}}", id: "42"))
        #expect(try parser.feed("") == nil, "nothing gathered since")
    }

    @Test("The stream's first line may carry a BOM, lines may end with \\r\\n, one space after the colon goes and no more")
    func lineEndings() throws {
        var parser = Parser()
        #expect(try parser.feed("\u{FEFF}data: one\r") == nil)
        #expect(try parser.feed("data:  two: three\r") == nil, "the rest is the data's")
        #expect(try parser.feed("data:four\r") == nil)
        #expect(try parser.feed("\r") == ServerEvent(name: nil, data: "one\n two: three\nfour", id: nil))
        // The BOM is the stream's, not a line's.
        #expect(try parser.feed("\u{FEFF}data: later") == nil)
        #expect(try parser.feed("") == nil, "no field in it: nothing")
    }

    @Test("A field without a colon has an empty value; an id with a NUL is dropped; what is unknown is nothing")
    func fields() throws {
        var parser = Parser()
        #expect(try parser.feed("event") == nil)
        #expect(try parser.feed("data") == nil)
        #expect(try parser.feed("retry: 3000") == nil)
        #expect(try parser.feed("id: a\0b") == nil)
        #expect(try parser.feed("") == ServerEvent(name: "", data: "", id: nil))
        // The id stays with the stream once set; the name and the data are the event's own.
        var kept = Parser()
        _ = try kept.feed("id: 7")
        _ = try kept.feed("data: first")
        #expect(try kept.feed("") == ServerEvent(name: nil, data: "first", id: "7"))
        _ = try kept.feed("data: second")
        #expect(try kept.feed("") == ServerEvent(name: nil, data: "second", id: "7"))
    }

    // MARK: - Cutting bytes into lines

    @Test("Chunks are cut into lines; what follows the last newline waits for the rest of it")
    func splitting() throws {
        var splitter = ServerSentEvents.LineSplitter()
        #expect(try splitter.feed(data("event: text\nda")) == ["event: text"])
        #expect(try splitter.feed(data("ta: 1\n\n: pi")) == ["data: 1", ""])
        #expect(try splitter.feed(data("ng\n")) == [": ping"])

        // A character cut across chunks is whole in its line: a newline is a byte of its own.
        let bytes = Array(data("é 😀\n"))
        #expect(try splitter.feed(Data(bytes[0..<1])) == [])
        #expect(try splitter.feed(Data(bytes[1..<5])) == [], "inside the emoji")
        #expect(try splitter.feed(Data(bytes[5...])) == ["é 😀"])
        #expect(try splitter.feed(Data()) == [])
    }

    @Test("LineSplitter bounds pending line length in both chunk and byte modes; Parser bounds aggregate event bytes")
    func wireLimits() async throws {
        var chunkSplitter = ServerSentEvents.LineSplitter(maxLineBytes: 8)
        #expect(throws: ServerEventStreamError.lineTooLong) {
            _ = try chunkSplitter.feed(data("0123456789"))
        }

        var byteSplitter = ServerSentEvents.LineSplitter(maxLineBytes: 4)
        for byte in Array(data("abcd")) {
            #expect(try byteSplitter.feed(byte) == nil)
        }
        #expect(throws: ServerEventStreamError.lineTooLong) {
            _ = try byteSplitter.feed(UInt8(ascii: "e"))
        }

        // Over chunks: oversized line fails the stream and closes the source.
        let badWire = ChunkSource([data("0123456789")])
        let limited = LineSourceEventStream.overChunks(badWire, maxLineBytes: 8)
        await #expect(throws: ServerEventStreamError.lineTooLong) {
            _ = try await limited.next()
        }
        #expect(await badWire.closed)

        // Repeated short `data:` lines without a blank line fail once aggregate event bytes exceed the bound.
        let bigEventWire = ChunkSource([data("data: 12345\ndata: 67890\n\n")])
        let boundedEvent = LineSourceEventStream.overChunks(bigEventWire, maxEventBytes: 8)
        await #expect(throws: ServerEventStreamError.eventTooLarge) {
            _ = try await boundedEvent.next()
        }
        #expect(await bigEventWire.closed)
    }

    @Test("LineSourceEventStream applies lossless backpressure when full and unblocks producers on read or close")
    func backpressure() async throws {
        final class Progress: @unchecked Sendable {
            private let lock = NSLock()
            private var _yielded = 0
            private var _finished = false
            var yielded: Int { lock.withLock { _yielded } }
            var finished: Bool { lock.withLock { _finished } }
            func markYielded() { lock.withLock { _yielded += 1 } }
            func markFinished() { lock.withLock { _finished = true } }
        }
        let progress = Progress()
        let stream = LineSourceEventStream(maxBufferedLines: 2, produce: { yield, finish in
            for i in 1...6 {
                await yield("data: \(i)")
                progress.markYielded()
                await yield("")
                progress.markYielded()
            }
            progress.markFinished()
            await finish(nil)
        })

        // Reading one event starts the producer; with maxBufferedLines=2 it must suspend well before all 12 lines.
        let first = try await stream.next()
        #expect(first == ServerEvent(name: nil, data: "1"))
        try await Task.sleep(for: .milliseconds(30))
        #expect(progress.yielded < 12, "producer must suspend under backpressure instead of buffering unboundedly")
        #expect(!progress.finished)

        // Reading another event drains room and preserves exact lossless order.
        let second = try await stream.next()
        #expect(second == ServerEvent(name: nil, data: "2"))

        // Closing releases any suspended producer cleanly without leaking its task.
        await stream.close()
        try await waitUntil { progress.finished }
    }

    // MARK: - Reading

    /// A wire's bytes as the test wrote them, ending — or holding until closed — when they run out.
    private actor ChunkSource: ByteChunkSource {
        private var chunks: [Data]
        private let holds: Bool
        private var held: CheckedContinuation<Data?, Never>?
        private(set) var closed = false

        init(_ chunks: [Data], holds: Bool = false) {
            self.chunks = chunks
            self.holds = holds
        }

        func nextChunk() async -> Data? {
            guard chunks.isEmpty else { return chunks.removeFirst() }
            guard holds, !closed else { return nil }
            return await withCheckedContinuation { held = $0 }
        }

        func close() async {
            closed = true
            held?.resume(returning: nil)
            held = nil
        }
    }

    @Test("Over a wire's bytes: the events in the order they came, the wire's end ending them, and the source closed with the stream")
    func overChunks() async throws {
        let wire = ChunkSource([
            data(": connected\n\nevent: a\ndata: 1\n\nevent: b\ndata: {"),
            data("\"kind\":\"b\"}\n\n"),
        ])
        let stream = LineSourceEventStream.overChunks(wire)
        #expect(try await stream.next() == ServerEvent(name: "a", data: "1"))
        #expect(try await stream.next() == ServerEvent(name: "b", data: "{\"kind\":\"b\"}"))
        #expect(try await stream.next() == nil, "the wire ended")
        #expect(await wire.closed)

        let held = ChunkSource([data("data: 1\n\n")], holds: true)
        let open = LineSourceEventStream.overChunks(held)
        #expect(try await open.next() == ServerEvent(name: nil, data: "1"))
        await open.close()
        #expect(await held.closed)
        #expect(try await open.next() == nil, "closed: nothing more, whatever the wire has")
        await open.close()
    }

    @Test("A complete event followed by an overlong line in the same chunk is delivered before lineTooLong")
    func completeEventDeliveredBeforeLaterLineTooLongInSameChunk() async throws {
        let singleChunk = ChunkSource([data("data: a\n\n123456789")])
        let singleStream = LineSourceEventStream.overChunks(singleChunk, maxLineBytes: 8)
        #expect(try await singleStream.next() == ServerEvent(name: nil, data: "a"))
        await #expect(throws: ServerEventStreamError.lineTooLong) {
            _ = try await singleStream.next()
        }

        let splitChunks = ChunkSource([data("data: a\n\n"), data("123456789")])
        let splitStream = LineSourceEventStream.overChunks(splitChunks, maxLineBytes: 8)
        #expect(try await splitStream.next() == ServerEvent(name: nil, data: "a"))
        await #expect(throws: ServerEventStreamError.lineTooLong) {
            _ = try await splitStream.next()
        }
    }

    @Test("A wire that breaks after its events: the events first, then the break")
    func brokenWire() async throws {
        let stream = LineSourceEventStream(produce: { yield, finish in
            await yield("data: one")
            await yield("")
            await finish(URLError(.networkConnectionLost))
        })
        #expect(try await stream.next() == ServerEvent(name: nil, data: "one"))
        do {
            _ = try await stream.next()
            Issue.record("The break was expected")
        } catch let error as URLError {
            #expect(error.code == .networkConnectionLost)
        }
    }

    @Test("Closing while a line is waited for ends the wait, and nothing arrives after it")
    func closedWhileWaiting() async throws {
        let stream = LineSourceEventStream(produce: { yield, finish in
            try? await Task.sleep(for: .seconds(5))
            await yield("data: late")
            await finish(nil)
        })
        let waiting = Task { try await stream.next() }
        try await Task.sleep(for: .milliseconds(20))
        await stream.close()
        #expect(try await waiting.value == nil)
        #expect(try await stream.next() == nil)
    }

    // MARK: - Over URLSession

    /// Answers each connection from a script, in order: a status, a content type, a body, and
    /// whether the wire stays open for more.
    private final class LoopbackHTTPServer: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "lumenbox.tests.loopback-http")
        private let lock = NSLock()
        private var scripted: [(status: Int, type: String, body: String, keptOpen: Bool)]
        private var requests: [String] = []
        private var connections: [NWConnection] = []
        private var kept: [NWConnection] = []
        var log: [String] = []

        init(_ answers: [(status: Int, type: String, body: String, keptOpen: Bool)]) throws {
            scripted = answers
            listener = try NWListener(using: .tcp, on: .any)
        }

        func start() async throws -> URL {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let resumed = Flag()
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        if !resumed.isRaised {
                            resumed.isRaised = true
                            continuation.resume()
                        }
                    case .failed(let error):
                        if !resumed.isRaised {
                            resumed.isRaised = true
                            continuation.resume(throwing: error)
                        }
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                listener.start(queue: queue)
            }
            let port = try #require(listener.port?.rawValue)
            return try #require(URL(string: "http://127.0.0.1:\(port)"))
        }

        private func accept(_ connection: NWConnection) {
            lock.withLock { connections.append(connection); log.append("accepted") }
            connection.start(queue: queue)
            readHead(of: connection, into: Data())
        }

        private func readHead(of connection: NWConnection, into buffer: Data) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, error in
                guard let self else { return }
                var buffer = buffer
                if let data { buffer.append(data) }
                if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                    self.answer(connection, to: buffer)
                } else if error == nil, connection.state == .ready {
                    self.readHead(of: connection, into: buffer)
                } else {
                    self.lock.withLock { self.log.append("head read ended: \(String(describing: error)) \(connection.state)") }
                }
            }
        }

        private func answer(_ connection: NWConnection, to request: Data) {
            let reply = lock.withLock { () -> (Int, String, String, Bool) in
                requests.append(String(decoding: request, as: UTF8.self))
                return scripted.isEmpty ? (404, "application/json", "{}", false) : scripted.removeFirst()
            }
            let (status, type, body, keptOpen) = reply
            let reason = status == 200 ? "OK" : "No"
            // A wire kept open sends its body in chunks, and ends it with the last chunk, as a
            // proxy in front of the server would; any other states its length.
            let framing = keptOpen ? "transfer-encoding: chunked\r\n" : "content-length: \(body.utf8.count)\r\n"
            let head = "HTTP/1.1 \(status) \(reason)\r\ncontent-type: \(type)\r\n\(framing)\r\n"
            connection.send(content: Data((head + (keptOpen ? chunk(body) : body)).utf8), completion: .contentProcessed { [weak self] _ in
                guard keptOpen else { return }
                self?.lock.withLock { self?.kept.append(connection) }
            })
        }

        /// A piece of a chunked body.
        private func chunk(_ text: String) -> String {
            String(text.utf8.count, radix: 16) + "\r\n" + text + "\r\n"
        }

        /// More on the wires kept open.
        func send(_ text: String) {
            let open = lock.withLock { kept }
            for connection in open {
                connection.send(content: Data(chunk(text).utf8), completion: .contentProcessed { _ in })
            }
        }

        /// Ends the bodies on the wires kept open, with the last chunk.
        func end() {
            let open = lock.withLock { kept }
            for connection in open {
                connection.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { _ in })
            }
        }

        func stop() {
            listener.cancel()
            lock.withLock { connections }.forEach { $0.cancel() }
        }

        var heads: [String] {
            lock.withLock { requests.map { $0.split(separator: "\r\n").first.map(String.init) ?? $0 } }
        }
    }

    @Test("Over URLSession: a 2xx is a stream of lines as they come; anything else is thrown as the refusal, with its body")
    func overURLSession() async throws {
        let refusalBody = "{\"code\":\"api-credential-expired\",\"error\":\"expired\",\"requestId\":\"r-1\"}"
        let server = try LoopbackHTTPServer([
            (200, "text/event-stream", ": connected\n\nevent: text\ndata: {\"kind\":\"text\"}\n\n", true),
            (401, "application/json", refusalBody, false),
        ])
        let base = try await server.start()
        defer { server.stop() }

        let stream = try await LineSourceEventStream.overURLSession(URLRequest(url: base.appendingPathComponent("api/v1/events")))
        #expect(try await stream.next() == ServerEvent(name: "text", data: "{\"kind\":\"text\"}"))
        server.send("id: 9\nevent: ready\ndata: {}\n\n")
        #expect(try await stream.next() == ServerEvent(name: "ready", data: "{}", id: "9"))
        await stream.close()
        try await Task.sleep(for: .milliseconds(20))
        server.end()

        do {
            _ = try await LineSourceEventStream.overURLSession(URLRequest(url: base.appendingPathComponent("api/v1/changes")))
            Issue.record("The refusal was expected")
        } catch let refusal as StreamRefusal {
            #expect(refusal == StreamRefusal(status: 401, body: refusalBody))
        }
        #expect(server.heads == ["GET /api/v1/events HTTP/1.1", "GET /api/v1/changes HTTP/1.1"])
    }

    @Test("Over URLSession: the server ending the stream ends it here too")
    func serverEnds() async throws {
        let server = try LoopbackHTTPServer([(200, "text/event-stream", "data: 1\n\n", false)])
        let base = try await server.start()
        defer { server.stop() }
        let stream = try await LineSourceEventStream.overURLSession(URLRequest(url: base))
        let first = try await stream.next()
        #expect(first == ServerEvent(name: nil, data: "1"), "\(server.heads) accepted=\(server.log)")
        #expect(try await stream.next() == nil)
    }
}
