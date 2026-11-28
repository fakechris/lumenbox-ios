import Foundation
import Network

/// Source of direct `_lumenbox._tcp` endpoints for the personal Mac (`docs/110 §3.1`).
public protocol LanDiscoveryProvider: Sendable {
    /// Emits `ws://host:port/direct`-style URLs as services are found on the local network. The
    /// stream finishes when `stop()` is called.
    func discoverDirectURLs() -> AsyncStream<URL>
    func stop()
}

public enum LanDirectURL {
    public static let serviceType = "_lumenbox._tcp"
    public static let defaultPath = "/direct"

    /// A service may advertise its WebSocket path in a TXT record; anything that is not an absolute
    /// path falls back to the host default.
    public static func path(fromTXTRecord record: [String: String]) -> String {
        guard let advertised = record["path"], advertised.hasPrefix("/") else { return defaultPath }
        return advertised
    }

    public static func make(host: String, port: Int, path: String = defaultPath, tls: Bool = false) -> URL? {
        guard !host.isEmpty, (1...65_535).contains(port), path.hasPrefix("/") else { return nil }
        let authority: String
        if host.contains(":") {
            // Bare IPv6 literals need brackets and a percent-encoded zone index.
            let inner = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            authority = "[\(inner.replacingOccurrences(of: "%", with: "%25"))]"
        } else {
            authority = host
        }
        let encodedPath = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        let candidate = "\(tls ? "wss" : "ws")://\(authority):\(port)\(encodedPath)"
        guard let url = URL(string: candidate), url.host != nil else { return nil }
        return url
    }

    /// Stable key for a Bonjour service instance, so repeated browse results resolve it only once.
    static func serviceKey(name: String, type: String, domain: String, interface: NWInterface?) -> String {
        "\(name)|\(type)|\(domain)|\(interface?.name ?? "")"
    }
}

/// `Network.framework` `NWBrowser` for `_lumenbox._tcp`. Each discovered service is resolved to a
/// host and port by opening (and immediately dropping) a TCP connection, because Bonjour results carry
/// only the service instance, not its address.
public final class NWBrowsingLanDiscovery: LanDiscoveryProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.lumenopen.lumenbox.lan-discovery")
    private var browser: NWBrowser?
    private var continuation: AsyncStream<URL>.Continuation?
    private var resolvers: [String: NWConnection] = [:]
    private var resolving: Set<String> = []
    private var emitted: Set<URL> = []

    public init() {}

    public func discoverDirectURLs() -> AsyncStream<URL> {
        let browser = NWBrowser(for: .bonjour(type: LanDirectURL.serviceType, domain: nil), using: .tcp)
        lock.withLock {
            stopLocked()
            self.browser = browser
        }
        return AsyncStream { continuation in
            lock.withLock { self.continuation = continuation }
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                self?.resolve(results)
            }
            browser.start(queue: queue)
        }
    }

    public func stop() {
        lock.withLock { stopLocked() }
    }

    private func stopLocked() {
        browser?.cancel()
        browser = nil
        for connection in resolvers.values { connection.cancel() }
        resolvers.removeAll()
        resolving.removeAll()
        continuation?.finish()
        continuation = nil
    }

    private func resolve(_ results: Set<NWBrowser.Result>) {
        lock.lock()
        guard continuation != nil else {
            lock.unlock()
            return
        }
        var toResolve: [(key: String, endpoint: NWEndpoint, record: [String: String])] = []
        for result in results {
            guard case .service(let name, let type, let domain, let interface) = result.endpoint else { continue }
            let key = LanDirectURL.serviceKey(name: name, type: type, domain: domain, interface: interface)
            guard !resolving.contains(key) else { continue }
            resolving.insert(key)
            var record: [String: String] = [:]
            if case .bonjour(let txt) = result.metadata {
                record = txt.dictionary
            }
            toResolve.append((key, .service(name: name, type: type, domain: domain, interface: interface), record))
        }
        lock.unlock()

        for (key, endpoint, record) in toResolve {
            let connection = NWConnection(to: endpoint, using: .tcp)
            lock.withLock { resolvers[key] = connection }
            connection.stateUpdateHandler = { [weak self, weak connection] state in
                guard case .ready = state, let connection else { return }
                defer { connection.cancel() }
                guard case .hostPort(let host, let port)? = connection.currentPath?.remoteEndpoint else { return }
                guard let url = LanDirectURL.make(
                    host: host.debugDescription,
                    port: Int(port.rawValue),
                    path: LanDirectURL.path(fromTXTRecord: record)
                ) else { return }
                self?.emit(url)
            }
            connection.start(queue: queue)
        }
    }

    private func emit(_ url: URL) {
        lock.withLock {
            guard continuation != nil, !emitted.contains(url) else { return }
            emitted.insert(url)
            continuation?.yield(url)
        }
    }
}

/// Fixed list of direct URLs, for tests, previews, and tailnet addresses cached at pairing time.
public struct StaticLanDiscovery: LanDiscoveryProvider {
    private let urls: [URL]

    public init(urls: [URL]) {
        self.urls = urls
    }

    public func discoverDirectURLs() -> AsyncStream<URL> {
        let urls = urls
        return AsyncStream { continuation in
            for url in urls { continuation.yield(url) }
            continuation.finish()
        }
    }

    public func stop() {}
}
