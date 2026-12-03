import Foundation

public enum PushOperationDeadline {
    public static func run<Value: Sendable>(
        timeout: Duration,
        fallback: Value,
        operation: @escaping @Sendable () async -> Value
    ) async -> Value {
        await PushOperationRace<Value>().run(timeout: timeout, fallback: fallback, operation: operation)
    }
}

private final class PushOperationRace<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var operationTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?

    func run(
        timeout: Duration,
        fallback: Value,
        operation: @escaping @Sendable () async -> Value
    ) async -> Value {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock { self.continuation = continuation }
                guard !Task.isCancelled else {
                    finish(fallback)
                    return
                }
                let operationTask = Task { self.finish(await operation()) }
                let timeoutTask = Task {
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    self.finish(fallback)
                }
                let alreadyFinished = lock.withLock { () -> Bool in
                    guard self.continuation != nil else { return true }
                    self.operationTask = operationTask
                    self.timeoutTask = timeoutTask
                    return false
                }
                if alreadyFinished {
                    operationTask.cancel()
                    timeoutTask.cancel()
                }
            }
        } onCancel: {
            finish(fallback)
        }
    }

    private func finish(_ value: Value) {
        let completion = lock.withLock {
            () -> (CheckedContinuation<Value, Never>?, Task<Void, Never>?, Task<Void, Never>?) in
            guard let continuation else { return (nil, nil, nil) }
            self.continuation = nil
            let operationTask = self.operationTask
            let timeoutTask = self.timeoutTask
            self.operationTask = nil
            self.timeoutTask = nil
            return (continuation, operationTask, timeoutTask)
        }
        completion.1?.cancel()
        completion.2?.cancel()
        completion.0?.resume(returning: value)
    }
}
