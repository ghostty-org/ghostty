import SwiftUI

/// Displays the pills of a `PillCenter`: the primary pill expanded, with the
/// remaining pills collapsed to dots on its leading side.
///
/// Windows place this wherever the pills belong for their style.
struct PillHost: View {
    @ObservedObject var center: PillCenter

    var body: some View {
        HStack(spacing: 4) {
            // Reversed so the primary pill sits at the trailing edge, with lower
            // priority and newer equal-priority dots further to the left.
            ForEach(center.entries.reversed()) { entry in
                Pill(content: entry.content, collapsed: entry.id != center.primary?.id)
            }
        }
    }
}

/// A pill-shaped button with an icon and label that opens a popover when clicked.
///
/// A collapsed pill is shown as a dot containing only its icon. Clicking it opens
/// the popover (or runs the action) without expanding the pill.
struct Pill: View {
    let content: PillContent

    /// Whether the pill should be shown as a dot.
    let collapsed: Bool

    @State private var showPopover = false

    private let textFont = NSFont.systemFont(ofSize: 11, weight: .medium)

    var body: some View {
        pillButton
            .popover(isPresented: $showPopover, arrowEdge: .bottom) {
                content.popover
            }
    }

    @ViewBuilder
    private var pillButton: some View {
        Button(action: click, label: {
            if collapsed {
                dot
            } else {
                expanded
            }
        })
        .buttonStyle(.plain)
        .help(content.text)
        .accessibilityLabel(content.text)
    }

    private var expanded: some View {
        HStack(spacing: 6) {
            if let icon = content.icon {
                icon.frame(width: 14, height: 14)
            }

            Text(content.text)
                .font(Font(textFont))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: textWidth)
        }
        .frame(height: 14)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            Capsule()
                .fill(content.tint)
        )
        .foregroundColor(content.foreground)
        .contentShape(Capsule())
    }

    private var dot: some View {
        Group {
            if let icon = content.icon {
                icon
            }
        }
        .frame(width: 14, height: 14)
        .padding(4)
        .background(
            Capsule()
                .fill(content.tint)
        )
        .foregroundColor(content.foreground)
        .contentShape(.circle)
    }

    private func click() {
        if let action = content.action {
            action()
            return
        }

        guard content.popover != nil else { return }

        showPopover.toggle()
    }

    /// Calculated width for the text to prevent resizing as the text changes
    private var textWidth: CGFloat? {
        let attributes: [NSAttributedString.Key: Any] = [.font: textFont]
        let text = content.reservedWidthText ?? content.text
        return (text as NSString).size(withAttributes: attributes).width
    }
}
