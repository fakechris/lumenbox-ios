import CryptoKit
import Foundation
import LaunchSignal

private func digest(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
}

public enum HealthPolicy: Equatable {
    case off, local, managed(Collector)

    public struct Collector: Equatable {
        let endpoint: URL
        let token: String
        public var destination: String {
            endpoint.deletingLastPathComponent().deletingLastPathComponent().absoluteString
        }
        var scope: String { digest(endpoint.absoluteString + "|" + token) }
    }

    public init(enabled: Bool, share: Bool, managed: [String: Any]) {
        guard enabled, managed["HealthEnabled"] == nil || managed["HealthEnabled"] as? Bool == true else {
            self = .off
            return
        }
        guard share, let origin = managed["HealthOrigin"] as? String,
              let parts = URLComponents(string: origin), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, ["", "/"].contains(parts.path),
              let url = parts.url, let token = managed["HealthWriteToken"] as? String,
              token.wholeMatch(of: /[A-Za-z0-9._~+\/-]{1,1024}={0,2}/) != nil else {
            self = .local
            return
        }
        self = .managed(Collector(endpoint: url.appending(path: "v1/release-health"), token: token))
    }

    var scope: String? {
        if case .managed(let collector) = self { return collector.scope }
        return nil
    }
}

struct HealthRecord: Codable {
    enum Startup: String, Codable { case unknown, ready, failed }
    enum Session: String, Codable { case unknown, clean, crash }
    enum Channel: String, Codable { case dev, testflight, appstore }

    let id: String
    let version: String
    let build: String
    let osMajor: Int
    let channel: Channel
    let safeMode: Bool
    var startup = Startup.unknown
    var session = Session.unknown
    var stackHash: String?

    var validDimensions: Bool {
        guard version.wholeMatch(of: /[0-9]{1,6}(\.[0-9]{1,6}){0,3}/) != nil,
              build.wholeMatch(of: /[0-9]{1,20}/) != nil, (1...999).contains(osMajor),
              id.wholeMatch(of: /[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}/) != nil else { return false }
        return true
    }

    func payload() -> Data? {
        guard validDimensions, stackHash == nil || stackHash?.wholeMatch(of: /[0-9a-f]{64}/) != nil else { return nil }
        var fields: [String: Any] = [
            "schema": 1, "platform": "ios", "id": id, "version": version, "build": build,
            "osMajor": osMajor, "channel": channel.rawValue, "startup": startup.rawValue,
            "session": session.rawValue, "safeMode": safeMode, "anr": NSNull()
        ]
        fields["stackHash"] = stackHash
        return try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
    }

    mutating func finish(marker: Data?) {
        guard let marker, marker.count == 16 else { return }
        session = .crash
        if startup == .unknown { startup = .failed }
        let offsets = marker.withUnsafeBytes { bytes in
            [0, 8].map { bytes.loadUnaligned(fromByteOffset: $0, as: UInt64.self) }
                .filter { $0 != 0 }.map { String($0, radix: 16) }
        }
        if !offsets.isEmpty { stackHash = digest(offsets.joined(separator: ":")) }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

extension HealthPolicy.Collector {
    func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 15
        return URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }

    func request(to url: URL, body: Data) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.httpBody = body
        return request
    }
}

@MainActor
public final class ReleaseHealth {
    struct Entry: Codable {
        var record: HealthRecord
        var scope: String?
        var attempts = 0
    }
    struct Journal: Codable {
        var current: Entry?
        var history: [Entry] = []
    }

    private let directory: URL
    private var journalURL: URL { directory.appending(path: "journal") }
    private var counter: URL { directory.appending(path: "attempts") }
    private var marker: URL { directory.appending(path: "fault") }
    private let policy: () -> HealthPolicy
    private(set) var upload: Task<Void, Never>?
    var post: (URLSession, URLRequest) async -> Int = { session, request in
        let response = try? await session.bytes(for: request).1
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }
    var backoff: (Int) async -> Void = { attempt in
        try? await Task.sleep(for: .seconds(5 * attempt))
    }
    private var watching = false
    private(set) var journal = Journal()
    public let safeMode: Bool
    public private(set) var recovering: Bool

