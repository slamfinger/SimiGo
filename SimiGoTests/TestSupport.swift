import XCTest

/// Shared concurrency-test helpers (RuntimeLifecycleGate / PrefillScheduler / integration tests).
struct TestTimeout: Error {}

/// operation result mailbox: delivered exactly once (first wins), then wakes waiters.
///
/// Using a mailbox instead of a direct `await operationTask.value` makes "operation converges" and
/// "timer fires" really race: a direct await value blocks until the operation converges, so the
/// timer never gets to fire and the timeout is decorative.
private final class ResultMailbox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<T, Error>?
    let delivered = TestSignal()

    func deliver(_ result: Result<T, Error>) {
        lock.lock()
        let isFirst = (stored == nil)
        if isFirst { stored = result }
        lock.unlock()

        guard isFirst else { return }
        Task { await delivered.fire() }
    }

    func take() -> Result<T, Error>? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// Bounded wait: throw TestTimeout if the operation misses the deadline, so the test cannot hang.
///
/// Audit ②: cannot race with a task group — the group joins every child before leaving scope, so if
/// the operation ignores cancellation, `cancelAll()` leaves the group stuck in join; and cannot
/// poll `try? await operationTask.value` — await blocks until convergence, and `try?` would swallow
/// the operation's real error (CancellationError misreported as TestTimeout).
///
/// So this races unstructured: operation and timer each post to the mailbox on completion (first
/// wins) and the wrapper only waits for the mailbox. So whether or not the operation is
/// cooperative, the wrapper returns within the deadline; the operation's real result/error
/// propagates as-is (CancellationError included). After timeout the operation is cancelled; if it
/// still does not converge it is dropped as a zombie task — a necessary trade-off in tests.
func withTestTimeout<T: Sendable>(
    seconds: Double,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    let mailbox = ResultMailbox<T>()
    let nanoseconds = UInt64(seconds * 1_000_000_000)

    let operationTask = Task {
        do {
            mailbox.deliver(.success(try await operation()))
        } catch {
            mailbox.deliver(.failure(error))
        }
    }

    let timerTask = Task {
        try? await Task.sleep(nanoseconds: nanoseconds)
        operationTask.cancel()
        mailbox.deliver(.failure(TestTimeout()))
    }

    defer {
        timerTask.cancel()
        operationTask.cancel()
    }

    await mailbox.delivered.wait()

    guard let result = mailbox.take() else {
        throw TestTimeout()
    }
    return try result.get()
}

/// Cross-context handshake: fire records state (no waiter = not lost); wait returns or suspends.
actor TestSignal {
    private var signaled = false
    private var continuation: CheckedContinuation<Void, Never>?

    func fire() {
        signaled = true
        continuation?.resume()
        continuation = nil
    }

    func wait() async {
        if signaled { return }
        await withCheckedContinuation { self.continuation = $0 }
    }

    var fired: Bool { signaled }
}
