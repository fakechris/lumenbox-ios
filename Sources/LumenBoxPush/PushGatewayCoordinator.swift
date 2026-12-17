import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport

public struct PushConnectionSyncIdentity: Equatable, Sendable {
    public let connectionID: String
    public let connId: String
    public let installationSessionID: UUID?

    public init(_ connection: InstallationConnection) {
        connectionID = connection.id
        connId = connection.connId
        installationSessionID = connection.installationSessionID
    }
}

public enum PushNotificationLevel: String, Codable, Sendable, Equatable, Hashable {
    case needsYouOnly = "needs-you-only"
    case needsYouAndCompletions = "needs-you-and-completions"
    case off
}

public struct QuietHoursPreference: Codable, Sendable, Equatable {
    public let startLocalTime: String
    public let endLocalTime: String
    public let timezone: String

    public init(startLocalTime: String, endLocalTime: String, timezone: String) {
        self.startLocalTime = startLocalTime
        self.endLocalTime = endLocalTime
        self.timezone = timezone
    }
}

public struct ConnectionPushPreferences: Codable, Sendable, Equatable {
    public let level: PushNotificationLevel
    public let quietHours: QuietHoursPreference?

    public init(
        level: PushNotificationLevel = .needsYouAndCompletions,
        quietHours: QuietHoursPreference? = nil
    ) {
        self.level = level
        self.quietHours = quietHours
    }
}

public struct PushGatewayRegisterRequest: Codable, Sendable, Equatable {
    public let appId: String
    public let deviceId: String
    public let platform: String
    public let channel: String
    public let nativePushToken: String

    public init(
        appId: String,
        deviceId: String,
        platform: String = "ios",
        channel: String = "apns",
        nativePushToken: String
    ) {
        self.appId = appId
        self.deviceId = deviceId
        self.platform = platform
        self.channel = channel
        self.nativePushToken = nativePushToken
    }
}

public enum PushGatewayError: Error, Sendable, Equatable {
    case invalidGatewayURL
    case invalidNativeToken
    case httpStatus(Int)
    case malformedCapabilityToken
    case missingHTTPResponse
    case registrationSuperseded
}

public final class PushGatewayClient: @unchecked Sendable {
    public typealias RoundTrip = @Sendable (String, TransportRequest) async throws -> TransportResponse

    public static let defaultPushGatewayURL = "https://push.lumenbox.com"
    public static let environmentVariable = "AGENTBOX_PUSH_GATEWAY_URL"
    public static let defaultAppID = "com.lumenopen.lumenbox"

    private enum Keys {
        static let namespace = "push.gateway"
        static let deviceID = "deviceId"
        static let nativeToken = "nativeToken"
        static let capabilityToken = "capabilityToken"
    }

    private let keychain: any KeychainStoreProtocol
    private let appID: String
    private let gatewayOriginOverride: String?
    private let envLookup: @Sendable (String) -> String?
    private let unauthenticatedRoundTrip: RoundTrip
    private let stateLock = NSLock()
    private var registrationGeneration: UInt64 = 0

    private struct RegistrationStart {
        let nativeToken: String
        let generation: UInt64
        let cachedCapabilityToken: String?
    }

    public init(
        keychain: any KeychainStoreProtocol,
        appID: String = PushGatewayClient.defaultAppID,
        gatewayOriginOverride: String? = nil,
        envLookup: @escaping @Sendable (String) -> String? = { ProcessInfo.processInfo.environment[$0] },
        unauthenticatedRoundTrip: RoundTrip? = nil
    ) {
        self.keychain = keychain
        self.appID = appID
        self.gatewayOriginOverride = gatewayOriginOverride
        self.envLookup = envLookup
        self.unauthenticatedRoundTrip = unauthenticatedRoundTrip ?? { origin, request in
            try await Self.defaultRoundTrip(origin: origin, request: request)
        }
    }

    public func resolveGatewayOrigin() throws -> String {
        let candidate = gatewayOriginOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty
            ?? envLookup(Self.environmentVariable)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            ?? Self.defaultPushGatewayURL
        var origin = candidate
        while origin.hasSuffix("/") { origin.removeLast() }

        guard let components = URLComponents(string: origin),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(),
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              components.path.isEmpty else {
            throw PushGatewayError.invalidGatewayURL
        }
        let loopback = ["localhost", "127.0.0.1", "::1"].contains(host)
        guard scheme == "https" || (scheme == "http" && loopback) else {
            throw PushGatewayError.invalidGatewayURL
        }
        return origin
    }

