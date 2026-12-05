import Foundation
import Testing
@testable import Ghostty

@Suite
struct TerminalTabColorTests {
    @Test func paletteColorKeepsItsSavedIndex() throws {
        // Palette colors were saved as the Int raw value of the old enum.
        let data = try JSONEncoder().encode([TerminalTabColor.green])
        #expect(String(bytes: data, encoding: .utf8) == "[7]")
        #expect(try JSONDecoder().decode([TerminalTabColor].self, from: data) == [.green])
    }

    @Test func customColorRoundTrips() throws {
        let color = TerminalTabColor.custom(red: 0x3b, green: 0x82, blue: 0xf6)
        let data = try JSONEncoder().encode([color])
        #expect(try JSONDecoder().decode([TerminalTabColor].self, from: data) == [color])
    }

    @Test func unknownSavedIndexFails() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([TerminalTabColor].self, from: Data("[42]".utf8))
        }
    }
}
