import Foundation
import LumenBoxStorage
import Testing

/// What a share sheet put by before anything was sent (`INV-3048`): the record sealed in the
/// installation's own store, the files in the installation's own directory, read back by the app.
@Suite("The share queue") struct ShareQueueTests {
    private struct World {
        let root: URL
        let keychain: InMemoryKeychainStore
        /// The app's store, made before anything was put by.
        let app: InstallationStore
        /// The share sheet's own: another process's, over the same directory and keychain.
        let sheet: InstallationStore
    }

    private func makeWorld() throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let keychain = InMemoryKeychainStore()
        let app = try InstallationStore(keychain: keychain, rootDirectory: root)
        for (id, name) in [("org-acme", "Acme"), ("org-globex", "Globex")] {
            try app.addConnection(InstallationConnection(
                id: id, connId: "conn-" + id, kind: .organisation,
                displayName: name, serverOriginOrRelayURL: "https://" + id + ".example.net"
            ))
        }
        return World(
            root: root, keychain: keychain, app: app,
            sheet: try InstallationStore(keychain: keychain, rootDirectory: root)
        )
    }

    private func queue(_ store: InstallationStore, _ connectionId: String = "org-acme") throws -> ShareQueue {
        ShareQueue(store: try store.offlineStore(forConnectionId: connectionId))
    }

    private func record(_ id: String = "s-1", files: [ShareFile] = [], words: String = "帮我总结", at: Date = Date(timeIntervalSince1970: 0)) -> ShareRecord {
        ShareRecord(
            id: id, target: .agent(id: "agent-1", name: "Researcher"), words: words,
            material: ShareMaterial(sourceApp: "Safari", title: "A page", url: "https://example.net/a", text: nil),
            files: files, notices: [.cutWords],
            clientMessageId: "11111111-1111-4111-8111-111111111111",
            fileMessageId: "22222222-2222-4222-8222-222222222222",
            sessionID: nil, at: at
        )
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// Puts a file where the sheet read it, as the sheet does.
    private func put(_ name: String, _ bytes: String, in world: World) throws -> URL {
        let url = world.root.appendingPathComponent(name)
        try Data(bytes.utf8).write(to: url)
        return url
    }

    @Test("The record is sealed in the installation's store and its files are in its own directory, read back as put in")
    func keptAndReadBack() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let sheet = try queue(world.sheet)
        try sheet.stage("s-1", slot: 0, from: put("photo.png", "png-bytes", in: world))
        try sheet.stage("s-1", slot: 2, from: put("notes.pdf", "pdf-bytes", in: world))
        try sheet.commit(record(files: [
            ShareFile(name: "photo.png", mimeType: "image/png", byteCount: 9, slot: 0),
            ShareFile(name: "notes.pdf", mimeType: "application/pdf", byteCount: 9, slot: 2),
        ]))

        let app = try queue(world.app)
        let waiting = try app.pending()
        #expect(waiting == [record(files: [
            ShareFile(name: "photo.png", mimeType: "image/png", byteCount: 9, slot: 0),
            ShareFile(name: "notes.pdf", mimeType: "application/pdf", byteCount: 9, slot: 2),
        ])])
        #expect(try Data(contentsOf: app.fileURL("s-1", slot: 0)) == Data("png-bytes".utf8))
        #expect(try Data(contentsOf: app.fileURL("s-1", slot: 2)) == Data("pdf-bytes".utf8))

        // The words of the share are nowhere in the clear: the record is a sealed row.
        let database = world.root.appendingPathComponent("org-acme/offline.sqlite")
        var raw = try Data(contentsOf: database)
        for sidecar in ["-wal", "-shm"] {
            raw += (try? Data(contentsOf: URL(fileURLWithPath: database.path + sidecar))) ?? Data()
        }
        let clear = String(decoding: raw, as: UTF8.self)
        #expect(!clear.contains("Safari"))
        #expect(!clear.contains("example.net"))
    }

    @Test("Nothing is waiting before the record is: files staged and not committed are nobody's share")
    func notCommittedIsNotWaiting() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let sheet = try queue(world.sheet)
        try sheet.stage("s-1", slot: 0, from: put("photo.png", "png-bytes", in: world))
        #expect(try queue(world.app).pending().isEmpty)
    }

    @Test("A commit naming a file that is not there is refused, and leaves no record")
    func commitNeedsItsFiles() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let sheet = try queue(world.sheet)
        try sheet.stage("s-1", slot: 0, from: put("photo.png", "png-bytes", in: world))
        #expect(throws: ShareQueueError.fileMissing("s-1", slot: 1)) {
            try sheet.commit(record(files: [ShareFile(name: "photo.png", mimeType: "image/png", byteCount: 9, slot: 1)]))
        }
        #expect(try queue(world.app).pending().isEmpty)
    }

    @Test("A commit naming a file of another size than the one waiting is refused, and leaves no record")
    func commitNeedsTheFileAsNamed() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let sheet = try queue(world.sheet)
        try sheet.stage("s-1", slot: 0, from: put("photo.png", "png-bytes", in: world))
        #expect(throws: ShareQueueError.fileMissing("s-1", slot: 0)) {
            try sheet.commit(record(files: [ShareFile(name: "photo.png", mimeType: "image/png", byteCount: 10, slot: 0)]))
        }
        #expect(try queue(world.app).pending().isEmpty)
    }

    @Test("Taken away once sent: the files and the record both, and nothing else's")
    func removedWhenSent() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let sheet = try queue(world.sheet)
        try sheet.stage("s-1", slot: 0, from: put("photo.png", "png-bytes", in: world))
        try sheet.stage("s-2", slot: 0, from: put("other.pdf", "pdf-bytes", in: world))
        try sheet.commit(record("s-1", files: [ShareFile(name: "photo.png", mimeType: "image/png", byteCount: 9, slot: 0)]))
        try sheet.commit(record("s-2", files: [ShareFile(name: "other.pdf", mimeType: "application/pdf", byteCount: 9, slot: 0)], at: Date(timeIntervalSince1970: 1)))

        let app = try queue(world.app)
        var sent = try #require(app.pending().first)
        sent.sentAt = Date(timeIntervalSince1970: 2)
        try app.save(sent)
        try app.remove(sent.id)

        #expect(try app.pending().map(\.id) == ["s-2"])
        #expect(!exists(world.root.appendingPathComponent("org-acme/shared/s-1")))
        #expect(try exists(app.fileURL("s-2", slot: 0)))
    }

    @Test("What was written of a share since it was put in is what is read: the conversation an opening made")
    func savedProgressIsRead() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let sheet = try queue(world.sheet)
        try sheet.commit(record())
        var opened = record()
        opened.openedConversationId = "c-main"
        try queue(world.app).save(opened)
        #expect(try sheet.pending().first?.openedConversationId == "c-main")
    }

    @Test("The oldest first, then by id")
    func oldestFirst() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let sheet = try queue(world.sheet)
        try sheet.commit(record("s-c", at: Date(timeIntervalSince1970: 5)))
        try sheet.commit(record("s-a", at: Date(timeIntervalSince1970: 9)))
        try sheet.commit(record("s-b", at: Date(timeIntervalSince1970: 5)))
        #expect(try sheet.pending().map(\.id) == ["s-b", "s-c", "s-a"])
    }

    @Test("One installation never shows another's shares")
    func installationsDoNotMix() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let acme = try queue(world.sheet, "org-acme")
        try acme.stage("s-1", slot: 0, from: put("photo.png", "png-bytes", in: world))
        try acme.commit(record("s-1", files: [ShareFile(name: "photo.png", mimeType: "image/png", byteCount: 9, slot: 0)]))

        let globex = try queue(world.app, "org-globex")
        #expect(try globex.pending().isEmpty)
        #expect(try !exists(globex.fileURL("s-1", slot: 0)))
        #expect(try acme.pending().count == 1)
    }

    @Test("Wiping the installation takes its shares with it")
    func wipedWithTheInstallation() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let sheet = try queue(world.sheet)
        try sheet.stage("s-1", slot: 0, from: put("photo.png", "png-bytes", in: world))
        try sheet.commit(record("s-1", files: [ShareFile(name: "photo.png", mimeType: "image/png", byteCount: 9, slot: 0)]))
        try world.app.wipeConnection(id: "org-acme")
        #expect(!FileManager.default.fileExists(atPath: world.root.appendingPathComponent("org-acme").path))
    }

    @Test("Nothing is staged for a store closed with its installation: its directory is not made again")
    func stageRefusesAClosedStore() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let app = ShareQueue(store: try world.app.offlineStore(forConnectionId: "org-acme"))
        try world.app.wipeConnection(id: "org-acme")
        #expect(throws: OfflineCacheError.closed) {
            try app.stage("s-1", slot: 0, from: put("photo.png", "png-bytes", in: world))
        }
        #expect(!exists(world.root.appendingPathComponent("org-acme")))
    }

    @Test("A share put by and then cancelled is taken back before there is any record of it")
    func discarded() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let sheet = try queue(world.sheet)
        try sheet.stage("s-1", slot: 0, from: put("photo.png", "png-bytes", in: world))
        try sheet.discard("s-1")
        #expect(!FileManager.default.fileExists(atPath: world.root.appendingPathComponent("org-acme/shared/s-1").path))
        #expect(try queue(world.app).pending().isEmpty)
    }

    @Test("What a crash left staged and never committed is swept; what waits or was just put by is left alone")
    func sweep() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let sheet = try queue(world.sheet)
        try sheet.stage("s-old", slot: 0, from: put("a.png", "a", in: world))
        try sheet.stage("s-waiting", slot: 0, from: put("b.png", "b", in: world))
        try sheet.commit(record("s-waiting", files: [ShareFile(name: "b.png", mimeType: "image/png", byteCount: 1, slot: 0)]))
        try sheet.stage("s-new", slot: 0, from: put("c.png", "c", in: world))
        let old = Date(timeIntervalSinceNow: -7_200)
        for name in ["s-old", "s-waiting"] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: world.root.appendingPathComponent("org-acme/shared/" + name).path)
        }

        try sheet.sweep(keeping: ["s-waiting"], olderThan: 3_600)

        let shared = world.root.appendingPathComponent("org-acme/shared")
        #expect(try FileManager.default.contentsOfDirectory(atPath: shared.path).sorted() == ["s-new", "s-waiting"])
    }

    @Test("A share id is no path: it may not leave the shared directory")
    func idIsNoPath() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let sheet = try queue(world.sheet)
        for bad in ["../org-globex", "a/b", "", ".", "s 1"] {
            #expect(throws: ShareQueueError.badShareId(bad)) {
                try sheet.stage(bad, slot: 0, from: put("photo.png", "png-bytes", in: world))
            }
            #expect(throws: ShareQueueError.badShareId(bad)) { try sheet.remove(bad) }
            #expect(throws: ShareQueueError.badShareId(bad)) { try sheet.discard(bad) }
            #expect(throws: ShareQueueError.badShareId(bad)) { try sheet.commit(record(bad)) }
            #expect(throws: ShareQueueError.badShareId(bad)) { try sheet.save(record(bad)) }
        }
        #expect(FileManager.default.fileExists(atPath: world.root.appendingPathComponent("org-globex").path))
    }

    @Test("A record that cannot be read is stepped over, and the rest still read")
    func unreadableRecordIsSteppedOver() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let offline = try world.sheet.offlineStore(forConnectionId: "org-acme")
        try offline.put(Data("{\"id\":\"s-broken\"}".utf8), table: ShareQueue.table, key: "s-broken")
        try queue(world.sheet).commit(record("s-1"))
        #expect(try queue(world.app).pending().map(\.id) == ["s-1"])
    }

    @Test("A file staged twice into one slot is the last one")
    func restaged() throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let sheet = try queue(world.sheet)
        _ = try sheet.stage("s-1", slot: 0, from: put("first.png", "first", in: world))
        #expect(try sheet.stage("s-1", slot: 0, from: put("second.png", "second!", in: world)) == 7)
        #expect(try Data(contentsOf: sheet.fileURL("s-1", slot: 0)) == Data("second!".utf8))
    }
}
