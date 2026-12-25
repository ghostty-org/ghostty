import SwiftUI

struct DirectorySyncSheet: View {
    @ObservedObject var session: FileTransferSessionViewModel
    let onDismiss: () -> Void

    @State private var direction: SyncDirection = .upload
    @State private var criteria: SyncComparisonCriteria = .modifiedTimeAndSize
    @State private var recursive = true
    @State private var deleteExtraneous = false
    @State private var ignoreText = ".git, .DS_Store, node_modules"

    @State private var isScanning = false
    @State private var scanError: String?
    @State private var hasScanned = false
    @State private var planItems: [SyncPlanItem] = []
    @State private var isConfirmingDeletes = false

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private var selectedItems: [SyncPlanItem] {
        planItems.filter(\.isSelected)
    }

    private var selectedDeleteCount: Int {
        selectedItems.filter { $0.action.isDeletion }.count
    }

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("目录对比与增量同步")
                        .font(.headline)
                    Text("本地：\(session.localPath)  ⇄  远程：\(session.remotePath)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
            }

            optionsPanel
            Divider()
            previewSection
            Divider()

            HStack {
                if hasScanned {
                    Text("共 \(planItems.count) 项差异 · 已选 \(selectedItems.count) 项" + (selectedDeleteCount > 0 ? "（含 \(selectedDeleteCount) 项删除）" : ""))
                        .font(.system(size: 11))
                        .foregroundColor(selectedDeleteCount > 0 ? .red : .secondary)
                }
                Spacer()
                Button("关闭", action: onDismiss)
                    .keyboardShortcut(.cancelAction)
                Button("开始同步") {
                    if selectedDeleteCount > 0 {
                        isConfirmingDeletes = true
                    } else {
                        executeAndDismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedItems.isEmpty || isScanning)
            }
        }
        .padding(18)
        .frame(width: 760, height: 540)
        .alert("确认包含删除操作", isPresented: $isConfirmingDeletes) {
            Button("取消", role: .cancel) {}
            Button("确认同步并删除", role: .destructive) {
                executeAndDismiss()
            }
        } message: {
            Text("本次同步包含 \(selectedDeleteCount) 项删除操作。删除本地文件会移到废纸篓，删除远程文件将永久删除。")
        }
    }

    private var optionsPanel: some View {
        VStack(spacing: 8) {
            HStack(spacing: 14) {
                HStack(spacing: 6) {
                    Text("方向:")
                        .font(.system(size: 11, weight: .semibold))
                    Picker("", selection: $direction) {
                        ForEach(SyncDirection.allCases, id: \.self) { dir in
                            Text(dir.displayName).tag(dir)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 210)
                    .onChange(of: direction) { newValue in
                        if newValue == .bidirectional {
                            deleteExtraneous = false
                        }
                    }
                }

                HStack(spacing: 6) {
                    Text("对比依据:")
                        .font(.system(size: 11, weight: .semibold))
                    Picker("", selection: $criteria) {
                        ForEach(SyncComparisonCriteria.allCases, id: \.self) { item in
                            Text(item.displayName).tag(item)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 140)
                }

                Spacer()

                Button {
                    Task { await runScan() }
                } label: {
                    HStack(spacing: 4) {
                        if isScanning {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "magnifyingglass")
                        }
                        Text(isScanning ? "扫描中..." : "扫描差异")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isScanning || !session.connectionState.isConnected)
            }

            HStack(spacing: 14) {
                Toggle("递归子目录", isOn: $recursive)
                    .font(.system(size: 11))

                Toggle("删除目标多余文件", isOn: $deleteExtraneous)
                    .font(.system(size: 11))
                    .foregroundColor(deleteExtraneous ? .red : .primary)
                    .disabled(direction == .bidirectional)

                HStack(spacing: 6) {
                    Text("忽略规则:")
                        .font(.system(size: 11, weight: .semibold))
                    TextField(".git, .DS_Store, *.log", text: $ignoreText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                }
            }
        }
        .padding(10)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(6)
    }

    @ViewBuilder
    private var previewSection: some View {
        if let scanError {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 24))
                    .foregroundColor(.orange)
                Text(scanError)
                    .font(.system(size: 12))
                Spacer()
            }
        } else if !hasScanned {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "arrow.triangle.2.circlepath.doc.on.clipboard")
                    .font(.system(size: 28))
                    .foregroundColor(.secondary.opacity(0.6))
                Text("选择同步选项后点击「扫描差异」，预览变更清单后再执行。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Spacer()
            }
        } else if planItems.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 28))
                    .foregroundColor(.green)
                Text("两侧目录内容已完全一致，无需同步。")
                    .font(.system(size: 13, weight: .medium))
                Spacer()
            }
        } else {
            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    Button("全选") {
                        for idx in planItems.indices { planItems[idx].isSelected = true }
                    }
                    .controlSize(.mini)
                    Button("全不选") {
                        for idx in planItems.indices { planItems[idx].isSelected = false }
                    }
                    .controlSize(.mini)
                    Spacer()
                    Text("相对路径 / 动作 / 本地 vs 远程 / 原因")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }

                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach($planItems) { $item in
                            HStack(spacing: 8) {
                                Toggle("", isOn: $item.isSelected)
                                    .labelsHidden()
                                    .controlSize(.small)

                                actionBadge(item.action)
                                    .frame(width: 66)

                                Text(item.relativePath)
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(minWidth: 200, maxWidth: .infinity, alignment: .leading)

                                Text(formatMeta(size: item.localSize, date: item.localModifiedAt))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .frame(width: 115, alignment: .trailing)

                                Text("→")
                                    .font(.system(size: 10))
                                    .foregroundColor(.secondary)

                                Text(formatMeta(size: item.remoteSize, date: item.remoteModifiedAt))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .frame(width: 115, alignment: .trailing)

                                Text(item.reason)
                                    .font(.system(size: 10))
                                    .foregroundColor(.secondary)
                                    .frame(width: 105, alignment: .trailing)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            Divider()
                        }
                    }
                }
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(6)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color(NSColor.separatorColor), lineWidth: 0.75)
                )
            }
        }
    }

    private func actionBadge(_ action: SyncActionKind) -> some View {
        let color: Color
        switch action {
        case .uploadNew, .uploadUpdate: color = .blue
        case .downloadNew, .downloadUpdate: color = .green
        case .deleteRemote, .deleteLocal: color = .red
        }
        return Text(action.displayLabel)
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14))
            .foregroundColor(color)
            .clipShape(Capsule())
    }

    private func formatMeta(size: UInt64?, date: Date?) -> String {
        guard let size else { return "—" }
        let s = ByteCountFormatter.string(
            fromByteCount: Int64(bitPattern: min(size, UInt64(Int64.max))),
            countStyle: .file
        )
        if let date {
            return "\(s) \(Self.dateFormatter.string(from: date))"
        }
        return s
    }

    private func runScan() async {
        guard let client = session.client else {
            scanError = "尚未连接到远程主机。"
            return
        }
        isScanning = true
        scanError = nil

        let patterns = ignoreText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let options = SyncOptions(
            direction: direction,
            criteria: criteria,
            recursive: recursive,
            deleteExtraneous: direction == .bidirectional ? false : deleteExtraneous,
            ignorePatterns: patterns
        )

        do {
            let localRoot = URL(fileURLWithPath: session.localPath, isDirectory: true)
            let items = try await DirectorySyncEngine.buildSyncPlan(
                localRoot: localRoot,
                remoteRoot: session.remotePath,
                client: client,
                options: options
            )
            planItems = items
            hasScanned = true
        } catch {
            scanError = error.localizedDescription
        }
        isScanning = false
    }

    private func executeAndDismiss() {
        let approved = selectedItems
        onDismiss()
        Task {
            await session.executeSyncPlan(approved)
        }
    }
}
