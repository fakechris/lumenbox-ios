import Foundation
import Testing
@testable import LumenBoxHealth

@MainActor
struct ReleaseHealthTests {
    private let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)

    private func launch(_ policy: HealthPolicy = .local) -> ReleaseHealth {
        ReleaseHealth(directory: folder, version: "0.5.11", build: "123", channel: "testflight",
                      policy: { policy }, watchSignals: false)
    }

    @Test func recoveryAndUnknownExit() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = launch()
        #expect(!first.safeMode)
        first.failed()
        let second = launch()
        #expect(!second.safeMode)
        #expect(second.journal.history.first?.record.startup == .failed)
        let third = launch()
        #expect(third.safeMode)
        #expect(third.journal.history.last?.record.session == .unknown)
        #expect(third.journal.history.last?.record.startup == .unknown)
        third.ready()
        third.terminating()
        let next = launch()
        #expect(!next.safeMode)
        #expect(next.journal.history.last?.record.session == .clean)
        #expect(next.journal.history.last?.record.safeMode == true)
        #expect(next.journal.history.last?.record.startup == .ready)
        next.ready()
        let reclaimed = launch()
        #expect(reclaimed.journal.history.last?.record.session == .unknown)
        #expect(reclaimed.journal.history.last?.record.startup == .ready)
    }

    @Test func crashAndWireFormat() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let marker = folder.appending(path: "fault")
        let frames = [UInt64(0x1234), UInt64(0xabcd)].withUnsafeBytes { Data($0) }
        let first = launch()
        try frames.write(to: marker)
        let second = launch()
        second.ready()
        try frames.write(to: marker)
        let third = launch()
        let records = third.journal.history.map(\.record)
        #expect(records.count == 2)
        #expect(records[0].startup == .failed)
        #expect(records[0].id == first.journal.current?.record.id)
        #expect(records[1].startup == .ready)
        #expect(records[0].id != records[1].id)
        #expect(records[0].stackHash == records[1].stackHash)
        #expect(records[0].stackHash == "3188d8a34e3f61221cddd29a7cc76604232337457659f47e7905b4713472696b")
        let payload = try #require(records[0].payload())
        #expect(payload.count <= 2048)
        let fields = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect(Set(fields.keys) == ["schema", "id", "platform", "version", "build", "osMajor", "channel",
                                     "startup", "session", "anr", "safeMode", "stackHash"])
        #expect(fields["session"] as? String == "crash")
        #expect(fields["platform"] as? String == "ios")
        #expect(fields["anr"] is NSNull)
        #expect(fields["channel"] as? String == "testflight")
        var noFrames = records[0]
        noFrames.stackHash = nil
        noFrames.finish(marker: Data(count: 16))
        #expect(noFrames.stackHash == nil)
    }

    @Test func disabledOnlyKeepsProtection() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = launch()
        _ = launch(.off)
        #expect(launch(.off).safeMode)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["attempts"])
    }

    @Test func retriesUseIdenticalRecordsAndRevocationDropsPending() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let managed = HealthPolicy(enabled: true, share: true, managed: [
            "HealthOrigin": "https://example.org", "HealthWriteToken": "example"
        ])
        let local = launch()
        local.ready()
        let first = launch(managed)
        #expect(first.journal.history.first?.scope == nil)
        first.ready()
        let second = launch(managed)
        var bodies: [Data] = []
        second.post = { _, request in
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer example")
            if let body = request.httpBody { bodies.append(body) }
            return 503
        }
        second.backoff = { _ in }
        await second.upload?.value
        #expect(bodies.count == 3)
        #expect(Set(bodies).count == 1)
        #expect(bodies.first == first.journal.current?.record.payload())
        final class Permission { var policy = HealthPolicy.local }
        let permission = Permission()
        permission.policy = managed
        let third = ReleaseHealth(directory: folder, version: "1", build: "1", channel: "dev",
                                  policy: { permission.policy }, watchSignals: false)
        third.post = { _, _ in Issue.record("Revoked request"); return 204 }
        permission.policy = .off
        third.policyChanged()
        await third.upload?.value
        #expect(third.journal.history.isEmpty)
        #expect(third.journal.current == nil)
    }

    @Test func policyAndRetries() {
        let valid = ["HealthOrigin": "https://example.org", "HealthWriteToken": "example"]
        #expect(HealthPolicy(enabled: true, share: false, managed: valid) == .local)
        #expect(HealthPolicy(enabled: true, share: true, managed: ["HealthEnabled": false]) == .off)
        #expect(HealthPolicy(enabled: false, share: true, managed: valid) == .off)
        for invalid in ["http://example.org", "https://a@example.org", "https://example.org/path",
                        "https://example.org?q=1", "https://example.org/#a"] {
            #expect(HealthPolicy(enabled: true, share: true, managed: [
                "HealthOrigin": invalid, "HealthWriteToken": "example"
            ]) == .local)
        }
        let allowed = HealthPolicy(enabled: true, share: true, managed: valid)
        guard case .managed(let collector) = allowed else { Issue.record("Expected HTTPS collector"); return }
        #expect(collector.destination == "https://example.org/")
        #expect(collector.endpoint.absoluteString == "https://example.org/v1/release-health")
        for status in [0, 429, 503] { #expect(ReleaseHealth.retry(status)) }
        for status in [204, 302, 401, 409] { #expect(!ReleaseHealth.retry(status)) }
    }
}
