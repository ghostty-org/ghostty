import Foundation
import GhosttyKit
import OSLog
import Darwin
import os

/// Formatting utilities for real-time session logs (template paths, streaming ANSI stripping, timestamps).
enum SessionLogFormatter {
    static func sanitizeFileComponent(_ value: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\*?\"<>|\n\r\t")
        let replaced = value.unicodeScalars.map { forbidden.contains($0) ? "_" : String($0) }.joined()
        let trimmed = replaced.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "session" : trimmed
    }

    static func expandPathTemplate(
        _ template: String,
        sessionName: String,
        hostname: String,
        date: Date = Date(),
        calendar: Calendar = .current
    ) -> URL {
        let rawTemplate = template.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "~/Logs/ghostty/%Y-%M-%D_%S.log"
            : template.trimmingCharacters(in: .whitespacesAndNewlines)

        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = String(format: "%04d", comps.year ?? 0)
        let month = String(format: "%02d", comps.month ?? 0)
        let day = String(format: "%02d", comps.day ?? 0)
        let hour = String(format: "%02d", comps.hour ?? 0)
        let minute = String(format: "%02d", comps.minute ?? 0)
        let second = String(format: "%02d", comps.second ?? 0)

        let expanded = rawTemplate
            .replacingOccurrences(of: "%Y", with: year)
            .replacingOccurrences(of: "%M", with: month)
            .replacingOccurrences(of: "%D", with: day)
            .replacingOccurrences(of: "%H", with: hour)
            .replacingOccurrences(of: "%m", with: minute)
            .replacingOccurrences(of: "%s", with: second)
            .replacingOccurrences(of: "%S", with: sanitizeFileComponent(sessionName))
            .replacingOccurrences(of: "%h", with: sanitizeFileComponent(hostname))

        let tildeExpanded = (expanded as NSString).expandingTildeInPath
        return URL(fileURLWithPath: tildeExpanded)
    }

    static func formatTimestamp(format: String, date: Date = Date(), calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.hour, .minute, .second], from: date)
        return format
            .replacingOccurrences(of: "%H", with: String(format: "%02d", comps.hour ?? 0))
            .replacingOccurrences(of: "%M", with: String(format: "%02d", comps.minute ?? 0))
            .replacingOccurrences(of: "%m", with: String(format: "%02d", comps.minute ?? 0))
            .replacingOccurrences(of: "%S", with: String(format: "%02d", comps.second ?? 0))
            .replacingOccurrences(of: "%s", with: String(format: "%02d", comps.second ?? 0))
    }

    /// Streaming ANSI/VT escape sequence stripper that handles sequences split across PTY chunks.
    struct ANSIStripper: Sendable {
        enum State: Sendable {
            case normal
            case escape
            case csi
            case osc
            case oscEscape
        }

        private(set) var state: State = .normal

        mutating func process(_ input: Data) -> Data {
            input.withUnsafeBytes { rawBuffer in
                process(rawBuffer.bindMemory(to: UInt8.self))
            }
        }

        mutating func process(_ bytes: UnsafeBufferPointer<UInt8>) -> Data {
            var output = Data()
            guard let base = bytes.baseAddress, !bytes.isEmpty else { return output }
            output.reserveCapacity(bytes.count)
            let count = bytes.count
            var i = 0

            while i < count {
                switch state {
                case .normal:
                    let runStart = i
                    while i < count {
                        let byte = base[i]
                        if byte == 0x1b || byte == 0x0d {
                            break
                        }
                        i += 1
                    }
                    if i > runStart {
                        output.append(base.advanced(by: runStart), count: i - runStart)
                    }
                    if i < count {
                        let byte = base[i]
                        if byte == 0x1b { // ESC
                            state = .escape
                        }
                        // 0x0d (CR) is dropped for clean LF line endings.
                        i += 1
                    }

                case .escape:
                    let byte = base[i]
                    i += 1
                    if byte == 0x5b { // '[' -> CSI
                        state = .csi
                    } else if byte == 0x5d { // ']' -> OSC
                        state = .osc
                    } else if byte == 0x28 || byte == 0x29 || byte == 0x2a || byte == 0x2b {
                        // Charset designation ESC ( X — consume next byte via short escape state if needed
                        state = .normal
                    } else {
                        state = .normal
                    }

                case .csi:
                    // Final byte of CSI sequence is in 0x40...0x7E
                    while i < count {
                        let byte = base[i]
                        i += 1
                        if byte >= 0x40 && byte <= 0x7e {
                            state = .normal
                            break
                        }
                    }

                case .osc:
                    while i < count {
                        let byte = base[i]
                        i += 1
                        if byte == 0x07 { // BEL terminates OSC
                            state = .normal
                            break
                        } else if byte == 0x1b { // Possible ST (ESC \)
                            state = .oscEscape
                            break
                        }
                    }

                case .oscEscape:
                    let byte = base[i]
                    i += 1
                    if byte == 0x5c { // '\'
                        state = .normal
                    } else if byte != 0x1b {
                        state = .osc
                    }
                }
            }

            return output
        }
    }

    /// Prepends a timestamp string at the start of every line across streaming chunks.
    struct LineTimestampFilter: Sendable {
        private(set) var atLineStart: Bool = true

        mutating func process(_ input: Data, timestampProvider: () -> String) -> Data {
            guard !input.isEmpty else { return input }
            var output = Data()
            output.reserveCapacity(input.count + 16)
            for byte in input {
                if atLineStart {
                    output.append(contentsOf: timestampProvider().utf8)
                    atLineStart = false
                }
                output.append(byte)
                if byte == 0x0a { // LF
                    atLineStart = true
                }
            }
            return output
        }
    }
}

