import Darwin
import Foundation

/// The byte pipe to one ACP agent: ndjson lines in, ndjson lines out.
public protocol AcpTransport: AnyObject, Sendable {
    /// Lines from the agent's stdout (no trailing newline). Finishes on EOF / process exit.
    var lines: AsyncStream<String> { get }
    func send(line: String) throws
    func terminate()
}

public struct AcpTransportError: Error, Equatable, CustomStringConvertible {
    public let description: String
}

/// Launches an agent command directly (no shell) and speaks ndjson over its stdio.
/// The agent's stderr is appended to `logURL`. `/usr/bin/env` looks the command up on the
/// `PATH` `LaunchEnvironment` decides (the login shell's, not launchd's), set in the child env.
public final class ProcessAcpTransport: AcpTransport, @unchecked Sendable {
    public let lines: AsyncStream<String>
    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrHandle: FileHandle
    private let writeLock = NSLock()
    private var stdinClosed = false

    public init(
        command: AcpCommand,
        env: [String: String],
        logURL: URL,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        loginPath: () -> String? = LoginShellPath.shared.current
    ) throws {
        // O_APPEND: Admiral appends its own lines to the same file (`AcpLog`), and a plain
        // offset would let the agent's next stderr write land on top of them.
        let logFD = AcpLog.openAppending(logURL)
        guard logFD >= 0 else { throw AcpTransportError(description: "cannot create log file \(logURL.path)") }
        stderrHandle = FileHandle(fileDescriptor: logFD, closeOnDealloc: true)

        var continuation: AsyncStream<String>.Continuation!
        lines = AsyncStream { continuation = $0 }
        let cont = continuation!

        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [command.command] + command.args
        process.environment = LaunchEnvironment.make(base: baseEnvironment, overrides: env, loginPath: loginPath)
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrHandle

        // Parent-side ends must not leak into any other child; stdin writes must not raise SIGPIPE.
        for fh in [stdinPipe.fileHandleForWriting, stdoutPipe.fileHandleForReading] {
            _ = fcntl(fh.fileDescriptor, F_SETFD, FD_CLOEXEC)
        }
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        let reader = LineBuffer()
        // Signalled once the exit is logged. EOF usually beats the termination handler, so it
        // waits (briefly: an agent may close stdout and live on) — when `lines` finishes, the
        // log already says how the agent exited, for the failure reason (`AcpLog.exitStatus`).
        let exitLogged = DispatchSemaphore(value: 0)
        stdoutPipe.fileHandleForReading.readabilityHandler = { fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
                _ = exitLogged.wait(timeout: .now() + 1)
                if reader.markFinished() {
                    if let rest = reader.flush() { cont.yield(rest) }
                    cont.finish()
                }
                return
            }
            for line in reader.append(data) { cont.yield(line) }
        }
        // The agent can die while a grandchild keeps stdout open, so EOF alone is not enough.
        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        process.terminationHandler = { [stdoutPipe] proc in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            Self.drain(fd: readFD, into: reader, cont: cont)
            Self.logExit(proc, to: logURL)
            exitLogged.signal()
            if reader.markFinished() {
                if let rest = reader.flush() { cont.yield(rest) }
                cont.finish()
            }
        }
        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            cont.finish()
            try? stderrHandle.close()
            throw error
        }
        // Child holds its own copies now.
        try? stdinPipe.fileHandleForReading.close()
        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrHandle.close()
    }

    public func send(line: String) throws {
        var bytes = Array((line + "\n").utf8)
        try writeLock.withLock {
            guard !stdinClosed else { throw AcpTransportError(description: "transport closed") }
            let fd = stdinPipe.fileHandleForWriting.fileDescriptor
            while !bytes.isEmpty {
                let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw AcpTransportError(description: "write failed: errno \(errno)")
                }
                bytes.removeFirst(n)
            }
        }
    }

    /// Reads whatever is already buffered in the pipe, without waiting for EOF.
    private static func drain(fd: Int32, into reader: LineBuffer, cont: AsyncStream<String>.Continuation) {
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 0) > 0, pfd.revents & Int16(POLLIN) != 0 else { return }
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return }
            for line in reader.append(Data(chunk[0..<n])) { cont.yield(line) }
        }
    }

    private static func logExit(_ proc: Process, to logURL: URL) {
        AcpLog.append(AcpLog.exitLine(
            signal: proc.terminationReason == .uncaughtSignal, status: proc.terminationStatus), to: logURL)
    }

    public func terminate() {
        // Kill first: a write(2) blocked on a full pipe holds writeLock and only fails once the reader is gone.
        if process.isRunning { process.terminate() }
        writeLock.withLock {
            if !stdinClosed {
                stdinClosed = true
                try? stdinPipe.fileHandleForWriting.close()
            }
        }
    }

    /// Splits a byte stream into `\n`-terminated lines (tolerating `\r\n`).
    final class LineBuffer: @unchecked Sendable {
        private var buffer = Data()
        private var finished = false
        private let lock = NSLock()

        /// Returns true exactly once; the caller that gets true must finish the stream.
        func markFinished() -> Bool {
            lock.withLock {
                defer { finished = true }
                return !finished
            }
        }

        func append(_ data: Data) -> [String] {
            lock.lock()
            defer { lock.unlock() }
            buffer.append(data)
            // Walk the lines in place and drop what they used once: copying the rest of the
            // buffer after every line made a chunk of many short lines quadratic.
            var out: [String] = []
            var start = buffer.startIndex
            while let nl = buffer[start...].firstIndex(of: 0x0A) {
                out.append(Self.string(buffer[start..<nl]))
                start = buffer.index(after: nl)
            }
            if start != buffer.startIndex { buffer.removeSubrange(buffer.startIndex..<start) }
            return out
        }

        func flush() -> String? {
            lock.lock()
            defer { lock.unlock() }
            defer { buffer = Data() }
            return buffer.isEmpty ? nil : Self.string(buffer)
        }

        private static func string(_ d: Data) -> String {
            var s = String(decoding: d, as: UTF8.self)
            if s.hasSuffix("\r") { s.removeLast() }
            return s
        }
    }
}
