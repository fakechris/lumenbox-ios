import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport

/// The background runs a conversation sent out, or that were sent out for a piece of work — each
/// a run with a conversation of its own (`Fork`), which goes while the agent goes on — and one of
/// them read on its own, with what it was handed and its steps (`INV-2996`). Where such a run is
/// stopped too: once the page confirmed it, the server is asked under a key of the request's own.
@MainActor
@Observable
public final class ForksFlow {
    /// What is read: the runs of a conversation or of a piece of work, or one run on its own.
    public enum Subject: Equatable, Sendable {
        case conversation(String)
        case work(String)
        case run(String)

        @MainActor var path: String {
            switch self {
            case .conversation(let id): "/api/v1/conversations/\(ConversationFlow.component(id))/forks"
            case .work(let id): "/api/v1/work/\(ConversationFlow.component(id))/forks"
            case .run(let id): "/api/v1/forks/\(ConversationFlow.component(id))"
            }
        }
    }

    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case ready
        /// Nothing to show, and nothing the matter: a server without background runs, or one this
        /// sign-in may not read the runs of — its 404 is one answer for both.
        case none
        case failed(InstallationProblem)
    }

    /// What the server said of a stop (`ForkCancelled.stopped`).
    public enum Stop: Equatable, Sendable {
        /// This request stopped it.
        case stopped
        /// It had been stopped already.
        case alreadyStopped
    }

    public private(set) var phase: Phase = .idle
    /// Oldest first, as the server lists them; one, read on its own.
    public private(set) var runs: [Fork] = []
    /// Of a list, how many runs are done and how many still go; none of a run read on its own.
    public private(set) var done: Int64 = 0
    public private(set) var active: Int64 = 0
    /// Why the last reading did not go through.
    public private(set) var lastProblem: InstallationProblem?
    /// The run being stopped, by its id: one at a time.
    public private(set) var cancelling: String?
    /// What the server said of the last stop that reached it, and why the last one did not.
    public private(set) var lastStop: Stop?
    public private(set) var lastStopProblem: InstallationProblem?

    private var subject: Subject?
    /// Which reading stands (`load`): one asked for by an earlier one is dropped on its way back.
    private var generation = 0
    /// This flow's store, under the session the flow was made in (`INV-2994`): of none once another
    /// stands, and nothing is stopped from what was made under the one that was.
    private let sessionStore: OfflineStoreOfSession
    private let transportProvider: @Sendable () async throws -> any APITransport

    public init(
        connectionId: String,
        store: InstallationStore,
        transportProvider: @escaping @Sendable () async throws -> any APITransport
    ) {
        self.sessionStore = OfflineStoreOfSession(store: store, connectionId: connectionId)
        self.transportProvider = transportProvider
    }

    // MARK: - Reading

    /// The runs of a conversation or of a piece of work (`GET …/forks`), or one on its own with its
    /// steps (`GET /forks/{id}`). Read again after a stop: what was held says a state before. A 404
    /// leaves nothing to show, and nothing the matter.
    public func load(_ subject: Subject) async {
        // Reading what is shown already does not put a spinner over it.
        let anew = self.subject != subject || runs.isEmpty
        self.subject = subject
        generation += 1
        let asked = generation
        if anew { phase = .loading }
        do {
            let transport = try await transportProvider()
            let response = try await transport.send(TransportRequest(
                method: "GET", path: subject.path, headers: ["accept": "application/json"]
            ))
            if let problem = InstallationProblem.check(response) { throw problem }
            var read: [Fork]
            var done: Int64 = 0
            var active: Int64 = 0
            if case .run = subject {
                read = [try JSONDecoder().decode(Fork.self, from: response.body)]
            } else {
                let list = try JSONDecoder().decode(ForkList.self, from: response.body)
                read = list.items
                done = list.done
                active = list.active
            }
            guard asked == generation else { return }
            runs = read
            self.done = done
            self.active = active
            lastProblem = nil
            phase = .ready
        } catch {
            guard asked == generation else { return }
            failed(InstallationProblem.of(error))
        }
    }

    /// Reads again what this flow last read — the runs of its conversation or work, or the one on
    /// its own — without putting a spinner over what is shown.
    public func reload() async {
        guard let subject else { return }
        await load(subject)
    }

    private func failed(_ problem: InstallationProblem) {
        // The device's access is gone: what was read is not the person's to see any more, and
        // whatever was asked for before is dropped on its way back.
        // By the status alone, a 404 — the server's own or, from a server from before the envelope,
        // a bare one — says the operation is not there, or that this sign-in may not read the runs:
        // nothing to show, either way.
        let gone: Bool
        switch problem {
        case .accessRemoved, .refused(_, _, 404): gone = true
        default: gone = false
        }
        guard gone else {
            lastProblem = problem
            phase = .failed(problem)
            return
        }
        generation += 1
        runs = []
        done = 0
        active = 0
        lastProblem = nil
        phase = .accessRemoved == problem ? .failed(problem) : .none
    }

    // MARK: - Stopping

    /// Stops a run (`POST /forks/{id}/cancel`): its turn and its jobs end, and what it did so far
    /// stays. Asked of the server once the page confirmed it, one run at a time, each ask under a
    /// key of its own. What the server refused is said as it said it; either way the runs are read
    /// again, for what was held says a state before. False when nothing was stopped.
    public func stop(_ run: Fork) async -> Bool {
        guard cancelling == nil else {
            lastStopProblem = .busy
            return false
        }
        guard Self.canStop(run), !sessionStore.isReplaced else {
            lastStopProblem = .notAllowedHere
            return false
        }
        cancelling = run.id
        defer { cancelling = nil }
        lastStop = nil
        lastStopProblem = nil
        do {
            let transport = try await transportProvider()
            let response = try await transport.send(TransportRequest(
                method: "POST",
                path: "/api/v1/forks/\(ConversationFlow.component(run.id))/cancel",
                headers: ["content-type": "application/json", "accept": "application/json"],
                body: try JSONEncoder().encode(ForkCancel())
            ))
            if let problem = InstallationProblem.check(response) { throw problem }
            let answer = try JSONDecoder().decode(ForkCancelled.self, from: response.body)
            lastStop = answer.stopped ? .stopped : .alreadyStopped
        } catch {
            let problem = InstallationProblem.of(error)
            lastStopProblem = problem
            if case .accessRemoved = problem {
                failed(problem)
            } else {
                await reload()
            }
            return false
        }
        await reload()
        // A second ask, refused while this one was on its way, is not the last word any more.
        if lastStopProblem == .busy { lastStopProblem = nil }
        return true
    }

    /// Whether a run can be stopped from here: one that finished — done, dropped, or stopped
    /// already — is not asked; the server would refuse it (`fork-cancel-failed`).
    public static func canStop(_ run: Fork) -> Bool {
        !["done", "cancelled", "dropped"].contains(run.status)
    }
}
