import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxPush

/// The app behind the device's lock (`INV-2701`), and every installation's notifications at once.
@Suite("The app's own lock and the notifications' one switch")
struct AppSettingsTests {
    private struct Refused: Error {}

    /// The system, answering each ask from a line of answers; an empty line lets the person through.
    private final class System: @unchecked Sendable {
        private let lock = NSLock()
        private var line: [Error?] = []
        private var asked = 0
        private var prompts: [String] = []

        func willAnswer(_ error: Error?) { lock.withLock { line.append(error) } }
        func answer(reason: String) throws {
            try lock.withLock {
                asked += 1
                prompts.append(reason)
                if line.isEmpty { return }
                if let error = line.removeFirst() { throw error }
            }
        }
        var asks: Int { lock.withLock { asked } }
        var reasons: [String] { lock.withLock { prompts } }
    }

    /// A defaults of its own, gone with the test.
    private func defaults() -> (UserDefaults, String) {
        let name = "settings-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return (defaults, name)
    }

    @MainActor
    private func makeLock(_ defaults: UserDefaults, _ system: System) -> AppLock {
        AppLock(defaults: defaults) { reason in try system.answer(reason: reason) }
    }

    @MainActor
    @Test("Off: never covered, whoever comes to the front or leaves it")
    func lockOff() async {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let system = System()
        let lock = makeLock(suite, system)
        #expect(!lock.enabled)
        #expect(lock.state == .open)
        await lock.cameToFront(reason: "Open LumenBox")
        lock.wentToBack()
        #expect(lock.state == .open)
        #expect(system.asks == 0)
    }

    @MainActor
    @Test("On: covered from the first frame, and open once the person is recognised")
    func lockOn() async {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let system = System()
        let lock = makeLock(suite, system)
        lock.setEnabled(true)
        #expect(lock.enabled)
        #expect(lock.state == .locked)
        await lock.cameToFront(reason: "Open LumenBox")
        #expect(lock.state == .open)
        #expect(system.asks == 1)
        #expect(system.reasons == ["Open LumenBox"])
        // Already open in the front: coming again asks nothing.
        await lock.cameToFront(reason: "Open LumenBox")
        #expect(system.asks == 1)
    }

    @MainActor
    @Test("Refused or dismissed: it stays covered, and coming to the front again asks nothing — one dismissed would raise another — until asked")
    func lockRefused() async {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let system = System()
        system.willAnswer(Refused())
        let lock = makeLock(suite, system)
        lock.setEnabled(true)
        await lock.cameToFront(reason: "Open LumenBox")
        #expect(lock.state == .locked)
        // Back in front is not a coming from behind: no second prompt unasked.
        await lock.cameToFront(reason: "Open LumenBox")
        #expect(lock.state == .locked)
        #expect(system.asks == 1)
        await lock.unlock(reason: "Open LumenBox")
        #expect(lock.state == .open)
        #expect(system.asks == 2)
    }

    @MainActor
    @Test("Leaving the front covers it again, so the system's snapshot shows nothing of it; once recognised is not for good")
    func lockAgain() async {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let system = System()
        let lock = makeLock(suite, system)
        lock.setEnabled(true)
        await lock.cameToFront(reason: "Open LumenBox")
        #expect(lock.state == .open)
        lock.wentToBack()
        #expect(lock.state == .locked)
        system.willAnswer(Refused())
        await lock.cameToFront(reason: "Open LumenBox")
        #expect(lock.state == .locked)
        // From behind once more: asked again.
        lock.wentToBack()
        await lock.cameToFront(reason: "Open LumenBox")
        #expect(lock.state == .open)
        #expect(system.asks == 3)
    }

    @MainActor
    @Test("Turning it off uncovers at once; on or off is remembered at the next launch")
    func lockRemembered() async {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let system = System()
        let lock = makeLock(suite, system)
        lock.setEnabled(true)
        await lock.cameToFront(reason: "Open LumenBox")
        lock.wentToBack()
        #expect(lock.state == .locked)
        lock.setEnabled(false)
        #expect(lock.state == .open)

        let again = makeLock(suite, system)
        #expect(!again.enabled)
        #expect(again.state == .open)
        again.setEnabled(true)
        let later = makeLock(suite, system)
        #expect(later.enabled)
        #expect(later.state == .locked, "covered from the first frame")
    }

    @Test("The one switch is on while an installation at least is not off")
    func switchIsOn() {
        #expect(PushMasterSwitch.isOn(levels: []) == false)
        #expect(PushMasterSwitch.isOn(levels: [.off]) == false)
        #expect(PushMasterSwitch.isOn(levels: [.off, .needsYouOnly]))
        #expect(PushMasterSwitch.isOn(levels: [.needsYouAndCompletions]))
    }

    @Test("Turning it off remembers each level by its pairing and turns everything off; turning it on gives them back")
    func switchOffAndOn() {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let master = PushMasterSwitch(defaults: suite)
        let off = master.turningOff(["c-1": .needsYouAndCompletions, "c-2": .off])
        #expect(off == ["c-1": .off, "c-2": .off])
        #expect(PushMasterSwitch.isOn(levels: Array(off.values)) == false)
        // Another turn, another instance over the same defaults: what was remembered is there.
        let on = PushMasterSwitch(defaults: suite).turningOn(connIds: ["c-1", "c-2"])
        #expect(on == ["c-1": .needsYouAndCompletions, "c-2": .off])
        #expect(PushMasterSwitch.isOn(levels: Array(on.values)))
    }

    @Test("An installation nothing is remembered for has the default; one remembered off stays off while another goes on")
    func switchDefaults() {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let master = PushMasterSwitch(defaults: suite)
        #expect(master.turningOn(connIds: ["new"]) == ["new": ConnectionPushPreferences().level])

        _ = master.turningOff(["c-1": .off, "c-2": .needsYouOnly])
        #expect(master.turningOn(connIds: ["c-1", "c-2"]) == ["c-1": .off, "c-2": .needsYouOnly])
    }

    @Test("Everything off before: turning on must turn something on, so each has the default")
    func switchAllOff() {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let master = PushMasterSwitch(defaults: suite)
        _ = master.turningOff(["c-1": .off, "c-2": .off])
        let all = master.turningOn(connIds: ["c-1", "c-2"])
        let defaultLevel = ConnectionPushPreferences().level
        #expect(all == ["c-1": defaultLevel, "c-2": defaultLevel])
    }

    @Test("What was remembered for a connection no longer on the phone is forgotten; a connection paired again is not handed the one before's")
    func switchForgetting() {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let master = PushMasterSwitch(defaults: suite)
        _ = master.turningOff(["c-1": .needsYouOnly, "c-2": .needsYouAndCompletions])
        master.forgetting(but: ["c-1"])
        #expect(master.turningOn(connIds: ["c-1", "c-2"]) == ["c-1": .needsYouOnly, "c-2": ConnectionPushPreferences().level])
        // Keyed by the pairing: a Mac paired over another has another `connId`.
        #expect(master.turningOn(connIds: ["c-3"]) == ["c-3": ConnectionPushPreferences().level])
    }
}
