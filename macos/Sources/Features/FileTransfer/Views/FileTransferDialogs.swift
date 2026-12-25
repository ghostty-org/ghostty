import SwiftUI
import AppKit

// MARK: - Conflict Resolution Sheet

struct TransferConflictSheet: View {
    let prompt: TransferConflictPrompt
    let onResolve: (TransferConflictResolution, Bool) -> Void

    @State private var applyToBatch = false

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 18))
                    .foregroundColor(.orange)
                Text("目标文件已存在")
                    .font(.headline)
            }

            Text(prompt.fileName)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .lineLimit(2)

            HStack(spacing: 16) {
                comparisonCard(
                    title: prompt.direction == .upload ? "源文件（本地）" : "源文件（远程）",
                    size: prompt.sourceSize,
                    modifiedAt: prompt.sourceModifiedAt
                )
                comparisonCard(
                    title: prompt.direction == .upload ? "目标文件（远程）" : "目标文件（本地）",
                    size: prompt.destinationSize,
                    modifiedAt: prompt.destinationModifiedAt
                )
            }

            Toggle("对本次队列中其余冲突文件应用相同操作", isOn: $applyToBatch)
                .font(.system(size: 12))

            HStack(spacing: 8) {
                Button("取消队列", role: .destructive) {
                    onResolve(.cancelBatch, applyToBatch)
                }
                Spacer()
                Button("跳过") {
                    onResolve(.skip, applyToBatch)
                }
                Button("自动重命名") {
                    onResolve(.rename, applyToBatch)
                }
                if prompt.canResume {
                    Button("断点续传") {
                        onResolve(.resume, applyToBatch)
                    }
                }
                Button("覆盖") {
                    onResolve(.overwrite, applyToBatch)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    private func comparisonCard(title: String, size: UInt64, modifiedAt: Date?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(.secondary)
            Text("大小：\(ByteCountFormatter.string(fromByteCount: Int64(bitPattern: min(size, UInt64(Int64.max))), countStyle: .file))")
                .font(.system(size: 11, design: .monospaced))
            Text("修改：\(modifiedAt.map { Self.dateFormatter.string(from: $0) } ?? "未知")")
                .font(.system(size: 11, design: .monospaced))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(NSColor.separatorColor), lineWidth: 0.75)
        )
    }
}

// MARK: - Chmod Sheet

struct ChmodSheet: View {
    let targetName: String
    @State private var mode: UInt32
    @State private var octalText: String
    let onCancel: () -> Void
    let onConfirm: (UInt32) -> Void

    init(targetName: String, currentMode: UInt32, onCancel: @escaping () -> Void, onConfirm: @escaping (UInt32) -> Void) {
        self.targetName = targetName
        let masked = currentMode & 0o7777
        self._mode = State(initialValue: masked)
        self._octalText = State(initialValue: String(format: "%04o", masked))
        self.onCancel = onCancel
        self.onConfirm = onConfirm
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("修改权限 (chmod)")
                .font(.headline)
            Text(targetName)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.secondary)
                .lineLimit(1)

            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
                GridRow {
                    Text("")
                    Text("读取 (R)").font(.system(size: 11, weight: .semibold))
                    Text("写入 (W)").font(.system(size: 11, weight: .semibold))
                    Text("执行 (X)").font(.system(size: 11, weight: .semibold))
                }
                permissionRow("所有者", readBit: 0o400, writeBit: 0o200, execBit: 0o100)
                permissionRow("所属组", readBit: 0o040, writeBit: 0o020, execBit: 0o010)
                permissionRow("其他用户", readBit: 0o004, writeBit: 0o002, execBit: 0o001)
            }
            .padding(10)
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(6)

            HStack {
                Text("八进制值:")
                    .font(.system(size: 12))
                TextField("0755", text: $octalText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 80)
                    .onChange(of: octalText) { newValue in
                        if let parsed = UInt32(newValue.trimmingCharacters(in: .whitespaces), radix: 8) {
                            mode = parsed & 0o7777
                        }
                    }
                Spacer()
                Text(RemoteFilePermissions(rawValue: 0o100000 | mode).symbolicString)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("应用") {
                    onConfirm(mode)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
    }

    private func permissionRow(_ label: String, readBit: UInt32, writeBit: UInt32, execBit: UInt32) -> some View {
        GridRow {
            Text(label).font(.system(size: 12))
            Toggle("", isOn: bitBinding(readBit)).labelsHidden()
            Toggle("", isOn: bitBinding(writeBit)).labelsHidden()
            Toggle("", isOn: bitBinding(execBit)).labelsHidden()
        }
    }

    private func bitBinding(_ bit: UInt32) -> Binding<Bool> {
        Binding(
            get: { (mode & bit) != 0 },
            set: { enabled in
                if enabled {
                    mode |= bit
                } else {
                    mode &= ~bit
                }
                octalText = String(format: "%04o", mode)
            }
        )
    }
}

// MARK: - File / Folder Name Prompt Sheet

struct FileNamePromptSheet: View {
    let title: String
    let placeholder: String
    @State private var name: String
    let onCancel: () -> Void
    let onConfirm: (String) -> Void

