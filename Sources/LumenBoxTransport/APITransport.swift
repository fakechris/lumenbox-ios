import Darwin
import Foundation
import LumenBoxContract
import LumenBoxHealth
import LumenBoxRelay
import LumenBoxStorage

public struct TransportRequest: Sendable, Equatable {
    public let method: String
    public let path: String
    public var headers: [String: String]
    public let body: Data?
    public let idempotencyKey: String?
    public let requiresCredential: Bool
    private var diagnostics: Journeys?

    package func tracingSends(in store: Journeys) -> Self {
        var copy = self
        copy.diagnostics = store
        return copy
    }

    // Resolve at dispatch, including after a token refresh, not at queue drain.
    package var sendTrace: String? {
        guard requiresCredential, method == "POST", let idempotencyKey else { return nil }
        return diagnostics?.sendTrace(for: idempotencyKey)
    }

    public init(
        method: String,
        path: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        idempotencyKey: String? = nil,
        requiresCredential: Bool = true
    ) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
        self.idempotencyKey = idempotencyKey ?? (method.uppercased() == "POST" ? UUID().uuidString.lowercased() : nil)
        self.requiresCredential = requiresCredential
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

    /// The same lock held across `await` points, for work that must stay inside it but suspends
    /// (a token rotation that waits on the network). `lock(at:)` waits off the cooperative pool.
    public final class Handle: @unchecked Sendable {
        private let fd: Int32
        private let lock = NSLock()
        private var released = false

        private init(fd: Int32) {
            self.fd = fd
        }

        static func acquire(lockFileURL: URL) throws -> Handle {
            let fd = open(lockFileURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
            guard fd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard flock(fd, LOCK_EX) == 0 else {
                let code = errno
                close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            return Handle(fd: fd)
        }

        public func unlock() {
            lock.withLock {
                guard !released else { return }
                released = true
                _ = flock(fd, LOCK_UN)
                close(fd)
            }
        }

        deinit { unlock() }
    }

    /// Waits for the lock off the cooperative pool, since `flock(LOCK_EX)` blocks: on Grand Central
    /// Dispatch's own threads, so whoever holds the lock can always go on and release it.
    public static func lock(at lockFileURL: URL) async throws -> Handle {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Handle, Error>) in
            DispatchQueue(label: "com.lumenopen.lumenbox.file-lock", qos: .utility).async {
                do {
                    continuation.resume(returning: try Handle.acquire(lockFileURL: lockFileURL))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

private final class StripSendTrace: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        var redirected = request
        redirected.setValue(nil, forHTTPHeaderField: "X-LumenBox-Send-Trace")
        completionHandler(redirected)
    }
}

public final class DirectHTTPSTransport: APITransport, StreamingTransport, @unchecked Sendable {
    private static func defaultTrip(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, res) = try await URLSession.shared.data(for: req, delegate: StripSendTrace())
        guard let http = res as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    public typealias RoundTripper = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    /// How a stream's request is opened; the answer must be `2xx` or it throws the refusal.
    public typealias ByteOpener = @Sendable (URLRequest) async throws -> any ServerEventStream

    private let baseURL: URL
    private let connectionId: String
    private let installation: InstallationConnection?
    private let store: InstallationStore
    private let roundTrip: RoundTripper
    private let openStream: ByteOpener
    private let lock = NSLock()
    private var accessTokenInMemory: String?

    public init(
        baseURL: URL,
        connectionId: String,
        store: InstallationStore,
        installation: InstallationConnection? = nil,
        initialAccessToken: String? = nil,
        roundTrip: RoundTripper? = nil,
        openStream: @escaping ByteOpener = { try await LineSourceEventStream.overURLSession($0) }
    ) {
        self.baseURL = baseURL
        self.connectionId = connectionId
        self.installation = installation
        self.store = store
        self.accessTokenInMemory = initialAccessToken
        self.roundTrip = roundTrip ?? Self.defaultTrip
        self.openStream = openStream
    }

    public func send(_ request: TransportRequest) async throws -> TransportResponse {
        let urlRequest = try urlRequest(for: request)
        let (data, http) = try await roundTrip(urlRequest)
        if http.statusCode == 401,
           let err = try? JSONDecoder().decode(ApiErrorEnvelope.self, from: data),
           err.isAccessRemoved {
            if let installation, installation.id == connectionId {
                _ = try store.wipeConnection(id: connectionId, matchingInstallation: installation)
            }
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

    public func openEvents(_ request: TransportRequest) async throws -> any ServerEventStream {
        try await openStream(try urlRequest(for: request))
    }

    /// The request as `URLSession` is given it: the path and its query under the server's own
    /// prefix, the headers, the `Idempotency-Key`, and the token held in memory when there is one.
    public func urlRequest(for request: TransportRequest) throws -> URLRequest {
        var components = URLComponents()
        components.scheme = baseURL.scheme
        components.host = baseURL.host
        components.port = baseURL.port
        // `path` may carry a query (`/api/v1/devices?cursor=2`); it stays a query, not part of the path.
        // The server's own path prefix (a reverse proxy's) is kept as it was written, escapes and all.
        let (path, query) = Self.split(request.path)
        let prefix = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? "/"
        components.percentEncodedPath = Self.join(prefix, path)
        components.percentEncodedQuery = query
        guard let url = components.url else { throw URLError(.badURL) }
        var urlRequest = URLRequest(url: url)
        if request.headers["cache-control"]?.contains("no-cache") == true {
            urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        }
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        for (k, v) in request.headers {
            urlRequest.setValue(v, forHTTPHeaderField: k)
        }
        if let idem = request.idempotencyKey {
            urlRequest.setValue(idem, forHTTPHeaderField: "Idempotency-Key")
        }
        if request.requiresCredential, let token = lock.withLock({ accessTokenInMemory }) {
            urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if url.scheme?.lowercased() == "https", urlRequest.value(forHTTPHeaderField: "Authorization") != nil,
           let trace = request.sendTrace {
            urlRequest.setValue(trace, forHTTPHeaderField: "X-LumenBox-Send-Trace")
        }
        return urlRequest
    }

    /// A request path with its query, if it was given one.
    static func split(_ path: String) -> (path: String, query: String?) {
        let pieces = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        return (String(pieces[0]), pieces.count > 1 ? String(pieces[1]) : nil)
    }

    /// `path` under a server's path prefix, with one slash where they meet.
    static func join(_ prefix: String, _ path: String) -> String {
        let head = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        let tail = path.hasPrefix("/") ? path : "/" + path
        return head + tail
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
