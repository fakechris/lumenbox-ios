import Foundation
import LumenBoxStorage

/// A sign-in that waits for an Admin to let its person in (`docs/106 §8.1`, client API 1.37): what
/// the server gave this phone to ask with, kept so the wait outlives the app being closed. It lets
/// nobody in by itself; whether the person was let in is the server's to say, each time it is asked.
public struct JoinWait: Codable, Equatable, Sendable {
    public let origin: URL
    /// The organisation's name, as its server gave it or its address says it.
    public let name: String
    /// The server's words for the person.
    public let message: String
    let token: String
    /// How long to leave between two questions while the waiting page is open.
    let seconds: Int

    public init(origin: URL, name: String, message: String, token: String, seconds: Int) {
        self.origin = origin
        self.name = name
        self.message = message
        self.token = token
        self.seconds = min(max(seconds, 1), 3600)
    }

    /// The account it becomes once its person is let in.
    public var installationId: String { OrganisationInstallation.identity(of: origin) }
}

/// Keeps the one wait there is on this phone — the last one asked for — where its tokens are.
public struct JoinWaitStore: Sendable {
    private static let namespace = "join-wait"
    private static let key = "current"
    private let keychain: any KeychainStoreProtocol

    public init(keychain: any KeychainStoreProtocol) { self.keychain = keychain }

    public func load() -> JoinWait? {
        guard let data = try? keychain.read(namespace: Self.namespace, key: Self.key), !data.isEmpty else { return nil }
        return try? JSONDecoder().decode(JoinWait.self, from: data)
    }

    /// Not kept, it still waits until the app is closed.
    public func save(_ wait: JoinWait) {
        guard let data = try? JSONEncoder().encode(wait) else { return }
        try? keychain.write(namespace: Self.namespace, key: Self.key, data: data)
    }

    /// `wait` is over; another one asked for since stays.
    public func clear(_ wait: JoinWait) {
        guard load() == wait else { return }
        try? keychain.remove(namespace: Self.namespace, key: Self.key)
    }

    /// The person is in, or asks again, at this server: a wait for it is over.
    func clear(installationId: String) {
        if let wait = load(), wait.installationId == installationId { clear(wait) }
    }
}
