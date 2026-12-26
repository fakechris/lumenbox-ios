import Foundation
import LumenBoxContract
import LumenBoxTransport

/// The automations the person may see (`GET /routines`, `INV-2996`), and what each did: its latest
/// windows, with what stops it now (`GET /routines/{id}/runs`).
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

    /// What a reading is of: the list itself, or one automation's history. Kept apart from routine
    /// ids, so an automation whose own slug is `"list"` never collides with the list.
    private enum Target: Hashable {
        case list
        case history(String)
    }

    /// One reading asked for: of what, and when.
    private struct Asking {
        let of: Target
        /// The number of the reading among all of them, whichever each is of.
        let number: Int
        /// How many times the device's access had been removed when it was asked for.
        let revoked: Int
    }
    private var clock = 0
    /// Of each target, the number of the reading asked for last.
    private var latest: [Target: Int] = [:]
    /// Counts the times the device's access was removed, and nothing else: a reading asked for
    /// before one is not the person's to see, whatever it brings back.
    private var revoked = 0
    private let transportProvider: @Sendable () async throws -> any APITransport

    public init(transportProvider: @escaping @Sendable () async throws -> any APITransport) {
        self.transportProvider = transportProvider
    }

    public private(set) var changing: String?
    public private(set) var changeProblems: [String: InstallationProblem] = [:]

    public static func mayChange(_ me: Me?) -> Bool {
        guard let me, me.credential.scopes.contains("work:decide") else { return false }
        return me.role == .known(.driver) || me.role == .known(.admin)
    }

    /// A lost response does not mean the change failed. Never queue or replay the write.
    public func setEnabled(_ enabled: Bool, for id: String, as me: Me?) async {
        guard Self.mayChange(me), changing == nil, phase == .ready,
              routines.contains(where: { $0.id == id }) else { return }
        let generation = revoked
        changing = id
        changeProblems[id] = nil
        defer { if generation == revoked { changing = nil } }
        do {
            let transport = try await transportProvider()
            guard generation == revoked else { return }
            let response = try await transport.send(TransportRequest(
                method: "PATCH", path: "/api/v1/routines/\(ConversationFlow.component(id))",
                headers: ["content-type": "application/json", "accept": "application/json"],
                body: try JSONEncoder().encode(RoutineUpdate(enabled: enabled)),
                idempotencyKey: UUID().uuidString.lowercased()
            ))
            if let problem = InstallationProblem.check(response) { throw problem }
            let updated = try JSONDecoder().decode(Routine.self, from: response.body)
            guard generation == revoked, let index = routines.firstIndex(where: { $0.id == id }) else { return }
            guard updated.id == id, updated.enabled == enabled, !enabled || updated.hold == nil else {
                throw InstallationProblem.unexpected
            }
            routines[index] = updated
            histories[id] = nil
            await loadHistory(of: id)
        } catch {
            guard generation == revoked else { return }
            let problem = InstallationProblem.of(error)
            if problem == .accessRemoved { invalidate() } else { changeProblems[id] = problem }
        }
    }

    private var listSnapshot = 0
    private var historySnapshots: [String: Int] = [:]

    public func currentHold(for routine: Routine) -> RoutineHold? {
        if (historySnapshots[routine.id] ?? 0) > listSnapshot, let history = histories[routine.id] {
            return history.hold
        }
        return routine.hold
    }

    // MARK: - The list

    /// The automations (`GET /routines`). A 404 leaves nothing to show, and nothing the matter.
    public func load() async {
        guard changing == nil else { return }
        let asked = begin(.list)
        phase = .loading
        do {
            let page = try JSONDecoder().decode(RoutinePage.self, from: try await get("/api/v1/routines"))
            guard stands(asked) else { return }
            listSnapshot = asked.number
            routines = page.items
            changeProblems = [:]
            lastProblem = nil
            phase = .ready
        } catch {
            guard stands(asked) else { return }
            failed(InstallationProblem.of(error), of: .list)
        }
    }

    /// Clears everything read and drops every reading still on its way, as when the installation's
    /// session ends or a pairing is replaced.
    public func invalidate() {
        failed(.accessRemoved, of: .list)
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
        let target = Target.history(routineId)
        let asked = begin(target)
        readings[routineId] = .loading
        let path = "/api/v1/routines/\(ConversationFlow.component(routineId))/runs?limit=\(Self.historyLimit)"
        do {
            let page = try JSONDecoder().decode(RoutineRunPage.self, from: try await get(path))
            guard stands(asked) else { return }
            historySnapshots[routineId] = asked.number
            histories[routineId] = History(
                runs: page.items, stall: page.stall, hold: page.hold, failures: page.failures, doneMeans: page.doneMeans
            )
            readings[routineId] = .ready
        } catch {
            guard stands(asked) else { return }
            failed(InstallationProblem.of(error), of: target)
        }
    }

    // MARK: - Inside

    private func begin(_ of: Target) -> Asking {
        clock += 1
        latest[of] = clock
        return Asking(of: of, number: clock, revoked: revoked)
    }

    /// Whether a reading still stands: it is the one asked for last of its thing, and the device's
    /// access was not removed while it was on its way.
    private func stands(_ asking: Asking) -> Bool {
        asking.revoked == revoked && latest[asking.of] == asking.number
    }

    private func failed(_ problem: InstallationProblem, of target: Target) {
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
            changing = nil
            changeProblems = [:]
            routines = []
            historySnapshots = [:]
            histories = [:]
            readings = [:]
            lastProblem = nil
            phase = .failed(problem)
            return
        }
        guard gone else {
            switch target {
            case .list:
                lastProblem = problem
                phase = .failed(problem)
            case .history(let id):
                readings[id] = .failed(problem)
            }
            return
        }
        switch target {
        case .list:
            routines = []
            lastProblem = nil
            phase = .none
        case .history(let id):
            histories[id] = nil
            readings[id] = AutomationsFlow.Reading.none
        }
    }

    private func get(_ path: String) async throws -> Data {
        let transport = try await transportProvider()
        let response = try await transport.send(TransportRequest(method: "GET", path: path, headers: ["accept": "application/json"]))
        if let problem = InstallationProblem.check(response) { throw problem }
        return response.body
    }
}
