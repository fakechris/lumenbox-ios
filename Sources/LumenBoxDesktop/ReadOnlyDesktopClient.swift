import Foundation
import LumenBoxContract
import LumenBoxRelay
import LumenBoxTransport

public enum ReadOnlyDesktopRoute: Sendable {
    case organization(origin: URL)
    case personal(relayMux: RelayMux)
    /// Resolves the live `RelayMux` of a `PersonalRelaySession` on each watch attempt so reconnecting
    /// to the personal Mac does not hold onto a closed multiplexer.
    case personalRelay(@Sendable () async throws -> RelayMux)
}

public protocol ReadOnlyDesktopByteStream: Sendable {
    func send(_ message: ReadOnlyRFBClientMessage) async throws
    func receive() async throws -> Data?
    func close() async
}

public protocol ReadOnlyDesktopStreamOpening: Sendable {
    func open(ticket: DesktopTicket, route: ReadOnlyDesktopRoute) async throws -> any ReadOnlyDesktopByteStream
}

public struct NetworkReadOnlyDesktopStreamOpener: ReadOnlyDesktopStreamOpening {
    public init() {}

    public func open(ticket: DesktopTicket, route: ReadOnlyDesktopRoute) async throws -> any ReadOnlyDesktopByteStream {
        switch route {
        case .organization(let origin):
            let path = try ReadOnlyDesktopTicketPath.validate(ticket.path, ticket: ticket.ticket, relay: false)
            return WebSocketReadOnlyDesktopStream(url: try ReadOnlyDesktopTicketPath.webSocketURL(origin: origin, path: path))
        case .personal(let relayMux):
            let request = try Self.relayRequest(ticket: ticket)
            let stream = try await relayMux.openStream(request)
            return RelayReadOnlyDesktopStream(stream: stream)
        case .personalRelay(let muxProvider):
            let request = try Self.relayRequest(ticket: ticket)
            let relayMux = try await muxProvider()
            let stream = try await relayMux.openStream(request)
            return RelayReadOnlyDesktopStream(stream: stream)
        }
    }

    static func relayRequest(ticket: DesktopTicket) throws -> VirtualStreamRequest {
        let path = try ReadOnlyDesktopTicketPath.validate(ticket.relayPath, ticket: ticket.ticket, relay: true)
        return VirtualStreamRequest(target: .vncRO, path: path)
    }
}

public struct ReadOnlyDesktopClient: Sendable {
    private let transport: any APITransport
    private let route: ReadOnlyDesktopRoute
    private let streamOpener: any ReadOnlyDesktopStreamOpening

    public init(
        transport: any APITransport,
        route: ReadOnlyDesktopRoute,
        streamOpener: any ReadOnlyDesktopStreamOpening = NetworkReadOnlyDesktopStreamOpener()
    ) {
        self.transport = transport
        self.route = route
        self.streamOpener = streamOpener
    }

    public func connect(agentID: String) async throws -> ReadOnlyDesktopSession {
        let safeAgentID = try Self.pathSegment(agentID)
        let requestBody = try JSONEncoder().encode(DesktopTicketRequest(mode: .known(.view)))
        let response = try await transport.send(
            TransportRequest(
                method: "POST",
                path: "/api/v1/desktops/\(safeAgentID)/tickets",
                headers: ["content-type": "application/json"],
                body: requestBody
            )
        )
        guard (200..<300).contains(response.statusCode) else {
            throw ReadOnlyRFBError(
                "ticket_request_failed", "Could not request a desktop view ticket", status: response.statusCode
            )
        }
        let ticket = try JSONDecoder().decode(DesktopTicket.self, from: response.body)
        guard case .known(.view) = ticket.mode else {
            throw ReadOnlyRFBError("control_ticket_refused", "Only read-only desktop tickets are accepted")
        }
        guard !ticket.ticket.isEmpty, (1...60).contains(ticket.expiresInSeconds) else {
            throw ReadOnlyRFBError("invalid_view_ticket", "Desktop ticket does not meet the 60-second view limit")
        }
        switch route {
        case .organization:
            _ = try ReadOnlyDesktopTicketPath.validate(ticket.path, ticket: ticket.ticket, relay: false)
        case .personal, .personalRelay:
            _ = try ReadOnlyDesktopTicketPath.validate(ticket.relayPath, ticket: ticket.ticket, relay: true)
        }
        let stream = try await streamOpener.open(ticket: ticket, route: route)
        return ReadOnlyDesktopSession(stream: stream)
    }

    /// An agent's id as one path segment, the same for its tickets and its clipboard.
    static func pathSegment(_ value: String) throws -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.~")
        guard !value.isEmpty, value != ".", value != "..", value.rangeOfCharacter(from: allowed.inverted) == nil else {
            throw ReadOnlyRFBError("invalid_agent_id", "Agent ID is not a valid path segment")
        }
        return value
    }
}

public final class ReadOnlyDesktopSession: @unchecked Sendable {
    private let stream: any ReadOnlyDesktopByteStream
    private let decoder = ReadOnlyRFB38Decoder()
    private let stateLock = NSLock()
    private var didStartReader = false
    private var isClosed = false