    public func cachedCapabilityToken() -> String? {
        stateLock.withLock {
            do {
                guard let data = try keychain.read(namespace: Keys.namespace, key: Keys.capabilityToken) else { return nil }
                let token = String(decoding: data, as: UTF8.self)
                return LumenPushToken.isValid(token) ? token : nil
            } catch {
                return nil
            }
        }
    }

    public func registerNativeToken(_ token: Data) async throws -> String {
        guard !token.isEmpty else { throw PushGatewayError.invalidNativeToken }
        let hexadecimalToken = token.map { String(format: "%02x", $0) }.joined()
        let start = try stateLock.withLock {
            try beginRegistration(hexadecimalToken, replaceStoredNativeToken: true)
        }
        if let cached = start.cachedCapabilityToken { return cached }
        return try await performRegistration(start)
    }

    public func retryCachedRegistration() async throws -> String? {
        let start = try stateLock.withLock { () -> RegistrationStart? in
            guard let data = try keychain.read(namespace: Keys.namespace, key: Keys.nativeToken) else { return nil }
            let token = String(decoding: data, as: UTF8.self)
            guard !token.isEmpty else { return nil }
            return try beginRegistration(token, replaceStoredNativeToken: false)
        }
        guard let start else { return nil }
        if let cached = start.cachedCapabilityToken { return cached }
        return try await performRegistration(start)
    }

    private func beginRegistration(
        _ hexadecimalToken: String,
        replaceStoredNativeToken: Bool
    ) throws -> RegistrationStart {
        guard !hexadecimalToken.isEmpty else { throw PushGatewayError.invalidNativeToken }
        registrationGeneration &+= 1
        let generation = registrationGeneration
        let storedNativeToken = try keychain.read(namespace: Keys.namespace, key: Keys.nativeToken)
        let storedToken = storedNativeToken.map { String(decoding: $0, as: UTF8.self) }
        if !replaceStoredNativeToken,
           storedToken != hexadecimalToken {
            throw PushGatewayError.registrationSuperseded
        }
        if replaceStoredNativeToken, storedToken != hexadecimalToken {
            try keychain.write(namespace: Keys.namespace, key: Keys.nativeToken, data: Data(hexadecimalToken.utf8))
            try keychain.remove(namespace: Keys.namespace, key: Keys.capabilityToken)
        }
        let cachedData = try keychain.read(namespace: Keys.namespace, key: Keys.capabilityToken)
        let cached = cachedData.map { String(decoding: $0, as: UTF8.self) }
            .flatMap { LumenPushToken.isValid($0) ? $0 : nil }
        return RegistrationStart(
            nativeToken: hexadecimalToken,
            generation: generation,
            cachedCapabilityToken: storedToken == hexadecimalToken ? cached : nil
        )
    }

    private func performRegistration(_ start: RegistrationStart) async throws -> String {
        let request = try stateLock.withLock { () throws -> TransportRequest in
            guard registrationGeneration == start.generation,
                  try keychain.read(namespace: Keys.namespace, key: Keys.nativeToken)
                    .map({ String(decoding: $0, as: UTF8.self) }) == start.nativeToken else {
                throw PushGatewayError.registrationSuperseded
            }
            let registration = PushGatewayRegisterRequest(
                appId: appID,
                deviceId: try installationDeviceIDLocked(),
                nativePushToken: start.nativeToken
            )
            return TransportRequest(
                method: "POST",
                path: "/v1/devices/register",
                headers: ["Content-Type": "application/json", "Accept": "application/json"],
                body: try JSONEncoder().encode(registration),
                idempotencyKey: UUID().uuidString.lowercased()
            )
        }
        let response = try await unauthenticatedRoundTrip(
            try resolveGatewayOrigin(),
            request
        )
        guard (200...299).contains(response.statusCode) else {
            throw PushGatewayError.httpStatus(response.statusCode)
        }
        guard let capability = try? JSONDecoder().decode(GatewayRegistrationResponse.self, from: response.body).pushToken,
              LumenPushToken.isValid(capability) else {
            throw PushGatewayError.malformedCapabilityToken
        }
        try stateLock.withLock {
            guard registrationGeneration == start.generation,
                  try keychain.read(namespace: Keys.namespace, key: Keys.nativeToken)
                    .map({ String(decoding: $0, as: UTF8.self) }) == start.nativeToken else {
                throw PushGatewayError.registrationSuperseded
            }
            try keychain.write(
                namespace: Keys.namespace,
                key: Keys.capabilityToken,
                data: Data(capability.utf8)
            )
        }
        return capability
    }

