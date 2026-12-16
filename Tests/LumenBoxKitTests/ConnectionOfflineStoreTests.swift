import CryptoKit
import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
import Testing
@testable import LumenBoxContract
@testable import LumenBoxStorage

/// Raw second connection to the database file, used only to tamper with stored ciphertext, or —
/// as another process's — to hold a write open.
private final class RawDatabase: @unchecked Sendable {
    private var handle: OpaquePointer?

    init(url: URL) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            throw OfflineCacheError.sqlite(code: 1, message: "raw open failed")
        }
        handle = db
    }

    deinit {
        if let handle { sqlite3_close_v2(handle) }
    }

    func sealedRow(table: String, key: String) throws -> Data {
        var statement: OpaquePointer?
        let sql = "SELECT sealed FROM sealed_rows WHERE table_name = ?1 AND primary_key = ?2"
        guard let handle, sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw OfflineCacheError.sqlite(code: 1, message: "raw prepare failed")
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, table, -1, sqliteTransient)
        sqlite3_bind_text(statement, 2, key, -1, sqliteTransient)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw OfflineCacheError.sqlite(code: 1, message: "row not found")
        }
        let count = Int(sqlite3_column_bytes(statement, 0))
        guard count > 0, let pointer = sqlite3_column_blob(statement, 0) else { return Data() }
        return Data(bytes: pointer, count: count)
    }

    func overwriteSealedRow(table: String, key: String, sealed: Data) throws {
        var statement: OpaquePointer?
        let sql = "UPDATE sealed_rows SET sealed = ?1 WHERE table_name = ?2 AND primary_key = ?3"
        guard let handle, sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw OfflineCacheError.sqlite(code: 1, message: "raw prepare failed")
        }
        defer { sqlite3_finalize(statement) }
        _ = sealed.withUnsafeBytes { raw in
            sqlite3_bind_blob(statement, 1, raw.baseAddress, Int32(raw.count), sqliteTransient)
        }
        sqlite3_bind_text(statement, 2, table, -1, sqliteTransient)
        sqlite3_bind_text(statement, 3, key, -1, sqliteTransient)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw OfflineCacheError.sqlite(code: 1, message: "raw update failed")
        }
    }

    func execute(_ sql: String) throws {
        guard let handle, sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw OfflineCacheError.sqlite(code: 1, message: "raw exec failed")
        }
    }
}

@Suite("Per-connection encrypted SQLite offline cache")
struct ConnectionOfflineStoreTests {
    private struct ConversationSnapshot: Codable, Equatable {
        let conversationId: String
        let title: String
        let lastSeq: Int
    }

    private struct InboxSnapshot: Codable, Equatable {
        let items: [InboxItem]
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @discardableResult
    private func addOrganisation(_ store: InstallationStore, id: String) throws -> InstallationStore {
        try store.addConnection(
            .init(
                id: id,
                connId: "conn-\(id)",
                kind: .organisation,
                displayName: "Installation \(id)",
                serverOriginOrRelayURL: "https://org.example.invalid"
            )
        )
        return store
    }

    private func draft(_ n: String) -> OutboundActionDraft {
        OutboundActionDraft(
            idempotencyKey: "idem-\(n)",
            clientMessageId: "cm-\(n)",
            kind: "inbox.decision",
            path: "/api/v1/approvals/DEC-\(n)",
            payloadJSON: #"{"decision":"approve"}"#,
            enqueuedAtEpochMillis: Int64(n)!
        )
    }

    private var snapshot: ConversationSnapshot {
        ConversationSnapshot(conversationId: "conv-1", title: "Standup", lastSeq: 42)
    }

    private var inbox: InboxSnapshot {
        InboxSnapshot(
            items: [
                InboxItem(id: "apr-1", kind: .known(.approval), title: "Deploy to production", detail: "deploy.sh", decision: true, actions: [.known(.allow), .known(.deny)], stepUpRequired: true),
                InboxItem(id: "q-1", kind: .known(.question), title: "Which region?", detail: "Pick one", decision: true, actions: [.known(.answer)], stepUpRequired: false, question: InboxQuestion(options: ["eu", "us"])),
                InboxItem(id: "x-9", kind: .other("future_kind"), title: "Something new", detail: "Something new", decision: false, actions: [], stepUpRequired: false),
            ]
        )
    }

