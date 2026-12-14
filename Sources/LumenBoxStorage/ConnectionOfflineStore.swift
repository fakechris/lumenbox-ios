import CryptoKit
import Foundation
import SQLite3

public enum OfflineCacheError: Error, Sendable, Equatable {
    /// AEAD authentication failed for a sealed row: tampering, row substitution, or a wrong key.
    case corruptRow(table: String)
    /// No 256-bit database key exists for the connection (never provisioned, or already wiped).
    case keyMissing(String)
    /// An outbound action with the same `clientMessageId` or `idempotencyKey` is already queued.
    case duplicateOutboundAction(String)
    case invalidArgument(String)
    case sqlite(code: Int32, message: String)
    case closed
}

/// A durable action waiting for connectivity (`docs/110 §2`): replayed in order once the network
/// returns, with its persisted `Idempotency-Key` and `clientMessageId` so a retry never duplicates
/// a prompt or an approval.
public struct OutboundActionDraft: Sendable, Equatable {
    public let idempotencyKey: String
    public let clientMessageId: String
    public let kind: String
    public let path: String
    public let payloadJSON: String
    public let enqueuedAtEpochMillis: Int64

    public init(
        idempotencyKey: String,
        clientMessageId: String,
        kind: String,
        path: String,
        payloadJSON: String,
        enqueuedAtEpochMillis: Int64
    ) {
        self.idempotencyKey = idempotencyKey
        self.clientMessageId = clientMessageId
        self.kind = kind
        self.path = path
        self.payloadJSON = payloadJSON
        self.enqueuedAtEpochMillis = enqueuedAtEpochMillis
    }
}

public struct PendingOutboundAction: Codable, Sendable, Equatable {
    public let idempotencyKey: String
    public let clientMessageId: String
    public let kind: String
    public let path: String
    public let payloadJSON: String
    public let enqueuedAtEpochMillis: Int64
    /// Monotonic replay order; numbering continues across restarts.
    public let sequence: Int64
}

/// Sealed content of an outbound queue row. `sequence`, `idempotencyKey`, and `clientMessageId`
/// stay as plaintext columns so duplicates can be rejected with SQL constraints; the AAD binds the
/// sealed content to `(connectionId, "outboundQueue", clientMessageId)`.
private struct OutboundRecord: Codable {
    let kind: String
    let path: String
    let payloadJSON: String
    let enqueuedAtEpochMillis: Int64
}

/// Per-connection encrypted offline cache (`docs/110 §2`, `docs/110 §4.5`, INV-2242).
///
/// Each connection owns one system SQLite database file sealed under its own 256-bit Keychain
/// `dbKey`. Every sensitive payload — inbox items, conversation messages, work cards, drafts — is
/// stored as a `ChaChaPoly` record whose additional authenticated data binds
/// `(connectionId, tableName, primaryKey)`, so ciphertext cannot be tampered with or moved between
/// rows. Destroying the key makes the whole file unreadable at once (cryptographic erase); see
/// `InstallationStore.wipeConnection(id:)`.
public final class ConnectionOfflineStore: @unchecked Sendable {
    public static let databaseFileName = "offline.sqlite"
    public static let databaseKeyBytes = 32
    public static let outboundTable = "outboundQueue"
    static let metaTable = "__meta"
    static let durableSeqRow = "durableSeq"

    public let connectionId: String
    public let databaseURL: URL

    private let lock = NSLock()
    private var dbKey: SymmetricKey?
    private var database: SQLiteDatabase?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let nowMillis: @Sendable () -> Int64

    /// - Parameters:
    ///   - connectionId: installation this cache belongs to; part of every row's AAD.
    ///   - databaseURL: isolated SQLite file for this connection.
    ///   - dbKey: the connection's 256-bit Keychain key.
    public init(
        connectionId: String,
        databaseURL: URL,
        dbKey: Data,
        now: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) throws {
        guard dbKey.count == Self.databaseKeyBytes else {
            throw OfflineCacheError.invalidArgument("dbKey must be 256-bit")
        }
        guard !connectionId.isEmpty else { throw OfflineCacheError.invalidArgument("connectionId") }
        self.connectionId = connectionId
        self.databaseURL = databaseURL
        self.dbKey = SymmetricKey(data: dbKey)
        self.nowMillis = now
        let directory = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        database = try SQLiteDatabase(url: databaseURL)
        do {
            try database?.execute(Self.schemaSQL)
        } catch {
            _ = database?.close()
            database = nil
            throw error
        }
    }

