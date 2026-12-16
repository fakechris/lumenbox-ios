import Foundation
import LumenBoxContract
import LumenBoxRelay
import LumenBoxTransport
import Observation

/// Loads the installation's `/api/v1/agents` pages and maps them into `ReadOnlyDesktopAgent` entries
/// for `ReadOnlyDesktopViewerScreen` (`INV-2614`).
@MainActor
@Observable
public final class ReadOnlyDesktopAgentsFlow {
    public enum Phase: Equatable, Sendable {
        case idle
        case loading
        case ready
        case failed(Problem)
    }

    /// What prevented reading the installation's agents. The app turns each case into localised copy.
    public enum Problem: Equatable, Sendable {
        case accessRemoved
        case notSignedIn
        case disconnected
        case refused(code: String, message: String)
        case offline
        case unexpected
    }

    public private(set) var phase: Phase = .idle
    public private(set) var isLoading = false
    public private(set) var agents: [ReadOnlyDesktopAgent] = []
    public var desktopAgents: [ReadOnlyDesktopAgent] { agents.filter(\.hasDesktop) }
    public let client: ReadOnlyDesktopClient

    /// The desktop clipboard over the same way in as the rest of the installation (`INV-2668`).
    public var clipboard: DesktopClipboardClient {
        DesktopClipboardClient(transportProvider: transportProvider)
    }

    private let transportProvider: @Sendable () async throws -> any APITransport
    /// What the host knows of its own errors; the viewer asks it too before asking a dropped
    /// watch again (`ReadOnlyDesktopViewerModel.mayAskAgain`).
    public let classifyError: @Sendable (Error) -> Problem?
    private let pageLimit: Int
    private let maxPages: Int
    private var generation = 0

    public init(
        client: ReadOnlyDesktopClient,
        transportProvider: @escaping @Sendable () async throws -> any APITransport,
        classifyError: @escaping @Sendable (Error) -> Problem? = { _ in nil },
        pageLimit: Int = 100,
        maxPages: Int = 100
    ) {
        self.client = client
        self.transportProvider = transportProvider
        self.classifyError = classifyError
        self.pageLimit = max(1, min(pageLimit, 100))
        self.maxPages = max(1, maxPages)
    }

    /// Reads `/api/v1/agents` across its cursor pages so every agent with a desktop is listed.
    public func load() async {
        generation &+= 1
        let current = generation
        let hadLoaded = phase == .ready
        isLoading = true
        defer {
            if current == generation {
                isLoading = false
            }
        }
        if !hadLoaded {
            phase = .loading
        }
        do {
            let transport = try await transportProvider()
            var loaded: [ReadOnlyDesktopAgent] = []
            var seenAgentIDs = Set<String>()
            var seenCursors = Set<String>()
            var cursor: String?
            var pagesRead = 0
            var truncated = false

            while true {
                try Task.checkCancellation()
                let path = Self.agentsPath(limit: pageLimit, cursor: cursor)
                let response = try await transport.send(TransportRequest(method: "GET", path: path))
                guard current == generation else { return }
                guard (200..<300).contains(response.statusCode) else {
                    let problem = Self.problem(fromHTTPResponse: response)
                    if problem == .accessRemoved {
                        agents = []
                    }
                    phase = .failed(problem)
                    return
                }
                let page = try JSONDecoder().decode(AgentPage.self, from: response.body)
                for agent in page.items where seenAgentIDs.insert(agent.id).inserted {
                    loaded.append(
                        ReadOnlyDesktopAgent(
                            id: agent.id,
                            name: agent.name,
                            hasDesktop: agent.hasDesktop == true
                        )
                    )
                }
                pagesRead += 1
                guard let next = page.nextCursor, !next.isEmpty, seenCursors.insert(next).inserted else {
                    break
                }
                if pagesRead >= maxPages {
                    truncated = true
                    break
                }
                cursor = next
            }

            guard current == generation else { return }
            if truncated {
                phase = .failed(.unexpected)
                return
            }
            agents = loaded
            phase = .ready
        } catch is CancellationError {
            guard current == generation else { return }
            if phase == .loading {
                phase = hadLoaded ? .ready : .idle
            }
        } catch {
            guard current == generation else { return }
            let problem = Self.classify(error, custom: classifyError)
            if problem == .accessRemoved {
                agents = []
            }
            phase = .failed(problem)
        }
    }

    private static let queryValueAllowed = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"
    )

    static func agentsPath(limit: Int, cursor: String?) -> String {
        guard let cursor, !cursor.isEmpty else {
            return "/api/v1/agents?limit=\(limit)"
        }
        let encoded = cursor.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? cursor
        return "/api/v1/agents?limit=\(limit)&cursor=\(encoded)"
    }

    private static func problem(fromHTTPResponse response: TransportResponse) -> Problem {
        if let envelope = try? JSONDecoder().decode(ApiErrorEnvelope.self, from: response.body) {
            if envelope.isAccessRemoved { return .accessRemoved }
            if response.statusCode == 401 { return .notSignedIn }
            return .refused(code: envelope.code, message: envelope.error)
        }
        if response.statusCode == 401 { return .notSignedIn }
        return .unexpected
    }

    private static func classify(_ error: Error, custom: @Sendable (Error) -> Problem?) -> Problem {
        if let mapped = custom(error) {
            return mapped
        }
        if let envelope = error as? ApiErrorEnvelope {
            return envelope.isAccessRemoved ? .accessRemoved : .refused(code: envelope.code, message: envelope.error)
        }
        if error is RelayMuxError {
            return .disconnected
        }
        if error is URLError {
            return .offline
        }
        return .unexpected
    }
}
