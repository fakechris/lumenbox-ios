import Foundation
import LumenBoxContract
import LumenBoxHealth

extension JourneyResult {
    static func failure(_ error: Error) -> Self {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return .cancelled }
        if (error as? URLError)?.code == .timedOut { return .timeout }
        if error is OrganisationDiscoveryError || error is SignInCallbackError { return .invalid }
        switch InstallationProblem.of(error) {
        case .offline: return .network
        case .accessRemoved, .notSignedIn, .stepUpRejected, .refused(_, _, 401), .refused(_, _, 403): return .auth
        case .refused(_, _, 408), .refused(_, _, 504): return .timeout
        case .refused(_, _, 400), .wordsMissing: return .invalid
        case .refused(_, _, 404), .refused(_, _, 500...599): return .unavailable
        default: return .other
        }
    }
}

/// Message and conversation identifiers are used for matching only in memory.
struct FirstReply {
    let id: UUID
    let sent: MessageSent
    let store: Journeys
    private(set) var sawQuestion = false

    mutating func read(_ messages: [Message]) -> JourneyResult? {
        var matched = false
        for message in messages where message.conversationId == sent.conversationId {
            switch message.kind {
            case .known(.person):
                if message.id == sent.messageId || message.sentIds?.contains(sent.messageId) == true {
                    matched = true
                    sawQuestion = true
                } else if matched {
                    return .abandoned
                }
            case .known(.agent) where matched && message.aside != true:
                if message.text?.isEmpty == false || message.files?.isEmpty == false { return .success }
            default: break
            }
        }
        return nil
    }
}
