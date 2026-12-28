import Darwin
import Foundation
import Network

/// Source of direct `_lumenbox._tcp` endpoints for the personal Mac (`docs/110 §3.1`).
public protocol LanDiscoveryProvider: Sendable {
    /// Emits `ws://host:port/direct`-style URLs as services are found on the local network. The
    /// stream finishes when `stop()` is called.
    func discoverDirectURLs() -> AsyncStream<URL>
    /// Collects matching `_lumenbox._tcp` direct URLs within `timeout`, filtering by `routeId`
    /// when a service advertises one in its Bonjour TXT record.
    func discoverDirectURLs(routeId: String?, timeout: TimeInterval) async -> [URL]
    func stop()
}

public extension LanDiscoveryProvider {
    func discoverDirectURLs(routeId: String?, timeout: TimeInterval) async -> [URL] {
        _ = routeId
        let stream = discoverDirectURLs()
        let collected = await withTaskGroup(of: [URL].self) { group in
            group.addTask {
                var urls: [URL] = []
                for await url in stream {
                    if !urls.contains(url) { urls.append(url) }
                }
                return urls
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(max(0.05, timeout)))
                self.stop()
                return []
            }
            var merged: [URL] = []
            for await batch in group {
                for url in batch where !merged.contains(url) {
                    merged.append(url)
                }
            }
            return merged
        }
        stop()
        return collected
    }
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

    /// True when the Bonjour TXT record matches the expected `routeId` (or advertises none).
    public static func matchesRoute(_ routeId: String?, txtRecord record: [String: String]) -> Bool {
        guard let expected = routeId, !expected.isEmpty else { return true }
        guard let advertised = record["route"], !advertised.isEmpty else { return true }
        return advertised == expected
    }

    /// Validates that a direct candidate URL targets only a private LAN, Tailscale/MagicDNS,
    /// or `.local` endpoint — never a public IP or arbitrary internet host.
    public static func isAllowedDirectCandidate(_ url: URL, allowLoopback: Bool = false) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "ws" || scheme == "wss" else { return false }
        guard url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return false }
        let path = url.path.isEmpty ? "/" : url.path
        guard path.hasPrefix("/") else { return false }
        if let port = url.port, !(1...65_535).contains(port) { return false }
        guard var host = url.host?.lowercased(), !host.isEmpty else { return false }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if let pct = host.firstIndex(of: "%") {
            host = String(host[..<pct])
        }
        if isPrivateOrTailscaleIPv4(host) || isPrivateIPv6ULA(host) { return true }
        if host.hasSuffix(".local") || host.hasSuffix(".ts.net") {
            let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-")
            return host.unicodeScalars.allSatisfy { allowed.contains($0) } && !host.hasPrefix(".")
        }
        if allowLoopback && (host == "localhost" || host == "::1" || host.hasPrefix("127.")) {
            return true
        }
        return false
    }

    private static func isPrivateOrTailscaleIPv4(_ host: String) -> Bool {
        var addr = in_addr()
        guard inet_pton(AF_INET, host, &addr) == 1 else { return false }
        let value = UInt32(bigEndian: addr.s_addr)
        let a = (value >> 24) & 0xFF
        let b = (value >> 16) & 0xFF
        if a == 10 { return true }                                // 10.0.0.0/8
        if a == 172 && (16...31).contains(b) { return true }      // 172.16.0.0/12
        if a == 192 && b == 168 { return true }                   // 192.168.0.0/16
        if a == 100 && (64...127).contains(b) { return true }     // 100.64.0.0/10 (Tailscale CGNAT)
        return false
    }

    private static func isPrivateIPv6ULA(_ host: String) -> Bool {
        var addr = in6_addr()
        guard inet_pton(AF_INET6, host, &addr) == 1 else { return false }
        let firstByte = withUnsafeBytes(of: &addr) { $0[0] }
        return (firstByte & 0xFE) == 0xFC                         // fc00::/7
    }

    public static func make(host: String, port: Int, path: String = defaultPath, tls: Bool = false) -> URL? {
        guard !host.isEmpty, (1...65_535).contains(port), path.hasPrefix("/") else { return nil }
        let authority: String
        if host.contains(":") {
            // Bare IPv6 literals need brackets and a percent-encoded zone index.
            let inner = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
            authority = "[\(inner.replacingOccurrences(of: "%", with: "%25"))]"
        } else if let zone = host.firstIndex(of: "%") {
            // Network.framework includes the resolving interface even for IPv4.
            let address = String(host[..<zone])
            guard IPv4Address(address) != nil else { return nil }
            authority = address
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
    private var routeFilter: String?

    public init() {}

    public func discoverDirectURLs() -> AsyncStream<URL> {
        discoverDirectURLs(matchingRoute: nil)
    }

    public func discoverDirectURLs(routeId: String?, timeout: TimeInterval) async -> [URL] {
        let stream = discoverDirectURLs(matchingRoute: routeId)
        let urls = await withTaskGroup(of: [URL].self) { group in
            group.addTask {
                var found: [URL] = []
                for await url in stream {
                    if !found.contains(url) { found.append(url) }
                }
                return found
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(max(0.1, timeout)))
                self.stop()
                return []
            }
            var merged: [URL] = []
            for await batch in group {
                for url in batch where !merged.contains(url) {
                    merged.append(url)
                }
            }
            return merged
        }
        stop()
        return urls
    }

    private func discoverDirectURLs(matchingRoute routeId: String?) -> AsyncStream<URL> {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: LanDirectURL.serviceType, domain: nil), using: .tcp)
        lock.withLock {
            stopLocked()
            self.routeFilter = routeId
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
        emitted.removeAll()
        routeFilter = nil
        continuation?.finish()
        continuation = nil
    }

    private func resolve(_ results: Set<NWBrowser.Result>) {
        lock.lock()
        guard continuation != nil else {
            lock.unlock()
            return
        }
        let expectedRoute = routeFilter
        var toResolve: [(key: String, endpoint: NWEndpoint, record: [String: String])] = []
        for result in results {
            guard case .service(let name, let type, let domain, let interface) = result.endpoint else { continue }
            var record: [String: String] = [:]
            if case .bonjour(let txt) = result.metadata {
                record = txt.dictionary
            }
            guard LanDirectURL.matchesRoute(expectedRoute, txtRecord: record) else { continue }
            let key = LanDirectURL.serviceKey(name: name, type: type, domain: domain, interface: interface)
            guard !resolving.contains(key) else { continue }
            resolving.insert(key)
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

    public func discoverDirectURLs(routeId: String?, timeout: TimeInterval) async -> [URL] {
        _ = (routeId, timeout)
        return urls
    }

    public func stop() {}
}