    private func installationDeviceIDLocked() throws -> String {
        if let data = try keychain.read(namespace: Keys.namespace, key: Keys.deviceID) {
            let saved = String(decoding: data, as: UTF8.self)
            if saved.hasPrefix("ios_"), saved.count > 4 { return saved }
        }
        let identifier = "ios_\(UUID().uuidString.lowercased())"
        try keychain.write(namespace: Keys.namespace, key: Keys.deviceID, data: Data(identifier.utf8))
        return identifier
    }

    private static func defaultRoundTrip(
        origin: String,
        request: TransportRequest
    ) async throws -> TransportResponse {
        guard let baseURL = URL(string: origin),
              let url = URL(string: request.path, relativeTo: baseURL)?.absoluteURL else {
            throw PushGatewayError.invalidGatewayURL
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = request.method
        urlRequest.httpBody = request.body
        urlRequest.timeoutInterval = 15
        urlRequest.httpShouldHandleCookies = false
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        if let idempotencyKey = request.idempotencyKey {
            urlRequest.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        }

        let (body, response) = try await URLSession.shared.data(for: urlRequest)
        guard let response = response as? HTTPURLResponse else { throw PushGatewayError.missingHTTPResponse }
        var headers: [String: String] = [:]
        for (name, value) in response.allHeaderFields {
            headers[String(describing: name).lowercased()] = String(describing: value)
        }
        return TransportResponse(statusCode: response.statusCode, headers: headers, body: body)
    }
}

public enum PushSyncError: Error, Sendable, Equatable {
    case httpStatus(Int)
    case malformedResponse
    case connectionMismatch
}

public final class DevicePushSyncCoordinator: Sendable {
    private enum Keys {
        static let preferencesTable = "pushPreferences"
        static let preferencesRow = "self"
    }

    private let store: InstallationStore
    private let gatewayClient: PushGatewayClient
    private let operationQueue = PushSyncOperationQueue()
    /// Every save of an installation's preferences, each one step under one lock (`INV-2701`). A
    /// change that waits in the queue behind another operation is written only where nothing was
    /// saved for the installation while it waited: what was saved later is the later wish — the
    /// one switch saves every level before any of them is told, while a page's change may still
    /// be waiting.
    private let saves = PushPreferenceSaves()

    public init(store: InstallationStore, gatewayClient: PushGatewayClient) {
        self.store = store
        self.gatewayClient = gatewayClient
    }

    public func readPreferences(connectionID: String) -> ConnectionPushPreferences {
        guard let offline = try? store.offlineStore(forConnectionId: connectionID) else {
            return ConnectionPushPreferences()
        }
        return (try? offline.value(
            ConnectionPushPreferences.self,
            table: Keys.preferencesTable,
            key: Keys.preferencesRow
        )) ?? ConnectionPushPreferences()
    }

    public func readPreferences(for connection: InstallationConnection) -> ConnectionPushPreferences {
        do {
            return try store.withOfflineStore(for: connection) { offline in
                (try? offline.value(
                    ConnectionPushPreferences.self,
                    table: Keys.preferencesTable,
                    key: Keys.preferencesRow
                )) ?? ConnectionPushPreferences()
            } ?? ConnectionPushPreferences()
        } catch {
            return ConnectionPushPreferences()
        }
    }

    public func savePreferencesLocal(
        connectionID: String,
        preferences: ConnectionPushPreferences
    ) throws {
        try saves.savingOutsideQueue(connectionID) {
            let offline = try store.offlineStore(forConnectionId: connectionID)
            try offline.put(preferences, table: Keys.preferencesTable, key: Keys.preferencesRow)
            return true
        }
    }

