import Foundation

/// What a share is to reach: the agent's own (`main`) conversation, or one the person picked.
public enum ShareTarget: Codable, Sendable, Hashable {
    case agent(id: String, name: String)
    case conversation(id: String, title: String)

    /// What the person picked, by name.
    public var name: String {
        switch self {
        case .agent(_, let name), .conversation(_, let name): name
        }
    }
}

/// One file handed over with a share, as it waits in the share's directory.
public struct ShareFile: Codable, Sendable, Equatable, Hashable {
    /// What the upload is called.
    public let name: String
    public let mimeType: String
    public let byteCount: Int
    /// The file's name in the share's directory: which item it came as, among all of the share's
    /// items, kept or not.
    public let slot: Int

    public init(name: String, mimeType: String, byteCount: Int, slot: Int) {
        self.name = name
        self.mimeType = mimeType
        self.byteCount = byteCount
        self.slot = slot
    }
}

/// What was left out of a share, or cut off it, said one item at a time so the rest still goes.
public enum ShareNotice: Codable, Sendable, Hashable {
    /// Over what one file may hold.
    case tooLarge(item: String)
    /// Over what one image may hold.
    case tooLargeImage(item: String)
    /// Past what one message may carry.
    case tooMany(item: String)
    /// The other app could not give it.
    case unreadable(item: String)
    /// Nothing in it.
    case empty(item: String)
    /// The share sheet was too short of memory to read it.
    case lowMemory(item: String)
    /// The person's words, past what a message may hold.
    case cutWords
    /// The other app's text, past what may go with them.
    case cutText
    case cutTitle
    case cutAddress
    case cutApp
}

/// What the other app handed over, as words: where it came from, a page's title and address, and
/// the text. Which of the contract's fields it goes in is decided when it is sent
/// (`ShareComposition`).
public struct ShareMaterial: Codable, Sendable, Equatable {
    public var sourceApp: String?
    public var title: String?
    public var url: String?
    public var text: String?

    public init(sourceApp: String? = nil, title: String? = nil, url: String? = nil, text: String? = nil) {
        self.sourceApp = sourceApp
        self.title = title
        self.url = url
        self.text = text
    }

    public var isEmpty: Bool { title == nil && url == nil && text == nil }
}

/// The opening an agent's conversation was asked for by, word for word. Written down before it is
/// asked for, so that a later try asks for it again as it was — and the server answers with the
/// conversation it made — rather than choosing again what to ask (`ShareOutboxFlow`).
public struct ShareOpening: Codable, Sendable, Equatable {
    public let text: String

    public init(text: String) {
        self.text = text
    }
}

/// A share as it waits: put in by the share sheet, sent by the app (`INV-3048`).
public struct ShareRecord: Codable, Sendable, Equatable {
    public let id: String
    public let target: ShareTarget
    /// The person's words: a note, or a quick phrase.
    public let words: String
    public let material: ShareMaterial
    public let files: [ShareFile]
    public let notices: [ShareNotice]
    /// The opening message's own id, kept across tries: the server is asked once
    /// (`StartConversation.clientMessageId`, and its `Idempotency-Key`).
    public let clientMessageId: String
    /// The id of the message the files go as when they follow an opening rather than go with it.
    public let fileMessageId: String
    /// The session of the installation the share was put in. One put in under another session —
    /// the person signed in again, or someone else did on this phone (`INV-2994`) — is not sent.
    public let sessionID: UUID?
    public let at: Date
    /// Set once it was settled that the words open the agent's conversation and the files follow,
    /// before that opening is asked for.
    public var opening: ShareOpening?
    /// Set once an opening made the conversation the files go to, so a later try does not open
    /// another.
    public var openedConversationId: String?
    /// Set once the server took it; what is left of the share is only to be taken away.
    public var sentAt: Date?
    /// Local diagnostic attempt, unrelated to either message id. Never sent with the share.
    public var journeyID: UUID?

    public init(
        id: String,
        target: ShareTarget,
        words: String,
        material: ShareMaterial,
        files: [ShareFile],
        notices: [ShareNotice],
        clientMessageId: String,
        fileMessageId: String,
        sessionID: UUID?,
        at: Date
    ) {
        self.id = id
        self.target = target
        self.words = words
        self.material = material
        self.files = files
        self.notices = notices
        self.clientMessageId = clientMessageId
        self.fileMessageId = fileMessageId
        self.sessionID = sessionID
        self.at = at
    }
}

public enum ShareQueueError: Error, Equatable, Sendable {
    /// A share id that is not the name of one directory inside the shared one.
    case badShareId(String)
    /// A committed share names a file that is not where it waits.
    case fileMissing(String, slot: Int)
    /// The installation is no longer on this phone, or another session of it stands: nothing more
    /// is staged for it.
    case installationGone
}

