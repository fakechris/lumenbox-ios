import Foundation
import Testing
@testable import LumenBoxAuth
@testable import LumenBoxPush
import LumenBoxStorage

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

    /// The system, holding each prompt until let go — as it does while the app is not there to
    /// see it end. What is waited for is a prompt held now, never a prompt merely begun: a wait
    /// answered by a prompt let go before would find nothing to let go of, and hang.
    private actor Held {
        private var hold: CheckedContinuation<Void, Never>?
        private var waitingForAPrompt: [CheckedContinuation<Void, Never>] = []

        func answer() async {
            await withCheckedContinuation { continuation in
                hold = continuation
                waitingForAPrompt.forEach { $0.resume() }
                waitingForAPrompt = []
            }
        }

        /// Returns once a prompt is held.
        func waitUntilHeld() async {
            if hold != nil { return }
            await withCheckedContinuation { waitingForAPrompt.append($0) }
        }

        func letGo() {
            hold?.resume()
            hold = nil
        }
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
    @Test("Refused or dismissed: it stays covered, and — while the app stays in the front — coming to the front again asks nothing, one dismissed would raise another, until asked; leaving the front and returning asks again")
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
        // From behind once more: asked again — a refusal holds for as long as the app stays in
        // the front, and no longer.
        lock.wentToBack()
        await lock.cameToFront(reason: "Open LumenBox")
        #expect(lock.state == .open)
        #expect(system.asks == 3)
    }

    @MainActor
    @Test("An answer that comes back after the app left the front opens nothing: the prompt it answered was settled over")
    func lateAnswerAfterLeaving() async {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let system = Held()
        let lock = AppLock(defaults: suite) { _ in await system.answer() }
        lock.setEnabled(true)
        let asking = Task { await lock.cameToFront(reason: "Open LumenBox") }
        await system.waitUntilHeld()
        #expect(lock.state == .asking)
        // The app leaves the front while the system is asking: covered, and to be asked again on
        // its return.
        lock.wentToBack()
        #expect(lock.state == .locked)
        // The system says yes to the prompt that was under way.
        await system.letGo()
        _ = await asking.value
        #expect(lock.state == .locked, "a yes that comes back late opens nothing")

        // Back in front: asked again, and opened by that answer alone.
        let again = Task { await lock.cameToFront(reason: "Open LumenBox") }
        await system.waitUntilHeld()
        #expect(lock.state == .asking)
        await system.letGo()
        _ = await again.value
        #expect(lock.state == .open)
    }

    @MainActor
    @Test("An answer to the prompt of before the lock was turned off and on again opens nothing either")
    func lateAnswerAfterTurning() async {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let system = Held()
        let lock = AppLock(defaults: suite) { _ in await system.answer() }
        lock.setEnabled(true)
        let asking = Task { await lock.cameToFront(reason: "Open LumenBox") }
        await system.waitUntilHeld()
        lock.setEnabled(false)
        #expect(lock.state == .open)
        lock.setEnabled(true)
        #expect(lock.state == .locked)
        await system.letGo()
        _ = await asking.value
        #expect(lock.state == .locked)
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

    @Test("Turning it off remembers each level by its pairing and its sign-in and turns everything off; turning it on gives them back")
    func switchOffAndOn() {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let master = PushMasterSwitch(defaults: suite)
        let first = PushPairing(connId: "c-1", sessionID: UUID())
        let second = PushPairing(connId: "c-2", sessionID: UUID())
        let off = master.turningOff([first: .needsYouAndCompletions, second: .off])
        #expect(off == [first: .off, second: .off])
        #expect(PushMasterSwitch.isOn(levels: Array(off.values)) == false)
        // Another turn, another instance over the same defaults: what was remembered is there.
        let on = PushMasterSwitch(defaults: suite).turningOn(pairings: [first, second])
        #expect(on == [first: .needsYouAndCompletions, second: .off])
        #expect(PushMasterSwitch.isOn(levels: Array(on.values)))
    }

    @Test("An installation nothing is remembered for has the default; one remembered off stays off while another goes on")
    func switchDefaults() {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let master = PushMasterSwitch(defaults: suite)
        let new = PushPairing(connId: "new", sessionID: UUID())
        #expect(master.turningOn(pairings: [new]) == [new: ConnectionPushPreferences().level])

        let first = PushPairing(connId: "c-1", sessionID: UUID())
        let second = PushPairing(connId: "c-2", sessionID: UUID())
        _ = master.turningOff([first: .off, second: .needsYouOnly])
        #expect(master.turningOn(pairings: [first, second]) == [first: .off, second: .needsYouOnly])
    }

    @Test("Everything off before: turning on must turn something on, so each has the default")
    func switchAllOff() {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let master = PushMasterSwitch(defaults: suite)
        let first = PushPairing(connId: "c-1", sessionID: UUID())
        let second = PushPairing(connId: "c-2", sessionID: UUID())
        _ = master.turningOff([first: .off, second: .off])
        let all = master.turningOn(pairings: [first, second])
        let defaultLevel = ConnectionPushPreferences().level
        #expect(all == [first: defaultLevel, second: defaultLevel])
    }

    @Test("What was remembered for an installation no longer on the phone is forgotten; a Mac paired over another has another `connId`")
    func switchForgetting() {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let master = PushMasterSwitch(defaults: suite)
        let first = PushPairing(connId: "c-1", sessionID: UUID())
        let gone = PushPairing(connId: "c-2", sessionID: UUID())
        let other = PushPairing(connId: "c-3", sessionID: UUID())
        _ = master.turningOff([first: .needsYouOnly, gone: .needsYouAndCompletions])
        master.forgetting(but: [first, other])
        #expect(master.turningOn(pairings: [first, gone, other]) == [first: .needsYouOnly, gone: ConnectionPushPreferences().level, other: ConnectionPushPreferences().level])
    }

    @Test("Signed in again in place — the same pairing under another sign-in — an organisation is not handed the level remembered for the one before")
    func switchSignedInAgain() {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let master = PushMasterSwitch(defaults: suite)
        let before = PushPairing(connId: "c-org", sessionID: UUID())
        let after = PushPairing(connId: "c-org", sessionID: UUID())
        _ = master.turningOff([before: .needsYouOnly])
        // The sign-in not changed: what was remembered is the organisation's own.
        #expect(master.turningOn(pairings: [before]) == [before: .needsYouOnly])
        #expect(master.turningOn(pairings: [after]) == [after: ConnectionPushPreferences().level], "the default, as for a new sign-in")
        // Met under its new sign-in, the one before's goes.
        master.forgetting(but: [after])
        #expect(master.turningOn(pairings: [before]) == [before: ConnectionPushPreferences().level])
    }

    @Test("An organisation is keyed by its pairing and its sign-in, as it stands")
    func pairing() {
        let session = UUID()
        let connection = InstallationConnection(
            id: "org-pairing",
            connId: "c_pairing",
            kind: .organisation,
            displayName: "Org",
            serverOriginOrRelayURL: "https://org.example",
            installationSessionID: session
        )
        #expect(PushPairing(connection) == PushPairing(connId: "c_pairing", sessionID: session))
        // Signed in again: another pairing.
        let again = InstallationConnection(
            id: connection.id, connId: connection.connId, kind: connection.kind, displayName: connection.displayName,
            serverOriginOrRelayURL: connection.serverOriginOrRelayURL, installationSessionID: UUID()
        )
        #expect(PushPairing(again) != PushPairing(connection))
    }

    @Test("What an installation took is kept under its sign-in, and covers only what stands on this phone: signed in again it is untold until told, and a change made since is not covered by what was taken before")
    func told() {
        let (suite, name) = defaults()
        defer { suite.removePersistentDomain(forName: name) }
        let told = PushToldLedger(defaults: suite)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let pairing = PushPairing(connId: "c-org", sessionID: UUID())
        let signedInAgain = PushPairing(connId: "c-org", sessionID: UUID())
        let taken = ConnectionPushPreferences(level: .needsYouAndCompletions)
        #expect(told.toldAt(pairing, preferences: taken) == nil, "never told")

        told.note(pairing, took: taken, at: start)
        #expect(told.toldAt(pairing, preferences: taken) == start)
        #expect(told.toldAt(signedInAgain, preferences: taken) == nil, "signed in again: untold until told in that sign-in")
        // Changed on this phone since, not yet taken: what was taken does not cover it.
        #expect(told.toldAt(pairing, preferences: ConnectionPushPreferences(level: .off)) == nil)

        // Read back by another instance over the same defaults.
        #expect(PushToldLedger(defaults: suite).toldAt(pairing, preferences: taken) == start)

        // Changed here: what was taken before is forgotten — so that a change back to it finds
        // nothing standing, where the telling of the change failed on the way — and is not said
        // again until told. Another installation's taking is not touched.
        let other = PushPairing(connId: "c-other", sessionID: UUID())
        told.note(other, took: taken, at: start)
        told.forget(pairing)
        #expect(told.toldAt(pairing, preferences: taken) == nil)
        #expect(told.toldAt(other, preferences: taken) == start)
        told.note(pairing, took: taken, at: start.addingTimeInterval(60))
        #expect(told.toldAt(pairing, preferences: taken) == start.addingTimeInterval(60))

        // Gone with the sign-in.
        told.forgetting(but: [signedInAgain])
        #expect(told.toldAt(pairing, preferences: taken) == nil)
        #expect(told.toldAt(other, preferences: taken) == nil)
    }
}
