import Observation

/// Shares one computed value between the views of a single update, such as a tab and the footer.
@MainActor @Observable final class UpdateCache<Value> {
    private var revision = 0
    @ObservationIgnored private var shared: Value?

    func value(_ make: () -> Value) -> Value {
        // Every reader depends on the revision, also when it gets the shared value.
        _ = revision
        if let shared { return shared }
        let value = withObservationTracking(make) { [weak self] in
            MainActor.assumeIsolated { self?.shared = nil; self?.revision += 1 }
        }
        shared = value
        // Files can change without the model, so share the value only within one update.
        Task { shared = nil }
        return value
    }
}
