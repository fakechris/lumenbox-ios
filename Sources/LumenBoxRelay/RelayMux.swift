import Foundation

public struct DirectCandidatesNotice: Sendable, Equatable {
    public let version: Int
    public let revision: Int
    public let urls: [String]

    public init(version: Int = 1, revision: Int, urls: [String]) {
        self.version = version
        self.revision = revision
        self.urls = urls
    }
}

public struct RelayConfigNotice: Sendable, Equatable {
    public let version: Int
    public let revision: Int
    public let relayURL: String?

    public init(version: Int = 1, revision: Int, relayURL: String?) {
        self.version = version
        self.revision = revision
        self.relayURL = relayURL
    }
}

/// Control frames of `src/mobile-relay/mux.ts`: JSON on stream 0 inside `kindControl` records.
/// Field names, value shapes and the bytes of the JSON mirror the server exactly; unknown frame
/// types decode to nil and are ignored, as the server ignores frame types it does not know.
enum RelayControlFrame: Equatable, Sendable {
    case httpRequest(streamId: UInt32, method: String, path: String, headers: [String: String], hasBody: Bool)
    case httpResponse(streamId: UInt32, status: Int, headers: [String: String], hasBody: Bool)
    case streamEnd(streamId: UInt32)
    case streamReset(streamId: UInt32, error: String)
    case streamOpen(streamId: UInt32, target: String, path: String, headers: [String: String])
    case streamOpened(streamId: UInt32)
    case windowUpdate(streamId: UInt32, deltaBytes: Int)
    case hostSleeping(at: String, reason: String)
    case directCandidates(version: Int, revision: Int, urls: [String])
    case relayConfig(version: Int, revision: Int, relayURL: String?)

    static func decode(_ payload: Data) throws -> RelayControlFrame? {
        guard let object = try? JSONSerialization.jsonObject(with: payload),
            let dictionary = object as? [String: Any]
        else {
            throw RelayMuxError.protocolError("Control payload must be a JSON object")
        }
        guard let type = dictionary["type"] as? String else {
            throw RelayMuxError.protocolError("Control frame has no type")
        }
        func streamId() throws -> UInt32 {
            guard let value = dictionary["streamId"] as? Int, value >= 0, value <= Int(UInt32.max) else {
                throw RelayMuxError.protocolError("\(type) has no valid streamId")
            }
            return UInt32(value)
        }
        func string(_ key: String) -> String {
            (dictionary[key] as? String) ?? ""
        }
        func headers() -> [String: String] {
            (dictionary["headers"] as? [String: String]) ?? [:]
        }
        switch type {
        case "http_request":
            let hasBody = (dictionary["hasBody"] as? Bool) ?? false
            return .httpRequest(streamId: try streamId(), method: string("method"), path: string("path"), headers: headers(), hasBody: hasBody)
        case "http_response":
            let hasBody = (dictionary["hasBody"] as? Bool) ?? false
            return .httpResponse(streamId: try streamId(), status: (dictionary["status"] as? Int) ?? 200, headers: headers(), hasBody: hasBody)
        case "stream_end":
            return .streamEnd(streamId: try streamId())
        case "stream_reset":
            return .streamReset(streamId: try streamId(), error: string("error").isEmpty ? "stream_reset" : string("error"))
        case "stream_open":
            return .streamOpen(streamId: try streamId(), target: string("target"), path: string("path"), headers: headers())
        case "stream_opened":
            return .streamOpened(streamId: try streamId())
        case "window_update":
            guard let delta = dictionary["deltaBytes"] as? Int, delta > 0 else { return nil }
            return .windowUpdate(streamId: try streamId(), deltaBytes: delta)
        case "host_sleeping":
            return .hostSleeping(at: string("at"), reason: string("reason"))
        case "direct_candidates":
            guard let version = dictionary["version"] as? Int, version == 1,
                let revision = dictionary["revision"] as? Int, revision >= 0,
                let rawUrls = dictionary["urls"] as? [Any]
            else { return nil }
            let urls = rawUrls.compactMap { $0 as? String }
            return .directCandidates(version: version, revision: revision, urls: urls)
        case "relay_config":
            guard let version = dictionary["version"] as? Int, version == 1,
                let revision = dictionary["revision"] as? Int, revision >= 0
            else { return nil }
            let raw = dictionary["relayUrl"]
            if raw is NSNull {
                return .relayConfig(version: version, revision: revision, relayURL: nil)
            }
            guard let relayURL = raw as? String else { return nil }
            return .relayConfig(version: version, revision: revision, relayURL: relayURL)
        default:
            return nil
        }
    }

