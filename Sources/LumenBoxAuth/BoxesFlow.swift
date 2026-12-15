import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// The boxes this phone's holder holds (`GET /api/v1/boxes`; `INV-2997`): how each stands, how much
/// waits in it, and whether it was handed over from somebody — which is to say whether that
/// somebody's sign-ins were cleared first. Read anew on each `load`, and kept in the installation's
/// own store to be read again while it cannot be reached.
@MainActor
@Observable
public final class BoxesFlow {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case ready
        case failed(InboxFlow.Problem)
    }

    public typealias Problem = InboxFlow.Problem

    static let table = "boxes"
    static let key = "list"

    public private(set) var phase = Phase.idle
    /// As the server lists them: by name.
    public private(set) var boxes: [Box] = []
    /// Why the latest reading did not go through, when it did not: what was kept still stands.
    public private(set) var lastProblem: Problem?

    /// Which reading stands: one begun later drops whatever the one before it has to say.
    private var generation = 0
    private let sessionStore: OfflineStoreOfSession
    private let transportProvider: @Sendable () async throws -> any APITransport

    public init(
        connectionId: String,
        store: InstallationStore,
        transportProvider: @escaping @Sendable () async throws -> any APITransport
    ) {
        sessionStore = OfflineStoreOfSession(store: store, connectionId: connectionId)
        self.transportProvider = transportProvider
    }

    /// What was last read, from the installation's store.
    public func cached() -> [Box] {
        guard let offline = try? sessionStore.offline() else { return [] }
        return (try? offline.value([Box].self, table: Self.table, key: Self.key)) ?? []
    }

    public func load() async {
        generation += 1
        let asked = generation
        if boxes.isEmpty { boxes = cached() }
        lastProblem = nil
        phase = boxes.isEmpty ? .loading : .ready
        // Of a sign-in that was replaced: nothing is asked or kept for it (`INV-2994`).
        guard !sessionStore.isReplaced else {
            phase = .failed(.notAllowedHere)
            return
        }
        guard let offline = try? sessionStore.offline() else {
            phase = .failed(.unexpected)
            return
        }
        do {
            let transport = try await transportProvider()
            guard asked == generation else { return }
            // The sign-in can be replaced while the transport is got.
            guard !sessionStore.isReplaced else {
                phase = .failed(.notAllowedHere)
                return
            }
            let response = try await transport.send(TransportRequest(method: "GET", path: "/api/v1/boxes", headers: ["accept": "application/json"]))
            if let problem = Problem.check(response) { throw problem }
            let list = try JSONDecoder().decode(BoxList.self, from: response.body)
            guard asked == generation else { return }
            guard !sessionStore.isReplaced else {
                phase = .failed(.notAllowedHere)
                return
            }
            boxes = list.items
            // Kept for a reading while the installation cannot be reached; a keeping that fails
            // is not the reading's failure.
            try? offline.put(boxes, table: Self.table, key: Self.key)
            phase = .ready
        } catch let problem as Problem {
            guard asked == generation else { return }
            lastProblem = problem
            phase = boxes.isEmpty ? .failed(problem) : .ready
        } catch {
            // Not reached, or not understood: what was kept stands.
            guard asked == generation else { return }
            let problem = Problem.of(error)
            lastProblem = problem
            phase = boxes.isEmpty ? .failed(problem) : .ready
        }
    }
}
