import Foundation
import Security
import Darwin

/// One credential entry matched against OpenSSH's `SSH_ASKPASS` prompt string.
struct AskpassEntry: Sendable, Equatable {
    /// Substrings matched case-insensitively against the prompt (e.g., `"root@180.184.55.18"`, `"180.184.55.18"`).
    let matchHints: [String]
    let password: String
}

enum AskpassPromptKind: Sendable, Equatable {
    case hostKeyVerification
    case password
}

struct AskpassPromptRequest: Sendable, Equatable {
    let kind: AskpassPromptKind
    let prompt: String
}

typealias AskpassInteractiveHandler = @Sendable (AskpassPromptRequest) -> String?

enum AskpassError: Error, LocalizedError, Sendable {
    case randomGenerationFailed
    case socketPathTooLong
    case socketCreationFailed(Int32)
    case socketBindFailed(Int32)
    case socketListenFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .randomGenerationFailed:
            return "Failed to generate random token for SSH_ASKPASS."
        case .socketPathTooLong:
            return "Temporary Unix socket path exceeds macOS sun_path limit."
        case let .socketCreationFailed(code):
            return "Failed to create Unix socket (errno \(code))."
        case let .socketBindFailed(code):
            return "Failed to bind Unix socket (errno \(code))."
        case let .socketListenFailed(code):
            return "Failed to listen on Unix socket (errno \(code))."
        }
    }
}

/// Manages a short-lived, token-authenticated, `0600` Unix Domain Socket server that feeds
/// passwords to OpenSSH's `SSH_ASKPASS` helper without exposing secrets via CLI arguments,
/// environment variables, or disk files.
final class AskpassSession: @unchecked Sendable {
    let socketURL: URL
    let helperScriptURL: URL
    let token: String

    private static let acceptQueue = DispatchQueue(label: "com.mitchellh.ghostty.askpass.accept", qos: .utility)

    private let lock = NSLock()
    private var entries: [AskpassEntry]
    private var usedStaticEntryIndices: Set<Int> = []
    private let interactiveHandler: AskpassInteractiveHandler?
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var remainingUses: Int
    private var isInvalidated = false
    private var expiryWorkItem: DispatchWorkItem?
    private var onInvalidate: (@Sendable () -> Void)?

    static func classifyPrompt(_ prompt: String) -> AskpassPromptKind {
        let lowerPrompt = prompt.lowercased()
        if lowerPrompt.contains("are you sure you want to continue connecting")
            || lowerPrompt.contains("authenticity of host") {
            return .hostKeyVerification
        }
        return .password
    }

    init(
        entries: [AskpassEntry],
        helperScriptURL: URL,
        timeout: TimeInterval = 60,
        interactiveHandler: AskpassInteractiveHandler? = nil,
        onInvalidate: (@Sendable () -> Void)? = nil
    ) throws {
        self.entries = entries
        self.helperScriptURL = helperScriptURL
        self.interactiveHandler = interactiveHandler
        // Allow jump host + target host + a couple retries before automatic teardown.
        self.remainingUses = max(entries.count + 2, 3)
        self.onInvalidate = onInvalidate

        var tokenBytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, tokenBytes.count, &tokenBytes) == errSecSuccess else {
            throw AskpassError.randomGenerationFailed
        }
        self.token = tokenBytes.map { String(format: "%02x", $0) }.joined()

        var idBytes = [UInt8](repeating: 0, count: 4)
        guard SecRandomCopyBytes(kSecRandomDefault, idBytes.count, &idBytes) == errSecSuccess else {
            throw AskpassError.randomGenerationFailed
        }
        let shortID = idBytes.map { String(format: "%02x", $0) }.joined()
        let tempDir = FileManager.default.temporaryDirectory
        self.socketURL = tempDir.appendingPathComponent("ga-\(shortID).sock", isDirectory: false)

