import Foundation

/// One event of a `text/event-stream` (`ServerSentEvents`): its name, its data with its `data:`
/// lines joined by newlines, and its `id` when it carried one.
public struct ServerEvent: Sendable, Equatable {
    public let name: String?
    public let data: String
    public let id: String?

    public init(name: String?, data: String, id: String? = nil) {
        self.name = name
        self.data = data
        self.id = id
    }
}

/// A server's `text/event-stream`, parsed: what a stream of the `/api/v1` is read through, over
/// HTTPS (`URLSession`) and over a personal Mac's relay alike.
public protocol ServerEventStream: Sendable {
    /// The next event, or nil once the server ended the stream.
    func next() async throws -> ServerEvent?
    /// Ends the stream; what was buffered is dropped.
    func close() async
}

/// A transport that also opens the server's streams (`GET /events`,
/// `GET /conversations/{id}/stream`): a request answered with `text/event-stream`, which does not
/// end on its own, rather than with a body.
public protocol StreamingTransport: APITransport {
    /// The stream of a request, past its refusal: one that is not answered `2xx` throws it.
    func openEvents(_ request: TransportRequest) async throws -> any ServerEventStream
}

/// The server's answer to a stream's request, when it refused it.
public struct StreamRefusal: Error, Sendable, Equatable {
    public let status: Int
    /// The answer's body.
    public let body: String

    public init(status: Int, body: String) {
        self.status = status
        self.body = body
    }
}

/// A wire's bytes as they come: a personal Mac's relay stream, once its answer's head is read off.
public protocol ByteChunkSource: Sendable {
    /// The next chunk, or nil at the wire's end.
    func nextChunk() async -> Data?
    func close() async
}

/// `text/event-stream` as the wire carries it (`docs/110 §2`, and the WHATWG stream's grammar):
/// lines of `field: value`, an event ended by a blank line, a line starting `:` a comment — the
/// server's `: ping` every twenty seconds.
public enum ServerSentEvents {
    /// One stream's parser, fed a line at a time.
    public struct Parser: Sendable {
        private var name: String?
        private var data: [String] = []
        private var id: String?
        private var firstLine = true

        public init() {}

        /// A line as it ended on the wire, without its end. The event, once its blank line came.
        public mutating func feed(_ line: String) -> ServerEvent? {
            var line = Substring(line)
            if line.hasSuffix("\r") { line = line.dropLast() }
            if firstLine, line.hasPrefix("\u{FEFF}") { line = line.dropFirst() }
            firstLine = false
            if line.isEmpty { return take() }
            if line.hasPrefix(":") { return nil }
            let colon = line.firstIndex(of: ":") ?? line.endIndex
            let field = line[line.startIndex..<colon]
            var value = colon < line.endIndex ? line[line.index(after: colon)...] : Substring()
            if value.hasPrefix(" ") { value = value.dropFirst() }
            switch field {
            case "event": name = String(value)
            case "data": data.append(String(value))
            case "id": if !value.contains("\0") { id = String(value) }
            default: break
            }
            return nil
        }

        /// What was gathered without a closing blank line is not an event.
        private mutating func take() -> ServerEvent? {
            defer {
                name = nil
                data = []
            }
            guard !data.isEmpty else { return nil }
            return ServerEvent(name: name, data: data.joined(separator: "\n"), id: id)
        }
    }

    /// Cuts chunks of the wire's bytes into lines. A newline is a byte of its own in UTF-8, so a
    /// line cut at one is whole; what follows the last newline waits for the rest of it.
    public struct LineSplitter: Sendable {
        private var pending = Data()

        public init() {}

        public mutating func feed(_ chunk: Data) -> [String] {
            pending.append(chunk)
            var lines: [String] = []
            var start = pending.startIndex
            while let newline = pending[start...].firstIndex(of: 0x0A) {
                lines.append(String(decoding: pending[start..<newline], as: UTF8.self))
                start = pending.index(after: newline)
            }
            if start > pending.startIndex {
                pending = Data(pending[start...])
            }
            return lines
        }

        /// Feeds one byte without reallocating the pending buffer on every byte.
        public mutating func feed(_ byte: UInt8) -> String? {
            if byte == 0x0A {
                let line = String(decoding: pending, as: UTF8.self)
                pending.removeAll(keepingCapacity: true)
                return line
            }
            pending.append(byte)
            return nil
        }
    }
}

