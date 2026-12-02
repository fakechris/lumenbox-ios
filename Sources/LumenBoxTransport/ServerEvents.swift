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

/// Wire-level bounds enforced while reading a `text/event-stream` so an unbounded line or event
/// without a closing blank line cannot exhaust app memory.
public enum ServerEventStreamError: Error, Sendable, Equatable {
    /// A line exceeded `maxLineBytes` without seeing LF.
    case lineTooLong
    /// Accumulated `data:` bytes in one event exceeded `maxEventBytes` without a closing blank line.
    case eventTooLarge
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
    public static let defaultMaxLineBytes = 256 * 1024
    public static let defaultMaxEventBytes = 1024 * 1024

    /// One stream's parser, fed a line at a time.
    public struct Parser: Sendable {
        private let maxEventBytes: Int
        private var name: String?
        private var data: [String] = []
        private var dataBytes = 0
        private var id: String?
        private var firstLine = true

        public init(maxEventBytes: Int = ServerSentEvents.defaultMaxEventBytes) {
            self.maxEventBytes = max(1, maxEventBytes)
        }

        /// A line as it ended on the wire, without its end. The event, once its blank line came.
        /// Throws `ServerEventStreamError.eventTooLarge` if accumulated `data:` bytes exceed `maxEventBytes`.
        public mutating func feed(_ line: String) throws -> ServerEvent? {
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
            case "data":
                let added = value.utf8.count + (data.isEmpty ? 0 : 1)
                guard dataBytes + added <= maxEventBytes else {
                    name = nil
                    data = []
                    dataBytes = 0
                    throw ServerEventStreamError.eventTooLarge
                }
                dataBytes += added
                data.append(String(value))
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
                dataBytes = 0
            }
            guard !data.isEmpty else { return nil }
            return ServerEvent(name: name, data: data.joined(separator: "\n"), id: id)
        }
    }

    /// Cuts chunks of the wire's bytes into lines. A newline is a byte of its own in UTF-8, so a
    /// line cut at one is whole; what follows the last newline waits for the rest of it, bounded
    /// by `maxLineBytes`.
    public struct LineSplitter: Sendable {
        private let maxLineBytes: Int
        private var pending = Data()

        public init(maxLineBytes: Int = ServerSentEvents.defaultMaxLineBytes) {
            self.maxLineBytes = max(1, maxLineBytes)
        }

        public mutating func feed(_ chunk: Data) throws -> [String] {
            var lines: [String] = []
            var start = chunk.startIndex
            while let newline = chunk[start...].firstIndex(of: 0x0A) {
                let segment = chunk[start..<newline]
                guard pending.count + segment.count <= maxLineBytes else {
                    pending.removeAll(keepingCapacity: false)
                    throw ServerEventStreamError.lineTooLong
                }
                if pending.isEmpty {
                    lines.append(String(decoding: segment, as: UTF8.self))
                } else {
                    pending.append(contentsOf: segment)
                    lines.append(String(decoding: pending, as: UTF8.self))
                    pending.removeAll(keepingCapacity: true)
                }
                start = chunk.index(after: newline)
            }
            let tail = chunk[start...]
            if !tail.isEmpty {
                guard pending.count + tail.count <= maxLineBytes else {
                    pending.removeAll(keepingCapacity: false)
                    throw ServerEventStreamError.lineTooLong
                }
                pending.append(contentsOf: tail)
            }
            return lines
        }

        /// Feeds one chunk incrementally, delivering each complete line before checking later bytes
        /// in the same chunk so complete events arrive even when a subsequent line exceeds `maxLineBytes`.
        public mutating func feed(_ chunk: Data, onLine: (String) async throws -> Void) async throws {
            var start = chunk.startIndex
            while let newline = chunk[start...].firstIndex(of: 0x0A) {
                let segment = chunk[start..<newline]
                guard pending.count + segment.count <= maxLineBytes else {
                    pending.removeAll(keepingCapacity: false)
                    throw ServerEventStreamError.lineTooLong
                }
                let line: String
                if pending.isEmpty {
                    line = String(decoding: segment, as: UTF8.self)
                } else {
                    pending.append(contentsOf: segment)
                    line = String(decoding: pending, as: UTF8.self)
                    pending.removeAll(keepingCapacity: true)
                }
                try await onLine(line)
                start = chunk.index(after: newline)
            }
            let tail = chunk[start...]
            if !tail.isEmpty {
                guard pending.count + tail.count <= maxLineBytes else {
                    pending.removeAll(keepingCapacity: false)
                    throw ServerEventStreamError.lineTooLong
                }
                pending.append(contentsOf: tail)
            }
        }

        /// Feeds one byte without reallocating the pending buffer on every byte.
        public mutating func feed(_ byte: UInt8) throws -> String? {
            if byte == 0x0A {
                let line = String(decoding: pending, as: UTF8.self)
                pending.removeAll(keepingCapacity: true)
                return line
            }
            guard pending.count < maxLineBytes else {
                pending.removeAll(keepingCapacity: false)
                throw ServerEventStreamError.lineTooLong
            }
            pending.append(byte)
            return nil
        }
    }
}

