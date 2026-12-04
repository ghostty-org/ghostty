#if DEBUG
import AppKit
import SwiftUI

// TEMPORARY: a "Pill Debug" menu for trying out pill layout and behavior.
// Remove this file and its install call in AppDelegate before merging.

enum PillDebugMenu {
    private struct TestPill {
        let title: String
        let category: PillCenter.Category
        let tint: Color
        let foreground: Color
        let icon: String
        let text: String
        let hasPopover: Bool
    }

    private static let testPills: [TestPill] = [
        TestPill(
            title: "Low Priority",
            category: .init(name: "debug-low", priority: .low),
            tint: .teal, foreground: .white, icon: "leaf.fill",
            text: "Low Priority Pill", hasPopover: true),
        TestPill(
            title: "Normal Priority A",
            category: .init(name: "debug-normal-a", priority: .normal),
            tint: .purple, foreground: .white, icon: "star.fill",
            text: "Normal A", hasPopover: true),
        TestPill(
            title: "Normal Priority B (long text)",
            category: .init(name: "debug-normal-b", priority: .normal),
            tint: .green.opacity(0.25), foreground: .green, icon: "bell.fill",
            text: "Normal B with a much longer label than usual", hasPopover: true),
        TestPill(
            title: "Normal Priority, Action Only (click dismisses)",
            category: .init(name: "debug-action", priority: .normal),
            tint: .pink, foreground: .white, icon: "hand.tap.fill",
            text: "Click to Dismiss", hasPopover: false),
        TestPill(
            title: "Default Background Tint",
            category: .init(name: "debug-plain", priority: .low),
            tint: Color(nsColor: .controlBackgroundColor), foreground: .primary, icon: "circle.dashed",
            text: "Plain Tint", hasPopover: true),
    ]

    private static let simulations: [(String, UpdateSimulator)] = [
        ("Happy Path", .happyPath),
        ("Slow Download", .slowDownload),
        ("Not Found", .notFound),
        ("Error", .error),
        ("Permission Request", .permissionRequest),
        ("Cancel During Download", .cancelDuringDownload),
        ("Installing", .installing),
    ]

    static func install(pillCenter: PillCenter, updateViewModel: UpdateViewModel) {
        guard let mainMenu = NSApp.mainMenu else { return }

        let menu = NSMenu(title: "Pill Debug")

        for pill in testPills {
            menu.addItem(ClosureMenuItem(title: "Toggle \(pill.title)") {
                if pillCenter.entries.contains(where: { $0.category == pill.category }) {
                    pillCenter.withdraw(pill.category)
                } else {
                    show(pill, in: pillCenter, count: 0)
                }
            })
        }

        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Show All Test Pills") {
            for pill in testPills {
                show(pill, in: pillCenter, count: 0)
            }
        })
        menu.addItem(ClosureMenuItem(title: "Dismiss All Test Pills") {
            for pill in testPills {
                pillCenter.withdraw(pill.category)
            }
        })

        menu.addItem(.separator())
        let simulate = NSMenuItem(title: "Simulate Update", action: nil, keyEquivalent: "")
        let simulateMenu = NSMenu(title: "Simulate Update")
        for (title, simulation) in simulations {
            simulateMenu.addItem(ClosureMenuItem(title: title) {
                simulation.simulate(with: updateViewModel)
            })
        }
        simulateMenu.addItem(.separator())
        simulateMenu.addItem(ClosureMenuItem(title: "Reset to Idle") {
            updateViewModel.state = .idle
        })
        simulate.submenu = simulateMenu
        menu.addItem(simulate)

        let root = NSMenuItem(title: "Pill Debug", action: nil, keyEquivalent: "")
        root.submenu = menu
        mainMenu.addItem(root)
    }

    private static func show(_ pill: TestPill, in center: PillCenter, count: Int) {
        let text = count == 0 ? pill.text : "\(pill.text) (\(count))"
        var content = PillContent(
            text: text,
            tint: pill.tint,
            foreground: pill.foreground,
            icon: AnyView(Image(systemName: pill.icon)))

        if pill.hasPopover {
            content.popover = AnyView(TestPopover(
                pill: pill,
                count: count,
                bump: { show(pill, in: center, count: count + 1) },
                dismiss: { center.withdraw(pill.category) }))
        } else {
            content.action = { center.withdraw(pill.category) }
        }

        center.post(content, category: pill.category)
    }

    private struct TestPopover: View {
        let pill: TestPill
        let count: Int
        let bump: () -> Void
        let dismiss: () -> Void

        var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                Text(pill.title)
                    .font(.system(size: 13, weight: .semibold))
                Text("Category \"\(pill.category.name)\", priority \(String(describing: pill.category.priority)). Updated \(count) times.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Update Content", action: bump)
                    Spacer()
                    Button("Dismiss Pill", action: dismiss)
                }
            }
            .padding(16)
            .frame(width: 300)
        }
    }

    private final class ClosureMenuItem: NSMenuItem {
        private let handler: () -> Void

        init(title: String, handler: @escaping () -> Void) {
            self.handler = handler
            super.init(title: title, action: #selector(run), keyEquivalent: "")
            target = self
        }

        required init(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        @objc private func run() {
            handler()
        }
    }
}
#endif