    // MARK: - Sealed key/value rows

    public func put(_ value: Data, table: String, key: String) throws {
        try withDatabase { db in
            try Self.validate(table: table, key: key)
            try writeUnlocked(db, value, table: table, key: key)
        }
    }

    public func put<T: Encodable>(_ value: T, table: String, key: String) throws {
        try put(try encoder.encode(value), table: table, key: key)
    }

    public func putText(_ value: String, table: String, key: String) throws {
        try put(Data(value.utf8), table: table, key: key)
    }

    public func text(table: String, key: String) throws -> String? {
        try data(table: table, key: key).map { String(decoding: $0, as: UTF8.self) }
    }

    public func data(table: String, key: String) throws -> Data? {
        try withDatabase { db in
            try Self.validate(table: table, key: key)
            return try readUnlocked(db, table: table, key: key)
        }
    }

    public func value<T: Decodable>(_ type: T.Type, table: String, key: String) throws -> T? {
        guard let raw = try data(table: table, key: key) else { return nil }
        return try decoder.decode(type, from: raw)
    }

    public func deleteRow(table: String, key: String) throws {
        try withDatabase { db in
            try Self.validate(table: table, key: key)
            let statement = try db.prepare(
                "DELETE FROM sealed_rows WHERE table_name = ?1 AND primary_key = ?2"
            )
            defer { statement.finalize() }
            statement.bindText(1, table)
            statement.bindText(2, key)
            _ = try statement.step()
        }
    }

    /// Primary keys of one table in sorted order; enumerate rows with `value(_:table:key:)`.
    public func rowKeys(table: String) throws -> [String] {
        try withDatabase { db in
            try Self.validate(table: table, key: Self.durableSeqRow)
            let statement = try db.prepare(
                "SELECT primary_key FROM sealed_rows WHERE table_name = ?1 ORDER BY primary_key"
            )
            defer { statement.finalize() }
            statement.bindText(1, table)
            var keys: [String] = []
            while try statement.step() { keys.append(statement.text(0)) }
            return keys
        }
    }

    /// Decodes every row of a table in primary-key order.
    public func values<T: Decodable>(_ type: T.Type, table: String) throws -> [T] {
        try rowKeys(table: table).map { key in
            guard let value = try self.value(type, table: table, key: key) else {
                throw OfflineCacheError.corruptRow(table: table)
            }
            return value
        }
    }

    // MARK: - durableSeq watermark

    /// Highest durable sequence acknowledged locally; feeds `/api/v1/changes?since=` after wake.
    public func durableSeq() throws -> Int64? {
        guard let raw = try data(table: Self.metaTable, key: Self.durableSeqRow) else { return nil }
        guard raw.count == 8 else { throw OfflineCacheError.corruptRow(table: Self.metaTable) }
        var value: Int64 = 0
        for byte in raw { value = (value << 8) | Int64(byte) }
        return value
    }

    /// Monotonic watermark: stale (lower) observations never regress it.
    public func advanceDurableSeq(_ observed: Int64) throws {
        try transaction { db in
            let current = try readUnlocked(db, table: Self.metaTable, key: Self.durableSeqRow)
                .map(Self.decodeInt64)
            if current.map({ observed > $0 }) ?? true {
                try writeUnlocked(db, Self.encodeInt64(observed), table: Self.metaTable, key: Self.durableSeqRow)
            }
        }
    }

    /// Explicit ledger reset watermark: persists the server's new baseline even when it is lower
    /// than the previously stored cursor, without weakening `advanceDurableSeq` for ordinary reads.
    public func resetDurableSeq(to baseline: Int64) throws {
        try transaction { db in
            try writeUnlocked(db, Self.encodeInt64(baseline), table: Self.metaTable, key: Self.durableSeqRow)
        }
    }

