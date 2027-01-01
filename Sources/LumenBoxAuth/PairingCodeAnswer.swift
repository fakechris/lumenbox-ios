import LumenBoxContract

/// What an organisation's server or a personal Mac said a scanned code is. Every check behind it is
/// the server's; the phone only shows the answer.
public enum PairingCodeAnswer: Sendable, Equatable {
    /// The code works. Each part is nil where the answer did not say it: a server or a Mac from
    /// before codes were described says none of them, and pairs as it always did.
    case works(installation: String?, account: String?, seconds: Int?)
    case expired
    case used
    /// Never one of this server's codes, or one it no longer knows.
    case unknown

    /// A server or a Mac that cannot say what its codes are.
    static let notSaid = PairingCodeAnswer.works(installation: nil, account: nil, seconds: nil)

    init(_ description: PairingCodeDescription) {
        switch description.status {
        case .known(.ready):
            self = .works(
                installation: description.installation?.name,
                account: description.account?.name,
                seconds: description.expiresInSeconds
            )
        case .known(.expired):
            self = .expired
        case .known(.used):
            self = .used
        // A status this app was not built with is a code that does not work.
        case .known(.unknown), .other:
            self = .unknown
        }
    }
}
