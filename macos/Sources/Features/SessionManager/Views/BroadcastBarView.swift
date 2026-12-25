import SwiftUI

struct BroadcastBarView: View {
    weak var controller: TerminalController?
    @ObservedObject var store: SessionStore
    @ObservedObject var coordinator: SessionSidebarCoordinator

    @State private var scope: BroadcastScope = .allTabs
    @State private var commandText: String = ""

    private var targetCount: Int {
        BroadcastController.targetControllers(scope: scope, from: controller, store: store).count
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 11, weight: .semibold))
                Text("广播目标")
                    .font(.system(size: 11, weight: .semibold))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.orange.opacity(0.2))
            .foregroundColor(.orange)
            .clipShape(RoundedRectangle(cornerRadius: 5))

            Picker("", selection: $scope) {
                ForEach(BroadcastScope.allCases) { item in
                    let count = BroadcastController.targetControllers(scope: item, from: controller, store: store).count
                    Text("\(item.displayName) (\(count))").tag(item)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 170)

            TextField("输入命令并回车，同步发送到 \(targetCount) 个终端...", text: $commandText)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .onSubmit {
                    sendCommand()
                }

            Button("Ctrl+C") {
                BroadcastController.sendControlC(scope: scope, from: controller, store: store)
            }
            .controlSize(.small)
            .help("向所选终端发送 Ctrl+C (SIGINT)")

            Button("发送 ↵") {
                sendCommand()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(commandText.isEmpty)

            Button {
                coordinator.isBroadcastBarVisible = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.plain)
            .help("隐藏广播栏 (⌘⇧B)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color(NSColor.controlBackgroundColor))
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private func sendCommand() {
        let trimmed = commandText
        guard !trimmed.isEmpty else { return }
        BroadcastController.send(
            text: trimmed,
            appendNewline: true,
            scope: scope,
            from: controller,
            store: store
        )
        commandText = ""
    }
}
