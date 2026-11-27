import Darwin
import Foundation
import LumenBoxContract
import LumenBoxRelay
import LumenBoxStorage

public struct TransportRequest: Sendable, Equatable {
    public let method: String
    public let path: String
    public var headers: [String: String]
    public let body: Data?
    public let idempotencyKey: String?

    public init(
        method: String,
        path: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        idempotencyKey: String? = nil
    ) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
        self.idempotencyKey = idempotencyKey ?? (method.uppercased() == "POST" ? UUID().uuidString.lowercased() : nil)
    }
}

public struct TransportResponse: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }
}

/// Abstract `/api/v1` transport (`docs/106 §4.1`, `docs/110 §0.3`):
/// identical generated API calls run over direct HTTPS or multiplexed `Noise_IK` relay streams.
public protocol APITransport: Sendable {
    func send(_ request: TransportRequest) async throws -> TransportResponse
}

/// Advisory App Group POSIX file lock (`docs/110 §4.2`) so the main app and
/// `UNNotificationServiceExtension` serialize refresh-token rotation across processes.
public enum CrossProcessFileLock {
    public static func withLock<T>(at lockFileURL: URL, body: () throws -> T) throws -> T {
        let fd = open(lockFileURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }
}

public final class DirectHTTPSTransport: APITransport, @unchecked Sendable {
    public typealias RoundTripper = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    private let baseURL: URL
    private let connectionId: String
    private let store: InstallationStore
    private let roundTrip: RoundTripper
    private let lock = NSLock()
    private var accessTokenInMemory: String?

    public init(
        baseURL: URL,
        connectionId: String,
        store: InstallationStore,
        initialAccessToken: String? = nil,
        roundTrip: @escaping RoundTripper = { req in
            let (data, res) = try await URLSession.shared.data(for: req)
            guard let http = res as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            return (data, http)
        }
    ) {
        self.baseURL = baseURL
        self.connectionId = connectionId
        self.store = store
        self.accessTokenInMemory = initialAccessToken
        self.roundTrip = roundTrip
    }

    public func send(_ request: TransportRequest) async throws -> TransportResponse {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        components.percentEncodedPath = request.path
        var urlRequest = URLRequest(url: components.url!)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (k, v) in request.headers {
            urlRequest.setValue(v, forHTTPHeaderField: k)
        }
        if let idem = request.idempotencyKey {
            urlRequest.setValue(idem, forHTTPHeaderField: "Idempotency-Key")
        }
        let token = lock.withLock { accessTokenInMemory }
        if let token {
            urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, http) = try await roundTrip(urlRequest)
        if http.statusCode == 401,
           let err = try? JSONDecoder().decode(ApiErrorEnvelope.self, from: data),
           err.isAccessRemoved {
            try store.wipeConnection(id: connectionId)
            throw err
        }

        var responseHeaders: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let ks = k as? String, let vs = v as? String {
                responseHeaders[ks.lowercased()] = vs
            }
        }
        return TransportResponse(statusCode: http.statusCode, headers: responseHeaders, body: data)
    }
}

/// Candidate-path encrypted relay transport (`docs/110 §3.1`):
/// probes direct LAN/tailnet URLs first and falls back seamlessly to the untrusted WebSocket relay.
public final class EncryptedRelayTransport: APITransport, Sendable {
    public enum SelectedPath: String, Sendable, Equatable {
        case direct
        case relay
    }

    public let directURLs: [String]
    public let relayURL: String
    private let probeDirect: @Sendable (String) async -> Bool
    private let exchangeOverNoiseIK: @Sendable (SelectedPath, String, TransportRequest) async throws -> TransportResponse

    public init(
        directURLs: [String],
        relayURL: String,
        probeDirect: @escaping @Sendable (String) async -> Bool,
        exchangeOverNoiseIK: @escaping @Sendable (SelectedPath, String, TransportRequest) async throws -> TransportResponse
    ) {
        self.directURLs = directURLs
        self.relayURL = relayURL
        self.probeDirect = probeDirect
        self.exchangeOverNoiseIK = exchangeOverNoiseIK
    }

    public func selectCandidate() async -> (path: SelectedPath, endpoint: String) {
        for candidate in directURLs {
            if await probeDirect(candidate) {
                return (.direct, candidate)
            }
        }
        return (.relay, relayURL)
    }

    public func send(_ request: TransportRequest) async throws -> TransportResponse {
        let chosen = await selectCandidate()
        return try await exchangeOverNoiseIK(chosen.path, chosen.endpoint, request)
    }
}