    // MARK: - Idempotent offline outbound queue

    /// Persists an action for replay. Rejects a repeated `clientMessageId` or `idempotencyKey`.
    @discardableResult
    public func enqueueOutboundAction(_ draft: OutboundActionDraft) throws -> PendingOutboundAction {
        guard !draft.idempotencyKey.isEmpty, !draft.clientMessageId.isEmpty else {
            throw OfflineCacheError.invalidArgument("outbound identifiers")
        }
        return try transaction { db in
            let exists = try db.prepare(
                "SELECT client_message_id FROM outbound_queue WHERE client_message_id = ?1 OR idempotency_key = ?2"
            )
            defer { exists.finalize() }
            exists.bindText(1, draft.clientMessageId)
            exists.bindText(2, draft.idempotencyKey)
            if try exists.step() {
                let duplicate = exists.text(0) == draft.clientMessageId ? draft.clientMessageId : draft.idempotencyKey
                throw OfflineCacheError.duplicateOutboundAction(duplicate)
            }

            let record = OutboundRecord(
                kind: draft.kind,
                path: draft.path,
                payloadJSON: draft.payloadJSON,
                enqueuedAtEpochMillis: draft.enqueuedAtEpochMillis
            )
            let sealed = try seal(try encoder.encode(record), table: Self.outboundTable, key: draft.clientMessageId)
            let insert = try db.prepare(
                "INSERT INTO outbound_queue (idempotency_key, client_message_id, sealed, enqueued_at_ms) "
                    + "VALUES (?1, ?2, ?3, ?4)"
            )
            defer { insert.finalize() }
            insert.bindText(1, draft.idempotencyKey)
            insert.bindText(2, draft.clientMessageId)
            insert.bindBlob(3, sealed)
            insert.bindInt64(4, nowMillis())
            _ = try insert.step()
            return PendingOutboundAction(
                idempotencyKey: draft.idempotencyKey,
                clientMessageId: draft.clientMessageId,
                kind: draft.kind,
                path: draft.path,
                payloadJSON: draft.payloadJSON,
                enqueuedAtEpochMillis: draft.enqueuedAtEpochMillis,
                sequence: db.lastInsertRowID
            )
        }
    }

    /// Pending actions in replay order.
    public func pendingOutboundActions() throws -> [PendingOutboundAction] {
        try withDatabase { db in
            let statement = try db.prepare(
                "SELECT sequence, idempotency_key, client_message_id, sealed FROM outbound_queue ORDER BY sequence"
            )
            defer { statement.finalize() }
            var actions: [PendingOutboundAction] = []
            while try statement.step() {
                let clientMessageId = statement.text(2)
                let record = try decoder.decode(
                    OutboundRecord.self,
                    from: try openRow(statement.blob(3), table: Self.outboundTable, key: clientMessageId)
                )
                actions.append(
                    PendingOutboundAction(
                        idempotencyKey: statement.text(1),
                        clientMessageId: clientMessageId,
                        kind: record.kind,
                        path: record.path,
                        payloadJSON: record.payloadJSON,
                        enqueuedAtEpochMillis: record.enqueuedAtEpochMillis,
                        sequence: statement.int64(0)
                    )
                )
            }
            return actions
        }
    }

    /// Removes an action once the server accepted its `Idempotency-Key`; false if it was not queued.
    @discardableResult
    public func acknowledgeOutboundAction(clientMessageId: String) throws -> Bool {
        try withDatabase { db in
            let statement = try db.prepare("DELETE FROM outbound_queue WHERE client_message_id = ?1")
            defer { statement.finalize() }
            statement.bindText(1, clientMessageId)
            _ = try statement.step()
            return db.changes > 0
        }
    }

    public func pendingOutboundCount() throws -> Int {
        try withDatabase { db in
            let statement = try db.prepare("SELECT COUNT(*) FROM outbound_queue")
            defer { statement.finalize() }
            guard try statement.step() else { return 0 }
            return Int(statement.int64(0))
        }
    }

    // MARK: - Lifecycle

    public var isClosed: Bool {
        lock.withLock { database == nil }
    }

