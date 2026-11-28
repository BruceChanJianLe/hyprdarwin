import CoreGraphics
import Testing
@testable import HyprdarwinCore

private func window(_ bundle: String, subrole: String = "AXStandardWindow") -> ManagedWindow {
    ManagedWindow(info: WindowInfo(id: 1, pid: 100, bundleID: bundle, appName: "App", title: "Window", subrole: subrole,
                                   frame: CGRect(x: 0, y: 0, width: 400, height: 300), isResizable: true),
                  workspace: .numbered(1), isFloating: false)
}

struct AppRoundingTests {
    @Test func macOS26RoundsByStyle() {
        #expect(AppRounding.radius(for: window("com.apple.Safari"), macOS: 26) == 28)
        #expect(AppRounding.radius(for: window("com.brave.Browser"), macOS: 26) == 22)
        #expect(AppRounding.radius(for: window("com.tinyspeck.slackmacgap"), macOS: 26) == 18)
        #expect(AppRounding.radius(for: window("com.mitchellh.ghostty"), macOS: 26) == 21)
    }

    @Test func macOS27RoundsEveryStyleAlike() {
        for bundle in AppRounding.styles.keys {
            #expect(AppRounding.radius(for: window(bundle), macOS: 27) == 17, "\(bundle)")
        }
    }

    @Test func unmeasuredReleasesUseTheNearestMeasuredOne() {
        #expect(AppRounding.radii(macOS: 15) == AppRounding.radii(macOS: 26), "earlier releases keep the macOS 26 radii")
        #expect(AppRounding.radii(macOS: 28) == AppRounding.radii(macOS: 27), "newer releases keep the latest radii")
    }

    @Test func onlyKnownAppsStandardWindows() {
        #expect(AppRounding.radius(for: window("com.example.app"), macOS: 27) == nil)
        #expect(AppRounding.radius(for: window("com.apple.Safari", subrole: "AXDialog"), macOS: 27) == nil)
    }

    @Test func unlistedStandardWindowsGetTheReleaseDefault() {
        let config = Config()
        #expect(config.borderRadius(for: window("com.example.app"), macOS: 27) == 17)
        #expect(config.borderRadius(for: window("com.example.app"), macOS: 26) == 12, "macOS 26 styles vary, so the plain default")
        #expect(config.borderRadius(for: window("com.example.app", subrole: "AXDialog"), macOS: 27) == 12, "only standard windows")
        #expect(config.borderRadius(for: window("com.brave.Browser", subrole: "AXDialog"), macOS: 27) == 12)
    }

    @Test func explicitBorderRadiusWinsOverTheReleaseDefault() {
        var config = Config()
        config.borderRadius = 12
        #expect(config.borderRadius(for: window("com.example.app"), macOS: 27) == 12)
        #expect(config.borderRadius(for: window("com.example.app"), macOS: 26) == 12)
        config.borderRadius = 5
        #expect(config.borderRadius(for: window("com.example.app", subrole: "AXDialog"), macOS: 27) == 5)
        #expect(config.borderRadius(for: window("com.brave.Browser"), macOS: 27) == 17, "the table still wins for listed apps")
        #expect(config.borderRadius(for: window("com.brave.Browser"), macOS: 26) == 22)
    }
}
