import Foundation
import LumenBoxStorage
import Testing

@Suite struct InstallationStoreRecoveryTests {
    @Test func addConnectionQuarantinesAndRecoversCorruptIndex() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let corruptBytes = Data("{not valid installation json".utf8)
        try corruptBytes.write(to: root.appendingPathComponent("installations.json"))

        let store = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        let connection = InstallationConnection(
            id: "org-recovered",
            connId: "c_recovered",
            kind: .organisation,
            displayName: "Recovered",
            serverOriginOrRelayURL: "https://recovered.example"
        )
        try store.addConnection(connection)

        let quarantined = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("installations.corrupt-") }
        #expect(try #require(quarantined).lastPathComponent.hasSuffix(".json"))
        #expect(try Data(contentsOf: #require(quarantined)) == corruptBytes)
        #expect(store.connection(byId: connection.id) == connection)
        let persisted = try Data(contentsOf: root.appendingPathComponent("installations.json"))
        #expect(try JSONDecoder().decode([String: InstallationConnection].self, from: persisted)[connection.id] == connection)
    }
}
