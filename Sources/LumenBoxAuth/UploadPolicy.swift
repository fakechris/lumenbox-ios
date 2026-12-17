import Foundation

/// What the server takes as an upload (`POST /uploads`): an image of at most 10 MB, a voice note or
/// another file of at most 20 MB, its bytes checked for an image (`INV-2666`). Over it, the file is
/// refused here, asked of no server.
public enum UploadPolicy {
    public enum Kind: Equatable, Sendable {
        case image
        case voiceNote
        case file
    }

    /// The contract's limits, in bytes.
    public static let imageLimit = 10 * 1024 * 1024
    public static let otherLimit = 20 * 1024 * 1024

    /// By the type's first part: `image/…`, `audio/…`, anything else.
    public static func kind(ofMIME mimeType: String) -> Kind {
        let type = mimeType.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first?
            .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if type.hasPrefix("image/") { return .image }
        if type.hasPrefix("audio/") { return .voiceNote }
        return .file
    }

    public static func limit(for kind: Kind) -> Int {
        kind == .image ? imageLimit : otherLimit
    }

    /// `nil` when the bytes may be sent; else why not, as the server would say it.
    public static func refusal(bytes: Int, mimeType: String) -> UploadRefused.Reason? {
        let kind = kind(ofMIME: mimeType)
        let limit = limit(for: kind)
        guard bytes > limit else { return nil }
        return .tooLarge(kind: kind, limitBytes: limit)
    }

    public static func canRetry(_ error: any Error) -> Bool {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return false }
        if let refused = error as? UploadRefused { return refused.reason == .boxNotRunning }
        switch InstallationProblem.of(error) {
        case .offline: return true
        case .refused(_, _, let status): return status == 408 || status == 429 || (500..<600).contains(status)
        default: return false
        }
    }

    public static func retry(_ upload: ConversationUpload, after error: any Error) -> ConversationUpload? {
        guard canRetry(error) else { return nil }
        // A server refusal is replayed under the old key. If no answer came back, keep the key
        // in case the first request was accepted and only its response was lost.
        if error is UploadRefused { return upload.withNewRequestKey() }
        if let problem = error as? InstallationProblem, case .refused = problem {
            return upload.withNewRequestKey()
        }
        return upload
    }
}

public struct ConversationUpload: Identifiable, Sendable {
    public let id = "up_\(UUID().uuidString.lowercased())"
    public let data: Data
    public let name: String
    public let mimeType: String
    public private(set) var requestKey: String

    public init(data: Data, name: String, mimeType: String) {
        self.data = data
        self.name = name
        self.mimeType = mimeType
        self.requestKey = id
    }

    fileprivate func withNewRequestKey() -> Self {
        var copy = self
        copy.requestKey = "up_\(UUID().uuidString.lowercased())"
        return copy
    }
}

/// Why an upload did not go through, in the server's own terms — `upload-too-large`,
/// `upload-type-refused`, `box-not-running` — for the screen to word by kind (`INV-2666`). Any
/// other refusal is the `InstallationProblem` it always was.
public struct UploadRefused: Error, Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        case tooLarge(kind: UploadPolicy.Kind, limitBytes: Int)
        case typeRefused
        case boxNotRunning
    }

    public let reason: Reason

    public init(reason: Reason) {
        self.reason = reason
    }

    /// The refusal an answer carries, by the server's code; `nil` when it is none of these three.
    public static func of(_ problem: InstallationProblem, mimeType: String) -> UploadRefused? {
        guard case .refused(let code, _, _) = problem else { return nil }
        switch code {
        case "upload-too-large":
            let kind = UploadPolicy.kind(ofMIME: mimeType)
            return UploadRefused(reason: .tooLarge(kind: kind, limitBytes: UploadPolicy.limit(for: kind)))
        case "upload-type-refused":
            return UploadRefused(reason: .typeRefused)
        case "box-not-running":
            return UploadRefused(reason: .boxNotRunning)
        default:
            return nil
        }
    }
}