    /// Closes the SQLite handle (a WAL checkpoint merges the `-wal` file back) and drops the key.
    /// The file stays on disk until `InstallationStore.wipeConnection(id:)` removes it.
    public func close() throws {
        lock.lock()
        defer { lock.unlock() }
        guard let database else { return }
        self.database = nil
        dbKey = nil
        if let failure = database.close() { throw failure }
    }

    // MARK: - Internals (callers hold `lock`)

    private func withDatabase<T>(_ body: (SQLiteDatabase) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard let database else { throw OfflineCacheError.closed }
        return try body(database)
    }

    private func transaction<T>(_ body: (SQLiteDatabase) throws -> T) throws -> T {
        try withDatabase { db in
            try db.execute("BEGIN IMMEDIATE")
            do {
                let result = try body(db)
                try db.execute("COMMIT")
                return result
            } catch {
                try? db.execute("ROLLBACK")
                throw error
            }
        }
    }

    private static func validate(table: String, key: String) throws {
        guard !table.isEmpty, table.utf8.count <= 128 else {
            throw OfflineCacheError.invalidArgument("table")
        }
        guard !key.isEmpty, key.utf8.count <= 4096 else {
            throw OfflineCacheError.invalidArgument("key")
        }
    }

    /// `LBX1 ∅ connectionId ∅ tableName ∅ primaryKey`, the same binding Android uses.
    private func aad(table: String, key: String) -> Data {
        var out = Data("LBX1\u{0}".utf8)
        out.append(Data(connectionId.utf8))
        out.append(0)
        out.append(Data(table.utf8))
        out.append(0)
        out.append(Data(key.utf8))
        return out
    }

    private func seal(_ plaintext: Data, table: String, key: String) throws -> Data {
        guard let dbKey else { throw OfflineCacheError.closed }
        do {
            return try ChaChaPoly.seal(plaintext, using: dbKey, authenticating: aad(table: table, key: key)).combined
        } catch {
            throw OfflineCacheError.invalidArgument("payload")
        }
    }

    private func openRow(_ sealed: Data, table: String, key: String) throws -> Data {
        guard let dbKey else { throw OfflineCacheError.closed }
        do {
            let box = try ChaChaPoly.SealedBox(combined: sealed)
            return try ChaChaPoly.open(box, using: dbKey, authenticating: aad(table: table, key: key))
        } catch {
            throw OfflineCacheError.corruptRow(table: table)
        }
    }

    private func writeUnlocked(_ db: SQLiteDatabase, _ value: Data, table: String, key: String) throws {
        let statement = try db.prepare(
            "INSERT INTO sealed_rows (table_name, primary_key, sealed, updated_at_ms) VALUES (?1, ?2, ?3, ?4) "
                + "ON CONFLICT (table_name, primary_key) DO UPDATE SET sealed = excluded.sealed, "
                + "updated_at_ms = excluded.updated_at_ms"
        )
        defer { statement.finalize() }
        statement.bindText(1, table)
        statement.bindText(2, key)
        statement.bindBlob(3, try seal(value, table: table, key: key))
        statement.bindInt64(4, nowMillis())
        _ = try statement.step()
    }

    private func readUnlocked(_ db: SQLiteDatabase, table: String, key: String) throws -> Data? {
        let statement = try db.prepare(
            "SELECT sealed FROM sealed_rows WHERE table_name = ?1 AND primary_key = ?2"
        )
        defer { statement.finalize() }
        statement.bindText(1, table)
        statement.bindText(2, key)
        guard try statement.step() else { return nil }
        return try openRow(statement.blob(0), table: table, key: key)
    }

    private static func encodeInt64(_ value: Int64) -> Data {
        var bigEndian = value.bigEndian
        return withUnsafeBytes(of: &bigEndian) { Data($0) }
    }

    private static func decodeInt64(_ raw: Data) -> Int64 {
        var value: Int64 = 0
        for byte in raw { value = (value << 8) | Int64(byte) }
        return value
    }

