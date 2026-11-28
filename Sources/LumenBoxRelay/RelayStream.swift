import Foundation

public enum RelayMuxError: Error, Sendable, Equatable {
    /// The transport closed before the authenticated `stream_end` frame arrived (`docs/110 §3.2`).
    case streamTruncated(streamId: UInt32)
    /// The peer explicitly reset the stream with a `stream_reset` control frame.
    case streamReset(streamId: UInt32, reason: String)
    /// The multiplexer is closed (locally, or after a protocol error).
    case muxClosed
    case protocolError(String)
}

/// Virtual `/api/v1/*` call carried over one multiplexed stream.
public struct VirtualHttpRequest: Sendable, Equatable {
    public let method: String
    public let path: String
    public var headers: [String: String]
    public var body: Data?

    public init(method: String, path: String, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }
}

public struct VirtualHttpResponse: Sendable, Equatable {
    public let status: Int
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

public struct HostRequestContext: Sendable, Equatable {
    public let deviceId: String?

    public init(deviceId: String? = nil) {
        self.deviceId = deviceId
    }
}

/// Host-side reply: a buffered body, or a stream the mux forwards chunk by chunk.
public struct HostHttpResponse: Sendable {
    public enum Body: Sendable {
        case buffered(Data)
        case streamed(AsyncThrowingStream<Data, Error>)
    }

    public let status: Int
    public let headers: [String: String]
    public let body: Body

    public init(status: Int, headers: [String: String] = [:], body: Body = .buffered(Data())) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// Server-pushed or read-only stream targets of `src/mobile-relay/mux.ts`; unknown targets survive
/// as `.other` so an older app still forwards them.
public enum StreamTarget: Sendable, Equatable {
    case events
    case conversationStream
    case vncRO
    case other(String)

    public var wireValue: String {
        switch self {
        case .events: return "events"
        case .conversationStream: return "conversation-stream"
        case .vncRO: return "vnc-ro"
        case .other(let raw): return raw
        }
    }

    public init(wireValue: String) {
        switch wireValue {
        case "events": self = .events
        case "conversation-stream": self = .conversationStream
        case "vnc-ro": self = .vncRO
        default: self = .other(wireValue)
        }
    }
}

public struct VirtualStreamRequest: Sendable, Equatable {
    public let target: StreamTarget
    public let path: String
    public var headers: [String: String]

    public init(target: StreamTarget, path: String, headers: [String: String] = [:]) {
        self.target = target
        self.path = path
        self.headers = headers
    }
}

public struct HostSleepingNotice: Sendable, Equatable {
    public let at: String
    public let reason: String

    public init(at: String, reason: String) {
        self.at = at
        self.reason = reason
    }
}

/// How a duplex stream ended. Only `.peerEnd` is an authenticated completion; every other outcome
/// means the stream ended without the peer's `stream_end`.
public enum StreamCloseOutcome: Sendable, Equatable {
    case peerEnd
    case localClose
    case reset(String)
    case truncated
    case muxClosed

    var wireReason: String {
        switch self {
        case .peerEnd: return "peer_end"
        case .localClose: return "local_close"
        case .reset(let reason): return reason
        case .truncated: return "truncated"
        case .muxClosed: return "mux_closed"
        }
    }
}

public struct RelayChunk: Sendable, Equatable {
    public let data: Data
    public let binary: Bool

    public init(data: Data, binary: Bool) {
        self.data = data
        self.binary = binary
    }
}

/// Handle on one multiplexed duplex stream (`events`, `conversation-stream`, `vnc-ro`). Inbound
/// chunks are pulled with `next()` / `chunks`; receive-window credit is returned to the peer only
/// as the consumer takes data, so a slow reader applies back-pressure to just this stream.
public final class RelayStream: @unchecked Sendable {
    public let streamId: UInt32
    private let mux: RelayMux
    private let lock = NSLock()
    private var pending: [RelayChunk] = []
    private var nextWaiters: [CheckedContinuation<Void, Never>] = []
    private var closeWaiters: [CheckedContinuation<StreamCloseOutcome, Never>] = []
    private var openedContinuation: CheckedContinuation<Void, Error>?
    private var isOpen = false
    private var outcome: StreamCloseOutcome?

    init(streamId: UInt32, mux: RelayMux) {
        self.streamId = streamId
        self.mux = mux
    }

