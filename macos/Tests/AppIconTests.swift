import AppKit
import Foundation
import Testing
@testable import Ghostty

/// `AppIcon` is persisted as JSON in `UserDefaults` and decoded by the dock
/// tile plugin, so its encoding must stay stable across releases.
struct AppIconTests {
    // MARK: - Codable

    @Test func decodesStoredBuiltInIcon() throws {
        let data = Data(#"{"blueprint":{}}"#.utf8)
        #expect(try JSONDecoder().decode(AppIcon.self, from: data) == .blueprint)
    }

    @Test func decodesStoredCustomIcon() throws {
        let data = Data(#"{"custom":{"_0":"aWNvbg=="}}"#.utf8)
        #expect(try JSONDecoder().decode(AppIcon.self, from: data) == .custom(Data("icon".utf8)))
    }

    @Test func decodesStoredCustomStyleIcon() throws {
        let data = Data("""
        {
            "customStyle": {
                "_0": {
                    "version": 1,
                    "screenColors": ["#112233", "#AABBCC"],
                    "ghostColor": "#445566",
                    "frame": "chrome"
                }
            }
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(AppIcon.self, from: data)
        let expected = ColorizedGhosttyIcon(
            screenColors: [NSColor(hex: "#112233")!, NSColor(hex: "#AABBCC")!],
            ghostColor: NSColor(hex: "#445566")!,
            frame: .chrome
        )
        #expect(decoded == .customStyle(expected))
    }

    @Test func encodingMatchesStoredFormat() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(try encoder.encode(AppIcon.xray) == Data(#"{"xray":{}}"#.utf8))
        #expect(
            try encoder.encode(AppIcon.custom(Data("icon".utf8)))
                == Data(#"{"custom":{"_0":"aWNvbg=="}}"#.utf8)
        )
    }

    // MARK: - Config

    @Test func officialConfigHasNoAppIcon() throws {
        let config = try TemporaryConfig("macos-icon = official")
        #expect(AppIcon(config: config) == nil)
    }

    @Test func builtInConfigMapsToAppIcon() throws {
        let config = try TemporaryConfig("macos-icon = chalkboard")
        #expect(AppIcon(config: config) == .chalkboard)
    }

    @Test func customConfigLoadsIconData() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-app-icon-\(UUID().uuidString).png")
        try Data("icon".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let config = try TemporaryConfig("macos-icon = custom=\(url.path)")
        #expect(AppIcon(config: config) == .custom(Data("icon".utf8)))
    }

    @Test func customConfigWithMissingFileHasNoAppIcon() throws {
        let config = try TemporaryConfig("macos-icon = custom=/nonexistent/ghostty/Icon.icns")
        #expect(AppIcon(config: config) == nil)
    }

    @Test func customStyleConfigMapsToColorizedIcon() throws {
        let config = try TemporaryConfig("""
        macos-icon = custom-style=frame:beige,ghost-color:#445566,screen-color:"#112233,#aabbcc"
        """)
        let expected = ColorizedGhosttyIcon(
            screenColors: [NSColor(hex: "#112233")!, NSColor(hex: "#AABBCC")!],
            ghostColor: NSColor(hex: "#445566")!,
            frame: .beige
        )
        #expect(AppIcon(config: config) == .customStyle(expected))
    }

    @Test func customStyleConfigWithoutColorsHasNoAppIcon() throws {
        let config = try TemporaryConfig("macos-icon = custom-style=frame:chrome")
        #expect(AppIcon(config: config) == nil)
    }
}
