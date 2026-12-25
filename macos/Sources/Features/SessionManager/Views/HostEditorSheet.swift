import SwiftUI
import AppKit

struct HostEditorSheet: View {
    enum EditorTab: String, CaseIterable, Identifiable {
        case basic = "基础连接"
        case auth = "认证与密钥"
        case proxy = "跳板机与端口转发"
        case logging = "终端、日志与自动化"

        var id: String { rawValue }
    }

    @ObservedObject var store: SessionStore
    @ObservedObject var ghostty: Ghostty.App
    weak var controller: TerminalController?
    let mode: HostEditorRequest.Mode
    let onDismiss: () -> Void

    @State private var selectedTab: EditorTab = .basic
    @State private var name: String = ""
    @State private var selectedFolderID: UUID?
    @State private var protocolType: ProtocolType = .ssh2
    @State private var hostname: String = ""
    @State private var portText: String = "22"
    @State private var username: String = ""
    @State private var tabColor: TerminalTabColor = .none
    @State private var notes: String = ""
    @State private var workingDirectory: String = ""

    @State private var authMethod: AuthConfig.Method = .agent
    @State private var identityFilePath: String = ""
    @State private var keychainAccountID: UUID?
    @State private var passwordInput: String = ""
    @State private var hasStoredPassword: Bool = false
    @State private var shouldClearStoredPassword: Bool = false

    @State private var selectedProxyID: UUID?
    @State private var customProxyJump: String = ""
    @State private var portForwards: [PortForward] = []
    @State private var showingAddProxyForm = false
    @State private var newProxyName = ""
    @State private var newProxyKind: ProxyProfile.Kind = .sshJump
    @State private var newProxyHost = ""
    @State private var newProxyPort = "22"
    @State private var newProxyUser = ""

    @State private var autoStartLogging: Bool = true
    @State private var logPathTemplate: String = "~/Logs/ghostty/%Y-%M-%D_%S.log"
    @State private var stripANSI: Bool = true
    @State private var prependTimestamp: Bool = false
    @State private var keepAliveText: String = "60"
    @State private var forwardAgent: Bool = false
    @State private var useGhosttySSHWrapper: Bool = true
    @State private var extraArgsText: String = ""
    @State private var logonCommandsText: String = ""

    @State private var didLoadInitialState = false

    private var existingNodeID: UUID? {
        if case let .edit(nodeID) = mode { return nodeID }
        return nil
    }