/// A stream over lines as a source brings them off the wire. The source runs on its own task from
/// the first read until the wire ends or the stream is closed, and is cancelled on close; lines are
/// read one at a time, in the order they came.
public actor LineSourceEventStream: ServerEventStream {
    private enum Line: Sendable { case line(String), end }

    private var buffered: [String] = []
    private var failure: Error?
    private var ended = false
    private var waiting: CheckedContinuation<Line, any Error>?
    private var source: Task<Void, Never>?
    private let produce: Producer
    private let sourceClose: (@Sendable () async -> Void)?
    private var parser = ServerSentEvents.Parser()

    /// - yield: hands over a line and returns once it is taken into the stream, so lines keep their order.
    /// - finish: the wire ended, with its error when it ended in one.
    public typealias Producer = @Sendable (_ yield: @Sendable (String) async -> Void, _ finish: @Sendable (Error?) async -> Void) async -> Void

    /// - Parameters:
    ///   - produce: brings the lines, then finishes. It returns once its task is cancelled.
    ///   - close: ends the source's own resource, as a relay stream; called by `close()`.
    public init(produce: @escaping Producer, close: (@Sendable () async -> Void)? = nil) {
        self.produce = produce
        sourceClose = close
    }

    public func next() async throws -> ServerEvent? {
        startIfNeeded()
        while true {
            guard let line = try await nextLine() else { return nil }
            if let event = parser.feed(line) { return event }
        }
    }

    public func close() async {
        guard !ended else { return }
        ended = true
        source?.cancel()
        waiting?.resume(returning: .end)
        waiting = nil
        buffered = []
        await sourceClose?()
    }

    private func startIfNeeded() {
        guard source == nil, !ended else { return }
        source = Task {
            await produce({ line in await self.yield(line) }, { error in await self.finish(error) })
        }
    }

    private func nextLine() async throws -> String? {
        if !buffered.isEmpty { return buffered.removeFirst() }
        guard !ended else {
            if let failure { throw failure }
            return nil
        }
        if Task.isCancelled {
            await close()
            return nil
        }
        let next: Line = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if !buffered.isEmpty {
                    continuation.resume(returning: .line(buffered.removeFirst()))
                } else if ended || Task.isCancelled {
                    continuation.resume(returning: .end)
                } else {
                    waiting?.resume(returning: .end)
                    waiting = continuation
                }
            }
        } onCancel: {
            Task { await self.close() }
        }
        switch next {
        case .line(let line): return line
        case .end:
            if let failure { throw failure }
            return nil
        }
    }

    private func yield(_ line: String) {
        if ended { return }
        if let waiting {
            self.waiting = nil
            waiting.resume(returning: .line(line))
        } else {
            buffered.append(line)
        }
    }

    private func finish(_ error: Error?) {
        guard !ended else { return }
        ended = true
        failure = error
        waiting?.resume(returning: .end)
        waiting = nil
    }
}

extension ServerEventStream where Self == LineSourceEventStream {
    /// Over `URLSession`: the request's answer must be `2xx`, else it is the refusal thrown, with
    /// its body (up to 64 KiB) read off for the message.
    public static func overURLSession(_ urlRequest: URLRequest, session: URLSession = .shared) async throws -> any ServerEventStream {
        let (bytes, response) = try await session.bytes(for: urlRequest)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(http.statusCode) else {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count >= 64 * 1024 { break }
            }
            throw StreamRefusal(status: http.statusCode, body: String(decoding: body, as: UTF8.self))
        }
        // Cut into lines here rather than with `bytes.lines`, which keeps back a line that ends the
        // answer — and the blank one is what ends an event.
        return LineSourceEventStream(produce: { yield, finish in
            do {
                var splitter = ServerSentEvents.LineSplitter()
                for try await byte in bytes {
                    if let line = splitter.feed(byte) { await yield(line) }
                }
                await finish(nil)
            } catch {
                await finish(error)
            }
        })
    }

    /// Over a wire's bytes. The source is closed when its wire ends, as when the stream is.
    public static func overChunks(_ source: any ByteChunkSource) -> any ServerEventStream {
        LineSourceEventStream(produce: { yield, finish in
            var splitter = ServerSentEvents.LineSplitter()
            while let chunk = await source.nextChunk() {
                for line in splitter.feed(chunk) { await yield(line) }
            }
            await source.close()
            await finish(nil)
        }, close: { await source.close() })
    }
}