    @discardableResult
    public func savePreferencesLocal(
        for connection: InstallationConnection,
        preferences: ConnectionPushPreferences,
        preservingLevel: Bool = false
    ) throws -> Bool {
        try saves.savingOutsideQueue(connection.id) {
            try write(preferences, for: connection, preservingLevel: preservingLevel)
        }
    }

    /// The store's write itself — made only inside `saves`, under its lock.
    private func write(
        _ preferences: ConnectionPushPreferences,
        for connection: InstallationConnection,
        preservingLevel: Bool = false
    ) throws -> Bool {
        try store.withOfflineStore(for: connection) { offline in
            let updated: ConnectionPushPreferences
            if preservingLevel {
                let current = try offline.value(ConnectionPushPreferences.self, table: Keys.preferencesTable, key: Keys.preferencesRow)
                updated = ConnectionPushPreferences(
                    level: current?.level ?? ConnectionPushPreferences().level, quietHours: preferences.quietHours
                )
            } else {
                updated = preferences
            }
            try offline.put(updated, table: Keys.preferencesTable, key: Keys.preferencesRow)
            return true
        } ?? false
    }

    /// How many changes for the installation are waiting their turn behind another: each counted
    /// from joining the queue — its place among the installation's saves already taken — until
    /// its turn comes. For tests, that one may wait until a change has joined before a later save
    /// is made (`INV-2701`).
    func changesWaiting(for connection: InstallationConnection) async -> Int {
        await operationQueue.waitingCount(connection.id)
    }

    public func syncConnectionPush(
        connectionID: String,
        transport: any APITransport,
        preferencesOverride: ConnectionPushPreferences? = nil
    ) async throws -> Bool {
        guard let connection = store.connection(byId: connectionID) else { return false }
        return try await syncConnectionPush(
            connection: connection,
            transport: transport,
            preferencesOverride: preferencesOverride
        )
    }

    public func syncConnectionPush(
        connection: InstallationConnection,
        transport: any APITransport,
        preferencesOverride: ConnectionPushPreferences? = nil
    ) async throws -> Bool {
        try await syncConnectionPushReported(
            connection: connection,
            transport: transport,
            preferencesOverride: preferencesOverride
        ) != nil
    }

    /// The same, saying what the installation took where it took this phone's push (`PushToldLedger`,
    /// `INV-2701`), and nil where it did not.
    public func syncConnectionPushReported(
        connection: InstallationConnection,
        transport: any APITransport,
        preferencesOverride: ConnectionPushPreferences? = nil,
        preservingLevel: Bool = false
    ) async throws -> ConnectionPushPreferences? {
        // Its place among the installation's saves, taken before the change joins the queue: a
        // save made for the installation from then until its turn comes is a later one.
        let joinedAfter = preferencesOverride == nil ? nil : saves.outsideSaves(connection.id)
        return try await operationQueue.run(connectionID: connection.id) {
            try await self.syncConnectionPushSerial(
                connection: connection,
                transport: transport,
                preferencesOverride: preferencesOverride,
                joinedAfter: joinedAfter,
                preservingLevel: preservingLevel
            )
        }
    }

