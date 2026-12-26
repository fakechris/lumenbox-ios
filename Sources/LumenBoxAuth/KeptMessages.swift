import Foundation
import LumenBoxContract
import LumenBoxStorage

/// What the person sent from a conversation that is not settled yet — the server has not taken
/// it, or refused it for good — as this phone keeps it (`INV-2993`).
///
/// The installation's queue (`ConnectionOfflineStore`) says what is still to be sent, under the
/// key it was made with. This says what the queue's row cannot: the files as the server described
/// them, to show by name and to know when the server has let them go; and, once the server refused
/// the message for good, the refusal, with the words — which stay the person's to take back or to
/// let go of. Kept sealed in the installation's own store by the message's `clientMessageId`, so
/// it is found again where it was sent after a relaunch, under no other conversation, and goes
/// with the installation when that is wiped.
struct KeptMessage: Codable, Equatable {
    /// The server's refusal for good, as it gave it.
    struct Refusal: Codable, Equatable {
        let code: String
        let message: String
        let status: Int

        /// Only the server's own refusal keeps a message for good: the one `InstallationProblem.check`
        /// read from its answer — the server's `step-up-invalid` included, as the key having changed.
        init(_ problem: InstallationProblem) {
            switch problem {
            case .refused(let code, let message, let status):
                self.code = code
                self.message = message
                self.status = status
            case .stepUpRejected:
                code = "step-up-invalid"
                message = ""
                status = 403
            default:
                preconditionFailure("a message is kept as refused only by the server's own refusal")
            }
        }

        /// As the app was given it: the server's `step-up-invalid` as the key having changed.
        var problem: InstallationProblem {
            code == "step-up-invalid" ? .stepUpRejected : .refused(code: code, message: message, status: status)
        }
    }

    let conversationId: String
    let text: String
    let files: [Upload]
    /// When the person sent it.
    let atEpochMillis: Int64
    /// Once the server refused it for good. From then on it is not in the queue.
    var refusal: Refusal?
    /// Set before the first POST. Nil on records from older clients.
    var attemptedAt: Date?
}

/// Where `KeptMessage`s are: sealed rows of the installation's own store, one by `clientMessageId`.
enum KeptMessages {
    static let table = "keptMessages"

    /// Throws when it could not be written down: a caller that goes on to do what would leave
    /// the message nowhere must know (`ConversationFlow.refuse`).
    static func keep(_ message: KeptMessage, clientMessageId: String, in offline: ConnectionOfflineStore) throws {
        try offline.put(message, table: table, key: clientMessageId)
    }

    /// What is kept for a message: nothing, when nothing is or when it cannot be read.
    static func kept(clientMessageId: String, in offline: ConnectionOfflineStore) -> KeptMessage? {
        try? offline.value(KeptMessage.self, table: table, key: clientMessageId)
    }

    /// All that is kept, by the message it is kept for. One that cannot be read is not among them.
    static func all(in offline: ConnectionOfflineStore) -> [(id: String, message: KeptMessage)] {
        ((try? offline.rowKeys(table: table)) ?? []).compactMap { id in
            (try? offline.value(KeptMessage.self, table: table, key: id)).map { (id, $0) }
        }
    }

    /// Throws when it would not go. One that is not there is let go of.
    static func letGo(clientMessageId: String, in offline: ConnectionOfflineStore) throws {
        try offline.deleteRow(table: table, key: clientMessageId)
    }
}