/// Thread-safe, two-stage buffered asynchronous file writer invoked from Ghostty's PTY output callback.
final class SessionLogWriter: @unchecked Sendable {
    let fileURL: URL
    let config: LoggingConfig
    let flushThresholdBytes: Int
    let immediateDrainThresholdBytes: Int
    let flushInterval: TimeInterval

    /// Shared low-priority serial I/O queue across all active session log writers.
    private static let ioQueue = DispatchQueue(label: "com.mitchellh.ghostty.session-log-writer", qos: .utility)

    /// Stage 1 lock & buffer (minimizes work inside Ghostty's `renderer_state.mutex`).
    private var stagingLock = os_unfair_lock_s()
    private var stagingBytes: [UInt8] = []
    private var timerPending = false
    private var immediateDrainScheduled = false
    private var isClosed = false

    /// Stage 2 state (accessed exclusively on `Self.ioQueue`).
    private var fileHandle: FileHandle?
    private var diskBuffer = Data()
    private var flushTimer: DispatchSourceTimer?
    private var ansiStripper = SessionLogFormatter.ANSIStripper()
    private var timestampFilter = SessionLogFormatter.LineTimestampFilter()
    private let timestampProvider: @Sendable () -> String

    private final class CachedTimestampProvider: @unchecked Sendable {
        private let format: String
        private var lastEpochSecond: time_t = -1
        private var cachedString: String = ""

        init(format: String) {
            self.format = format
        }

        func current() -> String {
            var now = time(nil)
            if now == lastEpochSecond && !cachedString.isEmpty {
                return cachedString
            }
            var localTime = tm()
            localtime_r(&now, &localTime)
            let formatted = format
                .replacingOccurrences(of: "%H", with: String(format: "%02d", localTime.tm_hour))
                .replacingOccurrences(of: "%M", with: String(format: "%02d", localTime.tm_min))
                .replacingOccurrences(of: "%m", with: String(format: "%02d", localTime.tm_min))
                .replacingOccurrences(of: "%S", with: String(format: "%02d", localTime.tm_sec))
                .replacingOccurrences(of: "%s", with: String(format: "%02d", localTime.tm_sec))
            lastEpochSecond = now
            cachedString = formatted
            return formatted
        }
    }

    init(
        fileURL: URL,
        config: LoggingConfig,
        flushThresholdBytes: Int = 32 * 1024,
        flushInterval: TimeInterval = 1.5,
        timestampProvider: (@Sendable () -> String)? = nil
    ) {
        self.fileURL = fileURL
        self.config = config
        self.flushThresholdBytes = max(1, flushThresholdBytes)
        self.immediateDrainThresholdBytes = min(self.flushThresholdBytes, 16 * 1024)
        self.flushInterval = max(0.01, flushInterval)
        if let timestampProvider {
            self.timestampProvider = timestampProvider
        } else {
            let cache = CachedTimestampProvider(format: config.timestampFormat)
            self.timestampProvider = { cache.current() }
        }
        self.diskBuffer.reserveCapacity(min(max(self.flushThresholdBytes * 2, 1024), 64 * 1024))
    }