    @Test("Reopening the database fully restores conversations, inbox, durableSeq, and the send queue")
    func reopenRestoresEverything() throws {
        let keychain = InMemoryKeychainStore()
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let first = try addOrganisation(try InstallationStore(keychain: keychain, rootDirectory: root), id: "org-a")
        let store = try first.offlineStore(forConnectionId: "org-a")
        #expect(store.databaseURL.lastPathComponent == ConnectionOfflineStore.databaseFileName)
        #expect(store.databaseURL.deletingLastPathComponent().lastPathComponent == "org-a")
        try store.put(snapshot, table: "conversations", key: "conv-1")
        try store.put(inbox, table: "inbox", key: "pending")
        try store.advanceDurableSeq(41)
        let queued = try store.enqueueOutboundAction(draft("1"))
        #expect(queued.sequence == 1)
        try store.close()

        // A fresh store over the same Keychain and directory: everything decrypts again.
        let reopened = try InstallationStore(keychain: keychain, rootDirectory: root)
            .offlineStore(forConnectionId: "org-a")
        #expect(try reopened.value(ConversationSnapshot.self, table: "conversations", key: "conv-1") == snapshot)
        #expect(try reopened.value(InboxSnapshot.self, table: "inbox", key: "pending") == inbox)
        #expect(try reopened.rowKeys(table: "conversations") == ["conv-1"])
        #expect(try reopened.durableSeq() == 41)
        #expect(try reopened.pendingOutboundActions() == [queued])
    }

    @Test("Tampering with stored ciphertext fails AEAD authentication")
    func tamperedCiphertextRejected() throws {
        let keychain = InMemoryKeychainStore()
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try addOrganisation(try InstallationStore(keychain: keychain, rootDirectory: root), id: "org-a")
            .offlineStore(forConnectionId: "org-a")
        try store.putText("keep this private", table: "workspace", key: "overview")

        var sealed = try RawDatabase(url: store.databaseURL).sealedRow(table: "workspace", key: "overview")
        sealed[sealed.count - 1] ^= 0x40 // flip a bit inside the Poly1305 tag
        try RawDatabase(url: store.databaseURL).overwriteSealedRow(table: "workspace", key: "overview", sealed: sealed)

        #expect(throws: OfflineCacheError.corruptRow(table: "workspace")) {
            try store.text(table: "workspace", key: "overview")
        }
    }

