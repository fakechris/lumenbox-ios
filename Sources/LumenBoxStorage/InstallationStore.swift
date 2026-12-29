import CryptoKit
import Darwin
import Foundation
import LumenBoxContract
import Security

public protocol KeychainStoreProtocol: Sendable {
    func write(namespace: String, key: String, data: Data) throws
    func read(namespace: String, key: String) throws -> Data?
    func deleteNamespace(_ namespace: String) throws
    func deleteAll() throws
}

public extension KeychainStoreProtocol {
    /// Forgets one entry and leaves the rest of its namespace alone — a namespace also holds the
    /// installation's cache key, so clearing a token must not take that with it. A store that can
    /// delete a single item does; the default empties the value, which `read` then reports absent.
    func remove(namespace: String, key: String) throws {
        try write(namespace: namespace, key: key, data: Data())
    }
}

public final class InMemoryKeychainStore: KeychainStoreProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: [String: Data]] = [:]

    public init() {}

    public func write(namespace: String, key: String, data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        if data.isEmpty {
            storage[namespace]?[key] = nil
        } else {
            storage[namespace, default: [:]][key] = data
        }
    }

    public func read(namespace: String, key: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let data = storage[namespace]?[key]
        return (data?.isEmpty ?? true) ? nil : data
    }

    public func remove(namespace: String, key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage[namespace]?[key] = nil
    }

    public func deleteNamespace(_ namespace: String) throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeValue(forKey: namespace)
    }

    public func deleteAll() throws {
        lock.lock()
        defer { lock.unlock() }
        storage.removeAll()
    }

    /// Everything a namespace holds, for tests that check what was or was not kept.
    func entries(namespace: String) -> [String: Data] {
        lock.withLock { storage[namespace] ?? [:] }
    }
}

/// Non-migratable Keychain wrapper (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, `docs/110 §4.2`).
public final class SystemKeychainStore: KeychainStoreProtocol, Sendable {
    private let servicePrefix: String
    private let accessGroup: String?

    public init(servicePrefix: String = "com.lumenopen.lumenbox", accessGroup: String? = nil) {
        self.servicePrefix = servicePrefix
        self.accessGroup = accessGroup
    }

