import Foundation
import Darwin

protocol SFTPByteStream: Sendable {
    func start() throws
    func write(_ data: Data) async throws
    func readExact(_ count: Int) async throws -> Data
    func readFramedPacket(maxPacketSize: Int) async throws -> Data
    func close()
    var stderrSnapshot: String { get }
    var terminationStatus: Int32? { get }
}

extension SFTPByteStream {
    func readFramedPacket(maxPacketSize: Int) async throws -> Data {
        let lengthData = try await readExact(4)
        let length: UInt32 = lengthData.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            return (UInt32(ptr[0]) << 24)
                | (UInt32(ptr[1]) << 16)
                | (UInt32(ptr[2]) << 8)
                | UInt32(ptr[3])
        }
        guard length >= 1, Int(length) <= maxPacketSize else {
            throw FileTransferError.protocolError("Invalid SFTP packet length: \(length)")
        }
        return try await readExact(Int(length))
    }
}

/// Spawns a child process (typically `/usr/bin/ssh -s sftp` or `/usr/libexec/sftp-server`)
/// and provides reliable async binary framing over stdin/stdout with bounded stderr capture.
final class ProcessSFTPTransport: SFTPByteStream, @unchecked Sendable {
    private let executablePath: String
    private let arguments: [String]
    private let environment: [String: String]?
    private let workingDirectory: String?
    private let askpassSession: AskpassSession?

    /// Shared low-priority serial queue for event-driven stdout/stderr reads across all SFTP transports.
    private static let ioQueue = DispatchQueue(label: "com.mitchellh.ghostty.sftp.io", qos: .utility)

    private let stateLock = NSLock()
    private var process: Process?
    private var stdinPipe: Pipe?
    private var isClosed = false
    private var stderrData = Data()
    private let maxStderrBytes = 16_384

    /// Event-driven read state (accessed exclusively on `Self.ioQueue`).
    private enum PendingReadMode {
        case exact(Int)
        case framed(maxPacketSize: Int)
    }

    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    private var readBuffer = Data()
    private var readOffset: Int = 0
    private var stdoutEOF = false
    private var pendingRead: (mode: PendingReadMode, continuation: CheckedContinuation<Data, Error>)?
    private var readScratch = [UInt8](repeating: 0, count: 65_536)
    private var stderrScratch = [UInt8](repeating: 0, count: 4096)

    private static let sharedWriteQueue = DispatchQueue(label: "com.mitchellh.ghostty.sftp.write", qos: .userInitiated)

    init(
        executablePath: String,
        arguments: [String],
        environment: [String: String]? = nil,
        workingDirectory: String? = nil,
        askpassSession: AskpassSession? = nil
    ) {
        self.executablePath = executablePath
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.askpassSession = askpassSession
    }

    deinit {
        close()
    }