    func start() throws {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: fileURL.path) {
            fm.createFile(
                atPath: fileURL.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
            chmod(fileURL.path, 0o600)
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        try handle.seekToEnd()
        Self.ioQueue.sync {
            self.fileHandle = handle
        }
    }

    /// Appends raw PTY bytes into a lightweight locked staging buffer without allocating `Data`
    /// or touching disk inside Ghostty's `renderer_state.mutex`.
    /// Only wakes `ioQueue` once to arm the flush timer for a burst of small writes, or when
    /// staged bytes cross `immediateDrainThresholdBytes`.
    func enqueueBytes(_ ptr: UnsafePointer<UInt8>, count: Int) {
        guard count > 0 else { return }
        var shouldDrainNow = false
        var shouldArmTimer = false

        os_unfair_lock_lock(&stagingLock)
        if !isClosed {
            stagingBytes.append(contentsOf: UnsafeBufferPointer(start: ptr, count: count))
            if stagingBytes.count >= immediateDrainThresholdBytes {
                if !immediateDrainScheduled {
                    immediateDrainScheduled = true
                    shouldDrainNow = true
                }
            } else if !timerPending && !immediateDrainScheduled {
                timerPending = true
                shouldArmTimer = true
            }
        }
        os_unfair_lock_unlock(&stagingLock)

        if shouldDrainNow {
            Self.ioQueue.async { [self] in
                self.drainStagingOnIOQueue()
            }
        } else if shouldArmTimer {
            Self.ioQueue.async { [self] in
                self.armFlushTimerIfNeededOnIOQueue()
            }
        }
    }

    /// Copies bytes immediately on the caller thread and buffers asynchronously on the shared I/O queue.
    func enqueue(_ data: Data) {
        guard !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            enqueueBytes(base, count: raw.count)
        }
    }

    /// Flushes any staged and buffered bytes immediately on the shared I/O queue.
    func flushSynchronously() {
        Self.ioQueue.sync { [self] in
            cancelFlushTimerOnIOQueue()
            ingestStagingOnIOQueue()
            flushDiskBufferOnIOQueue()
        }
    }

    /// Flushes pending writes synchronously and closes the underlying file descriptor.
    func closeSynchronously() {
        os_unfair_lock_lock(&stagingLock)
        let alreadyClosed = isClosed
        isClosed = true
        os_unfair_lock_unlock(&stagingLock)
        if alreadyClosed { return }

        Self.ioQueue.sync { [self] in
            cancelFlushTimerOnIOQueue()
            ingestStagingOnIOQueue()
            flushDiskBufferOnIOQueue()
            if let handle = fileHandle {
                try? handle.synchronize()
                try? handle.close()
                fileHandle = nil
            }
        }
    }

    private func drainStagingOnIOQueue() {
        os_unfair_lock_lock(&stagingLock)
        immediateDrainScheduled = false
        os_unfair_lock_unlock(&stagingLock)

        ingestStagingOnIOQueue()

        if diskBuffer.count >= flushThresholdBytes {
            cancelFlushTimerOnIOQueue()
            flushDiskBufferOnIOQueue()
        } else if !diskBuffer.isEmpty {
            armFlushTimerIfNeededOnIOQueue()
        }
    }

    private func ingestStagingOnIOQueue() {
        var batch: [UInt8] = []
        os_unfair_lock_lock(&stagingLock)
        if !stagingBytes.isEmpty {
            swap(&batch, &stagingBytes)
        }
        os_unfair_lock_unlock(&stagingLock)

        guard !batch.isEmpty, fileHandle != nil else { return }
        var processed: Data
        if config.stripANSI {
            processed = batch.withUnsafeBufferPointer { ansiStripper.process($0) }
        } else {
            processed = Data(batch)
        }
        if config.prependTimestamp {
            processed = timestampFilter.process(processed, timestampProvider: timestampProvider)
        }
        guard !processed.isEmpty else { return }
        diskBuffer.append(processed)
    }

    private func flushDiskBufferOnIOQueue() {
        guard !diskBuffer.isEmpty, let handle = fileHandle else { return }
        do {
            try handle.write(contentsOf: diskBuffer)
        } catch {
            // Swallow write errors after start to keep PTY running smoothly.
        }
        diskBuffer.removeAll(keepingCapacity: true)
    }

    private func armFlushTimerIfNeededOnIOQueue() {
        guard flushTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: Self.ioQueue)
        let delayNs = Int((flushInterval * 1_000_000_000).rounded())
        timer.schedule(
            deadline: .now() + .nanoseconds(delayNs),
            repeating: .never,
            leeway: .milliseconds(300)
        )
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.flushTimer?.cancel()
            self.flushTimer = nil
            os_unfair_lock_lock(&self.stagingLock)
            self.timerPending = false
            os_unfair_lock_unlock(&self.stagingLock)
            self.ingestStagingOnIOQueue()
            self.flushDiskBufferOnIOQueue()
        }
        self.flushTimer = timer
        timer.resume()
    }

    private func cancelFlushTimerOnIOQueue() {
        if let timer = flushTimer {
            timer.cancel()
            flushTimer = nil
        }
        os_unfair_lock_lock(&stagingLock)
        timerPending = false
        os_unfair_lock_unlock(&stagingLock)
    }

    deinit {
        flushTimer?.cancel()
        flushTimer = nil
        if let handle = fileHandle {
            try? handle.close()
        }
    }
}

private func ghosttySessionOutputTrampoline(
    _ userdata: UnsafeMutableRawPointer?,
    _ ptr: UnsafePointer<UInt8>,
    _ len: Int
) {
    guard let userdata, len > 0 else { return }
    let writer = Unmanaged<SessionLogWriter>.fromOpaque(userdata).takeUnretainedValue()
    writer.enqueueBytes(ptr, count: len)
}

