import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxPush
@testable import LumenBoxStorage

/// The diagnostics bundle (`INV-2701`): counts, watermarks, times and the names of states — and
/// nothing of the person's.
@Suite("The diagnostics bundle")
struct DiagnosticsBundleTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("It holds counts, times and the names of states: no credential, token, host name, name, connection id, or word of anything said")
    func nothingElse() throws {
        // Each where such a thing could hide: the push's connection, and under the installation.
        let canaries = ["LumenPushToken[SECRET]", "box.example.net", "relay.example.net", "Chris的MacBook Pro", "Acme Org", "conn-123", "The words the agent wrote", "rm -rf /", "refresh-token-xyz"]
        let wakes = [WakeRecord(at: Self.now.addingTimeInterval(-3_600), connId: "conn-123", outcome: .read)]
        let input = DiagnosticsBundle.Input(
            madeAt: Self.now,
            appVersion: "1.0", build: "12", systemVersion: "iPhone OS 17.4",
            permission: .allowed, hasPushToken: true,
            installations: [
                DiagnosticsBundle.Installation(
                    kind: .personalMac, standing: InstallationStanding.connected(.relay).name, sync: 1_234,
                    pushLevel: .needsYouAndCompletions, quietHours: true, toldAt: Self.now.addingTimeInterval(-720)
                ),
                DiagnosticsBundle.Installation(
                    kind: .organisation, standing: InstallationStanding.unreachable.name, sync: nil,
                    pushLevel: .off, quietHours: false, toldAt: nil
                ),
            ],
            wakes: wakes,
            loop: LoopStatistics.make(wakes: wakes, events: [LoopEvent(at: Self.now.addingTimeInterval(-30), kind: .tap)], now: Self.now)
        )

        let data = try DiagnosticsBundle.make(input)
        let text = String(decoding: data, as: UTF8.self)
        for canary in canaries {
            #expect(!text.contains(canary), "\(canary)")
        }

        // Read back: the shape is this one, and every word in it is one of these or a time.
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(json.keys) == ["format", "madeAt", "app", "notifications", "installations", "wakes", "loop"])
        var words: [String] = []
        func walk(_ value: Any) {
            switch value {
            case let word as String: words.append(word)
            case let array as [Any]: array.forEach(walk)
            case let object as [String: Any]: object.values.forEach(walk)
            default: break
            }
        }
        walk(json)
        let names: Set<String> = [
            "lumenbox-ios-diagnostics/1", "1.0", "12", "iPhone OS 17.4", "allowed",
            "personalMac", "organisation", "connected.relay", "unreachable",
            "needs-you-and-completions", "off", "read",
        ]
        let strict = ISO8601DateFormatter()
        for word in words {
            #expect(names.contains(word) || strict.date(from: word) != nil, "\(word)")
        }
        #expect(words.filter { strict.date(from: $0) != nil }.count == 3, "made, told, and the wake")

        let installations = try #require(json["installations"] as? [[String: Any]])
        #expect(installations.map { $0["sync"] as? Int } == [1_234, nil])
        #expect(installations.map { $0["toldAt"] as? String }.compactMap { $0 }.count == 1)
        let loop = try #require(json["loop"] as? [String: Any])
        #expect(loop["taps"] as? Int == 1)
        #expect(loop["medianSeconds"] == nil)
    }

    @Test("Its name says when it was made and nothing else")
    func name() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let made = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 9, minute: 7)))
        #expect(DiagnosticsBundle.name(for: made, timeZone: calendar.timeZone) == "lumenbox-diagnostics-20261205-0907.json")
    }
}
