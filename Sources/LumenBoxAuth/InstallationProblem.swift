import Foundation
import LumenBoxContract
import LumenBoxTransport

/// Why a read or an answer on an installation's `/api/v1` did not go through. What each says to the
/// person is the app's to say (`App/Localization.swift`).
public enum InstallationProblem: Error, Equatable, Sendable {
    /// Nothing could be reached. An answer that is not a secret is kept, to go with the next load.
    case offline
    case accessRemoved
    /// The server's refusal, by its code; `status` is the HTTP status it came with.
    case refused(code: String, message: String, status: Int)
    /// No device id to sign with: sign in again.
    case notSignedIn
    /// This phone holds no step-up key, so what needs one cannot be answered from here.
    case stepUpUnavailable
    /// The person dismissed the prompt; nothing was queued or sent.
    case stepUpCancelled
    /// The phone has no screen lock, and the organisation's policy asks for one.
    case screenLockRequired(hint: String)
    /// The biometry set changed since the key was made: signing in again registers a new key.
    case keyChanged
    /// The server refused the step-up proof (`step-up-invalid`): signing in again registers the
    /// key this phone holds.
    case stepUpRejected
    /// The explicit challenge's digits were not the challenge's.
    case challengeMismatch
    /// The words the answer needs are missing.
    case wordsMissing
    /// What was asked of this item is not among the things that may be done with it here.
    case notAllowedHere
    /// Another answer is still on its way; this one was not made.
    case busy
    /// The conversation may not be written in by this credential (`chat:write`).
    case notWritable
    case unexpected
}

public extension InstallationProblem {
    /// `nil` for an answer the server gave; the refusal for any other status, with its envelope read
    /// when the body is one: `access-removed` as itself, and `step-up-invalid` as the key having
    /// changed since the sign-in.
    static func check(_ response: TransportResponse) -> InstallationProblem? {
        if (200..<300).contains(response.statusCode) { return nil }
        let envelope = try? JSONDecoder().decode(ApiErrorEnvelope.self, from: response.body)
        if response.statusCode == 401, envelope?.isAccessRemoved == true { return .accessRemoved }
        if envelope?.code == "step-up-invalid" { return .stepUpRejected }
        return .refused(
            code: envelope?.code ?? "http-\(response.statusCode)",
            message: envelope?.error ?? "",
            status: response.statusCode
        )
    }

    /// Why a request did not go through, from what the way threw rather than from an answer: the
    /// device's access removed (which the authenticated transports throw once the installation is
    /// wiped), a stream's refusal, an answer that could not be understood, or nothing to reach.
    static func of(_ error: any Error) -> InstallationProblem {
        switch error {
        case let problem as InstallationProblem:
            return problem
        case let envelope as ApiErrorEnvelope:
            if envelope.isAccessRemoved { return .accessRemoved }
            return .refused(code: envelope.code, message: envelope.error, status: 401)
        case let sessionError as DeviceSessionError:
            switch sessionError {
            case .accessRemoved:
                return .accessRemoved
            case .signInRequired:
                return .notSignedIn
            case .temporarilyUnavailable(let status, let code, let message):
                return .refused(code: code, message: message, status: status)
            case .refused(let code, let message):
                if code == "step-up-invalid" { return .stepUpRejected }
                return .refused(code: code, message: message, status: 403)
            case .pairingOfferForAnotherServer, .unexpectedResponse:
                return .unexpected
            }
        case let refusal as StreamRefusal:
            return check(TransportResponse(statusCode: refusal.status, body: Data(refusal.body.utf8))) ?? .unexpected
        case PersonalRelaySession.SessionError.streamRefused(let status, let code):
            if code == "step-up-invalid" { return .stepUpRejected }
            return .refused(code: code ?? "http-\(status)", message: "", status: status)
        case is DecodingError:
            return .unexpected
        default:
            return .offline
        }
    }

    /// Whether the server will refuse it again later too: a refusal or a device gone, as against a
    /// server that failed or a line that dropped.
    static func isFinal(_ problem: InstallationProblem) -> Bool {
        switch problem {
        // Timeout, too early and rate limiting all permit replay under the original key.
        case .refused(_, _, let status): (400..<500).contains(status) && ![408, 425, 429].contains(status)
        case .accessRemoved, .keyChanged, .stepUpRejected: true
        default: false
        }
    }

    /// Whether signing in to the installation again is the way out (`INV-2699`).
    var needsSignInAgain: Bool {
        switch self {
        case .notSignedIn, .accessRemoved, .keyChanged, .stepUpRejected, .stepUpUnavailable: true
        case .refused(_, _, let status): status == 401
        default: false
        }
    }

    /// Whether the item itself expired or vanished on the server (`404 api-not-found`, `410`, or
    /// an expired code that is not a credential expiry, `INV-2699`).
    var isExpiredOrGone: Bool {
        guard !needsSignInAgain else { return false }
        switch self {
        case .refused("api-not-found", _, 404): return true
        case .refused(_, _, 410): return true
        case .refused(let code, _, _): return code.lowercased().contains("expired")
        default: return false
        }
    }
}