/// Coordinates active real-time session log recordings across all open terminal surfaces.
@MainActor
final class SessionLogManager: ObservableObject {
    static let shared = SessionLogManager()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.mitchellh.ghostty",
        category: "SessionLogManager"
    )

    struct ActiveLogInfo: Equatable, Sendable {
        let fileURL: URL
        let startedAt: Date
    }

    @Published private(set) var activeLogs: [ObjectIdentifier: ActiveLogInfo] = [:]
    private var activeWriters: [ObjectIdentifier: Unmanaged<SessionLogWriter>] = [:]

    func isLogging(_ surfaceView: Ghostty.SurfaceView?) -> Bool {
        guard let surfaceView else { return false }
        return activeLogs[ObjectIdentifier(surfaceView)] != nil
    }

    func logInfo(for surfaceView: Ghostty.SurfaceView?) -> ActiveLogInfo? {
        guard let surfaceView else { return nil }
        return activeLogs[ObjectIdentifier(surfaceView)]
    }

    @discardableResult
    func startLogging(
        surfaceView: Ghostty.SurfaceView,
        sessionName: String,
        hostname: String,
        config: LoggingConfig
    ) throws -> URL {
        guard let cSurface = surfaceView.surface else {
            throw NSError(
                domain: "com.mitchellh.ghostty.session-log",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Surface is not initialized yet."]
            )
        }

        let key = ObjectIdentifier(surfaceView)
        if let existing = activeLogs[key] {
            return existing.fileURL
        }

        let url = SessionLogFormatter.expandPathTemplate(
            config.pathTemplate,
            sessionName: sessionName,
            hostname: hostname
        )
        let writer = SessionLogWriter(fileURL: url, config: config)
        try writer.start()

        let retained = Unmanaged.passRetained(writer)
        activeWriters[key] = retained
        activeLogs[key] = ActiveLogInfo(fileURL: url, startedAt: Date())

        ghostty_surface_set_output_callback(
            cSurface,
            ghosttySessionOutputTrampoline,
            retained.toOpaque()
        )
        return url
    }

    func stopLogging(surfaceView: Ghostty.SurfaceView) {
        stopLogging(surfaceID: ObjectIdentifier(surfaceView), cSurface: surfaceView.surface)
    }

    func stopLogging(surfaceID key: ObjectIdentifier, cSurface: ghostty_surface_t?) {
        guard let retained = activeWriters.removeValue(forKey: key) else {
            activeLogs.removeValue(forKey: key)
            return
        }

        // Unregister callback first so the PTY thread cannot touch `writer` while closing/releasing.
        if let cSurface {
            ghostty_surface_set_output_callback(cSurface, nil, nil)
        }
        let writer = retained.takeUnretainedValue()
        writer.closeSynchronously()
        retained.release()
        activeLogs.removeValue(forKey: key)
    }

    func stopLoggingAll(in tree: SplitTree<Ghostty.SurfaceView>) {
        for surface in tree {
            stopLogging(surfaceView: surface)
        }
    }

    /// Stops and synchronously flushes all active session log writers (called on app exit).
    func stopAllLoggingSynchronously() {
        let allSurfaceViews = TerminalController.all.flatMap { Array($0.surfaceTree) }
        for surface in allSurfaceViews {
            stopLogging(surfaceView: surface)
        }
        // Also close any writers whose surface reference is already gone.
        let remaining = activeWriters
        activeWriters.removeAll()
        activeLogs.removeAll()
        for (_, retained) in remaining {
            let writer = retained.takeUnretainedValue()
            writer.closeSynchronously()
            retained.release()
        }
    }

    func toggleLogging(for controller: TerminalController, store: SessionStore = .shared) {
        guard let surfaceView = controller.focusedSurface else { return }
        if isLogging(surfaceView) {
            stopLogging(surfaceView: surfaceView)
            return
        }

        let sessionName: String
        let hostname: String
        let config: LoggingConfig

        if let hostID = controller.sessionHostID,
           let node = store.library.node(id: hostID),
           let host = node.hostConfig {
            sessionName = node.name
            hostname = host.hostname.isEmpty ? node.name : host.hostname
            config = host.logging ?? store.library.defaultLogging
        } else {
            sessionName = controller.titleOverride ?? (controller.window?.title ?? "local")
            hostname = "local"
            config = store.library.defaultLogging
        }

        do {
            _ = try startLogging(
                surfaceView: surfaceView,
                sessionName: sessionName,
                hostname: hostname,
                config: config
            )
        } catch {
            Self.logger.error("Failed to start session log: \(error.localizedDescription, privacy: .public)")
        }
    }
}
