import Foundation
import LumenBoxStorage
import Testing
import UniformTypeIdentifiers
@testable import LumenBoxAuth

/// How many are being read at once, kept by the slow file below.
private final class Within: @unchecked Sendable {
    private let lock = NSLock()
    private var now = 0
    private var most = 0

    func enter() {
        lock.lock()
        now += 1
        most = max(most, now)
        lock.unlock()
    }

    func leave() {
        lock.withLock { now -= 1 }
    }

    var peak: Int { lock.withLock { most } }
}

/// A file on its way from the other app: it arrives once the test lets it.
private final class Held: @unchecked Sendable {
    private let lock = NSLock()
    private var arrivedYet = false
    private let go = DispatchSemaphore(value: 0)

    var arrived: Bool { lock.withLock { arrivedYet } }

    func arrive() { lock.withLock { arrivedYet = true } }

    func waitToBeLetGo() { go.wait() }

    func letGo() { go.signal() }
}

/// What the share sheet reads of what the other app handed over, in its own process (`INV-3048`):
/// an address, words and files told apart; a file read into the share's directory as it is read,
/// one at a time; what is over the limit or cannot be read left out by itself; none read when the
/// sheet is short of memory.
@Suite("Share reading") struct ShareReaderTests {
    private struct World {
        let root: URL
        let queue: ShareQueue
        /// The sheet's store, over the installation's directory and keychain.
        let stores: [InstallationStore]
        /// The installation the share's queue belongs to, as the sheet is given it.
        let installation: (store: InstallationStore, connection: InstallationConnection)
        let keychain: InMemoryKeychainStore
    }

    /// The app's own store of the same installations — another process's, sharing the directory and
    /// the keychain and nothing in memory.
    private func theApp(_ world: World) throws -> InstallationStore {
        try InstallationStore(keychain: world.keychain, rootDirectory: world.root)
    }

    private func makeWorld() throws -> World {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let keychain = InMemoryKeychainStore()
        let store = try InstallationStore(keychain: keychain, rootDirectory: root)
        try store.addConnection(InstallationConnection(
            id: "org-acme", connId: "conn-acme", kind: .organisation,
            displayName: "Acme", serverOriginOrRelayURL: "https://acme.example.net"
        ))
        let connection = try #require(store.connection(byId: "org-acme"))
        return World(
            root: root, queue: ShareQueue(store: try store.offlineStore(forConnectionId: "org-acme")), stores: [store],
            installation: (store, connection), keychain: keychain
        )
    }