    private static let schemaSQL = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE IF NOT EXISTS sealed_rows (
            table_name    TEXT    NOT NULL,
            primary_key   TEXT    NOT NULL,
            sealed        BLOB    NOT NULL,
            updated_at_ms INTEGER NOT NULL,
            PRIMARY KEY (table_name, primary_key)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS outbound_queue (
            sequence           INTEGER PRIMARY KEY AUTOINCREMENT,
            idempotency_key    TEXT    NOT NULL UNIQUE,
            client_message_id  TEXT    NOT NULL UNIQUE,
            sealed             BLOB    NOT NULL,
            enqueued_at_ms     INTEGER NOT NULL
        );
        """
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Minimal system `SQLite3` wrapper: one connection, prepared statements, error mapping.
private final class SQLiteDatabase {
    private var handle: OpaquePointer?

    init(url: URL) throws {
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(url.path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unable to open database"
            if let db { sqlite3_close_v2(db) }
            throw OfflineCacheError.sqlite(code: rc, message: message)
        }
        handle = db
        // Another process may be writing this file — the share sheet while the app is open
        // (`INV-3048`): a write waits for its turn instead of failing at once.
        sqlite3_busy_timeout(db, 3_000)
    }

    var lastInsertRowID: Int64 {
        sqlite3_last_insert_rowid(handle)
    }

    var changes: Int {
        Int(sqlite3_changes(handle))
    }

    private var errorMessage: String {
        String(cString: sqlite3_errmsg(handle))
    }

    private static func failure(_ rc: Int32, _ message: String) -> OfflineCacheError {
        .sqlite(code: rc, message: message)
    }

    func execute(_ sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &errorPointer)
        if let errorPointer {
            defer { sqlite3_free(errorPointer) }
            guard rc == SQLITE_OK else { throw Self.failure(rc, String(cString: errorPointer)) }
        }
        guard rc == SQLITE_OK else { throw Self.failure(rc, errorMessage) }
    }

    func prepare(_ sql: String) throws -> SQLiteStatement {
        var statement: OpaquePointer?
        let rc = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard rc == SQLITE_OK, let statement else { throw Self.failure(rc, errorMessage) }
        return SQLiteStatement(statement: statement)
    }

    /// Closes the connection; returns the error if SQLite could not close it.
    func close() -> OfflineCacheError? {
        guard let handle else { return nil }
        self.handle = nil
        let rc = sqlite3_close_v2(handle)
        return rc == SQLITE_OK ? nil : Self.failure(rc, "sqlite3_close_v2 failed")
    }
}

private final class SQLiteStatement {
    private let statement: OpaquePointer
    private var finalized = false

    init(statement: OpaquePointer) {
        self.statement = statement
    }

    deinit {
        if !finalized { sqlite3_finalize(statement) }
    }

    func finalize() {
        guard !finalized else { return }
        sqlite3_finalize(statement)
        finalized = true
    }

    func bindText(_ index: Int32, _ value: String) {
        sqlite3_bind_text(statement, index, value, -1, sqliteTransient)
    }

    func bindInt64(_ index: Int32, _ value: Int64) {
        sqlite3_bind_int64(statement, index, value)
    }

    func bindBlob(_ index: Int32, _ value: Data) {
        guard !value.isEmpty else {
            sqlite3_bind_zeroblob(statement, index, 0)
            return
        }
        _ = value.withUnsafeBytes { raw in
            sqlite3_bind_blob(statement, index, raw.baseAddress, Int32(raw.count), sqliteTransient)
        }
    }

    /// True when a row is available, false when the statement is done.
    func step() throws -> Bool {
        let rc = sqlite3_step(statement)
        switch rc {
        case SQLITE_ROW:
            return true
        case SQLITE_DONE:
            return false
        default:
            throw OfflineCacheError.sqlite(code: rc, message: String(cString: sqlite3_errmsg(sqlite3_db_handle(statement))))
        }
    }

    func text(_ index: Int32) -> String {
        guard let cString = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: cString)
    }

    func int64(_ index: Int32) -> Int64 {
        sqlite3_column_int64(statement, index)
    }

    func blob(_ index: Int32) -> Data {
        let count = Int(sqlite3_column_bytes(statement, index))
        guard count > 0, let pointer = sqlite3_column_blob(statement, index) else { return Data() }
        return Data(bytes: pointer, count: count)
    }
}
