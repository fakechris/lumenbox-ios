import Foundation
import Network

/// One `URLSessionWebSocketTask` with the small surface the connector needs. Frames are sent in
/// call order and inbound messages are buffered by URLSession until `receive()` is called again.
final class WebSocketClient: @unchecked Sendable {
    /// Close code the host and relay use when they refuse a session (`connectors.ts`, `relay-server.ts`).
    static let hostRefusalCloseCode = 4003

    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var didTimeOut = false

    init(url: URL, configuration: URLSessionConfiguration, startsImmediately: Bool = true) {
        let session = URLSession(configuration: configuration)
        self.session = session
        task = session.webSocketTask(with: url)
        if startsImmediately { start() }
    }

    func start() { task.resume() }

    func sendText(_ text: String) async throws {
        try await task.send(.string(text))
    }

    /// Queues one binary record; URLSession preserves send order.
    func sendWire(_ wire: Data) {
        task.send(.data(wire)) { _ in }
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await task.receive()
    }

    /// Sends a WebSocket close and releases the session once that has flushed.
    func cancel() {
        task.cancel(with: .goingAway, reason: nil)
        session.finishTasksAndInvalidate()
    }

    /// Called by the handshake watchdog: aborts the socket and marks the failure as a timeout.
    func timedOut() {
        lock.withLock { didTimeOut = true }
        task.cancel(with: .goingAway, reason: nil)
        session.finishTasksAndInvalidate()
    }

    /// Turns a failed `receive()` into a typed connector error.
    func mapFailure(_ error: Error) -> RelayConnectorError {
        if lock.withLock({ didTimeOut }) { return .timeout }
        if let connectorError = error as? RelayConnectorError { return connectorError }
        let code = task.closeCode
        let reason = task.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? ""
        if code != .invalid, code.rawValue >= 1000 {
            return .handshakeRejected(closeCode: code.rawValue, reason: reason)
        }
        return .transport(error.localizedDescription)
    }
}

/// Short TCP connect probe for a direct candidate (`probeTcpReachable` in `pairing.ts`).
public enum RelayTCPProbe {
    public static func isReachable(_ url: URL, timeout: TimeInterval) async -> Bool {
        guard let host = url.host, let port = Self.port(of: url) else { return false }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
            let once = Once()
            let finish: @Sendable (Bool) -> Void = { reachable in
                guard once.claim() else { return }
                connection.cancel()
                continuation.resume(returning: reachable)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(true)
                case .failed, .cancelled:
                    finish(false)
                default:
                    break
                }
            }
            connection.start(queue: DispatchQueue(label: "com.lumenopen.lumenbox.relay-probe"))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                finish(false)
            }
        }
    }

    static func port(of url: URL) -> NWEndpoint.Port? {
        if let port = url.port { return NWEndpoint.Port(rawValue: UInt16(clamping: port)) }
        switch url.scheme?.lowercased() {
        case "wss": return 443
        case "ws": return 80
        default: return nil
        }
    }
}

/// Runs its body exactly once across threads.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    /// True for the first caller only.
    func claim() -> Bool {
        lock.withLock {
            if claimed { return false }
            claimed = true
            return true
        }
    }
}
