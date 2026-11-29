import Foundation
import os

/// Logs to the unified log (subsystem below), to stderr, and to
/// ~/Library/Logs/hyprdarwin.log, which is truncated at launch.
enum Log {
    static let subsystem = "io.github.brucechanjianle.hyprdarwin"
    private static let logger = Logger(subsystem: subsystem, category: "wm")
    private static let queue = DispatchQueue(label: "hyprdarwin.log")
    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    static let fileURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/hyprdarwin.log")

    private static let handle: FileHandle? = {
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        return try? FileHandle(forWritingTo: fileURL)
    }()

    static var debugEnabled = ProcessInfo.processInfo.environment["HYPRDARWIN_DEBUG"] == "1"

    /// When the kernel started this process (dyld and launch included), so
    /// startup lines can say how long hyprdarwin took to get going.
    static let processStart: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0 else { return Date() }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }()

    /// Seconds since the process started, as "t+1.23 s".
    static var sinceStart: String { String(format: "t+%.2f s", Date().timeIntervalSince(processStart)) }

    static func info(_ message: String) { write("info", message) }
    static func error(_ message: String) { write("error", message) }
    static func debug(_ message: @autoclosure () -> String) {
        guard debugEnabled else { return }
        write("debug", message())
    }

    private static func write(_ level: String, _ message: String) {
        switch level {
        case "error": logger.error("\(message, privacy: .public)")
        case "debug": logger.debug("\(message, privacy: .public)")
        default: logger.info("\(message, privacy: .public)")
        }
        let line = "\(formatter.string(from: Date())) [\(level)] \(message)\n"
        queue.async {
            FileHandle.standardError.write(Data(line.utf8))
            handle?.write(Data(line.utf8))
        }
    }
}
