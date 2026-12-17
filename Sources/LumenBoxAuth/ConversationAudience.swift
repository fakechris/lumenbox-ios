import Foundation
import LumenBoxContract
import LumenBoxStorage

/// Who may read what the person is about to send in a conversation (`INV-2995`), from what the
/// contract says of an installation, a conversation and the agent's box. It says who reads; what
/// that says to the person is the app's to say (`App/Localization.swift`).
public enum ConversationAudience: Equatable, Sendable {
    /// A personal installation has the one Owner, and nobody else reads it.
    case owner
    /// An organisation's agent's own conversation (`main`): every member with access to the agent
    /// reads it, whoever sends. `agentName` is the agent's, as the conversation says it.
    /// `inOwnBox`: the agent works in the person's own sandbox, where they are the one member.
    case membersWithAccess(agentName: String, inOwnBox: Bool)
    /// Another thread, or an outside chat's conversation: the contract says nothing of who reads
    /// it, so nothing is said.
    case asTheThreadIs

    /// - Parameters:
    ///   - agent: the conversation's agent as the roster lists it, when it does: its box says
    ///     whether the conversation is with an agent in the person's own sandbox.
    ///   - heldBoxIds: the boxes the person holds (`RosterFlow.heldBoxIds`). `nil` when they are
    ///     not known — not read yet, or a server from before `GET /boxes` — and then nothing is
    ///     said of a sandbox.
    public static func of(
        installation: InstallationConnection.Kind,
        conversation: Conversation,
        agent: Agent?,
        heldBoxIds: Set<String>?
    ) -> ConversationAudience {
        guard installation == .organisation else { return .owner }
        guard conversation.kind == .known(.main) else { return .asTheThreadIs }
        let inOwnBox = agent.map { heldBoxIds?.contains($0.boxId) ?? false } ?? false
        return .membersWithAccess(agentName: conversation.agentName, inOwnBox: inOwnBox)
    }

    /// Who may read the opening message sent to an agent when starting its `main` conversation
    /// (`POST /api/v1/conversations`), before a `Conversation` record exists on the phone.
    public static func forStarting(
        installation: InstallationConnection.Kind,
        agent: Agent,
        heldBoxIds: Set<String>?
    ) -> ConversationAudience {
        guard installation == .organisation else { return .owner }
        let inOwnBox = heldBoxIds?.contains(agent.boxId) ?? false
        return .membersWithAccess(agentName: agent.name, inOwnBox: inOwnBox)
    }
}

public extension Me {
    /// Whether this member's role and credential scopes allow writing in conversations
    /// (`POST /conversations` and `POST /conversations/{id}/messages`), matching the server's
    /// `person.role !== "viewer" && credential.scopes.includes("chat:write")`.
    var canWriteConversations: Bool {
        role != .known(.viewer) && credential.scopes.contains("chat:write")
    }
}
