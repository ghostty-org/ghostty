import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct SecureCRTImportSheet: View {
    enum Step: Int, CaseIterable {
        case source = 1
        case preview = 2
        case done = 3

        var title: String {
            switch self {
            case .source: return "1. 选择来源"
            case .preview: return "2. 预览与确认"
            case .done: return "3. 完成"
            }
        }
    }

    enum SourceMode: String, CaseIterable {
        case iniDirectory
        case xmlFile
        case sshConfig
    }

    @ObservedObject var store: SessionStore
    @ObservedObject var coordinator: SessionSidebarCoordinator
    let onDismiss: () -> Void

    @State private var step: Step = .source
    @State private var sourceMode: SourceMode = .iniDirectory
    @State private var selectedURL: URL?
    @State private var importPasswords: Bool = true
    @State private var importFirewalls: Bool = true
    @State private var passphrase: String = ""
    @State private var conflictStrategy: ImportConflictStrategy = .skip

    @State private var loadedBundle: SecureCRTImportBundle?
    @State private var preview: SecureCRTImportPreview?
    @State private var deselectedGroupIDs: Set<String> = []
    @State private var importResult: SecureCRTImportResult?
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            headerView
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let errorMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                            Text(errorMessage)
                                .font(.caption)
                            Spacer()
                            Button("关闭") { self.errorMessage = nil }
                                .buttonStyle(.plain)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(10)
                        .background(Color.orange.opacity(0.12))
                        .cornerRadius(8)
                    }

                    switch step {
                    case .source:
                        stepSourceView
                    case .preview:
                        stepPreviewView
                    case .done:
                        stepDoneView
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            footerView
        }
        .frame(width: 620, height: 520)
        .onAppear {
            let defaultDir = SecureCRTIniParser.defaultConfigDirectory()
            if selectedURL == nil, FileManager.default.fileExists(atPath: defaultDir.path) {
                selectedURL = defaultDir
            }
        }
    }

    // MARK: - Header

    private var headerView: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("导入 SecureCRT 主机会话")
                    .font(.headline)
                Text("支持 Config 目录 (.ini)、导出文件 (.xml) 与 ~/.ssh/config，保留分组树并迁移密码至 Keychain")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer()
            HStack(spacing: 4) {
                ForEach(Step.allCases, id: \.self) { item in
                    Text(item.title)
                        .font(.system(size: 11, weight: step == item ? .semibold : .regular))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(step == item ? Color.accentColor : Color(NSColor.controlBackgroundColor))
                        .foregroundColor(step == item ? .white : .secondary)
                        .clipShape(Capsule())
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(Color(NSColor.windowBackgroundColor))
    }

    // MARK: - Step 1: Source Selection

    private var stepSourceView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                sourceCard(
                    mode: .iniDirectory,
                    title: "方式 A：Config / Sessions 目录 (.ini)",
                    subtitle: "自动读取 Sessions/、Firewalls/ 与 Default.ini",
                    icon: "folder.fill",
                    placeholder: "选择 VanDyke/SecureCRT/Config 或 Sessions 目录...",
                    buttonTitle: "浏览目录..."
                ) {
                    pickDirectory()
                }

                sourceCard(
                    mode: .xmlFile,
                    title: "方式 B：SecureCRT 导出文件 (.xml)",
                    subtitle: "支持 Tools → Export Settings 导出的跨平台 XML",
                    icon: "doc.text.fill",
                    placeholder: "选择 SecureCRT 导出的 .xml 文件...",
                    buttonTitle: "选择 XML..."
                ) {
                    pickXMLFile()
                }
            }

            // Bonus SSH config option
            HStack(spacing: 10) {
                Button {
                    sourceMode = .sshConfig
                    selectedURL = SSHConfigImporter.defaultSSHConfigURL
                    errorMessage = nil
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: sourceMode == .sshConfig ? "largecircle.fill.circle" : "circle")
                            .foregroundColor(sourceMode == .sshConfig ? .accentColor : .secondary)
                        Text("也可快速导入 ~/.ssh/config")
                            .font(.system(size: 12))
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                if sourceMode == .sshConfig {
                    Text(SSHConfigImporter.defaultSSHConfigURL.path)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(NSColor.controlBackgroundColor).opacity(0.6))
            .cornerRadius(8)

            // Options Panel
            VStack(alignment: .leading, spacing: 10) {
                Text("密码迁移与冲突处理")
                    .font(.system(size: 12, weight: .semibold))

                Toggle("解密导入已保存密码（Password V2 02:/03: 与 v1）并直接存入 macOS Keychain", isOn: $importPasswords)
                    .font(.system(size: 12))

                Toggle("同时导入 Firewalls/ 跳板机代理与端口转发规则", isOn: $importFirewalls)
                    .font(.system(size: 12))

                if importPasswords {
                    HStack(spacing: 8) {
                        Text("SecureCRT 主密码（可选）：")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        SecureField("未设置 Config Passphrase 请留空", text: $passphrase)
                            .textFieldStyle(.roundedBorder)
                    }
                }

                HStack(spacing: 12) {
                    Text("同名会话冲突时：")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Picker("", selection: $conflictStrategy) {
                        ForEach(ImportConflictStrategy.allCases, id: \.self) { strategy in
                            Text(strategy.displayName).tag(strategy)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .horizontalRadioGroupLayout()
                    .labelsHidden()
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(10)
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color(NSColor.separatorColor), lineWidth: 0.75)
            )
        }
    }

    private func sourceCard(
        mode: SourceMode,
        title: String,
        subtitle: String,
        icon: String,
        placeholder: String,
        buttonTitle: String,
        onPick: @escaping () -> Void
    ) -> some View {
        let isSelected = sourceMode == mode
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: icon)
                    .foregroundColor(isSelected ? .accentColor : .secondary)
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer()
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundColor(isSelected ? .accentColor : .secondary)
            }
            Text(subtitle)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(2)

            HStack(spacing: 6) {
                Text(isSelected ? (selectedURL?.path ?? placeholder) : placeholder)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(isSelected && selectedURL != nil ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Color(NSColor.textBackgroundColor))
                    .cornerRadius(5)

                Button(buttonTitle) {
                    sourceMode = mode
                    onPick()
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? Color.accentColor.opacity(0.08) : Color(NSColor.controlBackgroundColor).opacity(0.5))
        .cornerRadius(10)
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isSelected ? Color.accentColor : Color(NSColor.separatorColor), lineWidth: isSelected ? 1.5 : 0.75)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            sourceMode = mode
            errorMessage = nil
        }
    }

    // MARK: - Step 2: Preview

    private var stepPreviewView: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let preview {
                HStack(spacing: 10) {
                    kpiCard(title: "分组目录", value: "\(preview.folderCount)", color: .primary)
                    kpiCard(title: "主机会话", value: "\(preview.hostCount)", color: .primary)
                    kpiCard(
                        title: "可解密密码",
                        value: "\(preview.decryptablePasswordCount)",
                        color: preview.decryptablePasswordCount > 0 ? .green : .secondary
                    )
                    kpiCard(title: "跳板机 / 隧道", value: "\(preview.firewallCount) / \(preview.portForwardCount)", color: .primary)
                }

                if preview.needsPassphrase {
                    HStack(spacing: 8) {
                        Image(systemName: "key.fill")
                            .foregroundColor(.orange)
                        Text("检测到受主密码保护的会话（03:/02:）：")
                            .font(.caption)
                        SecureField("输入 SecureCRT 主密码", text: $passphrase)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 180)
                        Button("重新验证") {
                            if let bundle = loadedBundle {
                                self.preview = SecureCRTImporter.preview(bundle: bundle, passphrase: passphrase)
                            }
                        }
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.1))
                    .cornerRadius(8)
                }

                if !preview.warnings.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(preview.warnings, id: \.self) { warning in
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 11))
                                    .foregroundColor(.orange)
                                Text(warning)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(8)
                }

                VStack(spacing: 0) {
                    HStack {
                        Text("待导入分组预览（可取消勾选不需要的分组）")
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Button("全选") { deselectedGroupIDs.removeAll() }
                            .buttonStyle(.plain)
                            .font(.caption)
                            .foregroundColor(.accentColor)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(NSColor.controlBackgroundColor))

                    Divider()

                    VStack(spacing: 0) {
                        ForEach(preview.groups) { group in
                            let isChecked = !deselectedGroupIDs.contains(group.id)
                            HStack {
                                Toggle(isOn: Binding(
                                    get: { isChecked },
                                    set: { checked in
                                        if checked {
                                            deselectedGroupIDs.remove(group.id)
                                        } else {
                                            deselectedGroupIDs.insert(group.id)
                                        }
                                    }
                                )) {
                                    HStack(spacing: 6) {
                                        Image(systemName: group.id.isEmpty ? "desktopcomputer" : "folder.fill")
                                            .foregroundColor(.accentColor)
                                            .font(.system(size: 12))
                                        Text(group.displayName)
                                            .font(.system(size: 12, weight: .medium))
                                        Text("(\(group.hostCount) 台主机)")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }
                                .toggleStyle(.checkbox)

                                Spacer()

                                if group.passwordCount > 0 {
                                    Text("\(group.passwordCount) 个密码")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)

                            if group.id != preview.groups.last?.id {
                                Divider()
                            }
                        }
                    }
                }
                .cornerRadius(8)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color(NSColor.separatorColor), lineWidth: 0.75)
                )
            }
        }
    }

    private func kpiCard(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .foregroundColor(color)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(NSColor.separatorColor), lineWidth: 0.75)
        )
    }

    // MARK: - Step 3: Done

    private var stepDoneView: some View {
        VStack(spacing: 14) {
            Spacer().frame(height: 16)
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 44))
                .foregroundColor(.green)

            if let result = importResult {
                Text("导入完成：新增 \(result.importedHosts) 台主机、\(result.importedFolders) 个分组")
                    .font(.headline)

                Text("覆盖更新 \(result.updatedHosts) 台 · 跳过 \(result.skippedHosts) 台 · 跳板机/代理 \(result.importedProxies) 个 · 存入 Keychain 密码 \(result.importedPasswords) 个")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Text("密码已通过 AES-256-GCM 加密存入本地凭证库（由 macOS Keychain 单主密钥保护），主机树已保存到 sessions.json。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)

                if !result.warnings.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(result.warnings.prefix(8), id: \.self) { w in
                            Text("• \(w)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        if result.warnings.count > 8 {
                            Text("...以及另外 \(result.warnings.count - 8) 条提示")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: 480, alignment: .leading)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(8)
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Footer

    private var footerView: some View {
        HStack {
            if step == .preview {
                Button("← 上一步") {
                    step = .source
                }
            } else if step == .source {
                Button("取消") {
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)
            }

            Spacer()

            switch step {
            case .source:
                Button("扫描并预览 →") {
                    scanSource()
                }
                .buttonStyle(.borderedProminent)
                .disabled(selectedURL == nil && sourceMode != .sshConfig)
                .keyboardShortcut(.defaultAction)

            case .preview:
                let count = selectedSessionPaths().count
                Button("确认导入 \(count) 台主机") {
                    performImport()
                }
                .buttonStyle(.borderedProminent)
                .disabled(count == 0)
                .keyboardShortcut(.defaultAction)

            case .done:
                Button("完成并查看侧边栏") {
                    coordinator.isSidebarVisible = true
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Actions

    private func pickDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = false
        let defaultDir = SecureCRTIniParser.defaultConfigDirectory()
        if FileManager.default.fileExists(atPath: defaultDir.path) {
            panel.directoryURL = defaultDir
        }
        if panel.runModal() == .OK, let url = panel.url {
            selectedURL = url
            errorMessage = nil
        }
    }

    private func pickXMLFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.xml]
        if panel.runModal() == .OK, let url = panel.url {
            selectedURL = url
            errorMessage = nil
        }
    }

    private func scanSource() {
        errorMessage = nil
        let targetURL: URL
        if sourceMode == .sshConfig {
            targetURL = SSHConfigImporter.defaultSSHConfigURL
        } else if let selectedURL {
            targetURL = selectedURL
        } else {
            return
        }

        do {
            let bundle = try SecureCRTImporter.loadBundle(from: targetURL)
            let p = SecureCRTImporter.preview(bundle: bundle, passphrase: passphrase)
            if p.hostCount == 0 {
                errorMessage = "所选来源中未找到可导入的主机会话。"
                return
            }
            loadedBundle = bundle
            preview = p
            deselectedGroupIDs.removeAll()
            step = .preview
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func selectedSessionPaths() -> Set<String> {
        guard let preview else { return [] }
        var paths = Set<String>()
        for group in preview.groups where !deselectedGroupIDs.contains(group.id) {
            paths.formUnion(group.sessionPaths)
        }
        return paths
    }

    private func performImport() {
        guard let bundle = loadedBundle else { return }
        let options = SecureCRTImportOptions(
            importPasswords: importPasswords,
            passphrase: passphrase,
            importFirewalls: importFirewalls,
            conflictStrategy: conflictStrategy,
            selectedRelativePaths: selectedSessionPaths()
        )
        let result = SecureCRTImporter.apply(
            bundle: bundle,
            options: options,
            store: store,
            credentials: KeychainCredentialStore.shared
        )
        // Auto-expand imported top-level folders so user immediately sees migrated hosts.
        for node in store.library.root where node.isFolder {
            coordinator.expandFolder(node.id)
        }
        importResult = result
        step = .done
    }
}