    var stderrSnapshot: String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return String(decoding: stderrData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var terminationStatus: Int32? {
        stateLock.lock()
        let proc = process
        stateLock.unlock()
        guard let proc, !proc.isRunning else { return nil }
        return proc.terminationStatus
    }

    func start() throws {
        stateLock.lock()
        guard !isClosed else {
            stateLock.unlock()
            throw FileTransferError.cancelled
        }
        guard process == nil else {
            stateLock.unlock()
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments

        if let workingDirectory {
            proc.currentDirectoryURL = URL(fileURLWithPath: workingDirectory, isDirectory: true)
        }

        var mergedEnv = ProcessInfo.processInfo.environment
        if let environment {
            for (key, value) in environment {
                mergedEnv[key] = value
            }
        }
        if let askpassSession {
            for (key, value) in askpassSession.environmentVariables() {
                mergedEnv[key] = value
            }
        }
        proc.environment = mergedEnv

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        // Prevent SIGPIPE from terminating Ghostty when the remote side disconnects mid-write.
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        do {
            try proc.run()
        } catch {
            stateLock.unlock()
            try? inPipe.fileHandleForReading.close()
            try? inPipe.fileHandleForWriting.close()
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForWriting.close()
            throw FileTransferError.processLaunchFailed(error.localizedDescription)
        }

        // Close unused child-side pipe ends in the parent immediately so EOF propagates properly.
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()

        // Switch parent read ends to non-blocking for DispatchSource event-driven reads.
        Self.setNonBlocking(outPipe.fileHandleForReading.fileDescriptor)
        Self.setNonBlocking(errPipe.fileHandleForReading.fileDescriptor)

        self.process = proc
        self.stdinPipe = inPipe
        stateLock.unlock()

        startEventDrivenReaders(stdoutPipe: outPipe, stderrPipe: errPipe)
    }

    private static func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            Self.sharedWriteQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: FileTransferError.cancelled)
                    return
                }
                do {
                    let pipe = try self.currentWritePipe()
                    try self.writeAll(data, to: pipe.fileHandleForWriting.fileDescriptor)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func readExact(_ count: Int) async throws -> Data {
        guard count > 0 else { return Data() }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            Self.ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: FileTransferError.cancelled)
                    return
                }
                let available = self.readBuffer.count - self.readOffset
                if available >= count {
                    let start = self.readBuffer.startIndex + self.readOffset
                    let end = start + count
                    let slice = Data(self.readBuffer[start..<end])
                    self.readOffset += count
                    self.compactReadBufferIfNeeded()
                    continuation.resume(returning: slice)
                    return
                }
                if self.isClosedFlag() || self.stdoutEOF {
                    continuation.resume(throwing: FileTransferError.unexpectedEOF)
                    return
                }
                self.pendingRead = (mode: .exact(count), continuation: continuation)
            }
        }
    }

    /// Reads a complete 4-byte length-prefixed SFTP packet in a single `ioQueue` hop.
    func readFramedPacket(maxPacketSize: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            Self.ioQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: FileTransferError.cancelled)
                    return
                }
                switch self.tryExtractFramedPacket(maxPacketSize: maxPacketSize) {
                case let .payload(data):
                    continuation.resume(returning: data)
                case let .error(err):
                    continuation.resume(throwing: err)
                case .needMore:
                    if self.isClosedFlag() || self.stdoutEOF {
                        continuation.resume(throwing: FileTransferError.unexpectedEOF)
                        return
                    }
                    self.pendingRead = (mode: .framed(maxPacketSize: maxPacketSize), continuation: continuation)
                }
            }
        }
    }

    private enum FramedExtractResult {
        case payload(Data)
        case needMore
        case error(Error)
    }

    private func tryExtractFramedPacket(maxPacketSize: Int) -> FramedExtractResult {
        let available = readBuffer.count - readOffset
        guard available >= 4 else { return .needMore }
        let start = readBuffer.startIndex + readOffset
        let length = (UInt32(readBuffer[start]) << 24)
            | (UInt32(readBuffer[start + 1]) << 16)
            | (UInt32(readBuffer[start + 2]) << 8)
            | UInt32(readBuffer[start + 3])
        guard length >= 1, Int(length) <= maxPacketSize else {
            return .error(FileTransferError.protocolError("Invalid SFTP packet length: \(length)"))
        }
        let totalNeeded = 4 + Int(length)
        guard available >= totalNeeded else { return .needMore }
        let payloadStart = start + 4
        let payloadEnd = payloadStart + Int(length)
        let slice = Data(readBuffer[payloadStart..<payloadEnd])
        readOffset += totalNeeded
        compactReadBufferIfNeeded()
        return .payload(slice)
    }

    func close() {
        stateLock.lock()
        if isClosed {
            stateLock.unlock()
            return
        }
        isClosed = true
        let proc = process
        let inPipe = stdinPipe
        process = nil
        stdinPipe = nil
        stateLock.unlock()

        Self.sharedWriteQueue.async {
            try? inPipe?.fileHandleForWriting.close()
        }

        Self.ioQueue.async { [self] in
            if let source = stdoutSource {
                stdoutSource = nil
                source.cancel()
            }
            if let source = stderrSource {
                stderrSource = nil
                source.cancel()
            }
            stdoutEOF = true
            readBuffer.removeAll()
            readOffset = 0
            if let pending = pendingRead {
                pendingRead = nil
                pending.continuation.resume(throwing: FileTransferError.unexpectedEOF)
            }
        }

        askpassSession?.invalidate()

        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    // MARK: - Private I/O Helpers

    private func currentWritePipe() throws -> Pipe {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !isClosed, let pipe = stdinPipe else {
            throw FileTransferError.unexpectedEOF
        }
        return pipe
    }

    private func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                if isClosedFlag() {
                    throw FileTransferError.cancelled
                }
                let written = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    if errno == EPIPE || errno == EBADF {
                        throw FileTransferError.unexpectedEOF
                    }
                    throw FileTransferError.connectionFailed("Write failed (errno \(errno)).")
                }
                offset += written
            }
        }
    }

    private func isClosedFlag() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isClosed
    }

    private func startEventDrivenReaders(stdoutPipe: Pipe, stderrPipe: Pipe) {
        let outFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let outSource = DispatchSource.makeReadSource(fileDescriptor: outFD, queue: Self.ioQueue)
        outSource.setEventHandler { [weak self] in
            self?.drainStdoutOnIOQueue(fd: outFD)
        }
        // Retain Pipe until cancelHandler runs and close FD exclusively here to prevent double-close.
        outSource.setCancelHandler {
            try? stdoutPipe.fileHandleForReading.close()
        }

        let errFD = stderrPipe.fileHandleForReading.fileDescriptor
        let errSource = DispatchSource.makeReadSource(fileDescriptor: errFD, queue: Self.ioQueue)
        errSource.setEventHandler { [weak self] in
            self?.drainStderrOnIOQueue(fd: errFD)
        }
        errSource.setCancelHandler {
            try? stderrPipe.fileHandleForReading.close()
        }

        Self.ioQueue.async { [weak self] in
            guard let self else {
                outSource.cancel()
                errSource.cancel()
                return
            }
            if self.isClosedFlag() {
                outSource.cancel()
                errSource.cancel()
                return
            }
            self.stdoutSource = outSource
            self.stderrSource = errSource
            outSource.resume()
            errSource.resume()
        }
    }

    private func drainStdoutOnIOQueue(fd: Int32) {
        while true {
            let bytesRead = Darwin.read(fd, &readScratch, readScratch.count)
            if bytesRead > 0 {
                readBuffer.append(contentsOf: readScratch[0..<bytesRead])
                fulfillPendingReadIfPossible()
                continue
            }
            if bytesRead == 0 {
                stdoutEOF = true
                if let source = stdoutSource {
                    stdoutSource = nil
                    source.cancel()
                }
                fulfillPendingReadIfPossible()
                break
            }
            if errno == EINTR {
                continue
            }
            if errno == EAGAIN || errno == EWOULDBLOCK {
                break
            }
            stdoutEOF = true
            if let source = stdoutSource {
                stdoutSource = nil
                source.cancel()
            }
            fulfillPendingReadIfPossible()
            break
        }
    }

    private func fulfillPendingReadIfPossible() {
        guard let pending = pendingRead else { return }
        switch pending.mode {
        case let .exact(count):
            let available = readBuffer.count - readOffset
            if available >= count {
                let start = readBuffer.startIndex + readOffset
                let end = start + count
                let slice = Data(readBuffer[start..<end])
                readOffset += count
                compactReadBufferIfNeeded()
                pendingRead = nil
                pending.continuation.resume(returning: slice)
            } else if stdoutEOF || isClosedFlag() {
                pendingRead = nil
                pending.continuation.resume(throwing: FileTransferError.unexpectedEOF)
            }

        case let .framed(maxPacketSize):
            switch tryExtractFramedPacket(maxPacketSize: maxPacketSize) {
            case let .payload(data):
                pendingRead = nil
                pending.continuation.resume(returning: data)
            case let .error(err):
                pendingRead = nil
                pending.continuation.resume(throwing: err)
            case .needMore:
                if stdoutEOF || isClosedFlag() {
                    pendingRead = nil
                    pending.continuation.resume(throwing: FileTransferError.unexpectedEOF)
                }
            }
        }
    }

    private func compactReadBufferIfNeeded() {
        if readOffset >= readBuffer.count {
            readBuffer.removeAll(keepingCapacity: readBuffer.count <= 262_144)
            readOffset = 0
        } else if readOffset >= 65_536 {
            let start = readBuffer.startIndex + readOffset
            readBuffer = Data(readBuffer[start...])
            readOffset = 0
        }
    }

    private func drainStderrOnIOQueue(fd: Int32) {
        while true {
            let bytesRead = Darwin.read(fd, &stderrScratch, stderrScratch.count)
            if bytesRead > 0 {
                stateLock.lock()
                if stderrData.count < maxStderrBytes {
                    let room = maxStderrBytes - stderrData.count
                    stderrData.append(contentsOf: stderrScratch[0..<min(bytesRead, room)])
                }
                stateLock.unlock()
                continue
            }
            if bytesRead < 0 && errno == EINTR {
                continue
            }
            if bytesRead < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                break
            }
            if let source = stderrSource {
                stderrSource = nil
                source.cancel()
            }
            break
        }
    }
}

