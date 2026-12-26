import Foundation
import Testing

@testable import Ghostty

/// The `calculate` tests are ports of the "calculate QuickTerminalSize" test
/// in `src/config/Config.zig`, using the same screens, sizes and positions,
/// plus `bottom` and `right`, which the Zig test doesn't cover.
struct QuickTerminalSizeTests {
    private static let landscape = CGSize(width: 2560, height: 1600)
    private static let portrait = CGSize(width: 1600, height: 2560)

    // MARK: - Config

    private func percentage(_ size: QuickTerminalSize.Size?) -> Float? {
        if case .percentage(let value) = size { value } else { nil }
    }

    private func pixels(_ size: QuickTerminalSize.Size?) -> UInt32? {
        if case .pixels(let value) = size { value } else { nil }
    }

    @Test func configDefaultsToNoSizes() throws {
        let size = try TemporaryConfig("").quickTerminalSize
        #expect(size.primary == nil)
        #expect(size.secondary == nil)
    }

    @Test func configPrimaryOnly() throws {
        let size = try TemporaryConfig("quick-terminal-size = 50%").quickTerminalSize
        #expect(percentage(size.primary) == 50)
        #expect(size.secondary == nil)
    }

    @Test func configPercentageThenPixels() throws {
        let size = try TemporaryConfig("quick-terminal-size = 50%,500px").quickTerminalSize
        #expect(percentage(size.primary) == 50)
        #expect(pixels(size.secondary) == 500)
    }

    @Test func configPixelsThenPercentage() throws {
        let size = try TemporaryConfig("quick-terminal-size = 300px,20%").quickTerminalSize
        #expect(pixels(size.primary) == 300)
        #expect(percentage(size.secondary) == 20)
    }

    // MARK: - calculate with defaults

    @Test(arguments: [
        (QuickTerminalPosition.top, landscape, CGSize(width: 2560, height: 400)),
        (QuickTerminalPosition.bottom, landscape, CGSize(width: 2560, height: 400)),
        (QuickTerminalPosition.left, landscape, CGSize(width: 400, height: 1600)),
        (QuickTerminalPosition.right, landscape, CGSize(width: 400, height: 1600)),
        (QuickTerminalPosition.center, landscape, CGSize(width: 800, height: 400)),
        (QuickTerminalPosition.center, portrait, CGSize(width: 400, height: 800)),
    ])
    func calculateDefaults(position: QuickTerminalPosition, screen: CGSize, expected: CGSize) {
        let size = QuickTerminalSize()
        #expect(size.calculate(position: position, screenDimensions: screen) == expected)
    }

    // MARK: - calculate with percentage primary

    @Test(arguments: [
        (QuickTerminalPosition.top, landscape, CGSize(width: 2560, height: 320)),
        (QuickTerminalPosition.bottom, landscape, CGSize(width: 2560, height: 320)),
        (QuickTerminalPosition.left, landscape, CGSize(width: 512, height: 1600)),
        (QuickTerminalPosition.right, landscape, CGSize(width: 512, height: 1600)),
        (QuickTerminalPosition.center, landscape, CGSize(width: 512, height: 400)),
        (QuickTerminalPosition.center, portrait, CGSize(width: 400, height: 512)),
    ])
    func calculatePercentagePrimary(
        position: QuickTerminalPosition, screen: CGSize, expected: CGSize
    ) {
        let size = QuickTerminalSize(primary: .percentage(20))
        #expect(size.calculate(position: position, screenDimensions: screen) == expected)
    }

    // MARK: - calculate with pixel primary

    @Test(arguments: [
        (QuickTerminalPosition.top, landscape, CGSize(width: 2560, height: 600)),
        (QuickTerminalPosition.bottom, landscape, CGSize(width: 2560, height: 600)),
        (QuickTerminalPosition.left, landscape, CGSize(width: 600, height: 1600)),
        (QuickTerminalPosition.right, landscape, CGSize(width: 600, height: 1600)),
        (QuickTerminalPosition.center, landscape, CGSize(width: 600, height: 400)),
        (QuickTerminalPosition.center, portrait, CGSize(width: 400, height: 600)),
    ])
    func calculatePixelPrimary(position: QuickTerminalPosition, screen: CGSize, expected: CGSize) {
        let size = QuickTerminalSize(primary: .pixels(600))
        #expect(size.calculate(position: position, screenDimensions: screen) == expected)
    }

    // MARK: - calculate with percentage primary, pixel secondary

    @Test(arguments: [
        (QuickTerminalPosition.top, landscape, CGSize(width: 420, height: 1104)),
        (QuickTerminalPosition.bottom, landscape, CGSize(width: 420, height: 1104)),
        (QuickTerminalPosition.left, landscape, CGSize(width: 1766.4, height: 420)),
        (QuickTerminalPosition.right, landscape, CGSize(width: 1766.4, height: 420)),
        (QuickTerminalPosition.center, landscape, CGSize(width: 1766.4, height: 420)),
        (QuickTerminalPosition.center, portrait, CGSize(width: 420, height: 1766.4)),
    ])
    func calculatePercentagePrimaryPixelSecondary(
        position: QuickTerminalPosition, screen: CGSize, expected: CGSize
    ) {
        let size = QuickTerminalSize(primary: .percentage(69), secondary: .pixels(420))
        #expect(size.calculate(position: position, screenDimensions: screen) == expected)
    }
}
