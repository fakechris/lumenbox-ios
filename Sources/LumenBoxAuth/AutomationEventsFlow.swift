import Foundation
import LumenBoxContract
import LumenBoxTransport

/// What came for one automation, as the event ledger keeps it (`GET /event-ledger`, `INV-2996`):
/// newest first, a page at a time. The ledger is its agent's, and names no routine to read: the
/// automation's own events are told from the rest by the routine each came for.
@MainActor
@Observable
public final class AutomationEventsFlow {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case ready
        /// Nothing to show, and nothing the matter: a server without the ledger.
        case none
        case failed(InstallationProblem)
    }

    public static let pageLimit = 50
    /// How many pages of its agent's ledger one ask reads at most to find the automation's events:
    /// among a chatty agent's, they may be far apart.
    public static let pagesPerAsk = 5

    public let agentId: String
    public let routineId: String
    public private(set) var phase: Phase = .idle
    public private(set) var events: [LedgerEvent] = []
    /// Where the ledger goes on, when it does.
    public private(set) var nextCursor: String?
    public private(set) var lastProblem: InstallationProblem?
    /// Whether a page is on its way.
    public private(set) var loadingMore = false

    private var firstPath: String {
        "/api/v1/event-ledger?agentId=\(ConversationFlow.query(agentId))&limit=\(Self.pageLimit)"
    }

    /// The cursors this reading from the start has already read behind: one named again by the page
    /// behind it would be read for ever.
    private var followed: Set<String> = []
    /// Counts the readings from the start; the one whose number it is stands.
    private var readings = 0
    private let transportProvider: @Sendable () async throws -> any APITransport

    public init(agentId: String, routineId: String, transportProvider: @escaping @Sendable () async throws -> any APITransport) {
        self.agentId = agentId
        self.routineId = routineId
        self.transportProvider = transportProvider
    }

    /// The first of the automation's events, newest first. They replace what was read, and the
    /// cursors followed are forgotten. A 404 leaves nothing to show, and nothing the matter.
    public func load() async {
        readings += 1
        let asked = readings
        phase = .loading
        do {
            let found = try await find(from: nil, read: [])
            // Read from the start again while this one was on its way: it is of the reading before.
            guard asked == readings else { return }
            events = found.events
            nextCursor = found.goesOn
            followed = Set(found.behind)
            lastProblem = found.again ? .unexpected : nil
            phase = .ready
        } catch {
            guard asked == readings else { return }
            failed(InstallationProblem.of(error))
        }
    }

    /// Reads from the start again.
    public func reload() async {
        await load()
    }

    /// Clears everything read and drops every reading still on its way, as when the installation's
    /// session ends or a pairing is replaced.
    public func invalidate() {
        readings += 1
        failed(.accessRemoved)
    }

    /// The automation's events behind the last one, appended; it asks for nothing when the ledger
    /// does not go on. What was read stays as it is when a page does not come.
    public func loadMore() async {
        guard case .ready = phase, let cursor = nextCursor, !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        let asked = readings
        do {
            let found = try await find(from: cursor, read: followed)
            // Read from the start while this page was on its way: the list is not what it was of.
            guard asked == readings else { return }
            var known = Set(events.map(\.id))
            events += found.events.filter { known.insert($0.id).inserted }
            followed.formUnion(found.behind)
            nextCursor = found.goesOn
            lastProblem = found.again ? .unexpected : nil
        } catch {
            guard asked == readings else { return }
            let problem = InstallationProblem.of(error)
            switch problem {
            case .accessRemoved, .refused(_, _, 404):
                failed(problem)
            default:
                lastProblem = problem
                // The ledger moved on past where the cursor stopped: asking behind it again is asked
                // nothing. What was read stands, and reading from the start is the way on.
                if case .refused("api-cursor-invalid", _, _) = problem { nextCursor = nil }
            }
        }
    }

    // MARK: - Inside

    /// What one ask found: the automation's events, the cursors read behind to find them, and
    /// where the ledger goes on — nowhere once it ends, or once a cursor names a page read already.
    private struct Found {
        var events: [LedgerEvent] = []
        var behind: [String] = []
        var goesOn: String?
        /// A cursor named again by the page behind it: the ledger goes on, but not to anywhere new.
        var again = false
    }

    /// Whether an event came for this automation. The ledger names the routine it came for by its
    /// slug; the list names it so too in the installation's own box, and `slug@boxId` in any other.
    private func cameForIt(_ event: LedgerEvent) -> Bool {
        guard let named = event.routineId, !named.isEmpty else { return false }
        return routineId == named || routineId.hasPrefix(named + "@")
    }

    /// Reads the ledger from behind a cursor until the automation's events are found, it ends, a
    /// cursor names a page read already (`read`, or one read behind in this ask), or `pagesPerAsk`
    /// pages were read.
    private func find(from cursor: String?, read already: Set<String>) async throws -> Found {
        var found = Found()
        var behind = cursor
        for _ in 0..<Self.pagesPerAsk {
            let page = try await read(after: behind)
            if let behind { found.behind.append(behind) }
            found.events += page.items.filter { cameForIt($0) }
            let next = page.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
            if let next {
                if already.contains(next) || found.behind.contains(next) {
                    found.again = true
                    behind = nil
                } else {
                    behind = next
                }
            } else {
                behind = nil
            }
            // What was asked for is in hand; or there is nowhere further to read.
            if !found.events.isEmpty || behind == nil { break }
        }
        found.goesOn = behind
        return found
    }

    private func read(after cursor: String?) async throws -> EventPage {
        let transport = try await transportProvider()
        var path = firstPath
        if let cursor { path += "&cursor=\(ConversationFlow.query(cursor))" }
        let response = try await transport.send(TransportRequest(method: "GET", path: path, headers: ["accept": "application/json"]))
        if let problem = InstallationProblem.check(response) { throw problem }
        return try JSONDecoder().decode(EventPage.self, from: response.body)
    }

    private func failed(_ problem: InstallationProblem) {
        // By the status alone, a 404 — the server's own or, from a server from before the envelope,
        // a bare one — says the ledger is not there: nothing to show, and nothing the matter. The
        // device's access removed takes what was read along, as nothing the person may see now.
        switch problem {
        case .accessRemoved, .refused(_, _, 404):
            events = []
            nextCursor = nil
            followed = []
            lastProblem = nil
            phase = problem == .accessRemoved ? .failed(problem) : .none
        default:
            lastProblem = problem
            phase = .failed(problem)
        }
    }
}
