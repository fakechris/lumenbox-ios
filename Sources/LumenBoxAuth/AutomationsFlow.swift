import Foundation
import LumenBoxContract
import LumenBoxTransport

/// The automations the person may see (`GET /routines`, `INV-2996`), and what each did: its latest
/// windows, with what stops it now (`GET /routines/{id}/runs`). Read-only: turning one on or off
/// is not done from here.
@MainActor
@Observable
public final class AutomationsFlow {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case ready
        /// Nothing to show, and nothing the matter: a server without automations, or one this
        /// sign-in may not read them of — its 404 is one answer for both.
        case none
        case failed(InstallationProblem)
    }

    /// How the last reading of one automation's history went.
    public enum Reading: Equatable, Sendable {
        case idle
        case loading
        case ready
        /// Nothing to show, and nothing the matter (`Phase.none`).
        case none
        case failed(InstallationProblem)
    }

    /// One automation's latest windows, newest first, with what stops it now (`RoutineRunPage`).
    public struct History: Equatable, Sendable {
        public let runs: [RoutineRun]
        /// The windows it has not run since it last started, as one thing.
        public let stall: RoutineStall?
        /// The host's pause on it, until a person turns it on.
        public let hold: RoutineHold?
        /// Failed runs in a row, towards the host's pause.
        public let failures: Int64
        /// What `done` means, said wherever a result is shown.
        public let doneMeans: String
    }

    public static let historyLimit = 50

    public private(set) var phase: Phase = .idle
    public private(set) var routines: [Routine] = []
    public private(set) var lastProblem: InstallationProblem?
    /// What was read of each automation's history, by its id.
    public private(set) var histories: [String: History] = [:]
    public private(set) var readings: [String: Reading] = [:]

    private static let list = "list"
    /// One reading asked for: of what, and when.
    private struct Asking {
        let of: String
        /// The number of the reading among all of them, whichever each is of.
        let number: Int
        /// How many times the device's access had been removed when it was asked for.
        let revoked: Int
    }
    private var clock = 0
    /// Of each thing, the number of the reading asked for last.
    private var latest: [String: Int] = [:]
    /// Counts the times the device's access was removed, and nothing else: a reading asked for
    /// before one is not the person's to see, whatever it brings back.
    private var revoked = 0
    private let transportProvider: @Sendable () async throws -> any APITransport

    public init(transportProvider: @escaping @Sendable () async throws -> any APITransport) {
        self.transportProvider = transportProvider
    }

    // MARK: - The list

    /// The automations (`GET /routines`). A 404 leaves nothing to show, and nothing the matter.
    public func load() async {
        let asked = begin(Self.list)
        phase = .loading
        do {
            let page = try JSONDecoder().decode(RoutinePage.self, from: try await get("/api/v1/routines"))
            guard stands(asked) else { return }
            routines = page.items
            lastProblem = nil
            phase = .ready
        } catch {
            guard stands(asked) else { return }
            failed(InstallationProblem.of(error), of: Self.list)
        }
    }

    /// Reads the list again.
    public func reload() async {
        await load()
    }

    // MARK: - One automation's history

    /// One automation's latest windows, newest first, and what stops it now
    /// (`GET /routines/{id}/runs`): its stall — the windows it has not run, and what stands in the
    /// way — and the host's pause on it. A 404 leaves nothing to show, and nothing the matter.
    public func loadHistory(of routineId: String) async {
        let asked = begin(routineId)
        readings[routineId] = .loading
        let path = "/api/v1/routines/\(ConversationFlow.component(routineId))/runs?limit=\(Self.historyLimit)"
        do {
            let page = try JSONDecoder().decode(RoutineRunPage.self, from: try await get(path))
            guard stands(asked) else { return }
            histories[routineId] = History(
                runs: page.items, stall: page.stall, hold: page.hold, failures: page.failures, doneMeans: page.doneMeans
            )
            readings[routineId] = .ready
        } catch {
            guard stands(asked) else { return }
            failed(InstallationProblem.of(error), of: routineId)
        }
    }

    // MARK: - Inside

    private func begin(_ of: String) -> Asking {
        clock += 1
        latest[of] = clock
        return Asking(of: of, number: clock, revoked: revoked)
    }

    /// Whether a reading still stands: it is the one asked for last of its thing, and the device's
    /// access was not removed while it was on its way.
    private func stands(_ asking: Asking) -> Bool {
        asking.revoked == revoked && latest[asking.of] == asking.number
    }

    private func failed(_ problem: InstallationProblem, of thing: String) {
        // The device's access is gone: what was read — the automations, every history — is not the
        // person's to see any more, and whatever was asked for before is dropped on its way back.
        // By the status alone, a 404 — the server's own or, from a server from before the envelope,
        // a bare one — says the operation is not there, or that this sign-in may not read it:
        // nothing to show, either way.
        let gone: Bool
        switch problem {
        case .accessRemoved, .refused(_, _, 404): gone = true
        default: gone = false
        }
        if case .accessRemoved = problem {
            revoked += 1
            routines = []
            histories = [:]
            readings = [:]
            lastProblem = nil
            phase = .failed(problem)
            return
        }
        guard gone else {
            if thing == Self.list {
                lastProblem = problem
                phase = .failed(problem)
            } else {
                readings[thing] = .failed(problem)
            }
            return
        }
        if thing == Self.list {
            routines = []
            lastProblem = nil
            phase = .none
        } else {
            histories[thing] = nil
            readings[thing] = AutomationsFlow.Reading.none
        }
    }

    private func get(_ path: String) async throws -> Data {
        let transport = try await transportProvider()
        let response = try await transport.send(TransportRequest(method: "GET", path: path, headers: ["accept": "application/json"]))
        if let problem = InstallationProblem.check(response) { throw problem }
        return response.body
    }
}
