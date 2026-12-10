import Foundation

/// Calls `onFinish` once, on the main thread, when an app finishes
/// launching, unless the watch ends first. Main-thread only.
///
/// The watch holds the app until it has removed its observation. AppKit
/// releases the NSRunningApplication it hands out (in a workspace
/// notification or from `runningApplications`) as soon as it is done with
/// it, and one that deallocates with a KVO observation still registered
/// crashes in its own `removeObserver` (0.4.3 crashed this way whenever an
/// app was activated while still launching). However the watch ends, by
/// the app finishing, `cancel()` or the watch being released, it removes
/// the observation first and lets go of the app after.
///
/// Generic so tests can stand in for NSRunningApplication.
final class LaunchWatch<App: NSObject> {
    private var app: App?
    private var observation: NSKeyValueObservation?

    init(_ app: App, finished: KeyPath<App, Bool>, onFinish: @escaping () -> Void) {
        self.app = app
        observation = app.observe(finished, options: [.initial, .new]) { [weak self] app, _ in
            guard app[keyPath: finished] else { return }
            DispatchQueue.main.async {
                // a finish that lands after the watch ended is stale
                guard let self, self.observation != nil else { return }
                self.cancel()
                onFinish()
            }
        }
    }

    /// Stop watching: remove the observation, then let go of the app.
    func cancel() {
        observation?.invalidate()
        observation = nil
        app = nil
    }

    deinit { cancel() }
}