    /// The frame's JSON: the server's own bytes for the same frame (`RelayJSON`).
    func encode() -> Data {
        var fields: [(String, RelayJSON)]
        switch self {
        case .httpRequest(let streamId, let method, let path, let headers, let hasBody):
            fields = [
                ("type", .string("http_request")), ("streamId", .int(Int(streamId))), ("method", .string(method)),
                ("path", .string(path)), ("headers", .headers(headers)), ("hasBody", .bool(hasBody)),
            ]
        case .httpResponse(let streamId, let status, let headers, let hasBody):
            fields = [
                ("type", .string("http_response")), ("streamId", .int(Int(streamId))), ("status", .int(status)),
                ("headers", .headers(headers)), ("hasBody", .bool(hasBody)),
            ]
        case .streamEnd(let streamId):
            fields = [("type", .string("stream_end")), ("streamId", .int(Int(streamId)))]
        case .streamReset(let streamId, let error):
            fields = [("type", .string("stream_reset")), ("streamId", .int(Int(streamId))), ("error", .string(error))]
        case .streamOpen(let streamId, let target, let path, let headers):
            fields = [
                ("type", .string("stream_open")), ("streamId", .int(Int(streamId))), ("target", .string(target)),
                ("path", .string(path)),
            ]
            // As the server's: no `headers` when there are none.
            if !headers.isEmpty { fields.append(("headers", .headers(headers))) }
        case .streamOpened(let streamId):
            fields = [("type", .string("stream_opened")), ("streamId", .int(Int(streamId)))]
        case .windowUpdate(let streamId, let deltaBytes):
            fields = [("type", .string("window_update")), ("streamId", .int(Int(streamId))), ("deltaBytes", .int(deltaBytes))]
        case .hostSleeping(let at, let reason):
            fields = [("type", .string("host_sleeping")), ("at", .string(at)), ("reason", .string(reason))]
        case .directCandidates(let version, let revision, let urls):
            fields = [
                ("type", .string("direct_candidates")),
                ("version", .int(version)),
                ("revision", .int(revision)),
                ("urls", .array(urls.map { .string($0) })),
            ]
        case .relayConfig(let version, let revision, let relayURL):
            fields = [
                ("type", .string("relay_config")),
                ("version", .int(version)),
                ("revision", .int(revision)),
                ("relayUrl", relayURL.map { RelayJSON.string($0) } ?? .null),
            ]
        }
        return RelayJSON.object(fields).data()
    }
}

/// A control frame's JSON, written in the order the server names its fields. The server's frames
/// are `JSON.stringify` output (`src/mobile-relay/mux.ts`): a fixed field order and no escaping of
/// `/`. `JSONSerialization` promises neither from a dictionary, so the same frame written here is
/// the server's frame byte for byte (`vectors/mux.json` in the contract package). Header names are
/// written in sorted order: a dictionary has no order of insertion, and neither side reads it.
private enum RelayJSON {
    case string(String)
    case int(Int)
    case bool(Bool)
    case null
    case array([RelayJSON])
    case object([(String, RelayJSON)])

    static func headers(_ headers: [String: String]) -> RelayJSON {
        .object(headers.sorted { $0.key < $1.key }.map { ($0.key, .string($0.value)) })
    }

    func data() -> Data {
        var out = Data()
        write(to: &out)
        return out
    }

    private func write(to out: inout Data) {
        switch self {
        case .string(let string):
            Self.writeString(string, to: &out)
        case .int(let int):
            out.append(contentsOf: String(int).utf8)
        case .bool(let bool):
            out.append(contentsOf: (bool ? "true" : "false").utf8)
        case .null:
            out.append(contentsOf: "null".utf8)
        case .array(let items):
            out.append(UInt8(ascii: "["))
            for (index, item) in items.enumerated() {
                if index > 0 { out.append(UInt8(ascii: ",")) }
                item.write(to: &out)
            }
            out.append(UInt8(ascii: "]"))
        case .object(let fields):
            out.append(UInt8(ascii: "{"))
            for (index, field) in fields.enumerated() {
                if index > 0 { out.append(UInt8(ascii: ",")) }
                Self.writeString(field.0, to: &out)
                out.append(UInt8(ascii: ":"))
                field.1.write(to: &out)
            }
            out.append(UInt8(ascii: "}"))
        }
    }