        let path = socketURL.path
        guard path.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            throw AskpassError.socketPathTooLong
        }

        // Remove any stale socket at the same path just in case.
        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw AskpassError.socketCreationFailed(errno)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        path.withCString { cPath in
            withUnsafeMutablePointer(to: &addr.sun_path.0) { dst in
                _ = strlcpy(dst, cPath, MemoryLayout.size(ofValue: sockaddr_un().sun_path))
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockAddr in
                bind(fd, sockAddr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            throw AskpassError.socketBindFailed(err)
        }

        chmod(path, 0o600)

        guard listen(fd, 4) == 0 else {
            let err = errno
            close(fd)
            unlink(path)
            throw AskpassError.socketListenFailed(err)
        }

        let fdFlags = fcntl(fd, F_GETFL, 0)
        if fdFlags >= 0 {
            _ = fcntl(fd, F_SETFL, fdFlags | O_NONBLOCK)
        }

        self.listenFD = fd

        let expiry = DispatchWorkItem { [weak self] in
            self?.invalidate()
        }
        self.expiryWorkItem = expiry
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: expiry)

        startAcceptLoop()
    }

    deinit {
        invalidate()
    }

    func environmentVariables() -> [String: String] {
        [
            "SSH_ASKPASS": helperScriptURL.path,
            "SSH_ASKPASS_REQUIRE": "force",
            "GHOSTTY_ASKPASS_SOCK": socketURL.path,
            "GHOSTTY_ASKPASS_TOKEN": token,
        ]
    }

    func invalidate() {
        let fdToCloseDirectly: Int32
        let sourceToCancel: DispatchSourceRead?
        let pathToUnlink: String
        let callback: (@Sendable () -> Void)?
        let workItem: DispatchWorkItem?

        lock.lock()
        if isInvalidated {
            lock.unlock()
            return
        }
        isInvalidated = true
        sourceToCancel = acceptSource
        acceptSource = nil
        fdToCloseDirectly = (sourceToCancel == nil) ? listenFD : -1
        listenFD = -1
        pathToUnlink = socketURL.path
        entries.removeAll()
        workItem = expiryWorkItem
        expiryWorkItem = nil
        callback = onInvalidate
        onInvalidate = nil
        lock.unlock()

        workItem?.cancel()
        // Unlink synchronously so socket file disappears immediately on invalidate();
        // FD close happens inside cancelHandler when DispatchSource owns it.
        unlink(pathToUnlink)
        if let sourceToCancel {
            sourceToCancel.cancel()
        } else if fdToCloseDirectly >= 0 {
            close(fdToCloseDirectly)
        }
        callback?()
    }

    private func startAcceptLoop() {
        let fd = currentListenFD()
        guard fd >= 0 else { return }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: Self.acceptQueue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            self.drainPendingConnections(listenFD: fd)
        }
        source.setCancelHandler {
            close(fd)
        }

        lock.lock()
        if isInvalidated {
            lock.unlock()
            source.cancel()
            return
        }
        acceptSource = source
        lock.unlock()

        source.resume()
    }

    private func drainPendingConnections(listenFD fd: Int32) {
        while true {
            let clientFD = accept(fd, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                // EAGAIN / EWOULDBLOCK / EBADF: stop draining.
                break
            }

            // Ensure accepted client socket is blocking with a short receive timeout.
            let clientFlags = fcntl(clientFD, F_GETFL, 0)
            if clientFlags >= 0 && (clientFlags & O_NONBLOCK) != 0 {
                _ = fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK)
            }
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            if interactiveHandler != nil {
                // Dispatch off the shared accept queue so user alerts never stall other sessions.
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    guard let self else {
                        close(clientFD)
                        return
                    }
                    let shouldContinue = self.handleClient(fd: clientFD)
                    close(clientFD)
                    if !shouldContinue {
                        self.invalidate()
                    }
                }
            } else {
                let shouldContinue = handleClient(fd: clientFD)
                close(clientFD)
                if !shouldContinue {
                    invalidate()
                    break
                }
            }
        }
    }

    private func currentListenFD() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return listenFD
    }

    private func handleClient(fd: Int32) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let bytesRead = read(fd, &buffer, buffer.count)
        guard bytesRead > 0 else { return true }

        let payload = String(decoding: buffer[0..<bytesRead], as: UTF8.self)
        let trimmed = payload.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        let parts = trimmed.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count >= 1 else { return true }

        let receivedToken = String(parts[0])
        let prompt = parts.count > 1 ? String(parts[1]) : ""

        guard Self.constantTimeEquals(receivedToken, token) else {
            return true
        }

        let promptKind = Self.classifyPrompt(prompt)
        switch promptKind {
        case .hostKeyVerification:
            guard let interactiveHandler else {
                // Legacy behavior: do not blindly answer host-key yes/no prompts with a password.
                return true
            }
            guard let answer = interactiveHandler(AskpassPromptRequest(kind: .hostKeyVerification, prompt: prompt)) else {
                return false
            }
            writeResponse(answer, to: fd)
            return true

        case .password:
            if let interactiveHandler {
                if let staticPassword = selectUnusedStaticPassword(for: prompt) {
                    writeResponse(staticPassword, to: fd)
                    return true
                }
                guard let answer = interactiveHandler(AskpassPromptRequest(kind: .password, prompt: prompt)) else {
                    return false
                }
                writeResponse(answer, to: fd)
                return true
            }

            guard let response = selectPasswordAndDecrement(for: prompt) else {
                return false
            }
            writeResponse(response.password, to: fd)
            return response.hasUsesRemaining
        }
    }

    private func writeResponse(_ text: String, to fd: Int32) {
        let responseBytes = Array((text + "\n").utf8)
        responseBytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = write(fd, base, raw.count)
        }
    }

    private func selectUnusedStaticPassword(for prompt: String) -> String? {
        lock.lock()
        defer { lock.unlock() }

        guard !isInvalidated, remainingUses > 0 else {
            return nil
        }

        let lowerPrompt = prompt.lowercased()
        let unusedIndices = entries.indices.filter { !usedStaticEntryIndices.contains($0) }
        guard !unusedIndices.isEmpty else {
            return nil
        }

        let matchedIndex = unusedIndices.first { idx in
            entries[idx].matchHints.contains { hint in
                !hint.isEmpty && lowerPrompt.contains(hint.lowercased())
            }
        }
        let chosenIndex = matchedIndex ?? unusedIndices.first!
        usedStaticEntryIndices.insert(chosenIndex)
        remainingUses -= 1
        return entries[chosenIndex].password
    }

    private func selectPasswordAndDecrement(for prompt: String) -> (password: String, hasUsesRemaining: Bool)? {
        lock.lock()
        defer { lock.unlock() }

        guard !isInvalidated, remainingUses > 0, !entries.isEmpty else {
            return nil
        }

        remainingUses -= 1
        let lowerPrompt = prompt.lowercased()

        // Prefer matching host/user hint (allows separate jump host & target passwords).
        let matched = entries.first { entry in
            entry.matchHints.contains { hint in
                !hint.isEmpty && lowerPrompt.contains(hint.lowercased())
            }
        }
        let chosen = matched ?? entries.last!
        return (chosen.password, remainingUses > 0)
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let aBytes = Array(a.utf8)
        let bBytes = Array(b.utf8)
        guard aBytes.count == bBytes.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<aBytes.count {
            diff |= aBytes[i] ^ bBytes[i]
        }
        return diff == 0
    }
}

