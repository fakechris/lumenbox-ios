import Foundation
import Testing
@testable import LumenBoxHealth

struct JourneyFixture {
    let store: Journeys
    let policy: HealthPolicy

    init(_ root: URL) {
        store = Journeys(directory: root.appending(path: "journeys"))
        policy = HealthPolicy(enabled: true, share: true, managed: [
            "HealthOrigin": "https://collector.example", "HealthWriteToken": "test"
        ])
        store.configure(policy, version: "1.2", build: "3", channel: "testflight", launch: true)
    }

    var next: Journeys.Attempt? { store.next(scope: policy.scope!) }
}

@MainActor
struct JourneyTests {
    private let root = URL.temporaryDirectory.appending(path: UUID().uuidString)

    @Test func boundaries() {
        #expect([0, 0.999, 1, 4.999, 5, 29.999, 30, 119.999, 120].map { JourneyDuration($0).rawValue }
                == ["lt1s", "lt1s", "1to5s", "1to5s", "5to30s", "5to30s", "30to120s", "30to120s", "ge120s"])
    }

    @Test func wireAndReplay() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = JourneyFixture(root)
        let store = fixture.store
        let now = Date()
        let id = try #require(store.begin(.notification, now: now))
        store.finish(id, .timeout, now: now.addingTimeInterval(5))
        store.finish(id, .success)
        var requests = [URLRequest]()
        let uploader = JourneyUploader(store: store, version: "2", build: "4", channel: "dev", policy: { fixture.policy })
        uploader.backoff = { _ in }
        uploader.post = { _, request in requests.append(request); return 503 }
        await uploader.upload?.value
        #expect(requests.count == 3)
        uploader.post = { _, request in requests.append(request); return 204 }
        uploader.reconcile(foreground: true)
        await uploader.upload?.value
        #expect(requests.count == 5)
        #expect(fixture.next == nil)
        for (index, request) in requests.enumerated() {
            #expect(request.url?.absoluteString == "https://collector.example/v1/journeys")
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test")
            let data = try #require(request.httpBody)
            let fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(Set(fields.keys) == ["schema", "id", "platform", "version", "build", "osMajor", "channel",
                                         "event", "outcome", "duration", "code"])
            #expect(fields["schema"] as? Int == 1)
            #expect(fields["platform"] as? String == "ios")
            #expect(fields["id"] as? String == id.uuidString.lowercased())
            #expect(fields["version"] as? String == "1.2")
            #expect(fields["build"] as? String == "3")
            #expect(fields["channel"] as? String == "testflight")
            #expect(fields["event"] as? String == "notification")
            #expect(fields["outcome"] as? String == (index == 4 ? "failure" : "started"))
            #expect(fields["duration"] as? String == (index == 4 ? "5to30s" : "none"))
            #expect(fields["code"] as? String == (index == 4 ? "timeout" : "none"))
            if index < 4 { #expect(data == requests.first?.httpBody) }
        }
    }

    @Test func consentAndInterruption() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = JourneyFixture(root)
        let store = fixture.store
        func configure(_ policy: HealthPolicy) {
            store.configure(policy, version: "1", build: "2", channel: "dev", launch: true)
        }
        configure(.local)
        let local = try #require(store.begin(.login))
        configure(fixture.policy)
        store.finish(local, .success)
        #expect(fixture.next == nil)
        let login = try #require(store.begin(.login))
        configure(fixture.policy)
        #expect(fixture.next?.id == login)
        #expect(fixture.next?.result == .abandoned)
        configure(HealthPolicy(enabled: true, share: true, managed: [
            "HealthOrigin": "https://collector.example", "HealthWriteToken": "changed"
        ]))
        configure(fixture.policy)
        #expect(fixture.next == nil)
        let share = try #require(store.begin(.share))
        configure(.off)
        store.finish(share, .success)
        #expect(store.begin(.login) == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: "journeys/journal").path))
    }

    @Test func extensionCanFinishWhileStartIsInFlight() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = JourneyFixture(root)
        let otherProcess = Journeys(directory: fixture.store.directory)
        let id = try #require(otherProcess.begin(.share))
        let uploader = JourneyUploader(store: fixture.store, version: "1", build: "2", channel: "dev", policy: { fixture.policy })
        var payloads: [Data] = []
        uploader.post = { _, request in
            if let data = request.httpBody { payloads.append(data) }
            if payloads.count == 1 { otherProcess.finish(id, .cancelled) }
            return 204
        }
        await uploader.upload?.value
        #expect(payloads.count == 2)
        let last = try #require(payloads.last)
        let fields = try #require(JSONSerialization.jsonObject(with: last) as? [String: Any])
        #expect(fields["outcome"] as? String == "interrupted")
        #expect(fields["code"] as? String == "cancelled")
        #expect(fields["id"] as? String == id.uuidString.lowercased())
        #expect(fixture.next == nil)
    }

    @Test func disablingDuringDeliveryStopsTheQueue() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = JourneyFixture(root)
        var permission = fixture.policy
        let uploader = JourneyUploader(store: fixture.store, version: "1", build: "2", channel: "dev", policy: { permission })
        fixture.store.finish(fixture.store.begin(.login), .success)
        var calls = 0
        uploader.post = { [weak uploader] _, _ in
            calls += 1
            permission = .off
            uploader?.policyChanged()
            return 204
        }
        await uploader.upload?.value
        #expect(calls == 1)
        #expect(fixture.store.begin(.share) == nil)
        #expect(fixture.next == nil)
    }

    @Test func invalidAndConflictingStartsAreNotRetried() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = JourneyFixture(root)
        let uploader = JourneyUploader(store: fixture.store, version: "1", build: "2", channel: "dev", policy: { fixture.policy })
        var calls = 0
        uploader.post = { _, _ in calls += 1; return calls == 1 ? 400 : 409 }
        for _ in 0..<2 {
            let id = fixture.store.begin(.share)
            fixture.store.finish(id, .success)
        }
        await uploader.upload?.value
        #expect(calls == 2)
        #expect(fixture.next == nil)
    }
}
