import Testing
@testable import HyprdarwinCore

@Suite struct LaunchFinishTests {
    @Test func onlyTheFirstSignalCounts() {
        var launch = LaunchFinish()
        var handled = 0
        for _ in ["didLaunchApplication", "isFinishedLaunching"] where launch.signal() {
            handled += 1
        }
        #expect(handled == 1)
        let later = launch.signal()
        #expect(!later, "a later signal is still ignored")
    }
}