    private func syncConnectionPushSerial(
        connection: InstallationConnection,
        transport: any APITransport,
        preferencesOverride: ConnectionPushPreferences?,
        joinedAfter: UInt64?,
        preservingLevel: Bool
    ) async throws -> ConnectionPushPreferences? {
        try Task.checkCancellation()
        guard store.isCurrentInstallation(connection) else { return nil }
        if let preferencesOverride, let joinedAfter {
            // Written, looked and written in one step, only where nothing was saved for the
            // installation after this change joined the queue. Overtaken while it waited — the one
            // switch saved every level meanwhile — it is not written: what stands is the later
            // save, and that is what is told below.
            let written = try saves.savingAWaitingChange(connection.id, joinedAfter: joinedAfter) {
                try write(preferencesOverride, for: connection, preservingLevel: preservingLevel)
            }
            // False: a store that would not take it. Nil: overtaken.
            if let written, !written { return nil }
        }

        while true {
            try Task.checkCancellation()
            guard store.isCurrentInstallation(connection) else { return nil }
            let preferences = readPreferences(for: connection)
            if preferences.level == .off {
                _ = try await deleteConnectionPush(using: transport)
                try Task.checkCancellation()
                guard store.isCurrentInstallation(connection) else { return nil }
            } else {
                guard let token = gatewayClient.cachedCapabilityToken() else { return nil }
                let level: OpenEnum<DevicePushRequest.Level> = switch preferences.level {
                case .needsYouOnly: .known(.needsYou)
                case .needsYouAndCompletions: .known(.needsYouAndCompletions)
                case .off: .known(.needsYou)
                }
                let request = DevicePushRequest(
                    pushToken: token,
                    connId: connection.connId,
                    level: level,
                    quietFrom: preferences.quietHours?.startLocalTime,
                    quietUntil: preferences.quietHours?.endLocalTime,
                    timeZone: preferences.quietHours?.timezone
                )
                let response = try await transport.send(
                    TransportRequest(
                        method: "PUT",
                        path: "/api/v1/devices/self/push",
                        headers: ["Content-Type": "application/json", "Accept": "application/json"],
                        body: try JSONEncoder().encode(request),
                        idempotencyKey: UUID().uuidString.lowercased()
                    )
                )
                try Task.checkCancellation()
                guard store.isCurrentInstallation(connection) else { return nil }
                guard (200...299).contains(response.statusCode) else {
                    throw PushSyncError.httpStatus(response.statusCode)
                }
                guard let configured = try? JSONDecoder().decode(DevicePush.self, from: response.body) else {
                    throw PushSyncError.malformedResponse
                }
                guard !configured.deviceId.isEmpty, configured.connId == connection.connId else {
                    throw PushSyncError.connectionMismatch
                }
            }
            guard store.isCurrentInstallation(connection) else { return nil }
            if readPreferences(for: connection) == preferences { return preferences }
        }
    }

    public func disableConnectionPush(connectionID: String, transport: any APITransport) async throws -> Bool {
        guard let connection = store.connection(byId: connectionID) else { return false }
        return try await disableConnectionPush(connection: connection, transport: transport)
    }

    public func disableConnectionPush(
        connection: InstallationConnection,
        transport: any APITransport
    ) async throws -> Bool {
        try await operationQueue.run(connectionID: connection.id) {
            try Task.checkCancellation()
            guard self.store.isCurrentInstallation(connection) else { return false }
            // On the queue's own order, counted nowhere: what joined before it ran before it.
            guard try self.saves.savingInQueue(connection.id, {
                try self.write(ConnectionPushPreferences(level: .off), for: connection)
            }) else { return false }
            try Task.checkCancellation()
            guard self.store.isCurrentInstallation(connection) else { return false }
            let deleted = try await self.deleteConnectionPush(using: transport)
            try Task.checkCancellation()
            return self.store.isCurrentInstallation(connection) && deleted
        }
    }

    public func syncAllConnections(
        _ connections: [InstallationConnection],
        transportForConnection: @escaping @Sendable (InstallationConnection) -> (any APITransport)?
    ) async -> Int {
        await syncAllReported(connections, transportForConnection: transportForConnection).values.count(where: { $0 })
    }

    /// The same, saying of each installation — by connection id — whether it took this phone's
    /// push, and telling `onTaken` of each one as it takes it, with what it took (`PushToldLedger`,
    /// `INV-2701`): the time of a taking is then its own, not that of the last one to answer.
    @discardableResult
    public func syncAllReported(
        _ connections: [InstallationConnection],
        transportForConnection: @escaping @Sendable (InstallationConnection) -> (any APITransport)?,
        onTaken: @escaping @Sendable (InstallationConnection, ConnectionPushPreferences, Date) -> Void = { _, _, _ in }
    ) async -> [String: Bool] {
        var taken: [String: Bool] = [:]
        for connection in connections {
            guard let transport = transportForConnection(connection) else { continue }
            let took = try? await syncConnectionPushReported(connection: connection, transport: transport)
            taken[connection.id] = took != nil
            if let took { onTaken(connection, took, Date()) }
        }
        return taken
    }

