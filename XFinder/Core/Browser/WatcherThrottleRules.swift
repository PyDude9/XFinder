import Foundation

/// XF-T42 W2 — Adaptive debounce + max-wait / throttle rules for `DirectoryWatcher`.
/// Guarantees bounded refresh cadence on huge folders while preventing starvation under continuous event storms.
/// Pure Foundation-only; symlinked into `Tests/XFinderLogicTests`.
enum WatcherThrottleRules {
    struct Window: Equatable, Sendable {
        let debounceSeconds: TimeInterval
        let maxWaitSeconds: TimeInterval
    }

    /// Adaptive window by open folder size:
    /// - `< 5_000`: trailing 80 ms debounce capped by a 250 ms max-wait ceiling.
    /// - `5_000 ..< 25_000`: 300 ms fixed throttle window.
    /// - `>= 25_000`: 700 ms fixed throttle window.
    static func window(forEntryCount entryCount: Int) -> Window {
        if entryCount >= 25_000 {
            return Window(debounceSeconds: 0.70, maxWaitSeconds: 0.70)
        }
        if entryCount >= 5_000 {
            return Window(debounceSeconds: 0.30, maxWaitSeconds: 0.30)
        }
        return Window(debounceSeconds: 0.08, maxWaitSeconds: 0.25)
    }

    enum Decision: Equatable, Sendable {
        /// Fire immediately on this event (max-wait ceiling has already elapsed).
        case fireNow
        /// Keep the already-scheduled timer untouched (prevents starvation when events arrive every few ms).
        case keepExistingTimer
        /// Cancel any prior timer and schedule a new fire after `delay` seconds (at `fireAt`).
        case schedule(delay: TimeInterval, fireAt: TimeInterval)
    }

    struct Scheduler: Equatable, Sendable {
        private static let epsilon: TimeInterval = 0.000_5

        private(set) var windowStart: TimeInterval? = nil
        private(set) var scheduledFireAt: TimeInterval? = nil
        private(set) var lastFireAt: TimeInterval? = nil

        init() {}

        mutating func recordEvent(at now: TimeInterval, entryCount: Int) -> Decision {
            let win: Window = WatcherThrottleRules.window(forEntryCount: entryCount)
            let start: TimeInterval
            if let existingStart: TimeInterval = windowStart {
                start = existingStart
            } else {
                start = now
                windowStart = now
            }

            let trailing: TimeInterval = now + win.debounceSeconds
            let ceiling: TimeInterval = start + win.maxWaitSeconds
            var deadline: TimeInterval = min(trailing, ceiling)
            if let last: TimeInterval = lastFireAt {
                let minNext: TimeInterval = last + win.debounceSeconds
                if win.debounceSeconds == win.maxWaitSeconds && deadline < minNext {
                    deadline = minNext
                }
            }

            if deadline <= now + Self.epsilon {
                noteFired(at: now)
                return .fireNow
            }

            if let currentScheduled: TimeInterval = scheduledFireAt,
               abs(deadline - currentScheduled) <= Self.epsilon {
                return .keepExistingTimer
            }

            scheduledFireAt = deadline
            return .schedule(delay: max(0, deadline - now), fireAt: deadline)
        }

        mutating func noteFired(at now: TimeInterval) {
            windowStart = nil
            scheduledFireAt = nil
            lastFireAt = now
        }

        mutating func reset() {
            windowStart = nil
            scheduledFireAt = nil
            lastFireAt = nil
        }
    }
}
