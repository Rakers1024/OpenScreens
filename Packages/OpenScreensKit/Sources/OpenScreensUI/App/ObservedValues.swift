import Observation

/// Reads the initial value and re-registers after each observed change.
/// The callback runs before the mutation, so each new read runs on the main actor.
func observedValues<Value: Sendable>(
    _ read: @escaping @MainActor @Sendable () -> Value?
) -> AsyncStream<Value> {
    let (stream, continuation) = AsyncStream<Value>.makeStream()

    @MainActor @Sendable func track() {
        let value = withObservationTracking {
            read()
        } onChange: {
            Task { @MainActor in track() }
        }

        if let value {
            continuation.yield(value)
        } else {
            continuation.finish()
        }
    }

    track()
    return stream
}
