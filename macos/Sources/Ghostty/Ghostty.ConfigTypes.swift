// This file contains the configuration types for Ghostty so that alternate targets
// can get typed information without depending on all the dependencies of GhosttyKit.

import AppKit

extension Ghostty {
    /// A configuration path value that may be optional or required.
    struct ConfigPath: Sendable {
        let path: String
        let optional: Bool
    }

    /// macos-icon
    ///
    /// This isn't Codable on purpose. The icon that is persisted for the
    /// dock tile plugin is `AppIcon`, which has its own stable format.
    enum MacOSIcon: Hashable, Sendable {
        case official
        case blueprint
        case chalkboard
        case glass
        case holographic
        case microchip
        case paper
        case retro
        case xray

        /// `custom=<path>`
        case custom(path: String)

        /// `custom-style=<style>`
        case customStyle(MacOSIconStyle)

        /// The icons that are fully described by their name, in the order
        /// the About window cycles through them.
        static let builtIn: [MacOSIcon] = [
            .official,
            .blueprint,
            .chalkboard,
            .microchip,
            .glass,
            .holographic,
            .paper,
            .retro,
            .xray,
        ]

        /// The name of the icon as written in the config, without the
        /// path or style, e.g. `custom-style`.
        var name: String {
            switch self {
            case .official: "official"
            case .blueprint: "blueprint"
            case .chalkboard: "chalkboard"
            case .glass: "glass"
            case .holographic: "holographic"
            case .microchip: "microchip"
            case .paper: "paper"
            case .retro: "retro"
            case .xray: "xray"
            case .custom: "custom"
            case .customStyle: "custom-style"
            }
        }

        /// Bundled asset name for built-in icons
        var assetName: String? {
            switch self {
            case .official: return nil
            case .blueprint: return "BlueprintImage"
            case .chalkboard: return "ChalkboardImage"
            case .microchip: return "MicrochipImage"
            case .glass: return "GlassImage"
            case .holographic: return "HolographicImage"
            case .paper: return "PaperImage"
            case .retro: return "RetroImage"
            case .xray: return "XrayImage"
            case .custom, .customStyle: return nil
            }
        }
    }

    /// The style of `macos-icon = custom-style=<style>`.
    struct MacOSIconStyle: Hashable, Sendable {
        let frame: MacOSIconFrame

        /// The ghost color, nil if it isn't set in which case the icon
        /// can't be rendered.
        let ghostColor: NSColor?

        /// The screen gradient from bottom to top, nil if it isn't set in
        /// which case the icon can't be rendered.
        let screenColors: [NSColor]?

        init(frame: MacOSIconFrame = .aluminum, ghostColor: NSColor? = nil, screenColors: [NSColor]? = nil) {
            self.frame = frame
            self.ghostColor = ghostColor
            self.screenColors = screenColors
        }
    }

    /// The `frame` of `macos-icon = custom-style=<style>`
    ///
    /// The raw values are persisted as part of `ColorizedGhosttyIcon` so
    /// they must not change.
    enum MacOSIconFrame: String, Codable, Sendable {
        case aluminum
        case beige
        case plastic
        case chrome
    }
}