    /// A file the other app gives only once told to.
    private func heldFile(_ world: World, within held: Held) throws -> NSItemProvider {
        let url = world.root.appendingPathComponent("held-" + UUID().uuidString + ".pdf")
        try Data(repeating: 7, count: 3).write(to: url)
        let provider = NSItemProvider()
        provider.suggestedName = "held.pdf"
        provider.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [], visibility: .all) { completion in
            held.arrive()
            DispatchQueue.global().async {
                held.waitToBeLetGo()
                completion(url, true, nil)
            }
            return nil
        }
        return provider
    }

    private func text(_ words: String) -> NSItemProvider {
        NSItemProvider(object: words as NSString)
    }

    private func page(_ address: String, title: String?) -> NSItemProvider {
        let provider = NSItemProvider(object: URL(string: address)! as NSURL)
        provider.suggestedName = title
        return provider
    }

    /// A file the other app hands over, as the system does: by its address.
    private func handed(_ world: World, _ name: String, bytes: Int, suggested: String? = nil) throws -> NSItemProvider {
        let url = world.root.appendingPathComponent("handed-" + UUID().uuidString + "-" + name)
        try Data(repeating: 7, count: bytes).write(to: url)
        let provider = try #require(NSItemProvider(contentsOf: url))
        provider.suggestedName = suggested
        return provider
    }

    /// A file the other app gives only after a while, as one still being fetched is.
    private func slow(_ world: World, _ name: String, within: Within) throws -> NSItemProvider {
        let url = world.root.appendingPathComponent("slow-" + UUID().uuidString + "-" + name)
        try Data(repeating: 7, count: 3).write(to: url)
        let provider = NSItemProvider()
        provider.suggestedName = name
        provider.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [], visibility: .all) { completion in
            within.enter()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) {
                within.leave()
                completion(url, true, nil)
            }
            return nil
        }
        return provider
    }

    private var researcher: ShareTarget { .agent(id: "agent-1", name: "Researcher") }

    private func staged(_ world: World, _ shareId: String, _ slot: Int) -> Bool {
        (try? world.queue.fileURL(shareId, slot: slot)).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    @Test("A page, words, an image and a document are told apart and read in the order they came")
    func readInOrder() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let reader = ShareReader(queue: world.queue, installation: world.installation)
        let outcomes = await reader.read([
            page("https://example.net/a", title: "A page"),
            text("第一行\n第二行"),
            try handed(world, "photo.png", bytes: 9),
            try handed(world, "paper.pdf", bytes: 12),
        ], shareId: "s-1")

        #expect(outcomes == [
            .read(.link(url: "https://example.net/a", title: "A page")),
            .read(.text("第一行\n第二行")),
            .read(.file(ShareFile(name: "image.png", mimeType: "image/png", byteCount: 9, slot: 2))),
            .read(.file(ShareFile(name: "attachment.pdf", mimeType: "application/pdf", byteCount: 12, slot: 3))),
        ])
        #expect(try Data(contentsOf: world.queue.fileURL("s-1", slot: 2)) == Data(repeating: 7, count: 9))
        #expect(try Data(contentsOf: world.queue.fileURL("s-1", slot: 3)) == Data(repeating: 7, count: 12))
    }

    @Test("A name the other app gave is kept, with the type's ending where it has none")
    func namedByTheOtherApp() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let outcomes = await ShareReader(queue: world.queue, installation: world.installation).read([
            try handed(world, "x.png", bytes: 5, suggested: "Holiday"),
            try handed(world, "x.pdf", bytes: 5, suggested: "Report final.pdf"),
        ], shareId: "s-1")
        #expect(outcomes.map { if case .read(.file(let file)) = $0 { return file.name } else { return "?" } }
            == ["Holiday.png", "Report final.pdf"])
    }

    @Test("A text file is a file, not words")
    func textFileIsAFile() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        try Data("saved".utf8).write(to: world.root.appendingPathComponent("saved-note.txt"))
        let provider = try #require(NSItemProvider(contentsOf: world.root.appendingPathComponent("saved-note.txt")))
        let outcomes = await ShareReader(queue: world.queue, installation: world.installation).read([provider], shareId: "s-1")
        #expect(outcomes == [.read(.file(ShareFile(name: "attachment.txt", mimeType: "text/plain", byteCount: 5, slot: 0)))])
    }

    @Test("Short of memory no file is read, and it is said; words still are")
    func shortOfMemory() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let reader = ShareReader(queue: world.queue, installation: world.installation, available: { 1_024 }, reserve: 2_048)
        let outcomes = await reader.read([
            try handed(world, "photo.png", bytes: 9), text("still read"),
        ], shareId: "s-1")
        #expect(outcomes == [.refused(.lowMemory(item: "image.png")), .read(.text("still read"))])
        #expect(!staged(world, "s-1", 0))
    }

    @Test("Just enough memory left reads the file")
    func enoughMemory() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let reader = ShareReader(queue: world.queue, installation: world.installation, available: { 2_049 }, reserve: 2_048)
        let outcomes = await reader.read([try handed(world, "photo.png", bytes: 9)], shareId: "s-1")
        #expect(outcomes.count == 1)
        if case .refused = outcomes[0] { Issue.record("refused with memory to spare") }
    }

    @Test("What the other app cannot give is refused by itself, and the rest still goes")
    func unreadable() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let outcomes = await ShareReader(queue: world.queue, installation: world.installation).read([
            page("mailto:someone@example.net", title: nil), NSItemProvider(), text("goes"),
        ], shareId: "s-1")
        #expect(outcomes == [
            .refused(.unreadable(item: "mailto:someone@example.net")), .refused(.unreadable(item: "attachment")),
            .read(.text("goes")),
        ])
    }

    @Test("One item at a time: nothing is read while another is being read")
    func oneAtATime() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let within = Within()
        let providers = try (0..<4).map { try slow(world, "slow\($0).pdf", within: within) }
        let outcomes = await ShareReader(queue: world.queue, installation: world.installation).read(providers, shareId: "s-1")
        #expect(outcomes.count == 4)
        #expect(within.peak == 1)
    }

    @Test("The share is put in the queue: what goes is staged and written down; what is over the limit or past ten is said, each by itself, and not kept")
    func taken() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let providers = try (0..<9).map { try handed(world, "file\($0).pdf", bytes: 10) }
            + [try handed(world, "big.png", bytes: 10 * 1024 * 1024 + 1)]
            + (10..<12).map { try handed(world, "file\($0).pdf", bytes: 10) }
        let taken = try await ShareReader(queue: world.queue, installation: world.installation).take(
            providers, shareId: "s-1", sourceApp: "Files", note: "帮我总结", target: researcher,
            clientMessageId: "c-1", fileMessageId: "c-2", sessionID: nil, at: Date(timeIntervalSince1970: 0)
        )
        let record = try #require(taken.record)
        #expect(taken.notices == record.notices)

        #expect(record.files.count == 10)
        // The ninth slot was the image; the tenth file is kept, the eleventh is past ten.
        #expect(record.files.map(\.slot) == Array(0..<9) + [10])
        #expect(record.notices == [.tooLargeImage(item: "image.png"), .tooMany(item: "attachment.pdf")])
        #expect(record.words == "帮我总结")
        #expect(record.material.sourceApp == "Files")
        #expect(try world.queue.pending() == [record])
        for slot in [9, 11] {
            #expect(!staged(world, "s-1", slot))
        }
    }

    @Test("What could not be read is said in the record, and what could still goes")
    func refusalsTakenDown() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let taken = try await ShareReader(queue: world.queue, installation: world.installation, available: { 0 }).take(
            [NSItemProvider(), page("https://example.net/a", title: "A page"), try handed(world, "photo.png", bytes: 9)],
            shareId: "s-1", sourceApp: "Safari", note: "", target: researcher,
            clientMessageId: "c-1", fileMessageId: "c-2", sessionID: nil
        )
        let record = try #require(taken.record)
        #expect(record.material == ShareMaterial(sourceApp: "Safari", title: "A page", url: "https://example.net/a", text: nil))
        #expect(record.files.isEmpty)
        #expect(taken.notices == [.unreadable(item: "attachment"), .lowMemory(item: "image.png")])
        #expect(!staged(world, "s-1", 2))
    }

    @Test("Read in under the installation's lock: a share being read when the installation is wiped stages nothing afterwards")
    func wipedWhileReading() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let held = Held()
        let reader = ShareReader(queue: world.queue, installation: world.installation)
        let taking = Task {
            try await reader.take([try heldFile(world, within: held)], shareId: "s-1", sourceApp: "Files", note: "", target: researcher,
                                  clientMessageId: "c-1", fileMessageId: "c-2", sessionID: nil)
        }
        // The other app's file is on its way; the installation goes before it arrives — by the
        // app's own store of it, as another process has it, not by the sheet's.
        while !held.arrived { await Task.yield() }
        try theApp(world).wipeConnection(id: "org-acme")
        held.letGo()

        // Nothing was staged for it, so the directory the wipe took is not there again.
        await #expect(throws: ShareQueueError.installationGone) { try await taking.value }
        #expect(!FileManager.default.fileExists(atPath: world.root.appendingPathComponent("org-acme").path))
    }

    @Test("With the installation already gone nothing is read into it: said so, and nothing staged")
    func installationGoneFirst() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        try theApp(world).wipeConnection(id: "org-acme")
        let reader = ShareReader(queue: world.queue, installation: world.installation)
        await #expect(throws: ShareQueueError.installationGone) {
            try await reader.take(
                [try handed(world, "photo.png", bytes: 9), text("words")], shareId: "s-1", sourceApp: "Files", note: "", target: researcher,
                clientMessageId: "c-1", fileMessageId: "c-2", sessionID: nil
            )
        }
        #expect(!FileManager.default.fileExists(atPath: world.root.appendingPathComponent("org-acme").path))
    }

    @Test("A share not put in leaves nothing staged behind it")
    func failedPutLeavesNothing() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        // Its file staged, then the store closed under it: the record cannot be written, and the file does not stay.
        let store = try #require(world.stores.first)
        let url = world.root.appendingPathComponent("handed-" + UUID().uuidString)
        try Data(repeating: 7, count: 9).write(to: url)
        _ = try world.queue.stage("s-1", slot: 0, from: url)
        _ = try store.offlineStore(forConnectionId: "org-acme").close()
        #expect(throws: OfflineCacheError.closed) {
            try ShareReader(queue: world.queue, installation: world.installation).put(
                [.read(.file(ShareFile(name: "image.png", mimeType: "image/png", byteCount: 9, slot: 0)))],
                shareId: "s-1", sourceApp: "Files", note: "", target: researcher, clientMessageId: "c-1", fileMessageId: "c-2", sessionID: nil
            )
        }
        #expect(!FileManager.default.fileExists(atPath: world.root.appendingPathComponent("org-acme/shared/s-1").path))
    }

    @Test("Nothing that would go leaves nothing staged and nothing waiting")
    func nothingTaken() async throws {
        let world = try makeWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let provider = try handed(world, "empty.png", bytes: 0)
        let taken = try await ShareReader(queue: world.queue, installation: world.installation).take(
            [provider, text(" \n")], shareId: "s-1", sourceApp: "Files", note: "", target: researcher,
            clientMessageId: "c-1", fileMessageId: "c-2", sessionID: nil
        )
        #expect(taken.record == nil)
        // Why nothing would go is still said.
        #expect(taken.notices == [.empty(item: "image.png")])
        #expect(try world.queue.pending().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: world.root.appendingPathComponent("org-acme/shared/s-1").path))
    }
}