    init(stream: any ReadOnlyDesktopByteStream) {
        self.stream = stream
    }

    public func frames() -> AsyncThrowingStream<RFBFrameSnapshot, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let canStart = stateLock.withLock {
                guard !didStartReader, !isClosed else { return false }
                didStartReader = true
                return true
            }
            guard canStart else {
                continuation.finish(throwing: ReadOnlyRFBError("desktop_session_unavailable", "The desktop session has already been read or closed"))
                return
            }
            let task = Task {
                do {
                    while !Task.isCancelled, let chunk = try await stream.receive() {
                        let result = try await decoder.consume(chunk)
                        for message in result.messages { try await stream.send(message) }
                        for frame in result.frames { continuation.yield(frame) }
                    }
                    await close()
                    continuation.finish()
                } catch {
                    await close()
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { @Sendable [weak self] _ in
                task.cancel()
                Task { await self?.close() }
            }
        }
    }

    public func requestFullRefresh() async throws {
        guard !stateLock.withLock({ isClosed }) else { return }
        guard let message = await decoder.fullRefreshRequest() else { return }
        try await stream.send(message)
    }

    public func close() async {
        let shouldClose = stateLock.withLock {
            guard !isClosed else { return false }
            isClosed = true
            return true
        }
        if shouldClose { await stream.close() }
    }
}

enum ReadOnlyDesktopTicketPath {
    static func validate(_ rawPath: String, ticket: String, relay: Bool) throws -> String {
        guard let components = URLComponents(string: rawPath),
              components.scheme == nil, components.host == nil,
              components.user == nil, components.password == nil,
              components.fragment == nil else {
            throw ReadOnlyRFBError("invalid_ticket_path", "Desktop ticket contains an invalid stream path")
        }
        let path = components.percentEncodedPath
        let decodedPath = components.path
        let prefix = relay ? "/vnc-ro/" : "/desktop/"
        guard path.hasPrefix(prefix), path.hasSuffix("/websockify"),
              !decodedPath.contains("\\"),
              decodedPath.split(separator: "/").allSatisfy({ $0 != "." && $0 != ".." }) else {
            throw ReadOnlyRFBError("non_readonly_path_refused", "Desktop stream path is not a read-only route")
        }
        let items = components.queryItems ?? []
        guard items.count == 1, items[0].name == "ticket", items[0].value == ticket, !ticket.isEmpty else {
            throw ReadOnlyRFBError("invalid_ticket_path", "Desktop stream path does not contain its issued ticket")
        }
        return path + "?" + (components.percentEncodedQuery ?? "")
    }

    static func webSocketURL(origin: URL, path: String) throws -> URL {
        guard var components = URLComponents(url: origin, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https", components.host != nil,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil,
              let pathComponents = URLComponents(string: path), pathComponents.scheme == nil,
              pathComponents.host == nil, pathComponents.fragment == nil else {
            throw ReadOnlyRFBError("invalid_desktop_origin", "Organization desktop requires a secure HTTPS origin")
        }
        let prefix = components.percentEncodedPath
        let head = prefix == "/" ? "" : prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.scheme = "wss"
        components.percentEncodedPath = "/" + (head.isEmpty ? "" : head + "/") + pathComponents.percentEncodedPath.dropFirst()
        components.percentEncodedQuery = pathComponents.percentEncodedQuery
        guard let url = components.url else {
            throw ReadOnlyRFBError("invalid_desktop_origin", "Could not form a secure desktop WebSocket URL")
        }
        return url
    }
}

private final class WebSocketReadOnlyDesktopStream: ReadOnlyDesktopByteStream, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(url: URL) {
        session = URLSession(configuration: .ephemeral)
        task = session.webSocketTask(with: url)
        task.resume()
    }

    func send(_ message: ReadOnlyRFBClientMessage) async throws {
        try await task.send(.data(try message.encoded()))
    }

    func receive() async throws -> Data? {
        switch try await task.receive() {
        case .data(let data): return data
        case .string: throw ReadOnlyRFBError("unexpected_text_frame", "Desktop WebSocket must carry binary RFB frames")
        @unknown default: throw ReadOnlyRFBError("unexpected_websocket_frame", "Desktop WebSocket returned an unknown frame")
        }
    }

    func close() async {
        task.cancel(with: .normalClosure, reason: nil)
        session.finishTasksAndInvalidate()
    }
}

private struct RelayReadOnlyDesktopStream: ReadOnlyDesktopByteStream {
    let stream: RelayStream

    func send(_ message: ReadOnlyRFBClientMessage) async throws {
        try await stream.send(try message.encoded(), binary: true)
    }

    func receive() async throws -> Data? {
        guard let chunk = await stream.next() else { return nil }
        guard chunk.binary else {
            throw ReadOnlyRFBError("unexpected_text_frame", "Relay desktop stream must carry binary RFB frames")
        }
        return chunk.data
    }

    func close() async {
        await stream.close()
    }
}
