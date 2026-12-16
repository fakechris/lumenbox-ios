import Foundation
import LumenBoxContract
import LumenBoxStorage
import LumenBoxTransport
import Observation

/// Why this device was or was not woken (`GET /api/v1/devices/self/push/diagnostics`; `INV-2998`):
/// how the server reads what this device asked for, and what became of its recent wakes, each
/// with the server's reason. A test wake (`POST /api/v1/devices/self/push/test`) goes the way any
/// wake goes and answers what became of it; the log holds it after. Nothing is kept here: the
/// server's log starts again with the server, and so does what is shown.
@MainActor
@Observable
public final class PushDiagnosticsFlow {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case ready
        case failed(InboxFlow.Problem)
    }

    public typealias Problem = InboxFlow.Problem

    public private(set) var phase = Phase.idle
    /// The server's answer as it last gave it: kept while it is asked again.
    public private(set) var diagnostics: PushDiagnostics?
    /// Why the latest reading did not go through, when it did not.
    public private(set) var lastProblem: Problem?
    /// A test wake under way: one at a time.
    public private(set) var testing = false
    /// What became of the latest test wake, as the server answered it.
    public private(set) var lastTest: PushDispatch?
    /// Why the latest test wake did not go through, when it did not.
    public private(set) var testProblem: Problem?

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

    public func load() async {
        generation += 1
        let asked = generation
        lastProblem = nil
        phase = diagnostics == nil ? .loading : .ready
        // Of a sign-in that was replaced: nothing is asked for it (`INV-2994`).
        guard !sessionStore.isReplaced else {
            phase = .failed(.notAllowedHere)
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
            let response = try await transport.send(TransportRequest(
                method: "GET", path: "/api/v1/devices/self/push/diagnostics", headers: ["accept": "application/json"]
            ))
            if let problem = Problem.check(response) { throw problem }
            let read = try JSONDecoder().decode(PushDiagnostics.self, from: response.body)
            guard asked == generation else { return }
            guard !sessionStore.isReplaced else {
                phase = .failed(.notAllowedHere)
                return
            }
            diagnostics = read
            phase = .ready
        } catch let problem as Problem {
            guard asked == generation else { return }
            keepAside(problem)
        } catch {
            // Not reached, or not understood: what was read before stands.
            guard asked == generation else { return }
            keepAside(Problem.of(error))
        }
    }

    /// Wakes this device as a test — the way any wake goes, never held back — and says what became
    /// of it. The log is read again after, where the test is the newest entry. One at a time: a
    /// second ask while one is under way is said to be busy, and asks nothing; a wake that goes
    /// through clears what it said.
    @discardableResult
    public func testWake() async -> PushDispatch? {
        guard !testing else {
            testProblem = .busy
            return nil
        }
        testProblem = nil
        // Of a sign-in that was replaced: nothing is asked for it (`INV-2994`).
        guard !sessionStore.isReplaced else {
            testProblem = .notAllowedHere
            return nil
        }
        testing = true
        defer { testing = false }
        do {
            let transport = try await transportProvider()
            guard !sessionStore.isReplaced else {
                testProblem = .notAllowedHere
                return nil
            }
            // The request carries a key of its own: one press is one wake, however the way retries it.
            let response = try await transport.send(TransportRequest(
                method: "POST", path: "/api/v1/devices/self/push/test", headers: ["accept": "application/json"]
            ))
            if let problem = Problem.check(response) { throw problem }
            let wake = try JSONDecoder().decode(PushDispatch.self, from: response.body)
            guard !sessionStore.isReplaced else {
                testProblem = .notAllowedHere
                return nil
            }
            // It went through: whatever an ask under the way said is not the last try's standing.
            testProblem = nil
            lastTest = wake
            await load()
            return wake
        } catch let problem as Problem {
            testProblem = problem
        } catch {
            testProblem = Problem.of(error)
        }
        return nil
    }

    /// A reading that did not go through: said, and what was read before stands if there is any.
    private func keepAside(_ problem: Problem) {
        lastProblem = problem
        phase = diagnostics == nil ? .failed(problem) : .ready
    }
}
