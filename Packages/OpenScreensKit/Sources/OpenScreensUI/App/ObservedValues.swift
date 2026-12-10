import Observation
import os

/// Reads the initial value and re-registers after each observed change.
func observedValues<Value: Sendable>(
    _ read: @escaping @MainActor @Sendable () -> Value?
) -> AsyncStream<Value> {
    let (stream, continuation) = AsyncStream<Value>.makeStream()
    let stopped = OSAllocatedUnfairLock(initialState: false)
    continuation.onTermination = { _ in stopped.withLock { $0 = true } }
    trackObservedValue(read, continuation: continuation, stopped: stopped)
    return stream
}

private func trackObservedValue<Value: Sendable>(
    _ read: @escaping @MainActor @Sendable () -> Value?,
    continuation: AsyncStream<Value>.Continuation,
    stopped: OSAllocatedUnfairLock<Bool>
) {
    guard !stopped.withLock({ $0 }) else { return }
    let value = withObservationTracking {
        read()
    } onChange: {
        // Read on the main actor after the mutation that triggered the callback.
        Task { @MainActor in
            trackObservedValue(read, continuation: continuation, stopped: stopped)
        }
    }

    if let value {
        continuation.yield(value)
    } else {
        continuation.finish()
    }
}
