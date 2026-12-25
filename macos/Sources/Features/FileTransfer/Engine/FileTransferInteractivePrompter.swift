import Foundation
import AppKit

/// Presents native macOS modal alerts for interactive SSH/SFTP prompts
/// (unknown host key verification, password/passphrase/2FA input, and SCP fallback confirmation).
enum FileTransferInteractivePrompter {
    @MainActor
    static func makeAskpassHandler(
        for endpoint: SFTPEndpoint,
        store: SessionStore? = nil,
        credentials: CredentialStoring = KeychainCredentialStore.shared
    ) -> AskpassInteractiveHandler {
        let resolvedStore = store ?? .shared
        return { request in
            // Always run synchronously on Askpass's background accept thread, never on MainActor.
            let semaphore = DispatchSemaphore(value: 0)
            let resultBox = LockedBox<String?>(nil)

            DispatchQueue.main.async {
                defer { semaphore.signal() }
                switch request.kind {
                case .hostKeyVerification:
                    resultBox.value = presentHostKeyAlert(for: endpoint, prompt: request.prompt)
                case .password:
                    resultBox.value = presentCredentialAlert(
                        for: endpoint,
                        prompt: request.prompt,
                        store: resolvedStore,
                        credentials: credentials
                    )
                }
            }

            semaphore.wait()
            return resultBox.value
        }
    }

    @MainActor
    static func confirmSCPFallback(for endpoint: SFTPEndpoint, reason: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "目标主机不支持 SFTP"
        alert.informativeText = """
        无法在「\(endpoint.displayName)」上启动 SFTP 子系统。
        \(reason.isEmpty ? "" : "\n详细信息：\(reason)\n")
        是否切换到兼容的 SCP 模式继续浏览和传输文件？（SCP 模式不支持断点续传）
        """
        alert.addButton(withTitle: "使用 SCP 模式连接")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - Main-Thread Alert Builders

    @MainActor
    private static func presentHostKeyAlert(for endpoint: SFTPEndpoint, prompt: String) -> String? {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "验证主机指纹 — \(endpoint.displayName)"
        alert.informativeText = "首次连接此主机或主机密钥已变化。确认信任后将写入 ~/.ssh/known_hosts。"

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 110))
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 110))
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.string = prompt
        scrollView.documentView = textView

        alert.accessoryView = scrollView
        alert.addButton(withTitle: "信任并继续")
        alert.addButton(withTitle: "拒绝")

        let response = alert.runModal()
        return response == .alertFirstButtonReturn ? "yes" : "no"
    }

    @MainActor
    private static func presentCredentialAlert(
        for endpoint: SFTPEndpoint,
        prompt: String,
        store: SessionStore,
        credentials: CredentialStoring
    ) -> String? {
        let lower = prompt.lowercased()
        let isOTP = lower.contains("verification code")
            || lower.contains("otp")
            || lower.contains("one-time")
            || lower.contains("token")
            || lower.contains("authenticator")
        let isPassphrase = lower.contains("passphrase")

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = isOTP
            ? "动态验证码 — \(endpoint.displayName)"
            : (isPassphrase ? "私钥口令 — \(endpoint.displayName)" : "身份验证 — \(endpoint.displayName)")
        alert.informativeText = prompt

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: (!isOTP && !isPassphrase && endpoint.hostID != nil) ? 56 : 28))
        let inputField: NSTextField
        if isOTP {
            inputField = NSTextField(frame: NSRect(x: 0, y: container.frame.height - 26, width: 340, height: 24))
        } else {
            inputField = NSSecureTextField(frame: NSRect(x: 0, y: container.frame.height - 26, width: 340, height: 24))
        }
        inputField.placeholderString = isOTP ? "输入验证码" : (isPassphrase ? "输入私钥口令" : "输入密码")
        container.addSubview(inputField)

        var saveCheckbox: NSButton?
        if !isOTP && !isPassphrase && endpoint.hostID != nil {
            let checkbox = NSButton(checkboxWithTitle: "将此密码保存到 macOS Keychain", target: nil, action: nil)
            checkbox.frame = NSRect(x: 0, y: 2, width: 340, height: 20)
            checkbox.state = .off
            container.addSubview(checkbox)
            saveCheckbox = checkbox
        }

        alert.accessoryView = container
        alert.addButton(withTitle: "确认")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = inputField

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else {
            return nil
        }

        let value = inputField.stringValue
        if let hostID = endpoint.hostID,
           saveCheckbox?.state == .on,
           !value.isEmpty {
            savePasswordToKeychain(password: value, hostID: hostID, store: store, credentials: credentials)
        }
        return value
    }

    @MainActor
    private static func savePasswordToKeychain(
        password: String,
        hostID: UUID,
        store: SessionStore,
        credentials: CredentialStoring
    ) {
        guard var node = store.library.node(id: hostID),
              case var .host(hostConfig) = node.kind else {
            return
        }
        let accountID = hostConfig.auth.keychainAccountID ?? UUID()
        guard (try? credentials.savePassword(password, for: accountID)) != nil else {
            return
        }
        if hostConfig.auth.keychainAccountID != accountID {
            hostConfig.auth.keychainAccountID = accountID
            if hostConfig.auth.method == .interactive {
                hostConfig.auth.method = .password
            }
            node.kind = .host(hostConfig)
            store.updateNode(node)
        }
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ initial: T) {
        self.storage = initial
    }

    var value: T {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}