/// Coordinates the `ghostty-askpass` helper script and active short-lived socket sessions.
final class AskpassBridge: @unchecked Sendable {
    static let shared = AskpassBridge()

    private let lock = NSLock()
    private var activeSessions: [ObjectIdentifier: AskpassSession] = [:]
    private static let helperCacheLock = NSLock()
    private static var verifiedHelperPaths: Set<String> = []

    static var defaultHelperScriptURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent("com.mitchellh.ghostty", isDirectory: true)
            .appendingPathComponent("helpers", isDirectory: true)
            .appendingPathComponent("ghostty-askpass", isDirectory: false)
    }

    /// Writes the minimal POSIX helper script with `0700` permissions if missing or outdated.
    @discardableResult
    static func ensureHelperScript(at url: URL = defaultHelperScriptURL) throws -> URL {
        let path = url.path
        helperCacheLock.lock()
        let isCached = verifiedHelperPaths.contains(path)
        helperCacheLock.unlock()

        if isCached && access(path, X_OK) == 0 {
            return url
        }

        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        chmod(dir.path, 0o700)

        let script = """
        #!/bin/sh
        set -eu
        [ -n "${GHOSTTY_ASKPASS_SOCK:-}" ] || exit 1
        [ -n "${GHOSTTY_ASKPASS_TOKEN:-}" ] || exit 1
        printf '%s\\t%s\\n' "$GHOSTTY_ASKPASS_TOKEN" "${1:-}" | /usr/bin/nc -U "$GHOSTTY_ASKPASS_SOCK"
        """
        let desired = Data((script + "\n").utf8)

        let needsWrite: Bool
        if let existing = try? Data(contentsOf: url), existing == desired {
            needsWrite = false
        } else {
            needsWrite = true
        }

        if needsWrite {
            try desired.write(to: url, options: .atomic)
        }
        chmod(path, 0o700)

        helperCacheLock.lock()
        verifiedHelperPaths.insert(path)
        helperCacheLock.unlock()
        return url
    }

    func invalidateAllSessions() {
        lock.lock()
        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        lock.unlock()

        for session in sessions {
            session.invalidate()
        }
    }

    func prepareSession(
        entries: [AskpassEntry],
        timeout: TimeInterval = 60,
        helperScriptURL: URL? = nil,
        interactiveHandler: AskpassInteractiveHandler? = nil
    ) throws -> AskpassSession {
        let helperURL = try Self.ensureHelperScript(at: helperScriptURL ?? Self.defaultHelperScriptURL)
        weak var createdSession: AskpassSession?
        let session = try AskpassSession(
            entries: entries,
            helperScriptURL: helperURL,
            timeout: timeout,
            interactiveHandler: interactiveHandler,
            onInvalidate: { [weak self] in
                guard let self, let id = createdSession.map(ObjectIdentifier.init) else { return }
                self.removeSession(id)
            }
        )
        createdSession = session

        lock.lock()
        activeSessions[ObjectIdentifier(session)] = session
        lock.unlock()
        return session
    }

    private func removeSession(_ id: ObjectIdentifier) {
        lock.lock()
        defer { lock.unlock() }
        activeSessions.removeValue(forKey: id)
    }
}
