import Foundation

/// How an operation run against a deadline ended.
public enum DeadlineOutcome<T: Sendable>: Sendable {
    case value(T)
    case failed(String)
    case timedOut
}

/// Runs `operation`; reports its value, its error, or that `deadline` passed first.
/// Unlike a task group, it does not wait for an operation that ignores cancellation (MT-06).
public func withDeadline<T: Sendable>(
    _ deadline: Duration, _ operation: @escaping @Sendable () async throws -> T
) async -> DeadlineOutcome<T> {
    let once = ResumeOnce<DeadlineOutcome<T>>()
    return await withCheckedContinuation { (cont: CheckedContinuation<DeadlineOutcome<T>, Never>) in
        once.set(cont)
        let work = Task {
            do {
                once.resume(.value(try await operation()))
            } catch {
                once.resume(.failed(String(describing: error)))
            }
        }
        Task {
            try? await Task.sleep(for: deadline)
            if once.resume(.timedOut) { work.cancel() }
        }
    }
}

final class ResumeOnce<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<T, Never>?
    private var done = false

    func set(_ c: CheckedContinuation<T, Never>) {
        lock.lock()
        cont = c
        lock.unlock()
    }

    @discardableResult
    func resume(_ value: T) -> Bool {
        lock.lock()
        guard !done, let c = cont else {
            lock.unlock()
            return false
        }
        done = true
        cont = nil
        lock.unlock()
        c.resume(returning: value)
        return true
    }
}