    /// Sends data, sliced to respect this stream's send credit; never blocks other streams.
    public func send(_ chunk: Data, binary: Bool = true) async throws {
        try await mux.sendStreamChunk(streamId, chunk, binary: binary)
    }

    /// Sends the authenticated `stream_end` frame and stops accepting inbound data.
    public func close() async {
        await mux.endStream(streamId)
    }

    /// Next inbound chunk, or nil once the stream ended and its buffered chunks are drained.
    public func next() async -> RelayChunk? {
        while true {
            let chunk: RelayChunk? = lock.withLock {
                guard !pending.isEmpty else { return nil }
                return pending.removeFirst()
            }
            if let chunk {
                await mux.returnReceiveCredit(streamId, deltaBytes: chunk.data.count)
                return chunk
            }
            let finished = lock.withLock { outcome != nil }
            if finished { return nil }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if !pending.isEmpty || outcome != nil { return true }
                    nextWaiters.append(continuation)
                    return false
                }
                if resumeNow { continuation.resume() }
            }
        }
    }

    /// Lazily-pulled chunk sequence: one `next()` per element demanded by the consumer.
    public var chunks: AsyncStream<RelayChunk> {
        AsyncStream(unfolding: { await self.next() })
    }

    /// Suspends until the stream ends and reports how.
    public func onClose() async -> StreamCloseOutcome {
        if let settled = lock.withLock({ outcome }) { return settled }
        return await withCheckedContinuation { (continuation: CheckedContinuation<StreamCloseOutcome, Never>) in
            let settled: StreamCloseOutcome? = lock.withLock {
                if let outcome { return outcome }
                closeWaiters.append(continuation)
                return nil
            }
            if let settled { continuation.resume(returning: settled) }
        }
    }

    public var closeOutcome: StreamCloseOutcome? {
        lock.withLock { outcome }
    }

    // MARK: - Called by RelayMux

    func receive(_ data: Data, binary: Bool) {
        guard !data.isEmpty else { return }
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            guard outcome == nil else { return [] }
            pending.append(RelayChunk(data: data, binary: binary))
            let resumed = nextWaiters
            nextWaiters.removeAll()
            return resumed
        }
        waiters.forEach { $0.resume() }
    }

    func openSucceeded() {
        let continuation: CheckedContinuation<Void, Error>? = lock.withLock {
            guard !isOpen, outcome == nil else { return nil }
            isOpen = true
            let resumed = openedContinuation
            openedContinuation = nil
            return resumed
        }
        continuation?.resume()
    }

    /// Resolves once the peer acknowledges with `stream_opened`; throws if it never does.
    func awaitOpened() async throws {
        let ready: Result<Void, Error>? = lock.withLock {
            if isOpen { return .success(()) }
            if let outcome { return .failure(Self.resetError(streamId, outcome)) }
            return nil
        }
        if let ready {
            return try ready.get()
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let settled: Result<Void, Error>? = lock.withLock {
                if isOpen { return .success(()) }
                if let outcome { return .failure(Self.resetError(streamId, outcome)) }
                openedContinuation = continuation
                return nil
            }
            if let settled { continuation.resume(with: settled) }
        }
    }

    func finish(_ newOutcome: StreamCloseOutcome, error: Error? = nil) {
        let final = lock.withLock { outcome ?? newOutcome }
        let failedOpenError = error ?? Self.resetError(streamId, final)
        let resumed = lock.withLock { () ->
            (next: [CheckedContinuation<Void, Never>], close: [CheckedContinuation<StreamCloseOutcome, Never>], opened: CheckedContinuation<Void, Error>?)
        in
            outcome = final
            let resumedNext = nextWaiters
            nextWaiters.removeAll()
            let resumedClose = closeWaiters
            closeWaiters.removeAll()
            let failedOpen = openedContinuation
            openedContinuation = nil
            return (resumedNext, resumedClose, failedOpen)
        }
        resumed.next.forEach { $0.resume() }
        resumed.close.forEach { $0.resume(returning: final) }
        resumed.opened?.resume(throwing: failedOpenError)
    }

    private static func resetError(_ streamId: UInt32, _ outcome: StreamCloseOutcome) -> RelayMuxError {
        switch outcome {
        case .truncated: return .streamTruncated(streamId: streamId)
        case .reset(let reason): return .streamReset(streamId: streamId, reason: reason)
        case .muxClosed, .localClose, .peerEnd: return .streamReset(streamId: streamId, reason: outcome.wireReason)
        }
    }
}
