/// Decisions for the short foreground handoff grace period.
/// A tick can sample `now` before requestActivation records `startedAt`.
/// Treat that stale sample as not expired instead of subtracting UInt64 values
/// in the wrong order and trapping the whole application.
enum TargetActivationTiming {
    static func shouldStop(isFrontmost: Bool, wasConfirmed: Bool,
                           startedAt: UInt64, now: UInt64,
                           timeoutNs: UInt64 = 750_000_000) -> Bool {
        if isFrontmost { return false }
        if wasConfirmed { return true }
        guard now >= startedAt else { return false }
        return now - startedAt > timeoutNs
    }
}
