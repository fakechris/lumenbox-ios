/// `PairingCodeDescription` in the contract (1.36): what a scanned code is, before anything is spent.
/// An organisation's server answers it at `POST /auth/pair/describe`; a personal Mac answers the same
/// fields inside the pairing channel (`docs/110 §3.2.1`).
///
/// Only a code that works (`ready`) names anything. One that is over carries its status alone.
public struct PairingCodeDescription: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable, Equatable {
        case ready
        case expired
        case used
        case unknown
    }

    public struct Account: Codable, Sendable, Equatable {
        public let name: String

        public init(name: String) {
            self.name = name
        }
    }

    public let status: OpenEnum<Status>
    public let installation: ServerInstallationDescriptor?
    /// Whose account the code signs in to.
    public let account: Account?
    /// Whole seconds the code still works, as the server counted them when it answered. This is what
    /// a phone counts down: its own clock may be wrong.
    public let expiresInSeconds: Int?
    public let expiresAt: String?

    public init(
        status: OpenEnum<Status>,
        installation: ServerInstallationDescriptor? = nil,
        account: Account? = nil,
        expiresInSeconds: Int? = nil,
        expiresAt: String? = nil
    ) {
        self.status = status
        self.installation = installation
        self.account = account
        self.expiresInSeconds = expiresInSeconds
        self.expiresAt = expiresAt
    }
}

/// `POST /auth/pair/describe`.
public struct PairingCodeDescriptionRequest: Codable, Sendable, Equatable {
    public let code: String

    public init(code: String) {
        self.code = code
    }
}