    private var canSave: Bool {
        if protocolType == .localShell {
            return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !hostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            // Sheet Header
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(existingNodeID == nil ? "新建主机会话" : "会话属性 — \(name)")
                        .font(.headline)
                    Text(headerSubtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Text(protocolType.displayName)
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.15))
                    .foregroundColor(.accentColor)
                    .clipShape(Capsule())
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(Color(NSColor.windowBackgroundColor))

            Divider()

            // Tab Strip
            Picker("", selection: $selectedTab) {
                ForEach(EditorTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)

            Divider()

            // Form Content
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch selectedTab {
                    case .basic:
                        basicTabView
                    case .auth:
                        authTabView
                    case .proxy:
                        proxyTabView
                    case .logging:
                        loggingTabView
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            // Footer Buttons
            HStack {
                Button("取消") {
                    onDismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("保存") {
                    _ = saveNode()
                    onDismiss()
                }
                .disabled(!canSave)

                Button("保存并连接") {
                    if let saved = saveNode() {
                        onDismiss()
                        SessionLauncher.connect(
                            node: saved,
                            mode: .newTab,
                            from: controller,
                            ghostty: ghostty,
                            store: store
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canSave)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 580, height: 470)
        .onAppear {
            loadInitialStateIfNeeded()
        }
    }

    private var headerSubtitle: String {
        if let existingNodeID {
            return "路径：\(store.library.folderPath(of: existingNodeID))"
        }
        if let folderID = selectedFolderID {
            let match = store.library.allFolders().first(where: { $0.id == folderID })
            return "新建于：\(match?.path ?? "Sessions")"
        }
        return "新建于：Sessions (根目录)"
    }

    // MARK: - Tab 1: Basic

    private var basicTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                labeledField("显示名称") {
                    TextField("例如：180.184.55.18-hs", text: $name)
                        .textFieldStyle(.roundedBorder)
                }
                labeledField("所属分组") {
                    Picker("", selection: $selectedFolderID) {
                        Text("Sessions (根目录)").tag(UUID?.none)
                        ForEach(store.library.allFolders(), id: \.id) { folder in
                            Text(folder.path).tag(Optional(folder.id))
                        }
                    }
                    .labelsHidden()
                }
            }

            if protocolType == .localShell {
                HStack(spacing: 12) {
                    labeledField("协议") {
                        Picker("", selection: $protocolType) {
                            ForEach(ProtocolType.allCases, id: \.self) { proto in
                                Text(proto.displayName).tag(proto)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: protocolType) { newValue in
                            if newValue.defaultPort > 0 {
                                portText = String(newValue.defaultPort)
                            }
                        }
                    }
                    .frame(width: 150)

                    labeledField("默认工作目录 (Working Directory)") {
                        HStack(spacing: 6) {
                            TextField("例如：~/Documents/projects/my-app", text: $workingDirectory)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                            Button("浏览...") {
                                browseWorkingDirectory()
                            }
                        }
                    }
                }

                labeledField("Tab 标识色") {
                    HStack(spacing: 6) {
                        ForEach(TerminalTabColor.allCases, id: \.self) { color in
                            Button {
                                tabColor = color
                            } label: {
                                Image(nsImage: color.swatchImage(selected: tabColor == color))
                            }
                            .buttonStyle(.plain)
                            .help(color.localizedName)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } else {
                HStack(spacing: 12) {
                    labeledField("协议") {
                        Picker("", selection: $protocolType) {
                            ForEach(ProtocolType.allCases, id: \.self) { proto in
                                Text(proto.displayName).tag(proto)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: protocolType) { newValue in
                            if newValue.defaultPort > 0 {
                                portText = String(newValue.defaultPort)
                            }
                        }
                    }
                    .frame(width: 150)

                    labeledField(protocolType == .custom ? "执行命令" : "主机地址 (Hostname / IP)") {
                        TextField(
                            protocolType == .custom ? "例如：mosh root@example.com" : "例如：180.184.55.18",
                            text: $hostname
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    }

                    labeledField("端口") {
                        TextField("22", text: $portText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .disabled(protocolType == .custom)
                    }
                    .frame(width: 78)
                }

                if protocolType == .custom {
                    Text("提示：Custom Command 适合持久进程（如 mosh/ssh）；若只是执行 cd 后退出会导致终端立即结束。打开本机目录请将协议切换为「本机 Shell (Local Shell)」。")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    labeledField("工作目录（可选）") {
                        HStack(spacing: 6) {
                            TextField("例如：~/Documents/projects/my-app", text: $workingDirectory)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                            Button("浏览...") {
                                browseWorkingDirectory()
                            }
                        }
                    }
                }

                HStack(spacing: 12) {
                    labeledField("用户名") {
                        TextField("例如：root", text: $username)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .disabled(protocolType == .custom)
                    }

                    labeledField("Tab 标识色") {
                        HStack(spacing: 6) {
                            ForEach(TerminalTabColor.allCases, id: \.self) { color in
                                Button {
                                    tabColor = color
                                } label: {
                                    Image(nsImage: color.swatchImage(selected: tabColor == color))
                                }
                                .buttonStyle(.plain)
                                .help(color.localizedName)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            labeledField("备注（参与侧边栏搜索）") {
                TextField("可选备注信息...", text: $notes)
                    .textFieldStyle(.roundedBorder)
            }
        }
    }

    // MARK: - Tab 2: Auth

    private var authTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            labeledField("认证方式") {
                Picker("", selection: $authMethod) {
                    ForEach(AuthConfig.Method.allCases, id: \.self) { method in
                        Text(method.displayName).tag(method)
                    }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }

            if authMethod == .password {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("macOS Keychain 密码安全存储", systemImage: "lock.shield.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        if hasStoredPassword && !shouldClearStoredPassword {
                            Text("已保存密码")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.15))
                                .foregroundColor(.green)
                                .clipShape(Capsule())
                        }
                    }

                    HStack(spacing: 8) {
                        SecureField(
                            hasStoredPassword && !shouldClearStoredPassword
                                ? "已保存（留空保持不变，输入可更新）"
                                : "输入 SSH 登录密码...",
                            text: $passwordInput
                        )
                        .textFieldStyle(.roundedBorder)
                        .onChange(of: passwordInput) { newValue in
                            if !newValue.isEmpty {
                                shouldClearStoredPassword = false
                            }
                        }

                        if hasStoredPassword && !shouldClearStoredPassword {
                            Button("清除") {
                                shouldClearStoredPassword = true
                                passwordInput = ""
                            }
                            .foregroundColor(.red)
                        }
                    }

                    Text("连接时通过一次性 0600 Unix Socket + SSH_ASKPASS_REQUIRE=force 注入，绝不落盘明文或出现在 ps 命令行中。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(8)
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color(NSColor.separatorColor), lineWidth: 0.75)
                )
            }

            labeledField("SSH 私钥文件路径（可选）") {
                HStack(spacing: 8) {
                    TextField("~/.ssh/id_ed25519", text: $identityFilePath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                    Button("浏览...") {
                        browseIdentityFile()
                    }
                }
            }

            Toggle("启用 SSH Agent Forwarding (-A)", isOn: $forwardAgent)
        }
    }

    // MARK: - Tab 3: Proxy & Port Forwards

    private var proxyTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .bottom, spacing: 10) {
                labeledField("跳板机 / 代理预设（兼容 SecureCRT Firewall）") {
                    Picker("", selection: $selectedProxyID) {
                        Text("无（直连）").tag(UUID?.none)
                        ForEach(store.library.proxies) { proxy in
                            Text("\(proxy.name) (\(proxy.kind.displayName): \(proxy.hostname):\(proxy.port))")
                                .tag(Optional(proxy.id))
                        }
                    }
                    .labelsHidden()
                }
                Button(showingAddProxyForm ? "收起" : "+ 新增预设") {
                    showingAddProxyForm.toggle()
                }
            }

            if showingAddProxyForm {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        TextField("预设名（如 bastion-prod）", text: $newProxyName)
                            .textFieldStyle(.roundedBorder)
                        Picker("", selection: $newProxyKind) {
                            ForEach(ProxyProfile.Kind.allCases, id: \.self) { kind in
                                Text(kind.displayName).tag(kind)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 120)
                    }
                    HStack(spacing: 8) {
                        TextField("主机地址", text: $newProxyHost)
                            .textFieldStyle(.roundedBorder)
                        TextField("端口", text: $newProxyPort)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 64)
                        TextField("用户（可选）", text: $newProxyUser)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 110)
                        Button("添加") {
                            let port = Int(newProxyPort) ?? (newProxyKind == .sshJump ? 22 : 1080)
                            let proxy = ProxyProfile(
                                name: newProxyName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? newProxyHost
                                    : newProxyName.trimmingCharacters(in: .whitespacesAndNewlines),
                                kind: newProxyKind,
                                hostname: newProxyHost.trimmingCharacters(in: .whitespacesAndNewlines),
                                port: port,
                                username: newProxyUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? nil
                                    : newProxyUser.trimmingCharacters(in: .whitespacesAndNewlines)
                            )
                            store.addProxy(proxy)
                            selectedProxyID = proxy.id
                            newProxyName = ""
                            newProxyHost = ""
                            newProxyUser = ""
                            showingAddProxyForm = false
                        }
                        .disabled(newProxyHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                .padding(10)
                .background(Color(NSColor.controlBackgroundColor))
                .cornerRadius(8)
            }

            labeledField("或手动指定 ProxyJump (-J，优先于预设)") {
                TextField("例如：ops@10.0.1.10:22", text: $customProxyJump)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("端口转发规则 (Port Forwarding)")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Button("+ 新增规则") {
                        portForwards.append(PortForward(
                            direction: .local,
                            bindAddress: "127.0.0.1",
                            bindPort: 13306,
                            destHost: "127.0.0.1",
                            destPort: 3306
                        ))
                    }
                    .controlSize(.small)
                }

                if portForwards.isEmpty {
                    Text("暂无端口转发规则。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.vertical, 6)
                } else {
                    ForEach($portForwards) { $forward in
                        HStack(spacing: 6) {
                            Picker("", selection: $forward.direction) {
                                ForEach(PortForward.Direction.allCases, id: \.self) { dir in
                                    Text(dir.flag).tag(dir)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 62)

                            TextField("127.0.0.1", text: $forward.bindAddress)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(width: 90)

                            TextField("本地端口", value: $forward.bindPort, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(width: 64)

                            if forward.direction != .dynamic {
                                Text("→")
                                    .foregroundColor(.secondary)
                                TextField("目标主机", text: Binding(
                                    get: { forward.destHost ?? "" },
                                    set: { forward.destHost = $0 }
                                ))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))

                                TextField("端口", text: Binding(
                                    get: { forward.destPort.map(String.init) ?? "" },
                                    set: { forward.destPort = Int($0) }
                                ))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(width: 56)
                            } else {
                                Spacer()
                            }

                            Button {
                                portForwards.removeAll { $0.id == forward.id }
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundColor(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    // MARK: - Tab 4: Terminal, Logging & Automation

    private var loggingTabView: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("连接时自动开启会话日志录制（默认开启）", isOn: $autoStartLogging)
                    .font(.system(size: 12, weight: .medium))

                labeledField("日志文件路径模板") {
                    TextField("~/Logs/ghostty/%Y-%M-%D_%S.log", text: $logPathTemplate)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                }

                HStack(spacing: 16) {
                    Toggle("自动去除 ANSI 颜色控制符", isOn: $stripANSI)
                    Toggle("每行添加时间戳前缀", isOn: $prependTimestamp)
                }
                .font(.system(size: 12))

                Text("注：底层实时日志录制 Hook 将在 M3 接入（不中断连接即可启停）。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding(12)
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(8)

            HStack(spacing: 16) {
                labeledField("SSH KeepAlive 心跳（秒）") {
                    TextField("30", text: $keepAliveText)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                }
                .frame(width: 170)

                Toggle("通过 ghostty +ssh 启动（自动同步 terminfo）", isOn: $useGhosttySSHWrapper)
                    .padding(.top, 16)
            }

            labeledField("附加 SSH 参数（每行一个，如 -o StrictHostKeyChecking=accept-new）") {
                TextEditor(text: $extraArgsText)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(height: 52)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color(NSColor.separatorColor), lineWidth: 0.75)
                    )
            }

            labeledField("登录后自动发送命令（每行一条）") {
                TextEditor(text: $logonCommandsText)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(height: 60)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color(NSColor.separatorColor), lineWidth: 0.75)
                    )
            }
        }
    }

    // MARK: - Helpers

    private func labeledField<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
            content()
        }
    }

    private func browseIdentityFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
        if panel.runModal() == .OK, let url = panel.url {
            identityFilePath = url.path
            authMethod = .identityFile
        }
    }

    private func browseWorkingDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        let trimmed = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = (trimmed as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
                panel.directoryURL = URL(fileURLWithPath: expanded, isDirectory: true)
            } else {
                panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
            }
        } else {
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
        }
        if panel.runModal() == .OK, let url = panel.url {
            workingDirectory = url.path
        }
    }

    private func loadInitialStateIfNeeded() {
        guard !didLoadInitialState else { return }
        didLoadInitialState = true

        switch mode {
        case let .create(inFolder):
            selectedFolderID = inFolder
            let defaultLog = store.library.defaultLogging
            autoStartLogging = defaultLog.autoStart
            logPathTemplate = defaultLog.pathTemplate
            stripANSI = defaultLog.stripANSI
            prependTimestamp = defaultLog.prependTimestamp

        case let .edit(nodeID):
            guard let node = store.library.node(id: nodeID),
                  case let .host(host) = node.kind else {
                return
            }
            name = node.name
            selectedFolderID = store.library.parentFolderID(of: nodeID)
            protocolType = host.protocolType
            hostname = host.hostname
            portText = host.port > 0 ? String(host.port) : ""
            username = host.username ?? ""
            tabColor = host.tabColor
            notes = host.notes ?? ""
            workingDirectory = host.workingDirectory ?? ""
            authMethod = host.auth.method
            identityFilePath = host.auth.identityFilePath ?? ""
            keychainAccountID = host.auth.keychainAccountID
            if let accountID = host.auth.keychainAccountID {
                hasStoredPassword = KeychainCredentialStore.shared.hasPassword(for: accountID)
            } else {
                hasStoredPassword = false
            }
            shouldClearStoredPassword = false
            passwordInput = ""
            selectedProxyID = host.proxyID
            customProxyJump = host.customProxyJump ?? ""
            portForwards = host.portForwards
            keepAliveText = host.keepAliveSeconds.map(String.init) ?? ""
            forwardAgent = host.forwardAgent
            useGhosttySSHWrapper = host.useGhosttySSHWrapper
            extraArgsText = host.extraArgs.joined(separator: "\n")
            logonCommandsText = host.logonCommands.joined(separator: "\n")

            let logConfig = host.logging ?? store.library.defaultLogging
            autoStartLogging = logConfig.autoStart
            logPathTemplate = logConfig.pathTemplate
            stripANSI = logConfig.stripANSI
            prependTimestamp = logConfig.prependTimestamp
        }
    }

    private func saveNode() -> SessionNode? {
        let trimmedHost = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedWorkingDir = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalName: String
        if !trimmedName.isEmpty {
            finalName = trimmedName
        } else if protocolType == .localShell {
            let last = URL(fileURLWithPath: (trimmedWorkingDir as NSString).expandingTildeInPath).lastPathComponent
            finalName = (trimmedWorkingDir.isEmpty || last.isEmpty || last == "/") ? "Local Shell" : last
        } else {
            finalName = trimmedHost.isEmpty ? "Local Shell" : trimmedHost
        }
        let parsedPort = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? protocolType.defaultPort
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedIdentity = identityFilePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedJump = customProxyJump.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let extraArgs = extraArgsText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let logonCommands = logonCommandsText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .newlines) }
            .filter { !$0.isEmpty }

        let logging = LoggingConfig(
            autoStart: autoStartLogging,
            pathTemplate: logPathTemplate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "~/Logs/ghostty/%Y-%M-%D_%S.log"
                : logPathTemplate.trimmingCharacters(in: .whitespacesAndNewlines),
            stripANSI: stripANSI,
            prependTimestamp: prependTimestamp
        )

        // Sync Keychain credential changes.
        var finalAccountID = keychainAccountID
        if shouldClearStoredPassword, let oldID = finalAccountID {
            KeychainCredentialStore.shared.deletePassword(for: oldID)
            finalAccountID = nil
        }
        if authMethod == .password && !passwordInput.isEmpty {
            let targetID = finalAccountID ?? UUID()
            try? KeychainCredentialStore.shared.savePassword(passwordInput, for: targetID)
            finalAccountID = targetID
        }

        let config = HostConfig(
            protocolType: protocolType,
            hostname: trimmedHost,
            port: parsedPort,
            username: trimmedUser.isEmpty ? nil : trimmedUser,
            auth: AuthConfig(
                method: authMethod,
                keychainAccountID: finalAccountID,
                identityFilePath: trimmedIdentity.isEmpty ? nil : trimmedIdentity
            ),
            proxyID: selectedProxyID,
            customProxyJump: trimmedJump.isEmpty ? nil : trimmedJump,
            portForwards: portForwards,
            keepAliveSeconds: Int(keepAliveText.trimmingCharacters(in: .whitespacesAndNewlines)),
            forwardAgent: forwardAgent,
            useGhosttySSHWrapper: useGhosttySSHWrapper,
            extraArgs: extraArgs,
            tabColor: tabColor,
            logging: logging,
            logonCommands: logonCommands,
            notes: trimmedNotes.isEmpty ? nil : trimmedNotes,
            workingDirectory: trimmedWorkingDir.isEmpty ? nil : trimmedWorkingDir
        )

        switch mode {
        case .create:
            return store.addHost(name: finalName, config: config, inFolder: selectedFolderID)

        case let .edit(nodeID):
            guard var existing = store.library.node(id: nodeID),
                  case let .host(oldConfig) = existing.kind else {
                return nil
            }
            var updatedConfig = config
            updatedConfig.lastConnectedAt = oldConfig.lastConnectedAt
            updatedConfig.importOrigin = oldConfig.importOrigin
            existing.name = finalName
            existing.kind = .host(updatedConfig)
            store.updateNode(existing)
            if store.library.parentFolderID(of: nodeID) != selectedFolderID {
                store.moveNode(id: nodeID, toFolder: selectedFolderID)
            }
            return existing
        }
    }
}
