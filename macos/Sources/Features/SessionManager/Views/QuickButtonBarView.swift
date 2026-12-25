import SwiftUI
import GhosttyKit

struct QuickButtonBarView: View {
    weak var controller: TerminalController?
    @ObservedObject var store: SessionStore
    @ObservedObject var coordinator: SessionSidebarCoordinator
    @ObservedObject var buttonStore: ButtonBarStore

    @State private var showingEditor = false
    @State private var editingButton: QuickCommandButton?
    @State private var draftLabel: String = ""
    @State private var draftCommand: String = ""
    @State private var draftBroadcast: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Picker("", selection: Binding(
                get: { buttonStore.selectedGroup?.id },
                set: { buttonStore.selectedGroupID = $0 }
            )) {
                ForEach(buttonStore.library.groups) { group in
                    Text(group.name).tag(Optional(group.id))
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 115)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    if let group = buttonStore.selectedGroup {
                        ForEach(group.buttons) { button in
                            Button {
                                trigger(button)
                            } label: {
                                HStack(spacing: 3) {
                                    if button.sendToAllTabs {
                                        Image(systemName: "dot.radiowaves.left.and.right")
                                            .font(.system(size: 9))
                                            .foregroundColor(.orange)
                                    }
                                    Text(button.label)
                                        .font(.system(size: 11))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Color(NSColor.controlColor))
                                .cornerRadius(5)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(Color(NSColor.separatorColor), lineWidth: 0.5)
                                )
                            }
                            .buttonStyle(.plain)
                            .help("发送命令: \(button.command.trimmingCharacters(in: .newlines))")
                            .contextMenu {
                                Button("编辑按钮...") {
                                    editingButton = button
                                    draftLabel = button.label
                                    draftCommand = button.command
                                    draftBroadcast = button.sendToAllTabs
                                    showingEditor = true
                                }
                                Button("删除按钮", role: .destructive) {
                                    buttonStore.deleteButton(id: button.id, inGroup: group.id)
                                }
                            }
                        }
                    }
                }
            }

            Button {
                editingButton = nil
                draftLabel = ""
                draftCommand = ""
                draftBroadcast = false
                showingEditor = true
            } label: {
                Text("+ 按钮")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(style: StrokeStyle(lineWidth: 0.75, dash: [3, 2]))
                            .foregroundColor(Color(NSColor.separatorColor))
                    )
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showingEditor, arrowEdge: .top) {
                buttonEditorPopover
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color(NSColor.windowBackgroundColor))
        .overlay(alignment: .top) {
            Divider()
        }
    }

    private var buttonEditorPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(editingButton == nil ? "新增快捷按钮" : "编辑快捷按钮")
                .font(.headline)

            TextField("按钮名称（如：磁盘 df -h）", text: $draftLabel)
                .textFieldStyle(.roundedBorder)

            VStack(alignment: .leading, spacing: 4) {
                Text("发送命令（末尾自动附加回车 \\n）")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextEditor(text: $draftCommand)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(height: 54)
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color(NSColor.separatorColor), lineWidth: 0.75)
                    )
            }

            Toggle("点击时广播到当前窗口全部 Tab", isOn: $draftBroadcast)
                .font(.system(size: 12))

            HStack {
                Spacer()
                Button("取消") { showingEditor = false }
                Button("保存") {
                    saveDraft()
                }
                .buttonStyle(.borderedProminent)
                .disabled(draftLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draftCommand.isEmpty)
            }
        }
        .padding(14)
        .frame(width: 280)
    }

    private func trigger(_ button: QuickCommandButton) {
        let shouldBroadcast = button.sendToAllTabs || coordinator.isBroadcastBarVisible
        if shouldBroadcast {
            let text = button.command.hasSuffix("\n") ? String(button.command.dropLast()) : button.command
            BroadcastController.send(
                text: text,
                appendNewline: button.command.hasSuffix("\n"),
                scope: .allTabs,
                from: controller,
                store: store
            )
            return
        }

        guard let surface = controller?.focusedSurface?.surface else { return }
        let payload = button.command.replacingOccurrences(of: "\n", with: "\r")
        let count = payload.utf8CString.count
        guard count > 1 else { return }
        payload.withCString { ptr in
            ghostty_surface_text(surface, ptr, UInt(count - 1))
        }
    }

    private func saveDraft() {
        guard let groupID = buttonStore.selectedGroup?.id else { return }
        let label = draftLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        let cmd = draftCommand.hasSuffix("\n") ? draftCommand : (draftCommand + "\n")
        if var existing = editingButton {
            existing.label = label
            existing.command = cmd
            existing.sendToAllTabs = draftBroadcast
            buttonStore.updateButton(existing, inGroup: groupID)
        } else {
            buttonStore.addButton(
                QuickCommandButton(label: label, command: cmd, sendToAllTabs: draftBroadcast),
                toGroup: groupID
            )
        }
        showingEditor = false
    }
}
