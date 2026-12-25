import Foundation
import Testing
@testable import Ghostty

@Suite
struct SessionLogFormatterTests {
    @Test func expandPathTemplateAndSanitize() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 9, minute: 5, second: 7))!

        let url = SessionLogFormatter.expandPathTemplate(
            "/tmp/logs/%Y-%M-%D_%H-%m-%s_%S_%h.log",
            sessionName: "out/whu:180",
            hostname: "180.184.55.18",
            date: date,
            calendar: calendar
        )
        #expect(url.path == "/tmp/logs/2026-12-23_09-05-07_out_whu_180_180.184.55.18.log")
    }

    @Test func ansiStripperHandlesSplitChunksCSIAndOSC() {
        var stripper = SessionLogFormatter.ANSIStripper()
        let chunk1 = Data("\u{1B}[3".utf8)
        let chunk2 = Data("1mError\u{1B}[0m: bad\r\n\u{1B}]0;window title\u{07}OK\n".utf8)

        let out1 = stripper.process(chunk1)
        let out2 = stripper.process(chunk2)
        let combined = String(decoding: out1 + out2, as: UTF8.self)
        #expect(combined == "Error: bad\nOK\n")
    }

    @Test func lineTimestampFilterAcrossPartialWrites() {
        var filter = SessionLogFormatter.LineTimestampFilter()
        let p1 = String(decoding: filter.process(Data("hel".utf8)) { "[10:00:00] " }, as: UTF8.self)
        let p2 = String(decoding: filter.process(Data("lo\nworld\n".utf8)) { "[10:00:01] " }, as: UTF8.self)
        #expect(p1 == "[10:00:00] hel")
        #expect(p2 == "lo\n[10:00:01] world\n")
    }

    @Test func sessionLogWriterEndToEnd() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-log-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("session.log")

        let config = LoggingConfig(
            autoStart: true,
            pathTemplate: fileURL.path,
            stripANSI: true,
            prependTimestamp: true,
            timestampFormat: "[%H:%M:%S] "
        )
        let writer = SessionLogWriter(fileURL: fileURL, config: config, timestampProvider: { "[12:34:56] " })
        try writer.start()
        writer.enqueue(Data("\u{1B}[32mHello\u{1B}[0m\r\nLine2\n".utf8))
        writer.closeSynchronously()

        let content = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(content == "[12:34:56] Hello\n[12:34:56] Line2\n")
    }

    @Test func sessionLogWriterCoalescesSmallChunksAndFlushesThresholdAndTimer() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-log-buf-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("buffered.log")

        let config = LoggingConfig(
            autoStart: true,
            pathTemplate: fileURL.path,
            stripANSI: true,
            prependTimestamp: false
        )
        let writer = SessionLogWriter(
            fileURL: fileURL,
            config: config,
            flushThresholdBytes: 1024,
            flushInterval: 0.08
        )
        try writer.start()

        // Enqueue many small chunks below threshold; should coalesce and flush on timer.
        var expected = ""
        for i in 0..<20 {
            let chunk = "line-\(i)\r\n"
            expected += "line-\(i)\n"
            writer.enqueue(Data(chunk.utf8))
        }
        Thread.sleep(forTimeInterval: 0.25)
        let afterTimer = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(afterTimer == expected)

        // Enqueue > threshold to trigger immediate disk write without waiting for timer.
        let largeLine = "\u{1B}[31m" + String(repeating: "A", count: 1500) + "\u{1B}[0m\n"
        expected += String(repeating: "A", count: 1500) + "\n"
        writer.enqueue(Data(largeLine.utf8))
        writer.closeSynchronously()

        let finalContent = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(finalContent == expected)
    }
}

@Suite
@MainActor
struct ButtonBarStoreTests {
    @Test func defaultsAndCRUDRoundtrip() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ghostty-buttonbar-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("button_bars.json")

        let store = ButtonBarStore(fileURL: fileURL)
        #expect(store.library.groups.count == 3)
        #expect(store.library.groups.map(\.name) == ["默认运维", "TAF / 服务", "Docker"])

        let customGroup = store.addGroup(name: "Custom")
        var btn = QuickCommandButton(label: "Check", command: "whoami\n", sendToAllTabs: true)
        store.addButton(btn, toGroup: customGroup.id)

        btn.label = "WhoAmI"
        store.updateButton(btn, inGroup: customGroup.id)

        let reloaded = ButtonBarStore(fileURL: fileURL)
        let loadedGroup = reloaded.library.groups.first(where: { $0.id == customGroup.id })
        #expect(loadedGroup?.buttons.count == 1)
        #expect(loadedGroup?.buttons.first?.label == "WhoAmI")
        #expect(loadedGroup?.buttons.first?.sendToAllTabs == true)

        reloaded.deleteButton(id: btn.id, inGroup: customGroup.id)
        #expect(reloaded.library.groups.first(where: { $0.id == customGroup.id })?.buttons.isEmpty == true)

        reloaded.deleteGroup(id: customGroup.id)
        #expect(reloaded.library.groups.count == 3)
    }
}
