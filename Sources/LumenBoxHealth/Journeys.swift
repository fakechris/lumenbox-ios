import Foundation

public enum JourneyEvent: String, Codable, Sendable {
    case login, firstReply = "first_reply", notification, share
}

public enum JourneyResult: String, Codable, Sendable {
    case success, network, auth, invalid, timeout, unavailable, other, cancelled, abandoned

    var outcome: String {
        switch self {
        case .success: "success"
        case .cancelled, .abandoned: "interrupted"
        default: "failure"
        }
    }
}

enum JourneyDuration: String, Codable {
    case lt1s, one = "1to5s", five = "5to30s", thirty = "30to120s", ge120s

    init(_ seconds: TimeInterval) {
        switch seconds {
        case ..<1: self = .lt1s
        case ..<5: self = .one
        case ..<30: self = .five
        case ..<120: self = .thirty
        default: self = .ge120s
        }
    }
}

/// Only the containing app sets policy and sends. Extensions can append to the
/// same bounded journal without learning the collector address or credential.
public struct Journeys: Sendable, Equatable {
    public static let shared = Journeys(directory: FileManager.default.containerURL(
        forSecurityApplicationGroupIdentifier: "group.com.lumenopen.lumenbox"
    )?.appending(path: "Journeys"))
    public static let changed = Notification.Name("Journeys.changed")
    let directory: URL?

    struct Attempt: Codable {
        let id: UUID
        let event: JourneyEvent
        let version: String
        let build: String
        let channel: HealthRecord.Channel
        let osMajor: Int
        var began: Date?
        var result: JourneyResult?
        var duration: JourneyDuration?
        var sentStart = false
        var done = false

        mutating func finish(_ value: JourneyResult, now: Date) {
            guard let began else { return }
            duration = JourneyDuration(now.timeIntervalSince(began))
            result = value
            self.began = nil
        }

        func body() -> Data? {
            let record = HealthRecord(id: id.uuidString.lowercased(), version: version, build: build,
                                      osMajor: osMajor, channel: channel, safeMode: false)
            guard record.validDimensions else { return nil }
            let end = sentStart ? result : nil
            let fields: [String: Any] = [
                "schema": 1, "platform": "ios", "version": version, "build": build,
                "channel": channel.rawValue, "osMajor": osMajor, "id": record.id,
                "event": event.rawValue, "outcome": end?.outcome ?? "started",
                "duration": end == nil ? "none" : duration?.rawValue ?? "none",
                "code": end == .success ? "none" : end?.rawValue ?? "none"
            ]
            return try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
        }
    }

    struct Journal: Codable {
        let scope: String?
        var version: String
        var build: String
        var channel: HealthRecord.Channel
        var attempts: [Attempt] = []
        // nil means no host tracing consent, including journals from earlier builds.
        var traces: [SendTrace]?
    }

    struct SendTrace: Codable {
        let keyHash: String
        let id: UUID
        let submitted: Date

        func valid(at now: Date) -> Bool {
            (0..<900).contains(now.timeIntervalSince(submitted))
        }

        var header: String {
            let hex = id.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            return "v1:ios:\(hex):\(Int64(submitted.timeIntervalSince1970 * 1000))"
        }
    }

    // Register only at submission, never while draining either outbox.
    package func submitted(_ key: String, now: Date = Date()) {
        edit { journal in
            guard var traces = journal?.traces else { return }
            traces.removeAll { !$0.valid(at: now) }
            let hash = digest(key)
            guard !traces.contains(where: { $0.keyHash == hash }) else { return }
            traces.append(SendTrace(keyHash: hash, id: UUID(), submitted: now))
            journal?.traces = Array(traces.suffix(256))
        }
    }

    package func sendTrace(for key: String, now: Date = Date()) -> String? {
        edit { journal -> String? in
            journal?.traces?.removeAll { !$0.valid(at: now) }
            let hash = digest(key)
            return journal?.traces?.first { $0.keyHash == hash }?.header
        } ?? nil
    }