    /// The one switch over every installation (`PushMasterSwitch`, `INV-2701`): each one's
    /// preferences as given are saved on this phone first — all of them, before anything is
    /// awaited, so that none is left half-done by an installation that does not answer, or by the
    /// app ending in between — and each is then told in turn. Says of each, by connection id,
    /// whether it took them. An installation that could not be saved is told nothing, and is left
    /// out of what is said. A change of the installation's own page still waiting in the queue
    /// does not write its level back over what was saved here (`PushPreferenceSaves`).
    @discardableResult
    public func syncAllAfterSaving(
        _ wanted: [(connection: InstallationConnection, preferences: ConnectionPushPreferences)],
        transportForConnection: @escaping @Sendable (InstallationConnection) -> (any APITransport)?,
        onTaken: @escaping @Sendable (InstallationConnection, ConnectionPushPreferences, Date) -> Void = { _, _, _ in }
    ) async -> [String: Bool] {
        let saved = wanted.compactMap { entry in
            (try? savePreferencesLocal(for: entry.connection, preferences: entry.preferences)) == true ? entry.connection : nil
        }
        return await syncAllReported(saved, transportForConnection: transportForConnection, onTaken: onTaken)
    }

    private func deleteConnectionPush(using transport: any APITransport) async throws -> Bool {
        let response = try await transport.send(
            TransportRequest(
                method: "DELETE",
                path: "/api/v1/devices/self/push",
                headers: ["Accept": "application/json"],
                idempotencyKey: UUID().uuidString.lowercased()
            )
        )
        guard (200...299).contains(response.statusCode) else {
            throw PushSyncError.httpStatus(response.statusCode)
        }
        return true
    }
}

/// An installation's saves of its push preferences, each one step under one lock
/// (`DevicePushSyncCoordinator`, `INV-2701`). A save made outside the queue — the one switch's,
/// before any of them is told — is written and counted in one step, and a change that waited in
/// the queue is written, in one step, only where the count is still what it was when it joined.
/// So neither can slip between the other's looking and its writing, and the later wish stands.
final class PushPreferenceSaves: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: UInt64] = [:]

    /// The installation's saves made outside the queue so far: a change's place among them,
    /// taken as it joins the queue.
    func outsideSaves(_ connectionID: String) -> UInt64 {
        lock.withLock { counts[connectionID, default: 0] }
    }

    /// Saved from outside the queue, and counted with it: later than every change already
    /// waiting. False where the store would not take it — and then not counted.
    func savingOutsideQueue(_ connectionID: String, _ write: () throws -> Bool) throws -> Bool {
        try lock.withLock {
            guard try write() else { return false }
            counts[connectionID, default: 0] &+= 1
            return true
        }
    }

    /// A change that joined the queue when the count was `joinedAfter`, written where it still
    /// is — nothing was saved for the installation after it joined. Nil where it was not written,
    /// having been overtaken: what stands is the later save.
    func savingAWaitingChange(
        _ connectionID: String,
        joinedAfter: UInt64,
        _ write: () throws -> Bool
    ) throws -> Bool? {
        try lock.withLock {
            guard counts[connectionID, default: 0] == joinedAfter else { return nil }
            return try write()
        }
    }

    /// Saved on the queue's own order, counted nowhere: what joined before it ran before it.
    func savingInQueue(_ connectionID: String, _ write: () throws -> Bool) throws -> Bool {
        try lock.withLock { try write() }
    }
}

private actor PushSyncOperationQueue {
    private var tails: [String: Task<Void, Never>] = [:]
    /// Per connection, the operations that joined the queue and have not begun.
    private var waiting: [String: Int] = [:]

    func run<Result: Sendable>(
        connectionID: String,
        operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        let predecessor = tails[connectionID]
        waiting[connectionID, default: 0] += 1
        let current = Task<Result, Error> {
            if let predecessor { await predecessor.value }
            await self.begun(connectionID)
            try Task.checkCancellation()
            return try await operation()
        }
        tails[connectionID] = Task { _ = try? await current.value }
        return try await withTaskCancellationHandler {
            try await current.value
        } onCancel: {
            current.cancel()
        }
    }

    func waitingCount(_ connectionID: String) -> Int {
        waiting[connectionID, default: 0]
    }

    private func begun(_ connectionID: String) {
        waiting[connectionID, default: 0] -= 1
    }
}

private struct GatewayRegistrationResponse: Decodable {
    let pushToken: String
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
