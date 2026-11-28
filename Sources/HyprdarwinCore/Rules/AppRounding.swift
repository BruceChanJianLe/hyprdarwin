import Foundation

/// Built-in border corner radii for common apps, so the border follows the
/// window's own corners. macOS rounds a window by its style, the radii change
/// between macOS releases, and no public API reads another app's radius, so
/// these are measured per release: the best-fit circle to the window
/// server's alpha of each window's corners.
/// A `rounding` window rule wins over this table, and an explicit
/// `border_radius` over the release's default for other standard windows.
public enum AppRounding {
    /// How an app's standard windows are rounded.
    public enum Style: Sendable {
        case titleBar        // title bar only, or a hidden title bar
        case compactToolbar  // NSToolbar .unifiedCompact
        case toolbar         // NSToolbar .unified, sidebar windows
        case ghostty         // Ghostty's own frame (macos-titlebar-style = tabs)
    }

    /// One macOS release's radius for each style, and for the standard
    /// windows of apps not in `styles` (nil: styles vary, so `border_radius`).
    public struct Radii: Equatable, Sendable {
        public var titleBar, compactToolbar, toolbar, ghostty: Double
        public var standardWindow: Double?

        public subscript(style: Style) -> Double {
            switch style {
            case .titleBar: titleBar
            case .compactToolbar: compactToolbar
            case .toolbar: toolbar
            case .ghostty: ghostty
            }
        }
    }

    /// macOS 26, measured on 26.6 (also used for earlier releases, which were
    /// never measured). Test windows of each AppKit style: title bar only,
    /// hidden title bar, .expanded toolbar and utility panels 17.5;
    /// .unifiedCompact toolbar 21.7; .unified toolbar, hidden title bar with
    /// toolbar and sidebar split views 27.9. Ghostty measured 20.8.
    static let macOS26 = Radii(titleBar: 18, compactToolbar: 22, toolbar: 28, ghostty: 21, standardWindow: nil)

    /// macOS 27, measured on 27.2.1: every window is rounded alike. Test
    /// windows of all the styles above 17.1; Safari, WhatsApp, Brave,
    /// Chrome and Slack 17.1; Ghostty 16.6.
    static let macOS27 = Radii(titleBar: 17, compactToolbar: 17, toolbar: 17, ghostty: 17, standardWindow: 17)

    /// The radii of macOS `major` (a release newer than the last measured
    /// one keeps that one's radii).
    public static func radii(macOS major: Int) -> Radii {
        major >= 27 ? macOS27 : macOS26
    }

    /// The major version of the running macOS.
    public static let runningMacOS = ProcessInfo.processInfo.operatingSystemVersion.majorVersion

    /// Bundle id -> style of its standard windows.
    public static let styles: [String: Style] = [
        // Apple toolbar and sidebar windows (Safari measured)
        "com.apple.finder": .toolbar,
        "com.apple.Safari": .toolbar,
        "com.apple.mail": .toolbar,
        "com.apple.systempreferences": .toolbar,
        "com.apple.Notes": .toolbar,
        "com.apple.reminders": .toolbar,
        "com.apple.iCal": .toolbar,
        "com.apple.MobileSMS": .toolbar,
        "com.apple.Music": .toolbar,
        "com.apple.Photos": .toolbar,
        "com.apple.AppStore": .toolbar,
        "com.apple.Preview": .toolbar,
        // Chromium browsers (Brave measured, the compact toolbar radius)
        "com.brave.Browser": .compactToolbar,
        "com.google.Chrome": .compactToolbar,
        "com.microsoft.edgemac": .compactToolbar,
        "org.chromium.Chromium": .compactToolbar,
        // Electron apps with a hidden title bar (Slack measured)
        "com.tinyspeck.slackmacgap": .titleBar,
        "com.microsoft.VSCode": .titleBar,
        "com.hnc.Discord": .titleBar,
        // terminals
        "com.mitchellh.ghostty": .ghostty,
        "net.kovidgoyal.kitty": .titleBar,
        "com.googlecode.iterm2": .titleBar,
        "com.apple.Terminal": .titleBar,
        // Mac Catalyst toolbar window (measured 27.4 on macOS 26)
        "net.whatsapp.WhatsApp": .toolbar,
    ]

    /// The built-in radius for `window`, an app in `styles`, on macOS
    /// `major`. Only standard windows: an app's dialogs and panels have other
    /// styles, so they keep `border_radius`.
    public static func radius(for window: ManagedWindow, macOS major: Int = runningMacOS) -> Double? {
        guard window.info.subrole == "AXStandardWindow", let style = styles[window.info.bundleID] else { return nil }
        return radii(macOS: major)[style]
    }

    /// The release's radius for a standard `window` of an app not in
    /// `styles`, used when `border_radius` is not set.
    public static func standardRadius(for window: ManagedWindow, macOS major: Int = runningMacOS) -> Double? {
        guard window.info.subrole == "AXStandardWindow", styles[window.info.bundleID] == nil else { return nil }
        return radii(macOS: major).standardWindow
    }
}