    public init(directory: URL, version: String, build: String, channel: String,
                policy: @escaping () -> HealthPolicy, watchSignals: Bool = true) {
        self.directory = directory
        self.policy = policy
        var folder = directory
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        let url = directory.appending(path: "attempts")
        let prior = (try? Data(contentsOf: url))?.first ?? 0
        safeMode = prior >= 2
        recovering = safeMode
        try? Data([min(2, prior) + 1]).write(to: url, options: .atomic)

        let permission = policy()
        guard permission != .off else { lastPolicy = .off; erase(); return }
        if let data = try? Data(contentsOf: journalURL),
           let saved = try? JSONDecoder().decode(Journal.self, from: data) {
            journal = saved
            if var previous = saved.current {
                previous.record.finish(marker: try? Data(contentsOf: marker))
                journal.history = Array((saved.history + [previous]).suffix(20))
            }
        }
        try? FileManager.default.removeItem(at: marker)
        let record = HealthRecord(id: UUID().uuidString.lowercased(), version: version, build: build,
                                  osMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                                  channel: HealthRecord.Channel(rawValue: channel) ?? .dev, safeMode: safeMode)
        journal.current = Entry(record: record, scope: permission.scope)
        reconcile()
        if watchSignals && journal.current != nil {
            LBWatchLaunch(marker.path)
            watching = true
        }
    }

    public func ready() {
        recovering = false
        try? FileManager.default.removeItem(at: counter)
        journal.current?.record.startup = .ready
        save()
    }

    public func failed() {
        journal.current?.record.startup = .failed
        save()
    }

    public func terminating() {
        journal.current?.record.session = .clean
        save()
    }

    private func erase() {
        if watching { LBStopWatching(); watching = false }
        journal = Journal()
        try? FileManager.default.removeItem(at: marker)
        try? FileManager.default.removeItem(at: journalURL)
    }

    private func save() {
        guard policy() != .off else { erase(); return }
        if let data = try? JSONEncoder().encode(journal) {
            try? data.write(to: journalURL, options: .atomic)
        }
    }

    private var lastPolicy: HealthPolicy?

    public func policyChanged() {
        if lastPolicy != policy() { reconcile() }
    }

    public func reconcile() {
        upload?.cancel()
        let permission = policy()
        lastPolicy = permission
        guard permission != .off else { erase(); return }
        if journal.current?.scope != permission.scope { journal.current?.scope = nil }
        for i in journal.history.indices where journal.history[i].scope != permission.scope {
            journal.history[i].scope = nil
        }
        save()
        guard case .managed(let collector) = permission else { return }
        upload = Task { await send(to: collector) }
    }

    static func retry(_ status: Int) -> Bool {
        status == 0 || status == 429 || (500...599).contains(status)
    }

    private func send(to collector: HealthPolicy.Collector) async {
        let session = collector.session()
        defer { session.invalidateAndCancel() }
        while !Task.isCancelled, policy() == .managed(collector),
              let i = journal.history.firstIndex(where: { $0.scope == collector.scope && $0.attempts < 3 }) {
            guard let body = journal.history[i].record.payload() else {
                journal.history[i].scope = nil
                save()
                continue
            }
            let request = collector.request(to: collector.endpoint, body: body)
            journal.history[i].attempts += 1
            save()
            guard policy() == .managed(collector) else { return }
            let status = await post(session, request)
            guard !Task.isCancelled, policy() == .managed(collector) else { return }
            if Self.retry(status) && journal.history[i].attempts < 3 {
                await backoff(journal.history[i].attempts)
            } else {
                journal.history[i].scope = nil
                save()
            }
        }
    }
}
