import AppKit
import SwiftUI

extension Ghostty {
    /// A preference key that propagates the ID of the SurfaceView currently being dragged,
    /// or nil if no surface is being dragged.
    struct DraggingSurfaceKey: PreferenceKey {
        static var defaultValue: SurfaceView.ID?

        static func reduce(value: inout SurfaceView.ID?, nextValue: () -> SurfaceView.ID?) {
            value = nextValue() ?? value
        }
    }

    /// A SwiftUI view that provides drag source functionality for terminal surfaces.
    ///
    /// This view wraps an AppKit-based drag source to enable drag-and-drop reordering
    /// of terminal surfaces within split views. When the user drags this view, it initiates
    /// an `NSDraggingSession` with the surface's UUID encoded in the pasteboard, allowing
    /// drop targets to identify which surface is being moved.
    ///
    /// The view also publishes the dragging state via `DraggingSurfaceKey` preference,
    /// enabling parent views to react to ongoing drag operations.
    struct SurfaceDragSource: View {
        /// The surface view that will be dragged.
        let surfaceView: SurfaceView

        /// Binding that reflects whether a drag session is currently active.
        @Binding var isDragging: Bool

        /// Binding that reflects whether the mouse is hovering over this view.
        @Binding var isHovering: Bool

        /// Binding that reflects whether a touch revealed the handle. Kept separate
        /// from hover, which a touch does not produce.
        @Binding var isTouchRevealed: Bool

        var body: some View {
            SurfaceDragSourceViewRepresentable(
                surfaceView: surfaceView,
                isDragging: $isDragging,
                isHovering: $isHovering,
                isTouchRevealed: $isTouchRevealed)
            .preference(key: DraggingSurfaceKey.self, value: isDragging ? surfaceView.id : nil)
        }
    }

    /// An NSViewRepresentable that provides AppKit-based drag source functionality.
    /// This gives us control over the drag lifecycle, particularly detecting drag start.
    fileprivate struct SurfaceDragSourceViewRepresentable: NSViewRepresentable {
        let surfaceView: SurfaceView
        @Binding var isDragging: Bool
        @Binding var isHovering: Bool
        @Binding var isTouchRevealed: Bool

        func makeNSView(context: Context) -> SurfaceDragSourceView {
            let view = SurfaceDragSourceView()
            configure(view)
            return view
        }

        func updateNSView(_ nsView: SurfaceDragSourceView, context: Context) {
            configure(nsView)
        }

        private func configure(_ view: SurfaceDragSourceView) {
            view.surfaceView = surfaceView
            view.onDragStateChanged = { dragging in
                isDragging = dragging
            }
            view.onHoverChanged = { hovering in
                withAnimation(.easeInOut(duration: 0.15)) {
                    isHovering = hovering
                }
            }
            view.onTouchRevealChanged = { revealed in
                withAnimation(.easeInOut(duration: 0.15)) {
                    isTouchRevealed = revealed
                }
            }
        }
    }

