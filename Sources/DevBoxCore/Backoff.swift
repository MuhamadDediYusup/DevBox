import Foundation

/// Polling helper: checks `condition` with exponential backoff (starting short,
/// capped at `maxInterval`) until it holds or `timeout` elapses. Fast readiness
/// is detected sooner than with a fixed sleep, while slow waits poll no more
/// often than the old fixed interval.
public enum Backoff {
    /// Pure schedule used by `wait`; exposed for tests.
    public static func nextInterval(_ current: TimeInterval, max maxInterval: TimeInterval) -> TimeInterval {
        Swift.min(Swift.max(current, 0.001) * 2, maxInterval)
    }

    @discardableResult
    public static func wait(timeout: TimeInterval,
                            initial: TimeInterval = 0.02,
                            maxInterval: TimeInterval = 0.25,
                            _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var interval = Swift.min(initial, maxInterval)
        while true {
            if condition() { return true }
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return false }
            usleep(useconds_t(Swift.min(interval, remaining) * 1_000_000))
            interval = nextInterval(interval, max: maxInterval)
        }
    }
}