    // Serialise read/modify/replace across all three processes. Never hold the
    // lock across a network call or an extension completion callback.
    private func edit<T>(_ change: (inout Journal?) -> T) -> T? {
        guard var folder = directory else { return nil }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try folder.setResourceValues(values)
            let fd = open(folder.appending(path: "lock").path, O_CREAT | O_RDWR, 0o600)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            guard flock(fd, LOCK_EX) == 0 else { return nil }
            let url = folder.appending(path: "journal")
            let data = try? Data(contentsOf: url)
            var journal = data.flatMap { try? JSONDecoder().decode(Journal.self, from: $0) }
            let result = change(&journal)
            if let journal {
                let encoded = try JSONEncoder().encode(journal)
                if encoded != data { try encoded.write(to: url, options: .atomic) }
            } else if data != nil {
                try FileManager.default.removeItem(at: url)
            }
            return result
        } catch { return nil }
    }

    func configure(_ policy: HealthPolicy, version: String, build: String, channel: String,
                   launch: Bool, traceSends: Bool = false, now: Date = Date()) {
        edit { journal in
            guard policy != .off else { journal = nil; return }
            var updated = Journal(scope: policy.scope, version: version, build: build,
                                  channel: HealthRecord.Channel(rawValue: channel) ?? .dev)
            if let old = journal, old.scope == policy.scope {
                updated.attempts = old.attempts.map { entry in
                    var attempt = entry
                    if let start = entry.began,
                       (launch && (entry.event == .login || entry.event == .firstReply))
                        || now.timeIntervalSince(start) > 86400 {
                        attempt.finish(.abandoned, now: now)
                    }
                    return attempt
                }
            }
            if traceSends {
                updated.traces = journal?.scope == policy.scope
                    ? journal?.traces?.filter { $0.valid(at: now) } ?? [] : []
            }
            journal = updated
        }
    }

    public func begin(_ event: JourneyEvent, now: Date = Date()) -> UUID? {
        let id = UUID()
        let saved = edit { journal in
            guard var state = journal else { return false }
            if state.attempts.count >= 64 {
                state.attempts.remove(at: state.attempts.firstIndex { $0.done || (state.scope == nil && $0.result != nil) } ?? 0)
            }
            state.attempts.append(Attempt(id: id, event: event, version: state.version, build: state.build,
                                          channel: state.channel, osMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
                                          began: now))
            journal = state
            return true
        }
        guard saved == true else { return nil }
        NotificationCenter.default.post(name: Self.changed, object: nil)
        return id
    }

    public func finish(_ id: UUID?, _ result: JourneyResult, now: Date = Date()) {
        guard let id else { return }
        edit { journal in
            guard let i = journal?.attempts.firstIndex(where: { $0.id == id }) else { return }
            journal?.attempts[i].finish(result, now: now)
        }
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    func next(scope: String) -> Attempt? {
        edit { journal -> Attempt? in
            guard journal?.scope == scope else { return nil }
            return journal?.attempts.first { !$0.done && (!$0.sentStart || $0.result != nil) }
        } ?? nil
    }

    @discardableResult
    func acknowledge(_ attempt: Attempt, accepted: Bool) -> Bool {
        edit { journal in
            guard let i = journal?.attempts.firstIndex(where: { $0.id == attempt.id }) else { return true }
            journal?.attempts[i].sentStart = true
            journal?.attempts[i].done = !accepted || attempt.sentStart
            return true
        } ?? false
    }
}

@MainActor
public final class JourneyUploader {
    private let store: Journeys
    private let policy: () -> HealthPolicy
    private let version: String
    private let build: String
    private let channel: String
    private let traceSends: () -> Bool
    private var tracing = false
    private var permission: HealthPolicy?
    private(set) var upload: Task<Void, Never>?
    var post: (URLSession, URLRequest) async -> Int = { session, request in
        let response = try? await session.bytes(for: request).1
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }
    var backoff: (Int) async -> Void = { attempt in
        try? await Task.sleep(for: .seconds(5 * attempt))
    }

    public init(store: Journeys = .shared, version: String, build: String, channel: String,
                traceSends: @escaping () -> Bool = { false },
                policy: @escaping () -> HealthPolicy) {
        self.traceSends = traceSends
        self.store = store
        self.policy = policy
        self.version = version
        self.build = build
        self.channel = channel
        reconcile()
    }

    public func policyChanged() {
        if permission != policy() || tracing != traceSends() { reconcile() }
    }

    public func reconcile(foreground: Bool = false) {
        let current = policy()
        let trace = traceSends()
        if permission != current || tracing != trace || foreground {
            if permission != current {
                upload?.cancel()
                upload = nil
            }
            store.configure(current, version: version, build: build, channel: channel, launch: permission == nil, traceSends: trace)
            tracing = trace
            permission = current
        }
        guard case .managed(let collector) = current, upload == nil else { return }
        upload = Task {
            await send(to: collector)
            if !Task.isCancelled { upload = nil }
        }
    }

    private func send(to collector: HealthPolicy.Collector) async {
        let session = collector.session()
        defer { session.invalidateAndCancel() }
        let url = collector.endpoint.deletingLastPathComponent().appending(path: "journeys")
        while !Task.isCancelled, policy() == .managed(collector), let attempt = store.next(scope: collector.scope) {
            guard let body = attempt.body() else {
                guard store.acknowledge(attempt, accepted: false) else { return }
                continue
            }
            let request = collector.request(to: url, body: body)
            for count in 1...3 {
                guard !Task.isCancelled, policy() == .managed(collector) else { return }
                let status = await post(session, request)
                guard !Task.isCancelled, policy() == .managed(collector) else { return }
                if ReleaseHealth.retry(status) {
                    guard count < 3 else { return }
                    await backoff(count)
                } else {
                    guard store.acknowledge(attempt, accepted: status == 204) else { return }
                    break
                }
            }
        }
    }
}
