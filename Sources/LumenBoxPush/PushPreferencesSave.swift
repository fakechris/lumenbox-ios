import Foundation
import Observation

@MainActor
@Observable
public final class PushPreferencesSave {
    public enum Status: Equatable {
        case pending, saving, synced, saved, failed
    }

    public private(set) var status: Status?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    private let delay: Duration

    public init(delay: Duration = .milliseconds(500)) {
        self.delay = delay
    }

    @discardableResult
    public func submit(
        _ preferences: ConnectionPushPreferences,
        debounced: Bool = false,
        sync: @escaping @MainActor (ConnectionPushPreferences) async throws -> Bool
    ) -> Task<Void, Never> {
        pending?.cancel()
        generation += 1
        let requested = generation
        status = debounced ? .pending : .saving
        let task = Task {
            if debounced {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard !Task.isCancelled, generation == requested else { return }
            pending = nil
            status = .saving
            let outcome: Status
            do {
                outcome = try await sync(preferences) ? .synced : .saved
            } catch {
                outcome = .failed
            }
            if generation == requested { status = outcome }
        }
        pending = task
        return task
    }
}