    @Test("Moving ciphertext to another row or table fails AEAD authentication")
    func rowSubstitutionRejected() throws {
        let keychain = InMemoryKeychainStore()
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try addOrganisation(try InstallationStore(keychain: keychain, rootDirectory: root), id: "org-a")
            .offlineStore(forConnectionId: "org-a")
        try store.putText("row a", table: "workspace", key: "alpha")
        try store.putText("row b", table: "workspace", key: "beta")

        let raw = try RawDatabase(url: store.databaseURL)
        let sealedAlpha = try raw.sealedRow(table: "workspace", key: "alpha")
        let sealedBeta = try raw.sealedRow(table: "workspace", key: "beta")
        try raw.overwriteSealedRow(table: "workspace", key: "alpha", sealed: sealedBeta)
        try raw.overwriteSealedRow(table: "workspace", key: "beta", sealed: sealedAlpha)

        #expect(throws: OfflineCacheError.corruptRow(table: "workspace")) {
            try store.text(table: "workspace", key: "alpha")
        }
        #expect(throws: OfflineCacheError.corruptRow(table: "workspace")) {
            try store.text(table: "workspace", key: "beta")
        }

        // Re-labelling a row's primary key (or its table) breaks the AAD binding as well.
        try raw.execute("UPDATE sealed_rows SET primary_key = 'gamma' WHERE table_name = 'workspace' AND primary_key = 'beta'")
        #expect(throws: OfflineCacheError.corruptRow(table: "workspace")) {
            try store.text(table: "workspace", key: "gamma")
        }
    }

    @Test("wipeConnection destroys the key, closes the handle, deletes db/WAL/SHM, and spares siblings")
    func wipeDestroysOnlyTargetConnection() throws {
        let keychain = InMemoryKeychainStore()
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let installations = try InstallationStore(keychain: keychain, rootDirectory: root)
        try addOrganisation(installations, id: "org-a")
        try addOrganisation(installations, id: "org-b")
        let storeA = try installations.offlineStore(forConnectionId: "org-a")
        try storeA.putText("wipe me", table: "workspace", key: "secret")
        let storeB = try installations.offlineStore(forConnectionId: "org-b")
        try storeB.putText("still here", table: "workspace", key: "keep")

        let databaseURL = storeA.databaseURL
        #expect(FileManager.default.fileExists(atPath: databaseURL.path))

        try installations.wipeConnection(id: "org-a")

        #expect(storeA.isClosed)
        #expect(throws: OfflineCacheError.closed) { try storeA.text(table: "workspace", key: "secret") }
        #expect(try keychain.read(namespace: "conn.org-a", key: "dbKey") == nil)
        for suffix in ["", "-wal", "-shm"] {
            #expect(!FileManager.default.fileExists(atPath: databaseURL.path + suffix))
        }
        // The wiped connection cannot be reopened: its key is gone.
        #expect(throws: OfflineCacheError.keyMissing("org-a")) {
            try installations.offlineStore(forConnectionId: "org-a")
        }
        // The sibling connection is untouched and still decrypts.
        #expect(try storeB.text(table: "workspace", key: "keep") == "still here")
        #expect(FileManager.default.fileExists(atPath: storeB.databaseURL.path))
        #expect(try keychain.read(namespace: "conn.org-b", key: "dbKey")?.count == 32)
    }

    @Test("Destroying the dbKey makes existing ciphertext unreadable even with the file still present")
    func destroyedKeyMakesCiphertextUnreadable() throws {
        let keychain = InMemoryKeychainStore()
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try addOrganisation(try InstallationStore(keychain: keychain, rootDirectory: root), id: "org-a")
            .offlineStore(forConnectionId: "org-a")
        try store.putText("top secret", table: "workspace", key: "secret")
        try store.close()
        try keychain.deleteNamespace("conn.org-a")

        // The database file survived, but without the key there is nothing to open it with.
        #expect(FileManager.default.fileExists(atPath: store.databaseURL.path))
        let wrongKey = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let stranger = try ConnectionOfflineStore(connectionId: "org-a", databaseURL: store.databaseURL, dbKey: wrongKey)
        #expect(throws: OfflineCacheError.corruptRow(table: "workspace")) {
            try stranger.text(table: "workspace", key: "secret")
        }
    }

    @Test("The offline send queue replays in order, rejects duplicates, acknowledges, and continues numbering")
    func outboundQueueIsIdempotentAndOrdered() throws {
        let keychain = InMemoryKeychainStore()
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let installations = try InstallationStore(keychain: keychain, rootDirectory: root)
        try addOrganisation(installations, id: "org-q")
        let store = try installations.offlineStore(forConnectionId: "org-q")
        _ = try store.enqueueOutboundAction(draft("1"))
        _ = try store.enqueueOutboundAction(draft("2"))
        _ = try store.enqueueOutboundAction(draft("3"))

        #expect(throws: OfflineCacheError.duplicateOutboundAction("cm-2")) { try store.enqueueOutboundAction(draft("2")) }
        #expect(throws: OfflineCacheError.duplicateOutboundAction("idem-3")) {
            try store.enqueueOutboundAction(
                OutboundActionDraft(
                    idempotencyKey: "idem-3",
                    clientMessageId: "cm-9",
                    kind: "inbox.decision",
                    path: "/api/v1/approvals/DEC-9",
                    payloadJSON: "{}",
                    enqueuedAtEpochMillis: 9
                )
            )
        }
        #expect(try store.pendingOutboundActions().map(\.clientMessageId) == ["cm-1", "cm-2", "cm-3"])

        #expect(try store.acknowledgeOutboundAction(clientMessageId: "cm-2"))
        #expect(try !store.acknowledgeOutboundAction(clientMessageId: "cm-2"))
        #expect(try store.pendingOutboundCount() == 2)
        try store.close()

        // After a restart the queue is intact and sequence numbering continues monotonically.
        let reopened = try InstallationStore(keychain: keychain, rootDirectory: root)
            .offlineStore(forConnectionId: "org-q")
        #expect(try reopened.pendingOutboundActions().map(\.clientMessageId) == ["cm-1", "cm-3"])
        #expect(try reopened.enqueueOutboundAction(draft("4")).sequence == 4)
        let replayed = try #require(reopened.pendingOutboundActions().last)
        #expect(replayed.idempotencyKey == "idem-4")
        #expect(replayed.payloadJSON == #"{"decision":"approve"}"#)
    }

    @Test("durableSeq only ever advances")
    func durableSeqIsMonotonic() throws {
        let keychain = InMemoryKeychainStore()
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let store = try addOrganisation(try InstallationStore(keychain: keychain, rootDirectory: root), id: "org-s")
            .offlineStore(forConnectionId: "org-s")
        #expect(try store.durableSeq() == nil)
        try store.advanceDurableSeq(10)
        try store.advanceDurableSeq(9) // stale server response
        #expect(try store.durableSeq() == 10)
        try store.advanceDurableSeq(11)
        #expect(try store.durableSeq() == 11)
    }

    @Test("Connections are physically isolated in separate database files under separate keys")
    func connectionsArePhysicallyIsolated() throws {
        let keychain = InMemoryKeychainStore()
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }

        let installations = try InstallationStore(keychain: keychain, rootDirectory: root)
        try addOrganisation(installations, id: "org-a")
        try addOrganisation(installations, id: "org-b")
        let storeA = try installations.offlineStore(forConnectionId: "org-a")
        let storeB = try installations.offlineStore(forConnectionId: "org-b")
        try storeA.putText("a", table: "workspace", key: "k")
        try storeB.putText("b", table: "workspace", key: "k")

        #expect(storeA.databaseURL != storeB.databaseURL)
        let keyA = try #require(try keychain.read(namespace: "conn.org-a", key: "dbKey"))
        let keyB = try #require(try keychain.read(namespace: "conn.org-b", key: "dbKey"))
        #expect(keyA != keyB)
        #expect(try storeA.text(table: "workspace", key: "k") == "a")
        #expect(try storeB.text(table: "workspace", key: "k") == "b")
        #expect(try storeA.rowKeys(table: "workspace") == ["k"])
    }

    @Test("A write waits for another writer's to end — the share sheet's, from another process (`INV-3048`) — instead of failing at once")
    func waitsForAnotherWriter() throws {
        let keychain = InMemoryKeychainStore()
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let installations = try addOrganisation(try InstallationStore(keychain: keychain, rootDirectory: root), id: "org-a")
        let store = try installations.offlineStore(forConnectionId: "org-a")
        // Another process's connection, with a write begun and not yet ended. It ends 300 ms after
        // this one's began — so it is still open as this one starts — on a thread of its own, not a
        // block left for the global queue to run when it can: with the whole suite running, that can
        // come later than the 3 s a write waits (`INV-3223`).
        let other = try RawDatabase(url: store.databaseURL)
        try other.execute("BEGIN IMMEDIATE")
        let ended = DispatchGroup()
        ended.enter()
        let began = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            began.wait()
            Thread.sleep(forTimeInterval: 0.3)
            try? other.execute("COMMIT")
            ended.leave()
        }
        defer { ended.wait() }

        // The write, begun while the other's was open; it could go through only once that one
        // ended, 300 ms later at the earliest.
        let begun = ContinuousClock.now
        began.signal()
        try store.put(Data("put while another wrote".utf8), table: "board", key: "k")
        #expect(ContinuousClock.now - begun >= .milliseconds(250))
        #expect(try store.data(table: "board", key: "k") == Data("put while another wrote".utf8))
    }
}