/// Runs a short-lived process to completion and captures stdout, stderr, and exit code.
enum ProcessCommandRunner {
    struct Output: Sendable, Equatable {
        let exitCode: Int32
        let stdout: Data
        let stderr: String
    }

    static func run(
        executablePath: String,
        arguments: [String],
        askpassSession: AskpassSession? = nil
    ) async throws -> Output {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        if let askpassSession {
            for (key, value) in askpassSession.environmentVariables() {
                env[key] = value
            }
        }
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try proc.run()
                    } catch {
                        askpassSession?.invalidate()
                        continuation.resume(throwing: FileTransferError.processLaunchFailed(error.localizedDescription))
                        return
                    }

                    let group = DispatchGroup()
                    var stdoutData = Data()
                    var stderrData = Data()

                    group.enter()
                    DispatchQueue.global(qos: .utility).async {
                        stdoutData = outPipe.fileHandleForReading.readDataToEndOfFile()
                        group.leave()
                    }

                    group.enter()
                    DispatchQueue.global(qos: .utility).async {
                        stderrData = errPipe.fileHandleForReading.readDataToEndOfFile()
                        group.leave()
                    }

                    proc.waitUntilExit()
                    group.wait()
                    askpassSession?.invalidate()

                    if Task.isCancelled {
                        continuation.resume(throwing: FileTransferError.cancelled)
                        return
                    }

                    let stderrString = String(decoding: stderrData, as: UTF8.self)
                    continuation.resume(returning: Output(
                        exitCode: proc.terminationStatus,
                        stdout: stdoutData,
                        stderr: stderrString
                    ))
                }
            }
        } onCancel: {
            if proc.isRunning {
                proc.terminate()
            }
            askpassSession?.invalidate()
        }
    }
}