    /// The underlying NSView that handles drag operations.
    ///
    /// This view manages mouse tracking and drag initiation for surface reordering.
    /// It uses a local event loop to detect drag gestures and initiates an
    /// `NSDraggingSession` when the user drags beyond the threshold distance.
    fileprivate class SurfaceDragSourceView: NSView, NSDraggingSource {
        /// Scale factor applied to the surface snapshot for the drag preview image.
        private static let previewScale: CGFloat = 0.2

        /// The surface view that will be dragged. Its UUID is encoded into the
        /// pasteboard for drop targets to identify which surface is being moved.
        var surfaceView: SurfaceView?

        /// Callback invoked when the drag state changes. Called with `true` when
        /// a drag session begins, and `false` when it ends (completed or cancelled).
        var onDragStateChanged: ((Bool) -> Void)?

        /// Callback invoked when the mouse enters or exits this view's bounds.
        /// Used to update the hover state for visual feedback in the parent view.
        var onHoverChanged: ((Bool) -> Void)?

        /// Whether we are currently in a mouse tracking loop (between mouseDown
        /// and either mouseUp or drag initiation). Used to determine cursor state.
        private var isTracking: Bool = false

        /// Local event monitor to detect escape key presses during drag.
        private var escapeMonitor: Any?

        /// Whether the current drag was cancelled by pressing escape.
        private var dragCancelledByEscape: Bool = false

        /// Callback invoked when a touch reveals the handle or the reveal ends.
        var onTouchRevealChanged: ((Bool) -> Void)?

        /// How long a touch-revealed handle stays visible without further interaction.
        private static let touchRevealDuration: TimeInterval = 3

        /// Whether a touch revealed the handle. Kept separate from mouse hover.
        private var isTouchRevealed: Bool = false

        /// Hides the touch reveal after a period of inactivity.
        private var revealTimer: Timer?

        /// Mouse-moved monitors installed only while the handle is touch-revealed.
        private var moveMonitors: [Any] = []

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            if #available(macOS 27.0, *) {
                setUpTouch()
            }
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not supported for this view")
        }

        deinit {
            if let escapeMonitor {
                NSEvent.removeMonitor(escapeMonitor)
            }
            revealTimer?.invalidate()
            moveMonitors.forEach { NSEvent.removeMonitor($0) }
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            // Ensure this view gets the mouse event before window dragging handlers
            return true
        }

        override func mouseDown(with event: NSEvent) {
            // Consume the mouseDown event to prevent it from propagating to the
            // window's drag handler. This fixes issue #10110 where grab handles
            // would drag the window instead of initiating pane drags.
            // Don't call super - the drag will be initiated in mouseDragged.
        }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()

            // To update our tracking area we just recreate it all.
            trackingAreas.forEach { removeTrackingArea($0) }

            // Add our tracking area for mouse events
            addTrackingArea(NSTrackingArea(
                rect: bounds,
                options: [.mouseEnteredAndExited, .activeInActiveApp],
                owner: self,
                userInfo: nil
            ))
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: isTracking ? .closedHand : .openHand)
        }

        override func mouseEntered(with event: NSEvent) {
            onHoverChanged?(true)
        }

        override func mouseExited(with event: NSEvent) {
            onHoverChanged?(false)
        }

        override func mouseDragged(with event: NSEvent) {
            guard !isTracking else { return }
            guard let item = makeDraggingItem(at: convert(event.locationInWindow, from: nil)) else { return }

            onDragStateChanged?(true)
            let session = beginDraggingSession(with: [item], event: event, source: self)

            // We need to disable this so that endedAt happens immediately for our
            // drags outside of any targets.
            session.animatesToStartingPositionsOnCancelOrFail = false
        }

        /// Builds the dragging item for the surface, with a scaled snapshot centered on
        /// `location` (in this view's coordinates).
        private func makeDraggingItem(at location: NSPoint) -> NSDraggingItem? {
            guard let surfaceView else { return nil }

            // Create our dragging item from our transferable
            guard let pasteboardItem = surfaceView.pasteboardItem() else { return nil }
            let item = NSDraggingItem(pasteboardWriter: pasteboardItem)

            // Create a scaled preview image from the surface snapshot
            if let snapshot = surfaceView.asImage {
                let imageSize = NSSize(
                    width: snapshot.size.width * Self.previewScale,
                    height: snapshot.size.height * Self.previewScale
                )
                let scaledImage = NSImage(size: imageSize)
                scaledImage.lockFocus()
                snapshot.draw(
                    in: NSRect(origin: .zero, size: imageSize),
                    from: NSRect(origin: .zero, size: snapshot.size),
                    operation: .copy,
                    fraction: 1.0
                )
                scaledImage.unlockFocus()

                // Position the drag image so the mouse is at the center of the image.
                // I personally like the top middle or top left corner best but
                // this matches macOS native tab dragging behavior (at least, as of
                // macOS 26.2 on Dec 29, 2025).
                let origin = NSPoint(
                    x: location.x - imageSize.width / 2,
                    y: location.y - imageSize.height / 2
                )
                item.setDraggingFrame(
                    NSRect(origin: origin, size: imageSize),
                    contents: scaledImage
                )
            }

            return item
        }

        // MARK: Touch

        /// Installs the touch-only recognizers. The mouse keeps using the responder
        /// methods above. Because this view has touch recognizers of its own, AppKit doesn't
        /// also emulate mouse events for touches on it, so a touch never starts two drags.
        @available(macOS 27.0, *)
        private func setUpTouch() {
            let reveal = NSClickGestureRecognizer(target: self, action: #selector(handleTouchReveal(_:)))
            reveal.buttonMask = 0x0
            reveal.allowedTouchTypes = .direct
            reveal.delaysPrimaryMouseButtonEvents = false
            addGestureRecognizer(reveal)

            let drag = NSPanGestureRecognizer(target: self, action: #selector(handleTouchDrag(_:)))
            drag.buttonMask = 0x0
            drag.allowedTouchTypes = .direct
            drag.minimumNumberOfTouches = 1
            drag.maximumNumberOfTouches = 1
            drag.delaysPrimaryMouseButtonEvents = false
            addGestureRecognizer(drag)
        }

        /// A tap reveals the handle in its larger, touch-sized form.
        @objc private func handleTouchReveal(_ sender: NSClickGestureRecognizer) {
            guard sender.state == .ended else { return }
            setTouchRevealed(true)
        }

        @available(macOS 27.0, *)
        @objc private func handleTouchDrag(_ sender: NSPanGestureRecognizer) {
            // Once a session exists the drag system tracks the finger; this recognizer
            // only starts it.
            guard sender.state == .began, !isTracking else { return }
            guard let item = makeDraggingItem(at: sender.location(in: self)) else { return }

            // Keep the handle revealed for the whole drag.
            cancelRevealTimer()
            onDragStateChanged?(true)
            guard let session = beginDraggingSession(items: [item], gesture: sender, source: self) else {
                // No drag began: undo what we just changed.
                onDragStateChanged?(false)
                if isTouchRevealed { scheduleRevealTimer() }
                return
            }
            session.animatesToStartingPositionsOnCancelOrFail = false
        }

        private func setTouchRevealed(_ revealed: Bool) {
            if revealed {
                // Restart the idle timer on every reveal tap.
                scheduleRevealTimer()
            } else {
                cancelRevealTimer()
            }

            guard revealed != isTouchRevealed else { return }
            isTouchRevealed = revealed
            onTouchRevealChanged?(revealed)

            if revealed {
                // The pointer has no tracking area to hide a touch reveal, so hide it as
                // soon as the mouse or trackpad moves again.
                moveMonitors = [
                    NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
                        self?.setTouchRevealed(false)
                        return event
                    },
                    NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
                        self?.setTouchRevealed(false)
                    },
                ].compactMap { $0 }
            } else {
                removeMoveMonitors()
            }
        }

        private func scheduleRevealTimer() {
            cancelRevealTimer()
            let timer = Timer(timeInterval: Self.touchRevealDuration, repeats: false) { [weak self] _ in
                guard let self, !self.isTracking else { return }
                self.setTouchRevealed(false)
            }
            RunLoop.main.add(timer, forMode: .common)
            revealTimer = timer
        }

        private func cancelRevealTimer() {
            revealTimer?.invalidate()
            revealTimer = nil
        }

        private func removeMoveMonitors() {
            moveMonitors.forEach { NSEvent.removeMonitor($0) }
            moveMonitors = []
        }

        // MARK: NSDraggingSource

        func draggingSession(
            _ session: NSDraggingSession,
            sourceOperationMaskFor context: NSDraggingContext
        ) -> NSDragOperation {
            return context == .withinApplication ? .move : []
        }

        func draggingSession(
            _ session: NSDraggingSession,
            willBeginAt screenPoint: NSPoint
        ) {
            isTracking = true

            // Reset our escape tracking
            dragCancelledByEscape = false
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                if event.keyCode == 53 { // Escape key
                    self?.dragCancelledByEscape = true
                }
                return event
            }
        }

        func draggingSession(
            _ session: NSDraggingSession,
            movedTo screenPoint: NSPoint
        ) {
            NSCursor.closedHand.set()
        }

        func draggingSession(
            _ session: NSDraggingSession,
            endedAt screenPoint: NSPoint,
            operation: NSDragOperation
        ) {
            if let escapeMonitor {
                NSEvent.removeMonitor(escapeMonitor)
                self.escapeMonitor = nil
            }

            if operation == [] && !dragCancelledByEscape {
                let endsInWindow = NSApplication.shared.windows.contains { window in
                    window.isVisible && window.frame.contains(screenPoint)
                }
                if !endsInWindow {
                    NotificationCenter.default.post(
                        name: .ghosttySurfaceDragEndedNoTarget,
                        object: surfaceView,
                        userInfo: [Foundation.Notification.Name.ghosttySurfaceDragEndedNoTargetPointKey: screenPoint]
                    )
                }
            }

            isTracking = false
            onDragStateChanged?(false)

            // A touch reveal ends with the drag it was revealed for.
            setTouchRevealed(false)
        }
    }
}

extension Notification.Name {
    /// Posted when a surface drag session ends with no operation (the drag was
    /// released outside a valid drop target) and was not cancelled by the user
    /// pressing escape. The notification's object is the SurfaceView that was dragged.
    static let ghosttySurfaceDragEndedNoTarget = Notification.Name("ghosttySurfaceDragEndedNoTarget")

    /// Key for the screen point where the drag ended in the userInfo dictionary.
    static let ghosttySurfaceDragEndedNoTargetPointKey = "endedAtPoint"
}
