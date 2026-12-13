import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// Who is signed in to an installation (`GET /api/v1/me`, `INV-2995`): asked for once a launch and
/// kept in the installation's own store, so 我 and a conversation's composer say whose words are
/// about to be sent before they are. Each installation is asked on its own — one member's name
/// never stands for another installation's — and until the installation said, in this launch or
/// one before, nobody is said to be signed in. What that says to the person is the app's to say
/// (`App/Localization.swift`).
@MainActor
@Observable
public final class IdentityFlow {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case ready
        case failed(InstallationProblem)
    }

    public private(set) var phase: Phase = .idle
    /// The person the credential acts for (`Me`), as the installation last said. `nil` until it
    /// said: nobody is said to be signed in then.
    public private(set) var me: Me?
    /// Why the last reading did not go through, when the one before it still shows.
    public private(set) var lastProblem: InstallationProblem?
    /// Which reading stands (`load()`): one asked for by an earlier call is dropped.
    private var generation = 0

    public let connectionId: String
    /// This flow's store, under the session the flow was made in (`INV-2994`): of none once
    /// another stands, so who was signed in is not kept for a sign-in that replaced it.
    private let sessionStore: OfflineStoreOfSession
    private let transportProvider: @Sendable () async throws -> any APITransport

    public init(
        connectionId: String,
        store: InstallationStore,
        transportProvider: @escaping @Sendable () async throws -> any APITransport
    ) {
        self.connectionId = connectionId
        self.sessionStore = OfflineStoreOfSession(store: store, connectionId: connectionId)
        self.transportProvider = transportProvider
    }

    /// Who was signed in, from the encrypted cache.
    public func cachedMe() -> Me? {
        guard let offline = try? sessionStore.offline() else { return nil }
        return try? offline.value(Me.self, table: "identity", key: "me")
    }

    /// Asks the installation who is signed in. With nothing to reach, who was signed in shows; with
    /// nothing read either, the reason.
    public func load() async {
        generation += 1
        let asked = generation
        if me == nil {
            me = cachedMe()
            phase = me == nil ? .loading : .ready
        }
        guard let transport = try? await transportProvider() else {
            guard asked == generation else { return }
            failed(.offline)
            return
        }
        do {
            let response = try await transport.send(TransportRequest(
                method: "GET", path: "/api/v1/me", headers: ["accept": "application/json"]
            ))
            if let problem = InstallationProblem.check(response) { throw problem }
            let read = try JSONDecoder().decode(Me.self, from: response.body)
            guard asked == generation, !sessionStore.isReplaced else { return }
            me = read
            phase = .ready
            lastProblem = nil
            if let offline = try? sessionStore.offline() {
                try? offline.put(read, table: "identity", key: "me")
            }
        } catch {
            guard asked == generation else { return }
            failed(InstallationProblem.of(error))
        }
    }

    private func failed(_ problem: InstallationProblem) {
        if case .accessRemoved = problem {
            me = nil
            if let offline = try? sessionStore.offline() {
                try? offline.deleteRow(table: "identity", key: "me")
            }
        }
        lastProblem = problem
        if me == nil { phase = .failed(problem) }
    }
}
