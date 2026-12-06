import Foundation
import Testing
@testable import LumenBoxPush

/// How an installation's push preferences are saved (`PushPreferenceSaves`, `INV-2701`): each save
/// one step under one lock, so that a save made outside the queue and a change that waited in it
/// cannot slip between each other's looking and their writing — in either order.
@Suite("The one lock under which an installation's push preferences are saved")
struct PushSaveOrderingTests {
    /// What the threads came to, in the order they came to it.
    private final class Order: @unchecked Sendable {
        private let lock = NSLock()
        private var words: [String] = []

        func note(_ word: String) {
            lock.withLock { words.append(word) }
        }

        var said: [String] { lock.withLock { words } }
    }

    @Test("A change that waited is written where nothing was saved after it joined, and not written where something was")
    func aWaitingChange() throws {
        let saves = PushPreferenceSaves()
        let joinedAfter = saves.outsideSaves("c")
        #expect(try saves.savingAWaitingChange("c", joinedAfter: joinedAfter) { true } == true)
        // An outside save after it joined: the later wish.
        #expect(try saves.savingOutsideQueue("c") { true })
        #expect(saves.outsideSaves("c") == joinedAfter + 1)
        #expect(try saves.savingAWaitingChange("c", joinedAfter: joinedAfter) { true } == nil, "overtaken: not written")
        // A change that joined after that save is written.
        #expect(try saves.savingAWaitingChange("c", joinedAfter: joinedAfter + 1) { true } == true)
        // Another installation's saves are its own.
        #expect(saves.outsideSaves("elsewhere") == 0)
        // A change saved on the queue's own order moves no count.
        #expect(try saves.savingInQueue("c") { true })
        #expect(saves.outsideSaves("c") == joinedAfter + 1)
    }

    @Test("A save the store would not take is not counted, and is said not taken")
    func notTaken() throws {
        let saves = PushPreferenceSaves()
        #expect(try saves.savingOutsideQueue("c") { false } == false)
        #expect(saves.outsideSaves("c") == 0)
        #expect(try saves.savingAWaitingChange("c", joinedAfter: 0) { false } == false)
        #expect(try saves.savingInQueue("c") { false } == false)
    }

    @Test("An outside save waits while a waiting change is inside its step, and has its own after")
    func theOutsideSaveWaits() throws {
        let saves = PushPreferenceSaves()
        let inside = DispatchSemaphore(value: 0)
        let letGo = DispatchSemaphore(value: 0)
        let secondDone = DispatchSemaphore(value: 0)
        let order = Order()
        DispatchQueue(label: "tests.waiting-change").async {
            _ = try? saves.savingAWaitingChange("c", joinedAfter: 0) {
                inside.signal()
                letGo.wait()
                order.note("waiting change")
                return true
            }
        }
        #expect(inside.wait(timeout: .now() + 10) == .success, "the waiting change is inside its step")
        DispatchQueue(label: "tests.outside-save").async {
            _ = try? saves.savingOutsideQueue("c") {
                order.note("outside save")
                return true
            }
            secondDone.signal()
        }
        #expect(secondDone.wait(timeout: .now() + 0.2) == .timedOut, "the outside save cannot have its step meanwhile")
        letGo.signal()
        #expect(secondDone.wait(timeout: .now() + 10) == .success)
        #expect(order.said == ["waiting change", "outside save"])
    }

    @Test("A waiting change waits while an outside save is inside its step — and, coming second, finds itself overtaken")
    func theWaitingChangeWaits() throws {
        let saves = PushPreferenceSaves()
        let inside = DispatchSemaphore(value: 0)
        let letGo = DispatchSemaphore(value: 0)
        let secondDone = DispatchSemaphore(value: 0)
        let order = Order()
        DispatchQueue(label: "tests.outside-save").async {
            _ = try? saves.savingOutsideQueue("c") {
                inside.signal()
                letGo.wait()
                return true
            }
        }
        #expect(inside.wait(timeout: .now() + 10) == .success, "the outside save is inside its step")
        DispatchQueue(label: "tests.waiting-change").async {
            let written = try? saves.savingAWaitingChange("c", joinedAfter: 0) {
                order.note("written")
                return true
            }
            order.note(written == nil ? "overtaken" : "not overtaken")
            secondDone.signal()
        }
        #expect(secondDone.wait(timeout: .now() + 0.2) == .timedOut, "the waiting change cannot have its step meanwhile")
        letGo.signal()
        #expect(secondDone.wait(timeout: .now() + 10) == .success)
        // It joined before the outside save, and has its step only after: overtaken, not written.
        #expect(order.said == ["overtaken"])
        #expect(saves.outsideSaves("c") == 1)
    }
}