    private func baseQuery(namespace: String, key: String? = nil) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(servicePrefix).\(namespace)",
        ]
        if let key { q[kSecAttrAccount as String] = key }
        if let accessGroup { q[kSecAttrAccessGroup as String] = accessGroup }
        return q
    }

    /// In place when the entry exists: a token rotated by way of delete-then-add would be nowhere
    /// at all if the app stopped between the two.
    public func write(namespace: String, key: String, data: Data) throws {
        let query = baseQuery(namespace: namespace, key: key)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updated = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updated == errSecItemNotFound {
            var entry = query
            for (name, value) in attributes { entry[name] = value }
            let status = SecItemAdd(entry as CFDictionary, nil)
            guard status == errSecSuccess else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
            }
        } else if updated != errSecSuccess {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(updated))
        }
    }

    public func read(namespace: String, key: String) throws -> Data? {
        var query = baseQuery(namespace: namespace, key: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return result as? Data
    }

    public func remove(namespace: String, key: String) throws {
        let status = SecItemDelete(baseQuery(namespace: namespace, key: key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    public func deleteNamespace(_ namespace: String) throws {
        let status = SecItemDelete(baseQuery(namespace: namespace) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    public func deleteAll() throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
}

/// Cold-launch reinstall detector (`docs/110 §3.4`):
/// `UserDefaults` disappears on app uninstall while Keychain persists; when the marker is missing,
/// stale Keychain entries are purged before generating a fresh `deviceId`.
public enum InstallMarker {
    private static let markerKey = "com.lumenopen.lumenbox.installId"

    @discardableResult
    public static func reconcileColdLaunch(
        defaults: UserDefaults,
        keychain: KeychainStoreProtocol
    ) throws -> (installId: String, didPurgeStaleKeychain: Bool) {
        if let existing = defaults.string(forKey: markerKey), !existing.isEmpty {
            return (existing, false)
        }
        try keychain.deleteAll()
        let fresh = "inst_\(UUID().uuidString.lowercased())"
        defaults.set(fresh, forKey: markerKey)
        return (fresh, true)
    }
}

public enum InstallationStoreError: Error, Sendable, Equatable {
    case personalInstallationAlreadyExists
    case installationNotFound(String)
    case installationIndexUnavailable
}

public struct InstallationConnection: Codable, Sendable, Hashable, Identifiable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case personalMac
        case organisation
    }

    public let id: String
    public let connId: String
    public let kind: Kind
    public let displayName: String
    public let serverOriginOrRelayURL: String
    public let installationSessionID: UUID?
    public var needsYouCount: Int
    public var redactLockScreenNotifications: Bool

    public init(
        id: String,
        connId: String,
        kind: Kind,
        displayName: String,
        serverOriginOrRelayURL: String,
        installationSessionID: UUID? = UUID(),
        needsYouCount: Int = 0,
        redactLockScreenNotifications: Bool = true
    ) {
        self.id = id
        self.connId = connId
        self.kind = kind
        self.displayName = displayName
        self.serverOriginOrRelayURL = serverOriginOrRelayURL
        self.installationSessionID = installationSessionID
        self.needsYouCount = needsYouCount
        self.redactLockScreenNotifications = redactLockScreenNotifications
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        connId = try container.decode(String.self, forKey: .connId)
        kind = try container.decode(Kind.self, forKey: .kind)
        displayName = try container.decode(String.self, forKey: .displayName)
        serverOriginOrRelayURL = try container.decode(String.self, forKey: .serverOriginOrRelayURL)
        installationSessionID = try container.decodeIfPresent(UUID.self, forKey: .installationSessionID)
        needsYouCount = try container.decodeIfPresent(Int.self, forKey: .needsYouCount) ?? 0
        // Default on (`INV-2699`): an older record without this key hides details on the lock screen.
        redactLockScreenNotifications = try container.decodeIfPresent(Bool.self, forKey: .redactLockScreenNotifications) ?? true
    }
}

/// Top-level cross-installation projection (`docs/95 §4`, `docs/110 §0.2`):
/// only per-installation `Needs you` counts cross installation boundaries.
public struct NeedsYouProjection: Sendable, Equatable {
    public let installationId: String
    public let displayName: String
    public let kind: InstallationConnection.Kind
    public let needsYouCount: Int
}

public final class InstallationStore: @unchecked Sendable {
    private struct OfflineStoreEntry {
        let installationSessionID: UUID?
        let store: ConnectionOfflineStore
    }

    private let lock = NSLock()
    private let keychain: KeychainStoreProtocol
    private let rootDirectory: URL
    /// The installations on this phone (`docs/110 §0.2`), written down to find them again at the
    /// next launch with the caches and credentials that go with them.
    private let listFileURL: URL
    private let listLockFileURL: URL
    /// Written once lock-screen redaction has defaulted on (`INV-2699`): existing installations
    /// saved under the earlier default (`false`) are turned on once, and any later choice to turn
    /// it off stays off.
    private let redactionDefaultMarkerURL: URL
    private var connections: [String: InstallationConnection] = [:]
    private var offlineStores: [String: OfflineStoreEntry] = [:]

    public init(keychain: KeychainStoreProtocol, rootDirectory: URL) throws {
        self.keychain = keychain
        self.rootDirectory = rootDirectory
        listFileURL = rootDirectory.appendingPathComponent("installations.json")
        listLockFileURL = rootDirectory.appendingPathComponent("installations.lock")
        redactionDefaultMarkerURL = rootDirectory.appendingPathComponent("redaction-default.v1")
        try FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        try migrateRedactionDefaultIfNeeded()
        // A list that cannot be read is started over.
        if let data = try? Data(contentsOf: listFileURL) {
            connections = (try? JSONDecoder().decode([String: InstallationConnection].self, from: data)) ?? [:]
        }
    }

    private func migrateRedactionDefaultIfNeeded() throws {
        guard !FileManager.default.fileExists(atPath: redactionDefaultMarkerURL.path) else { return }
        try InstallationListFileLock.withLock(at: listLockFileURL) {
            guard !FileManager.default.fileExists(atPath: redactionDefaultMarkerURL.path) else { return }
            guard FileManager.default.fileExists(atPath: listFileURL.path) else {
                try Data().write(to: redactionDefaultMarkerURL, options: .atomic)
                return
            }
            let data = try Data(contentsOf: listFileURL)
            guard var existing = try? JSONDecoder().decode([String: InstallationConnection].self, from: data) else {
                // Leave a corrupt index untouched so recovery can quarantine the original bytes.
                return
            }
            var changed = false
            for (id, var connection) in existing where !connection.redactLockScreenNotifications {
                connection.redactLockScreenNotifications = true
                existing[id] = connection
                changed = true
            }
            if changed {
                try JSONEncoder().encode(existing).write(to: listFileURL, options: .atomic)
            }
            try Data().write(to: redactionDefaultMarkerURL, options: .atomic)
        }
    }

    @discardableResult
    public func reloadConnectionsFromDisk() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        do {
            return try InstallationListFileLock.withLock(at: listLockFileURL) {
                try reloadConnectionsFromDiskLocked(allowMissing: false)
            }
        } catch {
            return false
        }
    }

    private func reloadConnectionsFromDiskLocked(allowMissing: Bool) throws -> Bool {
        guard FileManager.default.fileExists(atPath: listFileURL.path) else {
            if allowMissing { connections = [:] }
            return allowMissing
        }
        let data = try Data(contentsOf: listFileURL)
        guard let reloaded = try? JSONDecoder().decode([String: InstallationConnection].self, from: data) else {
            let quarantineURL = rootDirectory.appendingPathComponent(
                "installations.corrupt-\(UUID().uuidString).json"
            )
            try data.write(to: quarantineURL, options: .atomic)
            guard try Data(contentsOf: quarantineURL) == data else {
                throw InstallationStoreError.installationIndexUnavailable
            }
            try FileManager.default.removeItem(at: listFileURL)
            // Corrupt index recovered: mark the migration boundary complete so later opt-outs stay.
            if !FileManager.default.fileExists(atPath: redactionDefaultMarkerURL.path) {
                try Data().write(to: redactionDefaultMarkerURL, options: .atomic)
            }
            connections = [:]
            return true
        }
        connections = reloaded
        return true
    }

    private func requireFreshConnections() throws {
        guard try reloadConnectionsFromDiskLocked(allowMissing: true) else {
            throw InstallationStoreError.installationIndexUnavailable
        }
    }

    private func persist() throws {
        try JSONEncoder().encode(connections).write(to: listFileURL, options: .atomic)
    }

    public func addConnection(_ connection: InstallationConnection) throws {
        lock.lock()
        defer { lock.unlock() }
        try InstallationListFileLock.withLock(at: listLockFileURL) {
            try requireFreshConnections()
            if connection.kind == .personalMac,
               connections.values.contains(where: { $0.kind == .personalMac && $0.id != connection.id }) {
                throw InstallationStoreError.personalInstallationAlreadyExists
            }

            let previous = connections
            let dbKey = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            try keychain.write(namespace: "conn.\(connection.id)", key: "dbKey", data: dbKey)
            let connDir = rootDirectory.appendingPathComponent(connection.id, isDirectory: true)
            try FileManager.default.createDirectory(at: connDir, withIntermediateDirectories: true)

            connections[connection.id] = connection
            do {
                try persist()
            } catch {
                connections = previous
                throw error
            }
        }
    }

    public func connection(byId id: String) -> InstallationConnection? {
        lock.lock()
        defer { lock.unlock() }
        return connections[id]
    }

    public func currentConnection(byId id: String) throws -> InstallationConnection? {
        lock.lock()
        defer { lock.unlock() }
        return try InstallationListFileLock.withLock(at: listLockFileURL) {
            try requireFreshConnections()
            return connections[id]
        }
    }

    public func updatePersonalRelayURL(connectionId: String, connId: String, relayURL: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try InstallationListFileLock.withLock(at: listLockFileURL) {
            try requireFreshConnections()
            guard let existing = connections[connectionId],
                  existing.kind == .personalMac,
                  existing.connId == connId,
                  existing.serverOriginOrRelayURL != relayURL
            else { return }
            let previous = connections
            connections[connectionId] = InstallationConnection(
                id: existing.id,
                connId: existing.connId,
                kind: existing.kind,
                displayName: existing.displayName,
                serverOriginOrRelayURL: relayURL
            )
            do {
                try persist()
            } catch {
                connections = previous
                throw error
            }
        }
    }

    public func isCurrentInstallation(_ expected: InstallationConnection) -> Bool {
        guard let current = try? currentConnection(byId: expected.id) else { return false }
        return current.installationSessionID == expected.installationSessionID
    }

    @discardableResult
    public func replaceConnectionSession(
        _ connection: InstallationConnection,
        matchingSessionID expectedSessionID: UUID?
    ) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return try InstallationListFileLock.withLock(at: listLockFileURL) {
            try requireFreshConnections()
            guard let current = connections[connection.id],
                  current.installationSessionID == expectedSessionID else { return false }
            var replacement = connection
            replacement.needsYouCount = current.needsYouCount
            replacement.redactLockScreenNotifications = current.redactLockScreenNotifications
            connections[connection.id] = replacement
            do {
                try persist()
            } catch {
                connections[connection.id] = current
                throw error
            }
            return true
        }
    }

    public func withOfflineStore<Value>(
        for connection: InstallationConnection,
        perform operation: (ConnectionOfflineStore) throws -> Value
    ) throws -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return try InstallationListFileLock.withLock(at: listLockFileURL) {
            try requireFreshConnections()
            guard let current = connections[connection.id],
                  current.installationSessionID == connection.installationSessionID else {
                return nil
            }
            return try operation(offlineStoreLocked(forConnectionId: connection.id))
        }
    }

    public func withCurrentInstallation<Value>(
        _ expected: InstallationConnection,
        perform operation: () throws -> Value
    ) throws -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return try InstallationListFileLock.withLock(at: listLockFileURL) {
            try requireFreshConnections()
            guard let current = connections[expected.id],
                  current.installationSessionID == expected.installationSessionID else {
                return nil
            }
            return try operation()
        }
    }

    public func connection(byConnId connId: String) -> InstallationConnection? {
        lock.lock()
        defer { lock.unlock() }
        return connections.values.first { $0.connId == connId }
    }

    public func saveRefreshToken(_ token: String, forConnectionId id: String) throws {
        try keychain.write(namespace: "conn.\(id)", key: "refreshToken", data: Data(token.utf8))
    }

    public func readRefreshToken(forConnectionId id: String) throws -> String? {
        guard let data = try keychain.read(namespace: "conn.\(id)", key: "refreshToken") else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// What an installation has waiting, as the top-level list shows it, written down with the
    /// installation so a relaunch shows the same until it is read again.
    public func setNeedsYouCount(_ count: Int, forConnectionId id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try InstallationListFileLock.withLock(at: listLockFileURL) {
            try requireFreshConnections()
            let bounded = max(0, count)
            guard var connection = connections[id], connection.needsYouCount != bounded else { return }
            let before = connection.needsYouCount
            connection.needsYouCount = bounded
            connections[id] = connection
            do {
                try persist()
            } catch {
                connections[id]?.needsYouCount = before
                throw error
            }
        }
    }

    public func setLockScreenRedaction(_ enabled: Bool, forConnectionId id: String) throws {
        lock.lock()
        defer { lock.unlock() }
        try InstallationListFileLock.withLock(at: listLockFileURL) {
            try requireFreshConnections()
            guard var connection = connections[id], connection.redactLockScreenNotifications != enabled else { return }
            let before = connection.redactLockScreenNotifications
            connection.redactLockScreenNotifications = enabled
            connections[id] = connection
            do {
                try persist()
            } catch {
                connections[id]?.redactLockScreenNotifications = before
                throw error
            }
        }
    }

    public func topLevelNeedsYouProjection() -> [NeedsYouProjection] {
        lock.lock()
        defer { lock.unlock() }
        return connections.values
            .sorted { $0.id < $1.id }
            .map {
                NeedsYouProjection(
                    installationId: $0.id,
                    displayName: $0.displayName,
                    kind: $0.kind,
                    needsYouCount: $0.needsYouCount
                )
            }
    }

    /// Opens (or returns the already open) per-connection encrypted offline cache, sealed under this
    /// connection's own 256-bit Keychain `dbKey` (`docs/110 §2`, INV-2242). The SQLite file lives in
    /// the connection's isolated directory, so `wipeConnection(id:)` removes it with everything else.
    public func offlineStore(forConnectionId id: String) throws -> ConnectionOfflineStore {
        lock.lock()
        defer { lock.unlock() }
        return try offlineStoreLocked(forConnectionId: id)
    }

    /// The connection's store for what was made under the installation's session `expected` — and
    /// for nothing once another session is current: the person signed in again, or someone else did
    /// on this phone (`INV-2994`) — nor once the connection is no longer listed, whatever became
    /// of its key. What was made under the old one is then given no store, so it writes into
    /// neither the new session's queue nor its cache, and reads neither. Nil, then.
    public func offlineStore(forConnectionId id: String, underSession expected: UUID?) throws -> ConnectionOfflineStore? {
        lock.lock()
        defer { lock.unlock() }
        guard let current = connections[id], current.installationSessionID == expected else { return nil }
        return try offlineStoreLocked(forConnectionId: id)
    }

    private func offlineStoreLocked(forConnectionId id: String) throws -> ConnectionOfflineStore {
        let sessionID = connections[id]?.installationSessionID
        if let open = offlineStores[id] {
            if open.installationSessionID == sessionID, !open.store.isClosed { return open.store }
            try open.store.close()
            offlineStores[id] = nil
        }
        guard let dbKey = try keychain.read(namespace: "conn.\(id)", key: "dbKey") else {
            throw OfflineCacheError.keyMissing(id)
        }
        let databaseURL = rootDirectory
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent(ConnectionOfflineStore.databaseFileName)
        let store = try ConnectionOfflineStore(connectionId: id, databaseURL: databaseURL, dbKey: dbKey)
        offlineStores[id] = OfflineStoreEntry(installationSessionID: sessionID, store: store)
        return store
    }

    /// Immediate remote wipe on `401 code: "access-removed"` (`docs/110 §4.5`):
    /// 1. destroys the isolated Keychain namespace (refresh token + 256-bit SQLite key), which makes
    ///    every sealed row unreadable at once;
    /// 2. closes the connection's SQLite handle;
    /// 3. removes the cache directory, i.e. the database file and its `-wal` / `-shm` sidecars,
    /// without disturbing any other installation.
    ///
    /// Every step is attempted even if an earlier one fails; the first failure is rethrown.
    public func wipeConnection(id: String) throws {
        _ = try wipeConnection(id: id, matchingSessionID: nil, expectedExists: nil, requiresMatch: false)
    }

    @discardableResult
    public func wipeConnection(id: String, matchingSessionID: UUID?) throws -> Bool {
        try wipeConnection(id: id, matchingSessionID: matchingSessionID, expectedExists: true, requiresMatch: true)
    }

    @discardableResult
    public func wipeConnection(id: String, matchingInstallation expected: InstallationConnection?) throws -> Bool {
        try wipeConnection(
            id: id,
            matchingSessionID: expected?.installationSessionID,
            expectedExists: expected != nil,
            requiresMatch: true
        )
    }

    private func wipeConnection(
        id: String,
        matchingSessionID: UUID?,
        expectedExists: Bool?,
        requiresMatch: Bool
    ) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var firstError: Error?
        let wiped = try InstallationListFileLock.withLock(at: listLockFileURL) {
            let canPersist: Bool
            do {
                try requireFreshConnections()
                canPersist = true
            } catch {
                if requiresMatch { throw error }
                canPersist = false
                firstError = error
            }
            if requiresMatch {
                let current = connections[id]
                if let current {
                    guard expectedExists == true,
                          current.installationSessionID == matchingSessionID else { return false }
                }
            }
            connections.removeValue(forKey: id)
            let offlineStore = offlineStores.removeValue(forKey: id)?.store
            do {
                try keychain.deleteNamespace("conn.\(id)")
            } catch {
                firstError = firstError ?? error
            }
            do {
                try offlineStore?.close()
            } catch {
                firstError = firstError ?? error
            }
            let connDir = rootDirectory.appendingPathComponent(id, isDirectory: true)
            if FileManager.default.fileExists(atPath: connDir.path) {
                do {
                    try FileManager.default.removeItem(at: connDir)
                } catch {
                    firstError = firstError ?? error
                }
            }
            if canPersist {
                do {
                    try persist()
                } catch {
                    firstError = firstError ?? error
                }
            }
            return true
        }
        if let firstError { throw firstError }
        return wiped
    }
}

private enum InstallationListFileLock {
    static func withLock<Value>(at url: URL, body: () throws -> Value) throws -> Value {
        let descriptor = open(url.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { _ = flock(descriptor, LOCK_UN) }
        return try body()
    }
}