    init(
        title: String,
        placeholder: String,
        initialName: String = "",
        onCancel: @escaping () -> Void,
        onConfirm: @escaping (String) -> Void
    ) {
        self.title = title
        self.placeholder = placeholder
        self._name = State(initialValue: initialName)
        self.onCancel = onCancel
        self.onConfirm = onConfirm
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.headline)
            TextField(placeholder, text: $name)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("确定") {
                    onConfirm(name.trimmingCharacters(in: .whitespacesAndNewlines))
                }
                .buttonStyle(.borderedProminent)
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 340)
    }
}

// MARK: - Quick Connect / Saved Host Picker Sheet

struct QuickConnectSheet: View {
    @ObservedObject var sessionStore: SessionStore
    let onConnectNode: (SessionNode) -> Void
    let onQuickConnect: (SFTPEndpoint) -> Void
    let onCancel: () -> Void

    @State private var selectedTab = 0
    @State private var searchText = ""
    @State private var hostname = ""
    @State private var portText = "22"
    @State private var username = "root"
    @State private var authMethod: AuthConfig.Method = .agent
    @State private var identityPath = ""
    @State private var password = ""

    private var savedSSHHosts: [SessionNode] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return sessionStore.library.allHosts().filter { node in
            guard case let .host(cfg) = node.kind,
                  cfg.protocolType == .ssh2 || cfg.protocolType == .ssh1 else {
                return false
            }
            if query.isEmpty { return true }
            return node.name.lowercased().contains(query)
                || cfg.hostname.lowercased().contains(query)
                || (cfg.username?.lowercased().contains(query) ?? false)
        }
    }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("新建文件传输连接")
                    .font(.headline)
                Spacer()
                Picker("", selection: $selectedTab) {
                    Text("已保存主机").tag(0)
                    Text("快速连接").tag(1)
                }
                .pickerStyle(.segmented)
                .frame(width: 200)
            }

            if selectedTab == 0 {
                savedHostsPane
            } else {
                quickFormPane
            }

            HStack {
                Spacer()
                Button("取消", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                if selectedTab == 1 {
                    Button("连接") {
                        submitQuickConnect()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(hostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 480, height: 390)
    }

    private var savedHostsPane: some View {
        VStack(spacing: 8) {
            TextField("搜索主机名 / IP / 用户名...", text: $searchText)
                .textFieldStyle(.roundedBorder)

            if savedSSHHosts.isEmpty {
                Spacer()
                Text("未找到匹配的 SSH 主机，可切换到「快速连接」手动填写。")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                List(savedSSHHosts) { node in
                    if case let .host(cfg) = node.kind {
                        Button {
                            onConnectNode(node)
                        } label: {
                            HStack {
                                Image(systemName: "desktopcomputer")
                                    .foregroundColor(cfg.tabColor.displayColor.map { Color($0) } ?? .accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(node.name)
                                        .font(.system(size: 12, weight: .medium))
                                    let user = (cfg.username?.isEmpty == false) ? "\(cfg.username!)@" : ""
                                    Text("\(user)\(cfg.hostname):\(cfg.port)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Image(systemName: "arrow.right.circle")
                                    .foregroundColor(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private var quickFormPane: some View {
        Form {
            TextField("主机地址 (IP / 域名):", text: $hostname)
            HStack {
                TextField("用户名:", text: $username)
                TextField("端口:", text: $portText)
                    .frame(width: 90)
            }
            Picker("认证方式:", selection: $authMethod) {
                ForEach(AuthConfig.Method.allCases, id: \.self) { method in
                    Text(method.displayName).tag(method)
                }
            }
            if authMethod == .identityFile {
                HStack {
                    TextField("私钥路径:", text: $identityPath)
                    Button("浏览...") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = true
                        panel.canChooseDirectories = false
                        panel.showsHiddenFiles = true
                        panel.directoryURL = URL(fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent(".ssh"))
                        if panel.runModal() == .OK, let url = panel.url {
                            identityPath = url.path
                        }
                    }
                }
            }
            if authMethod == .password {
                SecureField("密码（可选，留空连接时提示）:", text: $password)
            }
        }
        .formStyle(.grouped)
    }

    private func submitQuickConnect() {
        let hostTrimmed = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hostTrimmed.isEmpty else { return }
        let userTrimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 22

        var accountID: UUID?
        if authMethod == .password && !password.isEmpty {
            let tempID = UUID()
            if (try? KeychainCredentialStore.shared.savePassword(password, for: tempID)) != nil {
                accountID = tempID
            }
        }

        let config = HostConfig(
            protocolType: .ssh2,
            hostname: hostTrimmed,
            port: port > 0 ? port : 22,
            username: userTrimmed.isEmpty ? nil : userTrimmed,
            auth: AuthConfig(
                method: authMethod,
                keychainAccountID: accountID,
                identityFilePath: identityPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : identityPath
            )
        )
        let label = userTrimmed.isEmpty ? hostTrimmed : "\(userTrimmed)@\(hostTrimmed)"
        let endpoint = SFTPEndpoint(hostID: nil, displayName: label, host: config, proxies: sessionStore.library.proxies)
        onQuickConnect(endpoint)
    }
}
