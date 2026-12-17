import Foundation
import LumenBoxContract
@testable import LumenBoxPush
import LumenBoxStorage
import LumenBoxTransport
import Testing

private struct GatewayCall: Sendable {
    let origin: String
    let request: TransportRequest
}

/// What was said of a taking, and in what order it was said against what the installations were asked.
private final class TakenLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [(connection: String, preferences: ConnectionPushPreferences, at: Date)] = []
    private var order: [String] = []

    func taken(_ connection: InstallationConnection, _ preferences: ConnectionPushPreferences, at: Date) {
        lock.withLock {
            recorded.append((connection.id, preferences, at))
            order.append("\(connection.id) taken")
        }
    }

    func asked(_ id: String) {
        lock.withLock { order.append("\(id) asked") }
    }

    var entries: [(connection: String, preferences: ConnectionPushPreferences, at: Date)] {
        lock.withLock { recorded }
    }

    var said: [String] { lock.withLock { order } }
}

private actor GatewayRecorder {
    private var recorded: [GatewayCall] = []
    private let responseBody: Data

    init(responseBody: Data) {
        self.responseBody = responseBody
    }

    func send(origin: String, request: TransportRequest) -> TransportResponse {
        recorded.append(GatewayCall(origin: origin, request: request))
        return TransportResponse(statusCode: 200, headers: ["content-type": "application/json"], body: responseBody)
    }

    func calls() -> [GatewayCall] { recorded }
}

private actor GatewayTokenRotationGate {
    private var oldRequestStarted = false
    private var oldRequestRelease: CheckedContinuation<Void, Never>?

    func blockOldRequest() async {
        await withCheckedContinuation { continuation in
            oldRequestStarted = true
            oldRequestRelease = continuation
        }
    }

    func hasStarted() -> Bool { oldRequestStarted }

    func releaseOldRequest() {
        oldRequestRelease?.resume()
        oldRequestRelease = nil
    }
}

private actor PushOperationDeadlineGate {
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private final class PushTestTransport: WakeNotificationTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let response: @Sendable (TransportRequest) async throws -> TransportResponse
    private var recorded: [TransportRequest] = []
    private var closeCount = 0

    init(response: @escaping @Sendable (TransportRequest) async throws -> TransportResponse) {
        self.response = response
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        lock.withLock { recorded.append(request) }
        return try await response(request)
    }

    func requests() -> [TransportRequest] {
        lock.withLock { recorded }
    }

    func closeForWakeNotification() async {
        lock.withLock { closeCount += 1 }
    }

    func closedForWakeNotification() -> Bool {
        lock.withLock { closeCount > 0 }
    }
}

/// Answers its first request only once let go — an installation slow to answer — and every one
/// after that at once, with the same response.
private final class FirstHeldTransport: APITransport, @unchecked Sendable {
    private let lock = NSLock()
    private let response: TransportResponse
    private var held: CheckedContinuation<TransportResponse, Error>?
    private var letGone = false
    private var methods: [String] = []

    init(response: TransportResponse) {
        self.response = response
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        let isFirst = lock.withLock {
            methods.append(request.method)
            return !letGone && held == nil
        }
        guard isFirst else { return response }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock { held = continuation }
        }
    }

    /// Whether the first request is in — and held — or was let go already.
    func hasStarted() -> Bool {
        lock.withLock { held != nil || letGone }
    }

    var sent: [String] {
        lock.withLock { methods }
    }

    /// Lets the first request go; every one from here on is answered at once.
    func letGo() {
        let continuation = lock.withLock { () -> CheckedContinuation<TransportResponse, Error>? in
            let gone = held
            held = nil
            letGone = true
            return gone
        }
        continuation?.resume(returning: response)
    }
}

private final class NonCooperativePushTestTransport: WakeNotificationTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<TransportResponse, Error>?
    private var cancelledAfterRelease = false
    private var closeCount = 0
    private var started = false
    private var requestsSent = 0
    private let response: TransportResponse

    init(response: TransportResponse = TransportResponse(statusCode: 200)) {
        self.response = response
    }

    func send(_ request: TransportRequest) async throws -> TransportResponse {
        let response = try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                self.continuation = continuation
                started = true
                requestsSent += 1
            }
        }
        lock.withLock { cancelledAfterRelease = Task.isCancelled }
        return response
    }

    func release() {
        let continuation = lock.withLock { () -> CheckedContinuation<TransportResponse, Error>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(returning: response)
    }

    func observedCancellation() -> Bool {
        lock.withLock { cancelledAfterRelease }
    }

    func closeForWakeNotification() async {
        lock.withLock { closeCount += 1 }
    }

    func closedForWakeNotification() -> Bool {
        lock.withLock { closeCount > 0 }
    }

    func hasStarted() -> Bool {
        lock.withLock { started }
    }

    func requestCount() -> Int {
        lock.withLock { requestsSent }
    }
}

struct PushCoordinatorTests {
    @Test func pushConnectionSyncIdentityTracksInstallationGeneration() {
        let connection = InstallationConnection(
            id: "org-push-identity",
            connId: "c_push_identity",
            kind: .organisation,
            displayName: "Org",
            serverOriginOrRelayURL: "https://org.example",
            installationSessionID: UUID()
        )
        let replacement = InstallationConnection(
            id: connection.id,
            connId: connection.connId,
            kind: connection.kind,
            displayName: connection.displayName,
            serverOriginOrRelayURL: connection.serverOriginOrRelayURL,
            installationSessionID: UUID()
        )

        #expect(PushConnectionSyncIdentity(connection) != PushConnectionSyncIdentity(replacement))
    }

