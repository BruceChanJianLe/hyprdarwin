import Foundation
import Testing
@testable import Hyprdarwin

/// What happened to a watched app, in order.
private final class History {
    var events: [String] = []
}

/// Stands in for NSRunningApplication: a KVO-observable launch flag, and a
/// `removeObserver(_:forKeyPath:)` override like the one that crashed
/// 0.4.3 when it ran while the app was deallocating.
private final class FakeApp: NSObject {
    @objc dynamic var isFinishedLaunching = false
    private let history: History

    init(_ history: History) { self.history = history }

    override func removeObserver(_ observer: NSObject, forKeyPath keyPath: String) {
        history.events.append("observer removed")
        super.removeObserver(observer, forKeyPath: keyPath)
    }

    deinit { history.events.append("deallocated") }
}

/// Run the main queue (where the watch reports) until `done` or a timeout.
@MainActor
private func waitUntil(_ done: () -> Bool) async throws {
    for _ in 0..<200 where !done() {
        try await Task.sleep(for: .milliseconds(10))
    }
}

@MainActor
@Suite struct LaunchWatchTests {
    /// AppKit releases the NSRunningApplication it hands out right away:
    /// the watch is then the only one holding it.
    private func watchUnheldApp(_ history: History, onFinish: @escaping () -> Void = {}) -> (LaunchWatch<FakeApp>, () -> FakeApp?) {
        let app = FakeApp(history)
        weak let weakApp = app
        let watch = LaunchWatch(app, finished: \.isFinishedLaunching, onFinish: onFinish)
        return (watch, { weakApp })
    }

    @Test func keepsTheAppUntilTheWatchEnds() {
        let history = History()
        let (watch, app) = watchUnheldApp(history)
        // 0.4.3 let the app go here, with its observation still registered
        #expect(app() != nil)
        #expect(history.events.isEmpty)
        withExtendedLifetime(watch) {}
    }

    /// The app quits (or is detached) before it finishes launching.
    @Test func cancelRemovesTheObservationBeforeLettingGoOfTheApp() {
        let history = History()
        let (watch, app) = watchUnheldApp(history)
        watch.cancel()
        #expect(history.events == ["observer removed", "deallocated"])
        #expect(app() == nil)
        watch.cancel()
        #expect(history.events == ["observer removed", "deallocated"])
    }

    /// The watch is dropped without a cancel (WindowSource.stop clears them all).
    @Test func releasingTheWatchRemovesTheObservationFirst() {
        let history = History()
        var (watch, app): (LaunchWatch<FakeApp>?, () -> FakeApp?) = watchUnheldApp(history)
        watch = nil
        #expect(history.events == ["observer removed", "deallocated"])
        #expect(app() == nil)
        _ = watch
    }

    @Test func finishingReportsOnceThenRemovesTheObservationBeforeLettingGoOfTheApp() async throws {
        let history = History()
        var finishes = 0
        let (watch, app) = watchUnheldApp(history) { finishes += 1 }
        try #require(app()).isFinishedLaunching = true
        try await waitUntil { finishes > 0 }
        #expect(finishes == 1)
        #expect(history.events == ["observer removed", "deallocated"])
        #expect(app() == nil)
        withExtendedLifetime(watch) {}
    }

    @Test func reportsAnAppThatFinishedBeforeTheWatchStarted() async throws {
        let history = History()
        let app = FakeApp(history)
        app.isFinishedLaunching = true
        var finishes = 0
        let watch = LaunchWatch(app, finished: \.isFinishedLaunching) { finishes += 1 }
        try await waitUntil { finishes > 0 }
        #expect(finishes == 1)
        withExtendedLifetime(watch) {}
    }

    /// The app finishes, then quits before the main thread hears of it: the
    /// late finish must not reach a newer app that reused the pid.
    @Test func aFinishThatLandsAfterCancelIsDropped() async throws {
        let history = History()
        var finishes = 0
        let (watch, app) = watchUnheldApp(history) { finishes += 1 }
        try #require(app()).isFinishedLaunching = true
        watch.cancel()
        try await Task.sleep(for: .milliseconds(100))
        #expect(finishes == 0)
        #expect(history.events == ["observer removed", "deallocated"])
    }
}