/// The shares put in for one installation and not sent yet (`INV-3048`): each a sealed row in the
/// installation's own store, its files in the installation's own directory beside the store, so
/// wiping the installation takes them with it.
///
/// The share sheet is another process, and calls no server: it stages the files as it reads them,
/// one at a time, and writes the record last — a share is waiting only once all of it is there.
/// The app reads what waits, sends it, and takes it away: the files, then the record, so a stop
/// in between leaves a record without its files, never the other way round. What a stop before
/// the record leaves — a share staged and never committed — is swept by the next share.
public final class ShareQueue: @unchecked Sendable {
    public static let table = "shareQueue"
    /// Beside the store, inside the installation's own directory.
    static let directoryName = "shared"

    public let connectionId: String
    private let store: ConnectionOfflineStore
    private let directory: URL

    /// - Parameter store: the installation's store; the shares wait in the directory its database
    ///   is in.
    public init(store: ConnectionOfflineStore) {
        connectionId = store.connectionId
        self.store = store
        directory = store.databaseURL.deletingLastPathComponent().appendingPathComponent(Self.directoryName, isDirectory: true)
    }

    /// Puts a file the sheet read into the share's directory, as the last one put in that slot.
    /// How many bytes it is.
    @discardableResult
    public func stage(_ shareId: String, slot: Int, from url: URL) throws -> Int {
        // A closed store is an installation gone: its directory is not made again for what would be staged.
        guard !store.isClosed else { throw OfflineCacheError.closed }
        let to = try fileURL(shareId, slot: slot)
        try FileManager.default.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: to.path) {
            try FileManager.default.removeItem(at: to)
        }
        // Copied, not moved: the system takes its own copy of the file back once the sheet's reading of it ends.
        try FileManager.default.copyItem(at: url, to: to)
        return try sizeOf(to)
    }

    /// A staged file taken back — one the plan left out — before there is any record of the share.
    public func unstage(_ shareId: String, slot: Int) throws {
        let url = try fileURL(shareId, slot: slot)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    /// Where a staged file waits.
    public func fileURL(_ shareId: String, slot: Int) throws -> URL {
        guard (0..<1_000).contains(slot) else { throw ShareQueueError.badShareId(shareId) }
        return try shareURL(shareId).appendingPathComponent(String(slot))
    }

    /// The share is waiting from here: its record written, once its files all are.
    public func commit(_ record: ShareRecord) throws {
        _ = try shareURL(record.id)
        for file in record.files {
            guard let size = try? sizeOf(fileURL(record.id, slot: file.slot)), size == file.byteCount else {
                throw ShareQueueError.fileMissing(record.id, slot: file.slot)
            }
        }
        try store.put(record, table: Self.table, key: record.id)
    }

    /// A share staged and not committed, taken back.
    public func discard(_ shareId: String) throws {
        try takeFiles(shareId)
    }

    /// What waits, oldest first; a record that cannot be read is stepped over.
    public func pending() throws -> [ShareRecord] {
        try store.rowKeys(table: Self.table)
            .compactMap { try? store.value(ShareRecord.self, table: Self.table, key: $0) }
            .sorted { ($0.at, $0.id) < ($1.at, $1.id) }
    }

    /// What was written of a waiting share since it was put in.
    public func save(_ record: ShareRecord) throws {
        _ = try shareURL(record.id)
        try store.put(record, table: Self.table, key: record.id)
    }

    /// The files, then the record.
    public func remove(_ shareId: String) throws {
        try takeFiles(shareId)
        try store.deleteRow(table: Self.table, key: shareId)
    }

    /// Takes away what a stop left: a share's directory older than `olderThan` with no record
    /// waiting under its name. Only the sheet calls this, before it stages — one being staged now
    /// is new, and is left alone.
    public func sweep(keeping shareIds: [String], olderThan age: TimeInterval) throws {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let keeping = Set(shareIds)
        let before = Date().addingTimeInterval(-age)
        for name in names {
            guard Self.isShareId(name), !keeping.contains(name) else { continue }
            let share = try shareURL(name)
            guard let made = try? share.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  made < before else { continue }
            try? FileManager.default.removeItem(at: share)
        }
    }

    // MARK: - Inside

    private func shareURL(_ shareId: String) throws -> URL {
        guard Self.isShareId(shareId) else { throw ShareQueueError.badShareId(shareId) }
        return directory.appendingPathComponent(shareId, isDirectory: true)
    }

    private func takeFiles(_ shareId: String) throws {
        let share = try shareURL(shareId)
        if FileManager.default.fileExists(atPath: share.path) {
            try FileManager.default.removeItem(at: share)
        }
    }

    private func sizeOf(_ url: URL) throws -> Int {
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
        return size?.intValue ?? 0
    }

    /// Letters, digits, `_` and `-`, up to 64: a name, never a path.
    static func isShareId(_ id: String) -> Bool {
        !(1...64).contains(id.count) ? false : id.utf8.allSatisfy { byte in
            (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || byte == 95 || byte == 45
        }
    }
}