/// A stream over lines as a source brings them off the wire. The source runs on its own task from
/// the first read until the wire ends or the stream is closed, and is cancelled on close; lines are
/// read one at a time, in the order they came, with bounded lossless backpressure so a fast wire
/// cannot outrun a paused consumer.
public actor LineSourceEventStream: ServerEventStream {
    private enum Line: Sendable { case line(String), end }

    private let maxBufferedLines: Int
    private var buffered: [String] = []
    private var head = 0
    private var pausedProducers: [CheckedContinuation<Void, Never>] = []
    private var failure: Error?
    private var ended = false
    private var waiting: CheckedContinuation<Line, any Error>?
    private var source: Task<Void, Never>?
    private let produce: Producer
    private let sourceClose: (@Sendable () async -> Void)?
    private var parser: ServerSentEvents.Parser

    /// - yield: hands over a line and suspends when the buffer is full until the consumer reads or closes.
    /// - finish: the wire ended, with its error when it ended in one.
    public typealias Producer = @Sendable (_ yield: @Sendable (String) async -> Void, _ finish: @Sendable (Error?) async -> Void) async -> Void

    /// - Parameters:
    ///   - maxBufferedLines: maximum unread lines held before suspending the producer.
    ///   - maxEventBytes: maximum aggregate `data:` bytes per event before failing the stream.
    ///   - produce: brings the lines, then finishes. It returns once its task is cancelled.
    ///   - close: ends the source's own resource, as a relay stream; called by `close()`.
    public init(
        maxBufferedLines: Int = 512,
        maxEventBytes: Int = ServerSentEvents.defaultMaxEventBytes,
        produce: @escaping Producer,
        close: (@Sendable () async -> Void)? = nil
    ) {
        self.maxBufferedLines = max(1, maxBufferedLines)
        self.parser = ServerSentEvents.Parser(maxEventBytes: maxEventBytes)
        self.produce = produce
        sourceClose = close
    }

    public func next() async throws -> ServerEvent? {
        startIfNeeded()
        while true {
            guard let line = try await nextLine() else { return nil }
            do {
                if let event = try parser.feed(line) { return event }
            } catch {
                await failAndClose(error)
                throw error
            }
        }
    }

    public func close() async {
        guard !ended else { return }
        ended = true
        source?.cancel()
        waiting?.resume(returning: .end)
        waiting = nil
        resumeAllProducers()
        buffered = []
        head = 0
        await sourceClose?()
    }

    private func failAndClose(_ error: Error) async {
        if failure == nil { failure = error }
        await close()
    }

    private var bufferedCount: Int {
        buffered.count - head
    }

    private func popBuffered() -> String? {
        guard head < buffered.count else { return nil }
        let line = buffered[head]
        head += 1
        if head == buffered.count {
            buffered.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= 64, head * 2 >= buffered.count {
            buffered.removeFirst(head)
            head = 0
        }
        if bufferedCount < maxBufferedLines, !pausedProducers.isEmpty {
            pausedProducers.removeFirst().resume()
        }
        return line
    }

    private func resumeAllProducers() {
        guard !pausedProducers.isEmpty else { return }
        let waiters = pausedProducers
        pausedProducers = []
        for waiter in waiters { waiter.resume() }
    }

    private func startIfNeeded() {
        guard source == nil, !ended else { return }
        source = Task {
            await produce({ line in await self.yield(line) }, { error in await self.finish(error) })
        }
    }

    private func nextLine() async throws -> String? {
        if let line = popBuffered() { return line }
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
                if let line = popBuffered() {
                    continuation.resume(returning: .line(line))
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

    private func yield(_ line: String) async {
        while !ended && waiting == nil && bufferedCount >= maxBufferedLines {
            await withCheckedContinuation { continuation in
                pausedProducers.append(continuation)
            }
        }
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
        if failure == nil { failure = error }
        waiting?.resume(returning: .end)
        waiting = nil
        resumeAllProducers()
    }
}

extension ServerEventStream where Self == LineSourceEventStream {
    /// Over `URLSession`: the request's answer must be `2xx`, else it is the refusal thrown, with
    /// its body (up to 64 KiB) read off for the message.
    public static func overURLSession(
        _ urlRequest: URLRequest,
        session: URLSession = .shared,
        maxLineBytes: Int = ServerSentEvents.defaultMaxLineBytes,
        maxEventBytes: Int = ServerSentEvents.defaultMaxEventBytes,
        maxBufferedLines: Int = 512
    ) async throws -> any ServerEventStream {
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
        return LineSourceEventStream(maxBufferedLines: maxBufferedLines, maxEventBytes: maxEventBytes, produce: { yield, finish in
            do {
                var splitter = ServerSentEvents.LineSplitter(maxLineBytes: maxLineBytes)
                for try await byte in bytes {
                    if let line = try splitter.feed(byte) { await yield(line) }
                }
                await finish(nil)
            } catch {
                await finish(error)
            }
        })
    }

    /// Over a wire's bytes. The source is closed when its wire ends, as when the stream is.
    public static func overChunks(
        _ source: any ByteChunkSource,
        maxLineBytes: Int = ServerSentEvents.defaultMaxLineBytes,
        maxEventBytes: Int = ServerSentEvents.defaultMaxEventBytes,
        maxBufferedLines: Int = 512
    ) -> any ServerEventStream {
        LineSourceEventStream(maxBufferedLines: maxBufferedLines, maxEventBytes: maxEventBytes, produce: { yield, finish in
            var splitter = ServerSentEvents.LineSplitter(maxLineBytes: maxLineBytes)
            do {
                while let chunk = await source.nextChunk() {
                    try await splitter.feed(chunk) { line in await yield(line) }
                }
                await source.close()
                await finish(nil)
            } catch {
                await source.close()
                await finish(error)
            }
        }, close: { await source.close() })
    }
}
