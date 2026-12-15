import SwiftUI

extension Ghostty {
    /// A grab handle overlay at the top of the surface for dragging a surface.
    struct SurfaceGrabHandle: View {
        // Size of the actual drag handle; the hover reveal region is larger.
        private static let handleSize = CGSize(width: 80, height: 12)

        // Size of the handle after a touch reveals it: a transient, finger-sized
        // target (at least 24pt tall) that's easier to drag. The mouse never triggers it.
        private static let touchRevealedHandleSize = CGSize(width: 120, height: 28)

        // Reveal the handle anywhere within the top % of the pane height.
        private static let hoverHeightFactor: CGFloat = 0.2

        @ObservedObject var surfaceView: SurfaceView
        let dragHandle: Ghostty.Config.DragHandle

        /// Whether this pane is the focused split. A focused pane shows the handle without
        /// hover, so touch users, who can't hover, can find it.
        let isFocused: Bool

        @State private var isHovering: Bool = false
        @State private var isDragging: Bool = false
        @State private var isTouchRevealed: Bool = false

        private var currentHandleSize: CGSize {
            isTouchRevealed ? Self.touchRevealedHandleSize : Self.handleSize
        }

        private var handleVisible: Bool {
            switch dragHandle {
            case .always:
                return true
            case .never:
                return false
            case .auto:
                break
            }
            // Handle should always be visible in non-fullscreen
            guard let window = surfaceView.window else { return true }
            guard window.styleMask.contains(.fullScreen) else { return true }

            // If fullscreen, only show the handle if we have splits
            guard let controller = window.windowController as? BaseTerminalController else { return false }
            return controller.surfaceTree.isSplit
        }

        private var ellipsisVisible: Bool {
            switch dragHandle {
            case .always:
                return true
            case .never:
                return false
            case .auto:
                break
            }
            // A touch reveal or an active drag always shows the handle. A touch doesn't
            // move the mouse cursor, so this comes before the cursor visibility check.
            if isTouchRevealed || isDragging { return true }
            // If the cursor isn't visible, never show the handle
            guard surfaceView.cursorVisible else { return false }
            // If we're hovering, or this is the focused pane, it's visible
            if isHovering || isFocused { return true }

            // Require our mouse location to be within the top area of the
            // surface.
            guard let mouseLocation = surfaceView.mouseLocationInSurface else { return false }
            return Self.isInHoverRegion(mouseLocation, in: surfaceView.bounds)
        }

        var body: some View {
            if handleVisible {
                ZStack {
                    // A touch-revealed handle draws a pill so its larger target is visible.
                    if isTouchRevealed {
                        Capsule()
                            .fill(Color.primary.opacity(0.15))
                            .frame(width: currentHandleSize.width, height: currentHandleSize.height)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }

                    SurfaceDragSource(
                        surfaceView: surfaceView,
                        isDragging: $isDragging,
                        isHovering: $isHovering,
                        isTouchRevealed: $isTouchRevealed
                    )
                    .frame(width: currentHandleSize.width, height: currentHandleSize.height)
                    .contentShape(Rectangle())

                    if ellipsisVisible {
                        Image(systemName: "ellipsis")
                            .font(.system(size: isTouchRevealed ? 16 : 10, weight: .semibold))
                            .foregroundColor(.primary.opacity(isHovering || isTouchRevealed ? 0.8 : 0.3))
                            .offset(y: isTouchRevealed ? 0 : -3)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
        }

        /// The full-width hover band that reveals the drag handle.
        private static func hoverRect(in bounds: CGRect) -> CGRect {
            guard !bounds.isEmpty else { return .zero }

            let hoverHeight = min(bounds.height, max(handleSize.height, bounds.height * hoverHeightFactor))
            return CGRect(
                x: bounds.minX,
                y: bounds.maxY - hoverHeight,
                width: bounds.width,
                height: hoverHeight
            )
        }

        /// Returns true when the pointer is inside the top hover band.
        private static func isInHoverRegion(_ point: CGPoint, in bounds: CGRect) -> Bool {
            hoverRect(in: bounds).contains(point)
        }
    }
}
