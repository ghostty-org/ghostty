import SwiftUI

struct TransferQueueView: View {
    @ObservedObject var queueManager: TransferQueueManager
    @State private var isExpanded = true
    @State private var panelHeight: CGFloat = 156
    @State private var dragStartHeight: CGFloat?

    var body: some View {
        VStack(spacing: 0) {
            if isExpanded {
                QueueResizeHandle(height: $panelHeight, dragStartHeight: $dragStartHeight)
            } else {
                Divider()
            }

            queueHeader

            if isExpanded {
                Divider()
                if queueManager.items.isEmpty {
                    HStack {
                        Spacer()
                        Text("传输队列为空 — 在双栏间拖拽或点击上传/下载开始传输")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .frame(height: 54)
                    .background(Color(NSColor.controlBackgroundColor))
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(queueManager.items) { item in
                                TransferQueueRow(
                                    item: item,
                                    onPause: { queueManager.pause(id: item.id) },
                                    onResume: { queueManager.resume(id: item.id) },
                                    onRetry: { queueManager.retry(id: item.id) },
                                    onCancel: { queueManager.cancel(id: item.id) }
                                )
                                Divider()
                            }
                        }
                    }
                    .frame(height: panelHeight)
                    .background(Color(NSColor.controlBackgroundColor))
                }
            }
        }
    }

    private var queueHeader: some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                    Text("传输队列")
                        .font(.system(size: 11, weight: .semibold))
                    if queueManager.activeCount > 0 {
                        Text("\(queueManager.activeCount) 进行中")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.16))
                            .foregroundColor(.accentColor)
                            .clipShape(Capsule())
                    }
                    if queueManager.failedCount > 0 {
                        Text("\(queueManager.failedCount) 失败")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.red.opacity(0.16))
                            .foregroundColor(.red)
                            .clipShape(Capsule())
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer()

            HStack(spacing: 4) {
                Text("冲突策略:")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                Picker("", selection: $queueManager.defaultConflictPolicy) {
                    ForEach(TransferConflictPolicy.allCases, id: \.self) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
                .labelsHidden()
                .controlSize(.mini)
                .frame(width: 112)
            }

            if queueManager.failedCount > 0 {
                Button("重试失败") {
                    queueManager.retryAllFailed()
                }
                .controlSize(.mini)
            }

            Button("清除已完成") {
                queueManager.clearFinished()
            }
            .controlSize(.mini)
            .disabled(!queueManager.items.contains { $0.status.isFinished })

            Button("全部取消") {
                queueManager.cancelAll()
            }
            .controlSize(.mini)
            .disabled(queueManager.activeCount == 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(Color(NSColor.windowBackgroundColor))
    }
}

private struct TransferQueueRow: View {
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    let item: TransferTaskItem
    let onPause: () -> Void
    let onResume: () -> Void
    let onRetry: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: item.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                .font(.system(size: 12))
                .foregroundColor(item.direction == .upload ? .accentColor : .green)

            Text(item.hostDisplayName)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Color(NSColor.separatorColor).opacity(0.25))
                .cornerRadius(3)
                .lineLimit(1)

            Text(item.fileName)
                .font(.system(size: 11))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(minWidth: 120, maxWidth: 260, alignment: .leading)

            ProgressView(value: item.progressFraction)
                .progressViewStyle(.linear)
                .frame(minWidth: 100, maxWidth: .infinity)

            Text(metricsText)
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(statusColor)
                .frame(width: 210, alignment: .trailing)
                .lineLimit(1)

            HStack(spacing: 4) {
                if case .running = item.status {
                    rowAction("pause.fill", help: "暂停", action: onPause)
                } else if case .paused = item.status {
                    rowAction("play.fill", help: "继续", action: onResume)
                } else if case .failed = item.status {
                    rowAction("arrow.clockwise", help: "重试", action: onRetry)
                } else if case .cancelled = item.status {
                    rowAction("arrow.clockwise", help: "重试", action: onRetry)
                }

                if !item.status.isFinished {
                    rowAction("xmark", help: "取消", action: onCancel)
                }
            }
            .frame(width: 44, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
    }

    private var metricsText: String {
        switch item.status {
        case .running:
            let done = Self.byteFormatter.string(fromByteCount: Int64(bitPattern: min(item.bytesTransferred, UInt64(Int64.max))))
            let total = Self.byteFormatter.string(fromByteCount: Int64(bitPattern: min(item.totalBytes, UInt64(Int64.max))))
            if item.bytesPerSecond > 1 {
                let speed = Self.byteFormatter.string(fromByteCount: Int64(item.bytesPerSecond)) + "/s"
                if let eta = item.etaSeconds {
                    return "\(done)/\(total) · \(speed) · \(formatETA(eta))"
                }
                return "\(done)/\(total) · \(speed)"
            }
            return "\(done)/\(total)"
        default:
            return item.status.displayText
        }
    }

    private var statusColor: Color {
        switch item.status {
        case .completed: return .green
        case .failed: return .red
        case .paused: return .orange
        default: return .secondary
        }
    }

    private func formatETA(_ seconds: TimeInterval) -> String {
        let secs = max(0, Int(seconds.rounded()))
        if secs < 60 { return "\(secs)s" }
        let mins = secs / 60
        let rem = secs % 60
        return "\(mins)m\(rem)s"
    }

    private func rowAction(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10))
                .foregroundColor(.secondary)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

private struct QueueResizeHandle: View {
    @Binding var height: CGFloat
    @Binding var dragStartHeight: CGFloat?
    @State private var isHovered = false

    var body: some View {
        ZStack {
            Rectangle()
                .fill(isHovered ? Color.accentColor : Color(NSColor.separatorColor))
                .frame(height: 1)
        }
        .frame(height: 5)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                NSCursor.resizeUpDown.push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { value in
                    if dragStartHeight == nil {
                        dragStartHeight = height
                    }
                    let proposed = (dragStartHeight ?? height) - value.translation.height
                    height = min(max(proposed, 80), 420)
                }
                .onEnded { _ in
                    dragStartHeight = nil
                }
        )
    }
}
