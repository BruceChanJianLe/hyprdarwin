/// An app reports that it finished launching through more than one signal
/// (the workspace's launch notification and `isFinishedLaunching`), which
/// may both arrive. Only the first one counts.
public struct LaunchFinish {
    private var finished = false

    public init() {}

    /// A signal arrived: whether it is the first.
    public mutating func signal() -> Bool {
        defer { finished = true }
        return !finished
    }
}