    @Test func lockScreenRedactionDefaultsOnAndPersistsUserEdits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keychain = InMemoryKeychainStore()
        let store = try InstallationStore(keychain: keychain, rootDirectory: root)
        let connection = InstallationConnection(
            id: "org-redaction",
            connId: "c_org_redaction_1",
            kind: .organisation,
            displayName: "Private org",
            serverOriginOrRelayURL: "https://private.example"
        )
        #expect(connection.redactLockScreenNotifications == true, "lock-screen redaction defaults on (INV-2699)")
        try store.addConnection(connection)
        #expect(store.connection(byId: connection.id)?.redactLockScreenNotifications == true)

        try store.setLockScreenRedaction(false, forConnectionId: connection.id)
        #expect(store.connection(byId: connection.id)?.redactLockScreenNotifications == false)
        let reopenedOff = try InstallationStore(keychain: keychain, rootDirectory: root)
        #expect(reopenedOff.connection(byId: connection.id)?.redactLockScreenNotifications == false, "an explicit opt-out persists")

        try reopenedOff.setLockScreenRedaction(true, forConnectionId: connection.id)
        let reopenedOn = try InstallationStore(keychain: keychain, rootDirectory: root)
        #expect(reopenedOn.connection(byId: connection.id)?.redactLockScreenNotifications == true)
    }

    @Test func lockScreenRedactionMigrationTurnsLegacyInstallationsOnOnceAndRespectsLaterOptOut() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Simulate a pre-INV-2699 installations.json (explicit false, no migration marker yet).
        let legacy = InstallationConnection(
            id: "org-legacy",
            connId: "c_legacy_1",
            kind: .organisation,
            displayName: "Legacy org",
            serverOriginOrRelayURL: "https://legacy.example",
            redactLockScreenNotifications: false
        )
        try JSONEncoder().encode([legacy.id: legacy]).write(to: root.appendingPathComponent("installations.json"))

        let keychain = InMemoryKeychainStore()
        let migrated = try InstallationStore(keychain: keychain, rootDirectory: root)
        #expect(migrated.connection(byId: legacy.id)?.redactLockScreenNotifications == true, "upgraded installations turn redaction on once")

        try migrated.setLockScreenRedaction(false, forConnectionId: legacy.id)
        let reopened = try InstallationStore(keychain: keychain, rootDirectory: root)
        #expect(reopened.connection(byId: legacy.id)?.redactLockScreenNotifications == false, "migration never overrides a later opt-out")
    }

    @Test func lockScreenRedactionMigrationFailureThrowsInsteadOfExposingLegacyFalse() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let legacy = InstallationConnection(
            id: "org-readonly",
            connId: "c_readonly_1",
            kind: .organisation,
            displayName: "Readonly org",
            serverOriginOrRelayURL: "https://readonly.example",
            redactLockScreenNotifications: false
        )
        try JSONEncoder().encode([legacy.id: legacy]).write(to: root.appendingPathComponent("installations.json"))
        // Make the directory read-only so migration cannot rewrite the list or lock file.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)

        #expect(throws: Error.self) {
            _ = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        }
    }

    @Test func corruptIndexRecoveryMarksMigrationCompleteSoLaterOptOutPersists() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("{not valid json".utf8).write(to: root.appendingPathComponent("installations.json"))

        let keychain = InMemoryKeychainStore()
        let store = try InstallationStore(keychain: keychain, rootDirectory: root)
        let connection = InstallationConnection(
            id: "org-post-corrupt",
            connId: "c_post_corrupt_1",
            kind: .organisation,
            displayName: "Post corrupt",
            serverOriginOrRelayURL: "https://post-corrupt.example"
        )
        try store.addConnection(connection)
        try store.setLockScreenRedaction(false, forConnectionId: connection.id)

        let reopened = try InstallationStore(keychain: keychain, rootDirectory: root)
        #expect(reopened.connection(byId: connection.id)?.redactLockScreenNotifications == false, "opt-out after corrupt recovery must persist")
    }

    @Test func apnsRegistrationExchangesAndCachesGatewayCapability() async throws {
        let capability = "LumenPushToken[AbCdEfGhIjKlMnOpQrSt12]"
        let response = try JSONEncoder().encode(GatewayResponse(pushToken: capability))
        let recorder = GatewayRecorder(responseBody: response)
        let keychain = InMemoryKeychainStore()
        let client = PushGatewayClient(
            keychain: keychain,
            envLookup: { name in
                name == PushGatewayClient.environmentVariable ? "https://push-whitelabel.lumenbox.example/" : nil
            },
            unauthenticatedRoundTrip: { origin, request in
                await recorder.send(origin: origin, request: request)
            }
        )

        let token = try await client.registerNativeToken(Data([0x01, 0xAB, 0xFF]))
        #expect(token == capability)
        #expect(client.cachedCapabilityToken() == capability)
        #expect(try client.resolveGatewayOrigin() == "https://push-whitelabel.lumenbox.example")

        let calls = await recorder.calls()
        let call = try #require(calls.first)
        #expect(calls.count == 1)
        #expect(call.origin == "https://push-whitelabel.lumenbox.example")
        #expect(call.request.method == "POST")
        #expect(call.request.path == "/v1/devices/register")
        #expect(call.request.idempotencyKey != nil)
        let registration = try JSONDecoder().decode(PushGatewayRegisterRequest.self, from: #require(call.request.body))
        #expect(registration.appId == "com.lumenopen.lumenbox")
        #expect(registration.deviceId.hasPrefix("ios_"))
        #expect(registration.platform == "ios")
        #expect(registration.channel == "apns")
        #expect(registration.nativePushToken == "01abff")

        let repeatedToken = try await client.registerNativeToken(Data([0x01, 0xAB, 0xFF]))
        let callsAfterRetry = await recorder.calls()
        #expect(repeatedToken == capability)
        #expect(callsAfterRetry.count == 1)
    }

    @Test func staleGatewayRegistrationCannotReplaceRotatedNativeTokenCapability() async throws {
        let capabilityForOldToken = "LumenPushToken[AbCdEfGhIjKlMnOpQrSt12]"
        let capabilityForNewToken = "LumenPushToken[ZyXwVuTsRqPoNmLkJiHg65]"
        let gate = GatewayTokenRotationGate()
        let client = PushGatewayClient(
            keychain: InMemoryKeychainStore(),
            unauthenticatedRoundTrip: { _, request in
                let registration = try JSONDecoder().decode(PushGatewayRegisterRequest.self, from: request.body ?? Data())
                if registration.nativePushToken == "01" {
                    await gate.blockOldRequest()
                    return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(GatewayResponse(pushToken: capabilityForOldToken)))
                }
                return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(GatewayResponse(pushToken: capabilityForNewToken)))
            }
        )
        let oldRegistration = Task { try await client.registerNativeToken(Data([0x01])) }
        for _ in 0..<100 where !(await gate.hasStarted()) {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await gate.hasStarted())
        #expect(try await client.registerNativeToken(Data([0x02])) == capabilityForNewToken)
        await gate.releaseOldRequest()
        do {
            _ = try await oldRegistration.value
            Issue.record("stale registration unexpectedly completed")
        } catch let error as PushGatewayError {
            #expect(error == .registrationSuperseded)
        }
        #expect(client.cachedCapabilityToken() == capabilityForNewToken)
    }

    @Test func gatewayRejectsNonHTTPSNonLoopbackOverride() throws {
        let client = PushGatewayClient(keychain: InMemoryKeychainStore(), gatewayOriginOverride: "http://push.example")
        #expect(throws: PushGatewayError.invalidGatewayURL) {
            try client.resolveGatewayOrigin()
        }
    }

    @Test func preferencesPersistAndMapToPutAndDeleteRequests() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keychain = InMemoryKeychainStore()
        let store = try InstallationStore(keychain: keychain, rootDirectory: root)
        let connection = InstallationConnection(
            id: "org-test",
            connId: "c_org_test_1",
            kind: .organisation,
            displayName: "Test organisation",
            serverOriginOrRelayURL: "https://org.example"
        )
        try store.addConnection(connection)

        let capability = "LumenPushToken[AbCdEfGhIjKlMnOpQrSt12]"
        let gateway = PushGatewayClient(
            keychain: keychain,
            unauthenticatedRoundTrip: { _, _ in
                TransportResponse(
                    statusCode: 200,
                    body: try JSONEncoder().encode(GatewayResponse(pushToken: capability))
                )
            }
        )
        _ = try await gateway.registerNativeToken(Data([0x41]))
        let transport = PushTestTransport { request in
            if request.method == "PUT" {
                return TransportResponse(
                    statusCode: 200,
                    body: try JSONEncoder().encode(
                        DevicePush(
                            deviceId: "dev_1",
                            connId: "c_org_test_1",
                            level: .known(.needsYou),
                            quietFrom: "23:00",
                            quietUntil: "08:00",
                            timeZone: "Asia/Shanghai",
                            updatedAt: "2026-11-28T10:00:00Z"
                        )
                    )
                )
            }
            return TransportResponse(statusCode: 200, body: Data("{\"deviceId\":\"dev_1\",\"removed\":true}".utf8))
        }
        let coordinator = DevicePushSyncCoordinator(store: store, gatewayClient: gateway)
        let preferences = ConnectionPushPreferences(
            level: .needsYouOnly,
            quietHours: QuietHoursPreference(
                startLocalTime: "23:00",
                endLocalTime: "08:00",
                timezone: "Asia/Shanghai"
            )
        )

        let didSync = try await coordinator.syncConnectionPush(
            connectionID: connection.id,
            transport: transport,
            preferencesOverride: preferences
        )
        #expect(didSync)
        #expect(coordinator.readPreferences(connectionID: connection.id) == preferences)
        let put = try #require(transport.requests().first)
        #expect(put.method == "PUT")
        #expect(put.path == "/api/v1/devices/self/push")
        #expect(put.idempotencyKey != nil)
        let wireRequest = try JSONDecoder().decode(DevicePushRequest.self, from: #require(put.body))
        #expect(wireRequest.pushToken == capability)
        #expect(wireRequest.connId == "c_org_test_1")
        #expect(wireRequest.level == .known(.needsYou))
        #expect(wireRequest.quietFrom == "23:00")
        #expect(wireRequest.quietUntil == "08:00")
        #expect(wireRequest.timeZone == "Asia/Shanghai")

        let didDisable = try await coordinator.syncConnectionPush(
            connectionID: connection.id,
            transport: transport,
            preferencesOverride: ConnectionPushPreferences(level: .off)
        )
        #expect(didDisable)
        #expect(coordinator.readPreferences(connectionID: connection.id).level == .off)
        let delete = try #require(transport.requests().last)
        #expect(delete.method == "DELETE")
        #expect(delete.path == "/api/v1/devices/self/push")
    }

    @Test func resolverFetchesBothConnectionKindsAndRedactsLockScreenContent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        let personal = InstallationConnection(
            id: "personal",
            connId: "c_personal_1",
            kind: .personalMac,
            displayName: "Studio Mac",
            serverOriginOrRelayURL: "wss://relay.example",
            redactLockScreenNotifications: false
        )
        let organisation = InstallationConnection(
            id: "organisation",
            connId: "c_organisation_1",
            kind: .organisation,
            displayName: "Org server",
            serverOriginOrRelayURL: "https://org.example",
            redactLockScreenNotifications: false
        )
        let redacted = InstallationConnection(
            id: "redacted",
            connId: "c_redacted_1",
            kind: .organisation,
            displayName: "Private org",
            serverOriginOrRelayURL: "https://private.example"
        )
        try store.addConnection(personal)
        try store.addConnection(organisation)
        try store.addConnection(redacted)

        let summary = NotificationSummary(
            seq: 42,
            itemId: "question:42",
            kind: .known(.question),
            title: "Question needs you",
            body: "Review the schedule choice",
            at: "2026-11-28T10:00:00Z"
        )
        let personalTransport = PushTestTransport { _ in
            TransportResponse(statusCode: 200, body: try JSONEncoder().encode(summary))
        }
        let organisationTransport = PushTestTransport { _ in
            TransportResponse(statusCode: 200, body: try JSONEncoder().encode(summary))
        }
        let resolver = WakeNotificationResolver(store: store, fallbackBody: "An item needs your attention") { connection in
            switch connection.kind {
            case .personalMac: personalTransport
            case .organisation: organisationTransport
            }
        }

        let personalBanner = await resolver.resolve(WakePayload(connId: personal.connId, seq: 42))
        #expect(personalBanner.title == "Question needs you")
        #expect(personalBanner.body == "Review the schedule choice")
        #expect(personalTransport.requests().first?.path == "/api/v1/notifications/42")

        let organisationBanner = await resolver.resolve(WakePayload(connId: organisation.connId, seq: 42))
        #expect(organisationBanner.title == "Question needs you")
        #expect(organisationTransport.requests().first?.path == "/api/v1/notifications/42")

        let redactedBanner = await resolver.resolve(WakePayload(connId: redacted.connId, seq: 42))
        #expect(redactedBanner.title == "Private org")
        #expect(redactedBanner.body == "An item needs your attention")
        #expect(!redactedBanner.usedFallback)
    }

    @Test func resolverReloadsSharedInstallationStateAndHidesInFlightSummaryAfterRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keychain = InMemoryKeychainStore()
        let appStore = try InstallationStore(keychain: keychain, rootDirectory: root)
        let extensionStore = try InstallationStore(keychain: keychain, rootDirectory: root)
        let connection = InstallationConnection(
            id: "org-shared",
            connId: "c_shared_1",
            kind: .organisation,
            displayName: "Shared org",
            serverOriginOrRelayURL: "https://shared.example"
        )
        try appStore.addConnection(connection)
        let summary = NotificationSummary(
            seq: 12,
            itemId: "private:12",
            kind: .known(.approval),
            title: "Private item",
            body: "Sensitive old-account content",
            at: "2026-11-28T10:00:00Z"
        )
        let transport = PushTestTransport { _ in
            try appStore.wipeConnection(id: connection.id)
            return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(summary))
        }
        let resolver = WakeNotificationResolver(store: extensionStore, fallbackBody: "An item needs your attention") { _ in transport }

        let banner = await resolver.resolve(WakePayload(connId: connection.connId, seq: 12))

        #expect(transport.requests().count == 1)
        #expect(banner.title == WakeNotificationResolver.fallbackTitle)
        #expect(banner.body == "An item needs your attention")
        #expect(banner.usedFallback)
    }

    @Test func resolverDoesNotFetchWhenPushWasDisabledLocally() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        let connection = InstallationConnection(
            id: "org-disabled",
            connId: "c_disabled_1",
            kind: .organisation,
            displayName: "Disabled org",
            serverOriginOrRelayURL: "https://disabled.example"
        )
        try store.addConnection(connection)
        let offline = try store.offlineStore(forConnectionId: connection.id)
        try offline.put(ConnectionPushPreferences(level: .off), table: "pushPreferences", key: "self")
        let transport = PushTestTransport { _ in
            Issue.record("disabled push unexpectedly fetched notification content")
            return TransportResponse(statusCode: 200)
        }
        let resolver = WakeNotificationResolver(store: store, fallbackBody: "An item needs your attention") { _ in transport }

        let banner = await resolver.resolve(WakePayload(connId: connection.connId, seq: 13))

        #expect(transport.requests().isEmpty)
        #expect(banner.usedFallback)
        #expect(banner.body == "An item needs your attention")
    }

    @Test func resolverUsesLatestLockScreenRedactionAfterFetch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        let connection = InstallationConnection(
            id: "org-latest-redaction",
            connId: "c_latest_redaction_1",
            kind: .organisation,
            displayName: "Private org",
            serverOriginOrRelayURL: "https://private.example"
        )
        try store.addConnection(connection)
        let summary = NotificationSummary(
            seq: 14,
            itemId: "private:14",
            kind: .known(.approval),
            title: "Private item",
            body: "Sensitive content",
            at: "2026-11-28T10:00:00Z"
        )
        let transport = PushTestTransport { _ in
            try store.setLockScreenRedaction(true, forConnectionId: connection.id)
            return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(summary))
        }
        let resolver = WakeNotificationResolver(store: store, fallbackBody: "An item needs your attention") { _ in transport }

        let banner = await resolver.resolve(WakePayload(connId: connection.connId, seq: 14))

        #expect(banner.title == "Private org")
        #expect(banner.body == "An item needs your attention")
        #expect(!banner.usedFallback)
    }

    @Test func resolverClosesLifecycleTransportAfterSuccessAndFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        let connection = InstallationConnection(
            id: "org-lifecycle",
            connId: "c_lifecycle_1",
            kind: .organisation,
            displayName: "Lifecycle org",
            serverOriginOrRelayURL: "https://lifecycle.example"
        )
        try store.addConnection(connection)
        let summary = NotificationSummary(
            seq: 17,
            itemId: "item:17",
            kind: .known(.approval),
            title: "Needs attention",
            body: "A summary",
            at: "2026-11-28T10:00:00Z"
        )
        let success = PushTestTransport { _ in
            TransportResponse(statusCode: 200, body: try JSONEncoder().encode(summary))
        }
        let successResolver = WakeNotificationResolver(store: store, fallbackBody: "Fallback") { _ in success }
        _ = await successResolver.resolve(WakePayload(connId: connection.connId, seq: 17))
        #expect(success.closedForWakeNotification())

        let failure = PushTestTransport { _ in throw URLError(.cannotConnectToHost) }
        let failureResolver = WakeNotificationResolver(store: store, fallbackBody: "Fallback") { _ in failure }
        _ = await failureResolver.resolve(WakePayload(connId: connection.connId, seq: 17))
        #expect(failure.closedForWakeNotification())
    }

    @Test func resolverRejectsInFlightWakeAfterConnectionIsRepairedWithNewID() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        let oldConnection = InstallationConnection(
            id: "org-repaired",
            connId: "c_old_account",
            kind: .organisation,
            displayName: "Old org",
            serverOriginOrRelayURL: "https://org.example"
        )
        let replacement = InstallationConnection(
            id: oldConnection.id,
            connId: "c_new_account",
            kind: .organisation,
            displayName: "New org",
            serverOriginOrRelayURL: oldConnection.serverOriginOrRelayURL
        )
        try store.addConnection(oldConnection)
        let summary = NotificationSummary(
            seq: 15,
            itemId: "private:15",
            kind: .known(.approval),
            title: "Old account content",
            body: "Must not be shown to the new account",
            at: "2026-11-28T10:00:00Z"
        )
        let transport = PushTestTransport { _ in
            try store.wipeConnection(id: oldConnection.id)
            try store.addConnection(replacement)
            return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(summary))
        }
        let resolver = WakeNotificationResolver(store: store, fallbackBody: "An item needs your attention") { _ in transport }

        let banner = await resolver.resolve(WakePayload(connId: oldConnection.connId, seq: 15))

        #expect(banner.title == WakeNotificationResolver.fallbackTitle)
        #expect(banner.body == "An item needs your attention")
        #expect(banner.usedFallback)
    }

    @Test func resolverRejectsPreviousAccountResponseAfterReLoginWithSameServerIDs() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        let previousAccount = InstallationConnection(
            id: "org-relogin",
            connId: "c_reused_by_server",
            kind: .organisation,
            displayName: "Shared installation",
            serverOriginOrRelayURL: "https://org.example"
        )
        let newAccount = InstallationConnection(
            id: previousAccount.id,
            connId: previousAccount.connId,
            kind: previousAccount.kind,
            displayName: previousAccount.displayName,
            serverOriginOrRelayURL: previousAccount.serverOriginOrRelayURL
        )
        #expect(previousAccount.installationSessionID != newAccount.installationSessionID)
        try store.addConnection(previousAccount)
        let summary = NotificationSummary(
            seq: 16,
            itemId: "private:16",
            kind: .known(.approval),
            title: "Previous account content",
            body: "Must not be shown after re-login",
            at: "2026-11-28T10:00:00Z"
        )
        let transport = PushTestTransport { _ in
            try store.wipeConnection(id: previousAccount.id)
            try store.addConnection(newAccount)
            return TransportResponse(statusCode: 200, body: try JSONEncoder().encode(summary))
        }
        let resolver = WakeNotificationResolver(store: store, fallbackBody: "An item needs your attention") { _ in transport }

        let banner = await resolver.resolve(WakePayload(connId: previousAccount.connId, seq: 16))

        #expect(banner.title == WakeNotificationResolver.fallbackTitle)
        #expect(banner.body == "An item needs your attention")
        #expect(banner.usedFallback)
    }

    @Test func staleExtensionWipePreservesInstallationAddedByApp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keychain = InMemoryKeychainStore()
        let appStore = try InstallationStore(keychain: keychain, rootDirectory: root)
        let removed = InstallationConnection(
            id: "org-to-remove",
            connId: "c_removed_1",
            kind: .organisation,
            displayName: "Removed org",
            serverOriginOrRelayURL: "https://removed.example"
        )
        try appStore.addConnection(removed)
        let extensionStore = try InstallationStore(keychain: keychain, rootDirectory: root)
        let concurrentlyAdded = InstallationConnection(
            id: "org-added-concurrently",
            connId: "c_added_1",
            kind: .organisation,
            displayName: "Added org",
            serverOriginOrRelayURL: "https://added.example"
        )
        try appStore.addConnection(concurrentlyAdded)

        try extensionStore.wipeConnection(id: removed.id)

        #expect(extensionStore.reloadConnectionsFromDisk())
        #expect(extensionStore.connection(byId: removed.id) == nil)
        #expect(extensionStore.connection(byId: concurrentlyAdded.id) == concurrentlyAdded)
    }

    @Test func resolverUsesGenericFallbackWhenOfflineOrTimedOut() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        let connection = InstallationConnection(
            id: "org-offline",
            connId: "c_offline_1",
            kind: .organisation,
            displayName: "Offline org",
            serverOriginOrRelayURL: "https://offline.example"
        )
        try store.addConnection(connection)

        let offline = WakeNotificationResolver(store: store, fallbackBody: "An item needs your attention") { _ in nil }
        let offlineBanner = await offline.resolve(WakePayload(connId: connection.connId, seq: 3))
        #expect(offlineBanner.title == WakeNotificationResolver.fallbackTitle)
        #expect(offlineBanner.body == "An item needs your attention")
        #expect(offlineBanner.usedFallback)

        let slow = PushTestTransport { _ in
            try await Task.sleep(for: .seconds(5))
            return TransportResponse(statusCode: 200)
        }
        let timeoutResolver = WakeNotificationResolver(store: store, fallbackBody: "An item needs your attention") { _ in slow }
        let timedOut = await timeoutResolver.resolve(
            WakePayload(connId: connection.connId, seq: 3),
            timeout: .milliseconds(40)
        )
        #expect(timedOut.body == "An item needs your attention")
        #expect(timedOut.usedFallback)
    }

    @Test func resolverReturnsAtDeadlineAndCancelsNonCooperativeFetch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        let connection = InstallationConnection(
            id: "org-blocked",
            connId: "c_blocked_1",
            kind: .organisation,
            displayName: "Blocked org",
            serverOriginOrRelayURL: "https://blocked.example"
        )
        try store.addConnection(connection)
        let transport = NonCooperativePushTestTransport()
        let resolver = WakeNotificationResolver(store: store, fallbackBody: "An item needs your attention") { _ in transport }
        let clock = ContinuousClock()
        let start = clock.now
        let result = await resolver.resolve(
            WakePayload(connId: connection.connId, seq: 9),
            timeout: .milliseconds(40)
        )
        // Bounded loosely, as a wall clock on a runner with every suite under way must be: what
        // is said is that it comes back at all while the transport never answers — without the
        // deadline it would never — not that a loaded machine schedules within the second.
        #expect(clock.now - start < .seconds(5))
        #expect(result.usedFallback)
        for _ in 0..<20 where !transport.closedForWakeNotification() {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(transport.closedForWakeNotification())

        transport.release()
        try await Task.sleep(for: .milliseconds(20))
        #expect(transport.observedCancellation())
    }

    @Test func resolverClosesLifecycleTransportWhenCallerCancels() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        let connection = InstallationConnection(
            id: "org-cancelled",
            connId: "c_cancelled_1",
            kind: .organisation,
            displayName: "Cancelled org",
            serverOriginOrRelayURL: "https://cancelled.example"
        )
        try store.addConnection(connection)
        let transport = NonCooperativePushTestTransport()
        let resolver = WakeNotificationResolver(store: store, fallbackBody: "An item needs your attention") { _ in transport }
        let resolution = Task {
            await resolver.resolve(WakePayload(connId: connection.connId, seq: 18), timeout: .seconds(5))
        }
        for _ in 0..<100 where !transport.hasStarted() {
            try await Task.sleep(for: .milliseconds(2))
        }

        resolution.cancel()

        #expect((await resolution.value).usedFallback)
        for _ in 0..<20 where !transport.closedForWakeNotification() {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(transport.closedForWakeNotification())
        transport.release()
    }

    @Test func removalDeadlineReturnsWhenDeleteTransportDoesNotCooperate() async {
        let gate = PushOperationDeadlineGate()
        let clock = ContinuousClock()
        let start = clock.now

        let result = await PushOperationDeadline.run(timeout: .milliseconds(40), fallback: false) {
            await gate.wait()
            return true
        }

        // The deadline fires on its own, the gate being held until after this: how long it took is
        // bounded loosely, for a runner with every suite under way at once oversleeps a
        // forty-millisecond deadline by more than a second (CI, `INV-2701`) — and the point is
        // that it returns at all, not how promptly.
        #expect(!result)
        #expect(clock.now - start < .seconds(5))
        await gate.release()
    }

    @Test func timedOutQueuedCleanupCannotDisableReplacementInstallation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keychain = InMemoryKeychainStore()
        let store = try InstallationStore(keychain: keychain, rootDirectory: root)
        let connection = InstallationConnection(
            id: "org-queued-cleanup",
            connId: "c_queued_cleanup",
            kind: .organisation,
            displayName: "Queued cleanup",
            serverOriginOrRelayURL: "https://queued.example"
        )
        try store.addConnection(connection)
        let gateway = PushGatewayClient(keychain: keychain)
        let coordinator = DevicePushSyncCoordinator(store: store, gatewayClient: gateway)
        let transport = NonCooperativePushTestTransport()
        let first = Task {
            try await coordinator.disableConnectionPush(connection: connection, transport: transport)
        }
        for _ in 0..<100 where !transport.hasStarted() {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(transport.hasStarted())

        let queuedResult = await PushOperationDeadline.run(timeout: .milliseconds(40), fallback: false) {
            (try? await coordinator.disableConnectionPush(connection: connection, transport: transport)) ?? false
        }
        #expect(!queuedResult)

        let replacement = InstallationConnection(
            id: connection.id,
            connId: connection.connId,
            kind: connection.kind,
            displayName: connection.displayName,
            serverOriginOrRelayURL: connection.serverOriginOrRelayURL
        )
        #expect(try store.replaceConnectionSession(replacement, matchingSessionID: connection.installationSessionID))
        let desired = ConnectionPushPreferences(level: .needsYouAndCompletions)
        #expect(try coordinator.savePreferencesLocal(for: replacement, preferences: desired))

        transport.release()
        _ = try await first.value
        #expect(coordinator.readPreferences(for: replacement) == desired)
        #expect(transport.requestCount() == 1)
    }

    @Test func concurrentPreferenceUpdatesLeaveLatestDesiredStateOnServer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keychain = InMemoryKeychainStore()
        let store = try InstallationStore(keychain: keychain, rootDirectory: root)
        let connection = InstallationConnection(
            id: "org-ordered",
            connId: "c_ordered_1",
            kind: .organisation,
            displayName: "Ordered org",
            serverOriginOrRelayURL: "https://ordered.example"
        )
        try store.addConnection(connection)
        let capability = "LumenPushToken[AbCdEfGhIjKlMnOpQrSt12]"
        let gateway = PushGatewayClient(
            keychain: keychain,
            unauthenticatedRoundTrip: { _, _ in
                TransportResponse(statusCode: 200, body: try JSONEncoder().encode(GatewayResponse(pushToken: capability)))
            }
        )
        _ = try await gateway.registerNativeToken(Data([0x10]))

        let transport = PushTestTransport { request in
            let wire = try JSONDecoder().decode(DevicePushRequest.self, from: #require(request.body))
            let level = try #require(wire.level)
            if level == .known(.needsYou) { try await Task.sleep(for: .milliseconds(80)) }
            return TransportResponse(
                statusCode: 200,
                body: try JSONEncoder().encode(DevicePush(
                    deviceId: "device-1",
                    connId: connection.connId,
                    level: level,
                    updatedAt: "2026-12-03T00:00:00Z"
                ))
            )
        }
        let coordinator = DevicePushSyncCoordinator(store: store, gatewayClient: gateway)
        let first = Task {
            try await coordinator.syncConnectionPush(
                connection: connection,
                transport: transport,
                preferencesOverride: ConnectionPushPreferences(level: .needsYouOnly)
            )
        }
        for _ in 0..<100 where transport.requests().isEmpty {
            try await Task.sleep(for: .milliseconds(2))
        }
        let second = Task {
            try await coordinator.syncConnectionPush(
                connection: connection,
                transport: transport,
                preferencesOverride: ConnectionPushPreferences(level: .needsYouAndCompletions)
            )
        }
        _ = try await first.value
        _ = try await second.value
        let last = try #require(transport.requests().last)
        let finalRequest = try JSONDecoder().decode(DevicePushRequest.self, from: #require(last.body))
        #expect(try #require(finalRequest.level) == .known(.needsYouAndCompletions))
        #expect(coordinator.readPreferences(connectionID: connection.id).level == .needsYouAndCompletions)
    }

    /// A store with two organisations and a push token for the phone: `slow` first, `quick` second.
    private func twoOrganisations() async throws -> (
        root: URL, coordinator: DevicePushSyncCoordinator, slow: InstallationConnection, quick: InstallationConnection
    ) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let keychain = InMemoryKeychainStore()
        let store = try InstallationStore(keychain: keychain, rootDirectory: root)
        func organisation(_ id: String) -> InstallationConnection {
            InstallationConnection(
                id: id, connId: "c_\(id)", kind: .organisation, displayName: id, serverOriginOrRelayURL: "https://\(id).example"
            )
        }
        let slow = organisation("org-slow")
        let quick = organisation("org-quick")
        try store.addConnection(slow)
        try store.addConnection(quick)
        let capability = "LumenPushToken[AbCdEfGhIjKlMnOpQrSt12]"
        let gateway = PushGatewayClient(
            keychain: keychain,
            unauthenticatedRoundTrip: { _, _ in
                TransportResponse(statusCode: 200, body: try JSONEncoder().encode(GatewayResponse(pushToken: capability)))
            }
        )
        _ = try await gateway.registerNativeToken(Data([0x10]))
        return (root, DevicePushSyncCoordinator(store: store, gatewayClient: gateway), slow, quick)
    }

    @Test func delayedQuietHoursSaveDoesNotReenableNotifications() async throws {
        let made = try await twoOrganisations()
        defer { try? FileManager.default.removeItem(at: made.root) }
        let coordinator = made.coordinator
        let connection = made.quick
        let pending = ConnectionPushPreferences(level: .needsYouOnly, quietHours: QuietHoursPreference(
            startLocalTime: "22:00", endLocalTime: "07:00", timezone: "UTC"
        ))
        let off = ConnectionPushPreferences(level: .off)
        await coordinator.syncAllAfterSaving([(connection, off)], transportForConnection: { _ in nil })
        let transport = PushTestTransport { _ in TransportResponse(statusCode: 204) }
        _ = try await coordinator.syncConnectionPushReported(
            connection: connection, transport: transport, preferencesOverride: pending, preservingLevel: true
        )
        #expect(transport.requests().map(\.method) == ["DELETE"])
        let saved = coordinator.readPreferences(for: connection)
        #expect(saved.level == .off)
        #expect(saved.quietHours == pending.quietHours)
    }

    @Test func theOneSwitchSavesEveryInstallationOnThePhoneBeforeAnyIsTold() async throws {
        let made = try await twoOrganisations()
        defer { try? FileManager.default.removeItem(at: made.root) }
        let coordinator = made.coordinator
        let slow = made.slow
        let quick = made.quick
        // What each had: the quiet hours stay the installation's own; the switch changes the level.
        let hours = QuietHoursPreference(startLocalTime: "22:00", endLocalTime: "07:00", timezone: "Asia/Shanghai")
        _ = try coordinator.savePreferencesLocal(
            for: slow, preferences: ConnectionPushPreferences(level: .needsYouOnly, quietHours: hours)
        )
        _ = try coordinator.savePreferencesLocal(
            for: quick, preferences: ConnectionPushPreferences(level: .needsYouAndCompletions)
        )
        // The first installation does not answer until let go.
        let held = NonCooperativePushTestTransport()
        let answering = PushTestTransport { _ in TransportResponse(statusCode: 200) }
        let taken = TakenLog()
        let switching = Task {
            await coordinator.syncAllAfterSaving(
                [
                    (slow, ConnectionPushPreferences(level: .off, quietHours: hours)),
                    (quick, ConnectionPushPreferences(level: .off)),
                ],
                transportForConnection: { connection in
                    if connection.id == slow.id { return held }
                    return answering
                },
                onTaken: { connection, preferences, at in taken.taken(connection, preferences, at: at) }
            )
        }
        for _ in 0..<1_000 where !held.hasStarted() {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(held.hasStarted(), "the first installation is being asked")
        // It is still waiting on its installation, and the second is already off on this phone —
        // so is the first, with its quiet hours.
        #expect(coordinator.readPreferences(for: quick) == ConnectionPushPreferences(level: .off))
        #expect(coordinator.readPreferences(for: slow) == ConnectionPushPreferences(level: .off, quietHours: hours))
        #expect(taken.entries.isEmpty, "nothing was told yet")
        #expect(answering.requests().isEmpty, "and the second not asked before the first was done")

        held.release()
        #expect(await switching.value == [slow.id: true, quick.id: true])
        // Each was told what was saved, and asked once: what was saved is what was sent.
        #expect(held.requestCount() == 1)
        #expect(answering.requests().map(\.method) == ["DELETE"])
        #expect(taken.entries.map(\.connection) == [slow.id, quick.id])
        #expect(taken.entries.map(\.preferences) == [ConnectionPushPreferences(level: .off, quietHours: hours), ConnectionPushPreferences(level: .off)])
    }

    @Test func anInstallationIsSaidToBeToldAsItTakesThePushAndNotWhenTheLastOneHas() async throws {
        let made = try await twoOrganisations()
        defer { try? FileManager.default.removeItem(at: made.root) }
        let slow = made.slow
        let quick = made.quick
        // Both to be told they are off — told by the request's removal, which answers with no body.
        for connection in [slow, quick] {
            _ = try made.coordinator.savePreferencesLocal(for: connection, preferences: ConnectionPushPreferences(level: .off))
        }
        let said = TakenLog()
        let atOnce = PushTestTransport { _ in
            said.asked(slow.id)
            return TransportResponse(statusCode: 200)
        }
        let afterAWhile = PushTestTransport { _ in
            said.asked(quick.id)
            try await Task.sleep(for: .milliseconds(80))
            return TransportResponse(statusCode: 200)
        }
        let taken = await made.coordinator.syncAllReported(
            [slow, quick],
            transportForConnection: { connection in
                if connection.id == slow.id { return atOnce }
                return afterAWhile
            },
            onTaken: { connection, preferences, at in said.taken(connection, preferences, at: at) }
        )
        #expect(taken == [slow.id: true, quick.id: true])
        // Said in the order it happened: the first installation took the push before the second was
        // even asked — so it is on record, were the app to end while the second still waits.
        #expect(said.said == ["\(slow.id) asked", "\(slow.id) taken", "\(quick.id) asked", "\(quick.id) taken"])
        let takings = said.entries
        #expect(takings.map(\.preferences) == [ConnectionPushPreferences(level: .off), ConnectionPushPreferences(level: .off)])
        let times = try #require(takings.count == 2 ? takings.map(\.at) : nil)
        #expect(times[1] >= times[0].addingTimeInterval(0.05), "each with the time of its own taking")
    }

    @Test func anOlderChangeStillWaitingInTheQueueDoesNotWriteItsLevelBackOverWhatTheOneSwitchSaved() async throws {
        let made = try await twoOrganisations()
        defer { try? FileManager.default.removeItem(at: made.root) }
        let coordinator = made.coordinator
        let slow = made.slow
        // The installation answers a PUT with what it configured, and a removal with no body.
        let held = FirstHeldTransport(response: TransportResponse(
            statusCode: 200,
            body: try JSONEncoder().encode(DevicePush(
                deviceId: "device-1", connId: slow.connId, level: .known(.needsYouAndCompletions), updatedAt: "2026-12-03T00:00:00Z"
            ))
        ))

        // A telling of this installation is under way, and the installation has not answered.
        let underway = Task { try await coordinator.syncConnectionPushReported(connection: slow, transport: held) }
        for _ in 0..<1_000 where !held.hasStarted() {
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(held.hasStarted(), "the installation is being asked")

        // A change on its page — it waits in the queue behind the telling under way — and then,
        // before either has had its turn, the one switch turns everything off.
        let page = Task {
            try await coordinator.syncConnectionPushReported(
                connection: slow,
                transport: held,
                preferencesOverride: ConnectionPushPreferences(level: .needsYouAndCompletions)
            )
        }
        // The change has joined the queue — its place among the installation's saves already
        // taken — before the switch is turned: said by the coordinator itself, not left to the
        // order two tasks happen to start in.
        for _ in 0..<1_000 {
            if await coordinator.changesWaiting(for: slow) == 1 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        try #require(await coordinator.changesWaiting(for: slow) == 1, "the page's change is waiting its turn")
        let switching = Task {
            await coordinator.syncAllAfterSaving(
                [(slow, ConnectionPushPreferences(level: .off))],
                transportForConnection: { _ in held }
            )
        }
        for _ in 0..<1_000 where coordinator.readPreferences(for: slow).level != .off {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(coordinator.readPreferences(for: slow) == ConnectionPushPreferences(level: .off), "saved before anything was awaited")

        // Let the installation answer: the change that waited must not write its level back.
        held.letGo()
        _ = try? await underway.value
        _ = try? await page.value
        #expect(await switching.value == [slow.id: true])
        #expect(coordinator.readPreferences(for: slow) == ConnectionPushPreferences(level: .off), "off on this phone")
        #expect(held.sent.first == "PUT", "one asking before the switch was turned")
        #expect(held.sent.dropFirst().allSatisfy { $0 == "DELETE" }, "and only removals after it: \(held.sent)")
    }

    @Test func notificationCleanupSelectsOnlyRemovedConnectionRequests() {
        let selection = PushNotificationCleanupSelection(
            connectionID: "c_removed",
            delivered: [
                PushNotificationReference(identifier: "delivered-removed", connectionID: "c_removed"),
                PushNotificationReference(identifier: "delivered-other", connectionID: "c_other"),
                PushNotificationReference(identifier: "delivered-unknown", connectionID: nil)
            ],
            pending: [
                PushNotificationReference(identifier: "pending-removed", connectionID: "c_removed"),
                PushNotificationReference(identifier: "pending-other", connectionID: "c_other")
            ]
        )

        #expect(selection.deliveredIdentifiers == ["delivered-removed"])
        #expect(selection.pendingIdentifiers == ["pending-removed"])
    }
}

private struct GatewayResponse: Encodable {
    let pushToken: String
}
