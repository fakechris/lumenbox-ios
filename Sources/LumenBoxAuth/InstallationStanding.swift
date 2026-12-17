import Foundation
import LumenBoxRelay
import LumenBoxStorage

/// How an installation on this phone stands, as 我 says it (`INV-2701`): one standing for each way
/// it can be reached or not, and the app has a sentence for each that says what to do next — never
/// that a connection failed, which says neither what went wrong nor what to do about it.
public enum InstallationStanding: Equatable, Sendable {
    /// What is reached.
    public enum Path: Equatable, Sendable {
        /// A personal Mac, on its own network.
        case ownNetwork
        /// A personal Mac, through the relay.
        case relay
        /// An organisation's server.
        case server

        /// Its name, for a diagnostics bundle (`DiagnosticsBundle`).
        public var name: String {
            switch self {
            case .ownNetwork: "ownNetwork"
            case .relay: "relay"
            case .server: "server"
            }
        }
    }

    /// Reached now.
    case connected(Path)
    /// A personal Mac paired and out of reach for the moment: asked for again from here on.
    case reconnecting(lastSeenAt: String?)
    /// The Mac said it is going to sleep (`docs/110 §3.3`).
    case asleep(lastSeenAt: String)
    /// The credential is gone or no longer taken: sign in again.
    case signInExpired
    /// Nothing answered: the phone's network, or the server.
    case unreachable

    /// A personal Mac's, from what its flow says. Nil while none is paired.
    public static func of(_ phase: PersonalMacFlow.Phase) -> InstallationStanding? {
        switch phase {
        case .online(let path): .connected(path == .direct ? .ownNetwork : .relay)
        case .reconnecting(let lastSeenAt): .reconnecting(lastSeenAt: lastSeenAt)
        case .sleeping(let lastSeenAt, _): .asleep(lastSeenAt: lastSeenAt)
        case .scanning, .confirming, .pairing: nil
        }
    }

    /// An organisation's, from what a request of its `/api/v1` ended in: nothing thrown is
    /// reached, nothing that reached anything is the network's, and a credential no longer taken
    /// is the sign-in's. A refusal the server gave is an answer all the same: it is reached.
    public static func of(_ error: (any Error)?) -> InstallationStanding {
        guard let error else { return .connected(.server) }
        switch InstallationProblem.of(error) {
        case .offline: return .unreachable
        case .notSignedIn, .accessRemoved: return .signInExpired
        default: return .connected(.server)
        }
    }

    @MainActor
    public static func refreshOrganisations(
        _ installations: [InstallationConnection],
        read: @escaping @MainActor @Sendable (InstallationConnection) async -> InstallationStanding,
        publish: (InstallationConnection, InstallationStanding) -> Void
    ) async {
        await withTaskGroup(of: (InstallationConnection, InstallationStanding).self) { group in
            for installation in installations where installation.kind == .organisation {
                group.addTask { await (installation, read(installation)) }
            }
            for await (installation, standing) in group where !Task.isCancelled {
                publish(installation, standing)
            }
        }
    }

    /// Whether something can be asked of the installation now.
    public var isReachable: Bool {
        switch self {
        case .connected: true
        case .reconnecting, .asleep, .signInExpired, .unreachable: false
        }
    }

    /// Its name, for a diagnostics bundle (`DiagnosticsBundle`): the standing, and nothing of the
    /// installation.
    public var name: String {
        switch self {
        case .connected(let path): "connected." + path.name
        case .reconnecting: "reconnecting"
        case .asleep: "asleep"
        case .signInExpired: "signInExpired"
        case .unreachable: "unreachable"
        }
    }
}
