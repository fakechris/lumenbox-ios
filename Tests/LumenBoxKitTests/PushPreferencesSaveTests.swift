import LumenBoxPush
import Testing

@MainActor
struct PushPreferencesSaveTests {
    @Test func rapidPickerChangesOnlySendLatestTimes() async {
        let save = PushPreferencesSave(delay: .zero)
        var sent: [ConnectionPushPreferences] = []
        let sync: @MainActor (ConnectionPushPreferences) async throws -> Bool = {
            sent.append($0)
            return true
        }
        let first = save.submit(preferences("20:00"), debounced: true, sync: sync)
        let next = save.submit(preferences("21:00"), debounced: true, sync: sync)
        let last = save.submit(preferences("22:00"), debounced: true, sync: sync)
        #expect(save.status == .pending)
        await first.value
        await next.value
        await last.value
        #expect(sent == [preferences("22:00")])
        #expect(save.status == .synced)
    }

    @Test func failedSaveCanBeRetriedImmediately() async {
        enum Failure: Error { case unavailable }
        let save = PushPreferencesSave()
        let changed = preferences("22:00")
        await save.submit(changed) { _ in throw Failure.unavailable }.value
        #expect(save.status == .failed)
        await save.submit(changed) { value in
            #expect(value == changed)
            return false
        }.value
        #expect(save.status == .saved)
        await save.submit(changed) { _ in true }.value
        #expect(save.status == .synced)
    }

    private func preferences(_ start: String) -> ConnectionPushPreferences {
        ConnectionPushPreferences(level: .needsYouOnly, quietHours: QuietHoursPreference(
            startLocalTime: start, endLocalTime: "07:00", timezone: "UTC"
        ))
    }
}
