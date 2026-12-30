import AppKit
import WebKit

/// A review item's screenshot, big over the whole Switchboard window (not only inside the list's
/// pane): a click or Esc closes it, ← and → show the other screenshots of the list as it shows now.
/// (asked 2026-12-29: "When I zoom in on this it needs to be big … zoom in on the whole on the
/// whole screen overlaid over everything".)
@MainActor
final class SBReviewZoom: NSView {
    private(set) static var current: SBReviewZoom?

    private let urls: [URL]
    private(set) var index: Int
    private let image = NSImageView()
    private let caption = NSTextField(labelWithString: "")
    private weak var before: NSResponder?

    /// Show these screenshots (file names in review/), the one at `at` first, over the window of
    /// the page that asked (the main window when the list floats in its own panel).
    static func show(files: [String], at: Int, from web: WKWebView) {
        current?.close()
        let dir = URL(fileURLWithPath: SBPaths.data).appendingPathComponent("review", isDirectory: true)
        let urls = files.filter { !$0.isEmpty && !$0.contains("/") && !$0.hasPrefix(".") }.map { dir.appendingPathComponent($0) }
        guard !urls.isEmpty else { return }
        let w = (web.window is NSPanel ? nil : web.window) ?? SessionsAPI.mainWindow() ?? web.window
        guard let w, let host = w.contentView?.superview ?? w.contentView else { return }
        let z = SBReviewZoom(urls: urls, index: min(max(0, at), urls.count - 1))
        z.frame = host.bounds
        z.autoresizingMask = [.width, .height]
        host.addSubview(z, positioned: .above, relativeTo: nil)
        z.before = w.firstResponder
        w.makeFirstResponder(z)
        current = z
    }

    private init(urls: [URL], index: Int) {
        self.urls = urls
        self.index = index
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.84).cgColor
        image.imageScaling = .scaleProportionallyUpOrDown
        image.imageAlignment = .alignCenter
        image.wantsLayer = true
        image.layer?.cornerRadius = 6
        image.layer?.masksToBounds = true
        addSubview(image)
        caption.font = .systemFont(ofSize: 12, weight: .semibold)
        caption.textColor = NSColor.white.withAlphaComponent(0.85)
        caption.alignment = .center
        addSubview(caption)
        load()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func load() {
        image.image = NSImage(contentsOf: urls[index])
        let n = urls.count
        caption.stringValue = (n > 1 ? "\(index + 1) of \(n)  ·  ← → for the others  ·  " : "") + "Esc or a click closes it"
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let pad: CGFloat = 28
        caption.frame = NSRect(x: pad, y: 10, width: bounds.width - 2 * pad, height: 18)
        image.frame = NSRect(x: pad, y: 36, width: bounds.width - 2 * pad, height: bounds.height - 36 - pad)
    }

    /// For checks: what shows.
    var state: [String: Any] { ["index": index, "count": urls.count, "file": urls[index].lastPathComponent,
                                "width": bounds.width, "height": bounds.height] }

    /// For checks: what it shows, as a PNG (the window's own picture leaves it out: it sits over
    /// the window's content view).
    func png() -> Data? {
        guard let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    func step(_ d: Int) {
        guard urls.count > 1 else { return }
        index = (index + d + urls.count) % urls.count
        load()
    }

    func close() {
        let w = window
        removeFromSuperview()
        if Self.current === self { Self.current = nil }
        if let b = before, let w { w.makeFirstResponder(b) }
    }

    override var acceptsFirstResponder: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func mouseDown(with event: NSEvent) { close() }
    override func rightMouseDown(with event: NSEvent) { close() }
    override func scrollWheel(with event: NSEvent) {}

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: close()                 // Esc
        case 123, 126: step(-1)          // ← ↑
        case 124, 125, 49: step(1)       // → ↓ space
        default: break
        }
    }

    override func cancelOperation(_ sender: Any?) { close() }
}