    /// A JSON string as `JSON.stringify` writes it: `"` and `\` escaped, the short forms for the
    /// six controls that have one and `\u00xx` for the rest, and every other character as it is,
    /// in UTF-8.
    private static func writeString(_ string: String, to out: inout Data) {
        out.append(UInt8(ascii: "\""))
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out.append(contentsOf: Array("\\\"".utf8))
            case "\\": out.append(contentsOf: Array("\\\\".utf8))
            case "\u{08}": out.append(contentsOf: Array("\\b".utf8))
            case "\u{0C}": out.append(contentsOf: Array("\\f".utf8))
            case "\n": out.append(contentsOf: Array("\\n".utf8))
            case "\r": out.append(contentsOf: Array("\\r".utf8))
            case "\t": out.append(contentsOf: Array("\\t".utf8))
            case let other where other.value < 0x20:
                out.append(contentsOf: Array(String(format: "\\u%04x", other.value).utf8))
            default:
                out.append(contentsOf: scalar.utf8)
            }
        }
        out.append(UInt8(ascii: "\""))
    }
}

/// Credit-based stream multiplexer over an authenticated Noise session (`docs/110 §3.2`), the Swift
/// mirror of `src/mobile-relay/mux.ts`.
///
/// Carries virtual `/api/v1` request/response calls, server-pushed event streams, and read-only
/// desktop streams over one encrypted socket. Client stream ids are odd, host ids are even. A sender
/// pauses only the stream whose credit hits zero until the peer returns a `window_update`, so a
/// multi-megabyte download never blocks a concurrent `POST /stop`. A stream is complete only after
/// the peer's authenticated `stream_end`; when the transport closes first, pending calls fail with
/// `RelayMuxError.streamTruncated` and streams end with `StreamCloseOutcome.truncated`.
public actor RelayMux {
    public enum Role: Sendable, Equatable {
        case client
        case host
    }

    public struct HostHandlers: Sendable {
        public typealias HttpRequestHandler = @Sendable (VirtualHttpRequest, HostRequestContext) async throws -> HostHttpResponse
        public typealias OpenStreamHandler = @Sendable (VirtualStreamRequest, RelayStream, HostRequestContext) async throws -> Void

        public var onHttpRequest: HttpRequestHandler?
        public var onOpenStream: OpenStreamHandler?

        public init(onHttpRequest: HttpRequestHandler? = nil, onOpenStream: OpenStreamHandler? = nil) {
            self.onHttpRequest = onHttpRequest
            self.onOpenStream = onOpenStream
        }
    }

    public static let defaultInitialWindowBytes = 256 * 1024
    public static let controlStreamId: UInt32 = 0
    private static let maxSendSliceBytes = 32 * 1024

    public nonisolated let role: Role

    private let session: NoiseTransportSession
    private let sendWire: @Sendable (Data) -> Void
    private let handlers: HostHandlers?
    private let deviceId: String?
    private let initialWindowBytes: Int
    private let maxRecordBytes: Int
    private let onHostSleeping: (@Sendable (HostSleepingNotice) -> Void)?
    private let onDirectCandidates: (@Sendable (DirectCandidatesNotice) -> Void)?
    private let onRelayConfig: (@Sendable (RelayConfigNotice) -> Void)?
    private let onProtocolError: (@Sendable (Error) -> Void)?

    private var nextStreamIdValue: UInt32
    private var closed = false
    private var credits: [UInt32: OutboundCredit] = [:]
    private var pendingHTTP: [UInt32: PendingHTTPCall] = [:]
    /// Results that arrived before the caller could install its continuation.
    private var settledHTTP: [UInt32: Result<VirtualHttpResponse, Error>] = [:]
    private var inboundHTTPRequests: [UInt32: InboundHTTPRequest] = [:]
    private var streams: [UInt32: RelayStream] = [:]

    private struct OutboundCredit {
        var available: Int
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private struct PendingHTTPCall {
        var status: Int?
        var headers: [String: String] = [:]
        var chunks: [Data] = []
        var continuation: CheckedContinuation<VirtualHttpResponse, Error>?
    }

    private struct InboundHTTPRequest {
        let method: String
        let path: String
        let headers: [String: String]
        var chunks: [Data] = []
    }

    /// - Parameters:
    ///   - sendWire: emits one sealed wire record; must be safe to call from any thread and must
    ///     preserve ordering (the transport queues frames in send order).
    ///   - initialWindowBytes: receive window each side grants a new stream. Clients only control
    ///     their own sends with it; the host window is fixed by the host.
    ///   - onHostSleeping: called with every `host_sleeping` notice from the Mac.
    ///   - onProtocolError: called when a record fails to decrypt or a control frame is malformed;
    ///     the mux closes itself first.
    public init(
        role: Role,
        session: NoiseTransportSession,
        sendWire: @escaping @Sendable (Data) -> Void,
        handlers: HostHandlers? = nil,
        deviceId: String? = nil,
        initialWindowBytes: Int = RelayMux.defaultInitialWindowBytes,
        maxRecordBytes: Int = RecordFramer.defaultMaxRecordBytes,
        onHostSleeping: (@Sendable (HostSleepingNotice) -> Void)? = nil,
        onDirectCandidates: (@Sendable (DirectCandidatesNotice) -> Void)? = nil,
        onRelayConfig: (@Sendable (RelayConfigNotice) -> Void)? = nil,
        onProtocolError: (@Sendable (Error) -> Void)? = nil
    ) {
        self.role = role
        self.session = session
        self.sendWire = sendWire
        self.handlers = handlers
        self.deviceId = deviceId
        self.initialWindowBytes = initialWindowBytes
        self.maxRecordBytes = maxRecordBytes
        self.onHostSleeping = onHostSleeping
        self.onDirectCandidates = onDirectCandidates
        self.onRelayConfig = onRelayConfig
        self.onProtocolError = onProtocolError
        nextStreamIdValue = role == .client ? 1 : 2
    }

    // MARK: - Client API

    /// Executes a virtual `/api/v1/*` request over its own stream and returns the full body once the
    /// host sent `stream_end`.
    public func request(_ request: VirtualHttpRequest) async throws -> VirtualHttpResponse {
        guard !closed else { throw RelayMuxError.muxClosed }
        let streamId = allocateStreamId()
        credits[streamId] = OutboundCredit(available: initialWindowBytes)
        pendingHTTP[streamId] = PendingHTTPCall()
        let body = request.body ?? Data()
        sendControl(
            .httpRequest(
                streamId: streamId,
                method: request.method,
                path: request.path,
                headers: request.headers,
                hasBody: !body.isEmpty
            )
        )
        do {
            if !body.isEmpty {
                try await sendFlowControlled(streamId, body, kind: RecordFramer.kindBinary)
                sendControl(.streamEnd(streamId: streamId))
            }
        } catch {
            abandon(streamId)
            throw error
        }
        return try await withTaskCancellationHandler {
            try await awaitResponse(streamId)
        } onCancel: {
            Task { await self.cancelRequest(streamId) }
        }
    }

    /// Opens a duplex stream and returns once the host acknowledged it with `stream_opened`.
    public func openStream(_ request: VirtualStreamRequest) async throws -> RelayStream {
        guard !closed else { throw RelayMuxError.muxClosed }
        let streamId = allocateStreamId()
        credits[streamId] = OutboundCredit(available: initialWindowBytes)
        let stream = RelayStream(streamId: streamId, mux: self)
        streams[streamId] = stream
        sendControl(
            .streamOpen(
                streamId: streamId,
                target: request.target.wireValue,
                path: request.path,
                headers: request.headers
            )
        )
        do {
            try await stream.awaitOpened()
        } catch {
            releaseStream(streamId)
            throw error
        }
        return stream
    }

    /// Host only: tells every connected client the Mac is about to sleep (`docs/110 §3.3`).
    public func notifyHostSleeping(reason: String = "suspend", at: String? = nil) {
        sendControl(.hostSleeping(at: at ?? Self.timestamp(), reason: reason))
    }

    /// Host only: shares current direct LAN / Tailscale URLs over an authenticated session.
    public func notifyDirectCandidates(_ urls: [String], revision: Int) {
        sendControl(.directCandidates(version: 1, revision: revision, urls: urls))
    }

    /// Host only: broadcasts a changed (or cleared) relay address on the authenticated session.
    public func notifyRelayConfig(_ relayURL: String?, revision: Int) {
        sendControl(.relayConfig(version: 1, revision: revision, relayURL: relayURL))
    }

    // MARK: - Inbound

    /// Feeds one sealed wire record from the transport socket.
    public func receiveWire(_ wire: Data) {
        guard !closed else { return }
        let record: RecordFramer.DecodedRecord
        do {
            record = try RecordFramer.openRecord(cipher: session.receive, wire: wire, maxRecordBytes: maxRecordBytes)
        } catch {
            fail(error)
            return
        }

        if record.kind == RecordFramer.kindControl {
            handleControl(record.payload)
            return
        }

        let length = record.payload.count
        // Virtual HTTP bodies are buffered until `stream_end`, so their credit returns on receipt.
        if length > 0, pendingHTTP[record.streamId] != nil {
            sendControl(.windowUpdate(streamId: record.streamId, deltaBytes: length))
        }
        if var inbound = inboundHTTPRequests[record.streamId] {
            inbound.chunks.append(record.payload)
            inboundHTTPRequests[record.streamId] = inbound
            return
        }
        if var pending = pendingHTTP[record.streamId] {
            pending.chunks.append(record.payload)
            pendingHTTP[record.streamId] = pending
            return
        }
        // Duplex streams return credit as the consumer takes each chunk (see RelayStream.next()).
        streams[record.streamId]?.receive(record.payload, binary: record.kind == RecordFramer.kindBinary)
    }

    private func handleControl(_ payload: Data) {
        let frame: RelayControlFrame?
        do {
            frame = try RelayControlFrame.decode(payload)
        } catch {
            fail(error)
            return
        }
        guard let frame else { return }

        switch frame {
        case .windowUpdate(let streamId, let deltaBytes):
            guard var credit = credits[streamId] else { return }
            credit.available += deltaBytes
            let waiters = credit.waiters
            credit.waiters.removeAll()
            credits[streamId] = credit
            waiters.forEach { $0.resume() }

        case .hostSleeping(let at, let reason):
            onHostSleeping?(HostSleepingNotice(at: at, reason: reason))

        case .directCandidates(let version, let revision, let urls):
            onDirectCandidates?(DirectCandidatesNotice(version: version, revision: revision, urls: urls))

        case .relayConfig(let version, let revision, let relayURL):
            onRelayConfig?(RelayConfigNotice(version: version, revision: revision, relayURL: relayURL))

        case .httpRequest(let streamId, let method, let path, let headers, let hasBody):
            guard role == .host else { return }
            credits[streamId] = OutboundCredit(available: initialWindowBytes)
            let request = VirtualHttpRequest(method: method, path: path, headers: headers)
            if hasBody {
                inboundHTTPRequests[streamId] = InboundHTTPRequest(method: method, path: path, headers: headers)
            } else {
                Task { await self.dispatchHttpRequest(streamId, request) }
            }

        case .httpResponse(let streamId, let status, let headers, let hasBody):
            guard var pending = pendingHTTP[streamId] else { return }
            pending.status = status
            pending.headers = headers
            pendingHTTP[streamId] = pending
            if !hasBody {
                settle(streamId, .success(VirtualHttpResponse(status: status, headers: headers)))
            }

        case .streamOpen(let streamId, let target, let path, let headers):
            guard role == .host else { return }
            credits[streamId] = OutboundCredit(available: initialWindowBytes)
            let stream = RelayStream(streamId: streamId, mux: self)
            streams[streamId] = stream
            guard let onOpenStream = handlers?.onOpenStream else {
                releaseStream(streamId)
                sendControl(.streamReset(streamId: streamId, error: "streams_unsupported"))
                return
            }
            sendControl(.streamOpened(streamId: streamId))
            let request = VirtualStreamRequest(target: StreamTarget(wireValue: target), path: path, headers: headers)
            let context = HostRequestContext(deviceId: deviceId)
            Task {
                do {
                    try await onOpenStream(request, stream, context)
                } catch {
                    self.releaseStream(streamId)
                    self.sendControl(.streamReset(streamId: streamId, error: error.localizedDescription))
                }
            }

        case .streamOpened(let streamId):
            streams[streamId]?.openSucceeded()

        case .streamEnd(let streamId):
            if let inbound = inboundHTTPRequests.removeValue(forKey: streamId) {
                let request = VirtualHttpRequest(
                    method: inbound.method,
                    path: inbound.path,
                    headers: inbound.headers,
                    body: RelayMux.concatenate(inbound.chunks)
                )
                Task { await self.dispatchHttpRequest(streamId, request) }
                return
            }
            if let pending = pendingHTTP[streamId] {
                let response = VirtualHttpResponse(
                    status: pending.status ?? 200,
                    headers: pending.headers,
                    body: RelayMux.concatenate(pending.chunks)
                )
                settle(streamId, .success(response))
                return
            }
            if let stream = streams[streamId] {
                releaseStream(streamId)
                stream.finish(.peerEnd)
            }

        case .streamReset(let streamId, let error):
            if pendingHTTP[streamId] != nil {
                settle(streamId, .failure(RelayMuxError.streamReset(streamId: streamId, reason: error)))
            }
            if let stream = streams[streamId] {
                releaseStream(streamId)
                stream.finish(.reset(error), error: RelayMuxError.streamReset(streamId: streamId, reason: error))
            }
        }
    }

    // MARK: - Host dispatch

    private func dispatchHttpRequest(_ streamId: UInt32, _ request: VirtualHttpRequest) async {
        guard let onHttpRequest = handlers?.onHttpRequest else {
            sendControl(
                .httpResponse(streamId: streamId, status: 404, headers: ["content-type": "application/json"], hasBody: false)
            )
            releaseStream(streamId)
            return
        }
        do {
            let response = try await onHttpRequest(request, HostRequestContext(deviceId: deviceId))
            switch response.body {
            case .buffered(let body):
                sendControl(
                    .httpResponse(streamId: streamId, status: response.status, headers: response.headers, hasBody: !body.isEmpty)
                )
                if !body.isEmpty {
                    try await sendFlowControlled(streamId, body, kind: RecordFramer.kindBinary)
                    sendControl(.streamEnd(streamId: streamId))
                }
            case .streamed(let chunks):
                sendControl(
                    .httpResponse(streamId: streamId, status: response.status, headers: response.headers, hasBody: true)
                )
                for try await chunk in chunks where !chunk.isEmpty {
                    try await sendFlowControlled(streamId, chunk, kind: RecordFramer.kindBinary)
                }
                sendControl(.streamEnd(streamId: streamId))
            }
        } catch {
            sendControl(.streamReset(streamId: streamId, error: error.localizedDescription))
        }
        releaseStream(streamId)
    }

    // MARK: - Lifecycle

    /// The underlying socket closed (EOF, reset, or relay dropped the session). Anything still open
    /// never received its authenticated `stream_end`, so it is reported as truncated.
    public func transportClosed() {
        shutdown(streams: .truncated) { RelayMuxError.streamTruncated(streamId: $0) }
    }

    /// Closes the multiplexer locally, or after `error`; fails everything still open.
    public func close(error: Error? = nil) {
        shutdown(streams: .muxClosed) { _ in error ?? RelayMuxError.muxClosed }
    }

    private func shutdown(streams streamOutcome: StreamCloseOutcome, _ failure: (UInt32) -> Error) {
        guard !closed else { return }
        closed = true
        for streamId in Array(pendingHTTP.keys) {
            settle(streamId, .failure(failure(streamId)))
        }
        for (streamId, stream) in streams {
            stream.finish(streamOutcome, error: failure(streamId))
        }
        streams.removeAll()
        inboundHTTPRequests.removeAll()
        for credit in credits.values {
            credit.waiters.forEach { $0.resume() }
        }
        credits.removeAll()
        // Noise §5.1's "delete the CipherState" option: a closed mux leaves no usable key behind.
        session.destroy()
    }

    /// Whether the session's transport keys were released, i.e. the mux was closed.
    var isSessionDestroyed: Bool {
        session.isDestroyed
    }

    // MARK: - Called by RelayStream

    func sendStreamChunk(_ streamId: UInt32, _ chunk: Data, binary: Bool) async throws {
        try await sendFlowControlled(streamId, chunk, kind: binary ? RecordFramer.kindBinary : RecordFramer.kindText)
    }

    func endStream(_ streamId: UInt32) {
        guard let stream = streams[streamId] else { return }
        releaseStream(streamId)
        sendControl(.streamEnd(streamId: streamId))
        stream.finish(.localClose)
    }

    func returnReceiveCredit(_ streamId: UInt32, deltaBytes: Int) {
        // After `stream_end` the peer is done sending; credit for drained chunks would only leak.
        guard deltaBytes > 0, streams[streamId] != nil else { return }
        sendControl(.windowUpdate(streamId: streamId, deltaBytes: deltaBytes))
    }

    // MARK: - Internals

    private func allocateStreamId() -> UInt32 {
        let streamId = nextStreamIdValue
        nextStreamIdValue &+= 2
        return streamId
    }

    private func sendControl(_ frame: RelayControlFrame) {
        guard !closed else { return }
        do {
            let wire = try RecordFramer.sealRecord(
                cipher: session.send,
                record: .init(kind: RecordFramer.kindControl, streamId: Self.controlStreamId, payload: frame.encode()),
                maxRecordBytes: maxRecordBytes
            )
            sendWire(wire)
        } catch {
            fail(RelayMuxError.protocolError("sealing control frame: \(error)"))
        }
    }

    /// Sends `data` on `streamId`, pausing only this stream whenever its credit runs out.
    private func sendFlowControlled(_ streamId: UInt32, _ data: Data, kind: UInt8) async throws {
        guard !data.isEmpty else { return }
        var offset = data.startIndex
        let end = data.endIndex
        while offset < end {
            guard !closed, var credit = credits[streamId] else {
                throw closed ? RelayMuxError.muxClosed : RelayMuxError.streamReset(streamId: streamId, reason: "stream_closed")
            }
            if credit.available <= 0 {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    // Same actor turn as the check above: no window_update can land in between.
                    credits[streamId]?.waiters.append(continuation)
                }
                continue
            }
            let step = min(credit.available, end - offset, Self.maxSendSliceBytes)
            credit.available -= step
            credits[streamId] = credit
            let chunk = data.subdata(in: offset..<(offset + step))
            offset += step
            let wire = try RecordFramer.sealRecord(
                cipher: session.send,
                record: .init(kind: kind, streamId: streamId, payload: chunk),
                maxRecordBytes: maxRecordBytes
            )
            sendWire(wire)
        }
    }

    private func awaitResponse(_ streamId: UInt32) async throws -> VirtualHttpResponse {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<VirtualHttpResponse, Error>) in
            if let settled = settledHTTP.removeValue(forKey: streamId) {
                continuation.resume(with: settled)
                return
            }
            guard var pending = pendingHTTP[streamId] else {
                continuation.resume(throwing: RelayMuxError.muxClosed)
                return
            }
            pending.continuation = continuation
            pendingHTTP[streamId] = pending
        }
    }

    private func cancelRequest(_ streamId: UInt32) {
        guard pendingHTTP[streamId] != nil else { return }
        settle(streamId, .failure(CancellationError()))
        sendControl(.streamReset(streamId: streamId, error: "cancelled"))
    }

    private func settle(_ streamId: UInt32, _ result: Result<VirtualHttpResponse, Error>) {
        guard let pending = pendingHTTP.removeValue(forKey: streamId) else { return }
        releaseCredit(streamId)
        if let continuation = pending.continuation {
            continuation.resume(with: result)
        } else {
            settledHTTP[streamId] = result
        }
    }

    /// The caller gave up before waiting (its body send failed or it was cancelled).
    private func abandon(_ streamId: UInt32) {
        pendingHTTP[streamId] = nil
        settledHTTP[streamId] = nil
        releaseCredit(streamId)
    }

    private func releaseStream(_ streamId: UInt32) {
        releaseCredit(streamId)
        streams[streamId] = nil
    }

    private func releaseCredit(_ streamId: UInt32) {
        guard var credit = credits.removeValue(forKey: streamId) else { return }
        let waiters = credit.waiters
        credit.waiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    private func fail(_ error: Error) {
        close(error: error)
        onProtocolError?(error)
    }

    private static func concatenate(_ chunks: [Data]) -> Data {
        var out = Data()
        for chunk in chunks { out.append(chunk) }
        return out
    }

    private static func timestamp() -> String {
        ISO8601DateFormatter().string(from: Date())
    }
}
