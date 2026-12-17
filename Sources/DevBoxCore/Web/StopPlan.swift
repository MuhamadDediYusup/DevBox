import Foundation

/// Escalation plan for stopping a managed daemon: the gentle signal first,
/// then SIGKILL. Pure so it is testable without root.
public enum StopPlan {
    public struct Step: Equatable {
        public let signal: Int32
        public let wait: TimeInterval
        public init(signal: Int32, wait: TimeInterval) {
            self.signal = signal
            self.wait = wait
        }
    }

    public static let killWait: TimeInterval = 2

    public static func steps(gentle: Int32, timeout: TimeInterval) -> [Step] {
        let first = Step(signal: gentle, wait: max(0, timeout))
        guard gentle != SIGKILL else { return [first] }
        return [first, Step(signal: SIGKILL, wait: killWait)]
    }
}
