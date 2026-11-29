import Foundation
import Testing
@testable import HyprdarwinCore

private let start = Date(timeIntervalSinceReferenceDate: 0)

private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

/// When an app that fails from 0 s and answers from `answersAt` is first
/// asked successfully, following the retry schedule.
private func firstAnswer(answersAt: TimeInterval) -> TimeInterval? {
    var retry = ReadinessRetry()
    var now: TimeInterval = 0
    while now < answersAt {
        guard case .retry(let delay) = retry.failed(now: at(now)) else { return nil }
        now += delay
    }
    return now
}

@Suite struct ReadinessRetryTests {
    @Test func asksOftenAtFirstThenLessOftenThenGivesUp() {
        var retry = ReadinessRetry()
        #expect(!retry.isFailing)
        #expect(retry.failed(now: at(0)) == .retry(after: 0.25))
        #expect(retry.isFailing)
        #expect(retry.failed(now: at(4.9)) == .retry(after: 0.25))
        #expect(retry.failed(now: at(5)) == .retry(after: 1))
        #expect(retry.failed(now: at(59.9)) == .retry(after: 1))
        #expect(retry.failed(now: at(60)) == .gaveUp)
        #expect(retry.failed(now: at(70)) == .exhausted)
    }

    @Test func answeringEndsTheStreakAndStartsAfresh() {
        var retry = ReadinessRetry()
        #expect(retry.answered(now: at(0)) == nil, "an app that always answered has no streak")
        _ = retry.failed(now: at(1))
        _ = retry.failed(now: at(1.25))
        #expect(retry.answered(now: at(1.5)) == ReadinessRetry.Streak(retries: 2, waited: 0.5))
        #expect(!retry.isFailing)
        _ = retry.failed(now: at(100))
        _ = retry.failed(now: at(161))
        #expect(retry.failed(now: at(162)) == .exhausted)
        #expect(retry.answered(now: at(163)) == ReadinessRetry.Streak(retries: 1, waited: 63))
        #expect(retry.failed(now: at(200)) == .retry(after: 0.25), "given up only until it answers")
    }

    /// The login case: an app started with hyprdarwin answers Accessibility
    /// only after a few seconds. Its windows are listed within a quarter
    /// second of it answering during the first 5 s, and within a second
    /// after that; the doubling probe backoff this replaces could leave it
    /// untiled for up to 4 s, and past 7.75 s until the 10 s re-list.
    @Test func appAnsweringLateIsListedSoonAfter() {
        for tenths in 1...590 {
            let answersAt = TimeInterval(tenths) / 10
            guard let listed = firstAnswer(answersAt: answersAt) else {
                Issue.record("gave up on an app that answers at \(answersAt) s")
                continue
            }
            let bound = answersAt < ReadinessRetry.fastPeriod ? ReadinessRetry.fastDelay : ReadinessRetry.slowDelay
            #expect(listed - answersAt <= bound + 1e-9, "answers at \(answersAt) s, listed at \(listed) s")
        }
    }
}
