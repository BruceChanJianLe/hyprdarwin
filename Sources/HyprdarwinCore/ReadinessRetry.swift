import Foundation

/// When to ask an app again that does not answer Accessibility yet. An app
/// still launching (as many are at login, starting alongside hyprdarwin)
/// refuses the observer or fails to list its windows for a while, then
/// answers. It is asked again often at first, so its windows are tiled
/// within a fraction of a second of it answering, then less often, and not
/// at all after `giveUpAfter` (the periodic re-list still covers it). An app
/// that answers costs nothing here.
public struct ReadinessRetry {
    /// The wait before each retry while the app has been failing for less
    /// than `fastPeriod`.
    public static let fastDelay: TimeInterval = 0.25
    public static let fastPeriod: TimeInterval = 5
    /// The wait before each retry after that.
    public static let slowDelay: TimeInterval = 1
    public static let giveUpAfter: TimeInterval = 60

    public enum Step: Equatable {
        case retry(after: TimeInterval)
        /// Failing for `giveUpAfter`: no more retries until it answers.
        case gaveUp
        /// Already given up; nothing to do.
        case exhausted
    }

    /// One run of failures, ended by `answered`.
    public struct Streak: Equatable {
        public var retries: Int
        public var waited: TimeInterval
    }

    private var since: Date?
    private var retries = 0
    private var gaveUp = false

    public init() {}

    /// The app did not answer at `now`.
    public mutating func failed(now: Date) -> Step {
        guard !gaveUp else { return .exhausted }
        let since = self.since ?? now
        self.since = since
        let waited = now.timeIntervalSince(since)
        guard waited < Self.giveUpAfter else {
            gaveUp = true
            return .gaveUp
        }
        retries += 1
        return .retry(after: waited < Self.fastPeriod ? Self.fastDelay : Self.slowDelay)
    }

    /// The app answered at `now`. Returns the run of failures this ends,
    /// if there was one.
    public mutating func answered(now: Date) -> Streak? {
        defer {
            since = nil
            retries = 0
            gaveUp = false
        }
        guard let since else { return nil }
        return Streak(retries: retries, waited: now.timeIntervalSince(since))
    }

    public var isFailing: Bool { since != nil }
}
