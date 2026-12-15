import Foundation
import Intents
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxContract
@testable import LumenBoxStorage

/// What the share sheet offers, read from what the app last cached of an installation and asking no
/// server (`INV-3048`); and what the app tells the system of a share sent, for the sheet to offer
/// that agent next time.
@Suite("What the share sheet offers") struct SharePickTests {
    private func makeStore() throws -> (root: URL, offline: ConnectionOfflineStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let installations = try InstallationStore(keychain: InMemoryKeychainStore(), rootDirectory: root)
        try installations.addConnection(InstallationConnection(
            id: "org-acme", connId: "conn-acme", kind: .organisation,
            displayName: "Acme", serverOriginOrRelayURL: "https://acme.example.net"
        ))
        return (root, try installations.offlineStore(forConnectionId: "org-acme"))
    }

    private func agent(_ id: String, _ name: String? = nil) -> Agent {
        Agent(id: id, name: name ?? id, boxId: "box", boxName: "Box", teams: [], status: .known(.idle), isHome: false)
    }

    private func conversation(_ id: String, agent: String, canWrite: Bool = true, updatedAt: String? = nil) -> Conversation {
        Conversation(
            id: id, agentId: agent, agentName: agent, kind: .known(.main), title: agent, updatedAt: updatedAt,
            running: false, canWrite: canWrite
        )
    }

    @Test("The installation's agents and conversations as the app last read them: only the ones this phone may write in")
    func fromTheCache() throws {
        let world = try makeStore()
        defer { try? FileManager.default.removeItem(at: world.root) }
        try world.offline.put([agent("a-2", "Writer"), agent("a-1", "Researcher")], table: "roster", key: "agents")
        try world.offline.put([
            conversation("c-1", agent: "a-1", updatedAt: "2026-12-14T10:00:00Z"),
            conversation("c-2", agent: "a-1", canWrite: false, updatedAt: "2026-12-14T11:00:00Z"),
        ], table: "conversations", key: "list")

        #expect(SharePick.agents(in: world.offline).map(\.id) == ["a-2", "a-1"])
        #expect(SharePick.conversations(in: world.offline).map(\.id) == ["c-1"])
    }

    @Test("Nothing where nothing was ever read")
    func nothingCached() throws {
        let world = try makeStore()
        defer { try? FileManager.default.removeItem(at: world.root) }
        #expect(SharePick.agents(in: world.offline).isEmpty)
        #expect(SharePick.conversations(in: world.offline).isEmpty)
    }

    @Test("The agent written to last is offered first; those never written to keep the roster's order")
    func suggestedOrder() {
        let agents = [agent("a-1"), agent("a-2"), agent("a-3"), agent("a-4")]
        let conversations = [
            conversation("c-3", agent: "a-3", updatedAt: "2026-12-14T09:00:00Z"),
            conversation("c-2", agent: "a-2", updatedAt: "2026-12-14T11:00:00Z"),
            conversation("c-2-old", agent: "a-2", updatedAt: "2026-12-10T11:00:00Z"),
        ]
        #expect(SharePick.suggested(agents: agents, conversations: conversations).map(\.id) == ["a-2", "a-3", "a-1", "a-4"])
        #expect(SharePick.suggested(agents: agents, conversations: []).map(\.id) == ["a-1", "a-2", "a-3", "a-4"])
    }

    @Test("The system is told of a share sent to an agent as a message to that agent, with no word of the share in it")
    func intent() {
        let intent = ShareSuggestions.sent(toAgent: "agent-1", named: "Researcher")
        #expect(intent.recipients?.count == 1)
        #expect(intent.recipients?.first?.displayName == "Researcher")
        #expect(intent.recipients?.first?.personHandle?.value == "agent-1")
        #expect(intent.recipients?.first?.customIdentifier == "agent-1")
        #expect(intent.speakableGroupName?.spokenPhrase == "Researcher")
        #expect(intent.conversationIdentifier == "agent:agent-1")
        #expect(intent.serviceName == "LumenBox")
        #expect(intent.content == nil)
    }
}
