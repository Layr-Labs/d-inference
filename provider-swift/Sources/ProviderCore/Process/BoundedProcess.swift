import Foundation
import ProviderCoreFoundation
#if canImport(Darwin)
import Darwin
#endif

public enum BoundedProcess {
    enum Failure: Error, LocalizedError, CustomStringConvertible {
        case exited(status: Int32, stderrTail: String? = nil)
        case signalled(signal: Int32)
        case timedOut(seconds: TimeInterval)
        case wouldNotTerminate

        var description: String {
            switch self {
            case .exited(let status, let tail):
                guard let tail, !tail.isEmpty else { return "process exited \(status)" }
                return "process exited \(status): \(tail)"
            case .signalled(let signal):
                return "process terminated by signal \(signal)"
            case .timedOut(let seconds):
                return "process exceeded \(seconds) seconds"
            case .wouldNotTerminate:
                return "process did not terminate after SIGKILL"
            }
        }

        var errorDescription: String? { description }
    }

    static func run(
        _ executable: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval,
        captureStderrTail: Int = 0
    ) throws {
        try runProcess(
            executable,
            arguments: arguments,
            environment: environment,
            standardOutput: FileHandle.nullDevice,
            timeout: timeout,
            captureStderrTail: captureStderrTail)
    }

    /// Capture stdout without pipe backpressure or waiting for descendants to
    /// close an inherited pipe. A successful exit is required by default;
    /// best-effort diagnostic probes can retain output from a nonzero exit.
    public static func runCapturingStandardOutput(
        _ executable: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval,
        requireSuccessfulExit: Bool = true
    ) throws -> Data {
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("darkbloom-child-\(UUID().uuidString).stdout")
        guard FileManager.default.createFile(
            atPath: outputURL.path, contents: nil)
        else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? FileManager.default.removeItem(at: outputURL) }

        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }
        try runProcess(
            executable,
            arguments: arguments,
            environment: environment,
            standardOutput: output,
            timeout: timeout,
            captureStderrTail: 0,
            requireSuccessfulExit: requireSuccessfulExit)
        try output.synchronize()
        try output.close()
        return try Data(contentsOf: outputURL)
    }

    private static func runProcess(
        _ executable: URL,
        arguments: [String],
        environment: [String: String]?,
        standardOutput: Any,
        timeout: TimeInterval,
        captureStderrTail: Int,
        requireSuccessfulExit: Bool = true
    ) throws {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment {
            process.environment = ProcessInfo.processInfo.environment.merging(
                environment,
                uniquingKeysWith: { _, override in override })
        }
        process.standardOutput = standardOutput

        // A discarded stderr costs more than it saves. When the child fails,
        // its own message is the entire actionable content -- a preflight
        // that exits 1 because its resource bundle was not copied beside the
        // binary says exactly that, and reporting only "child exited 1" sent
        // two investigations down wrong paths for an hour.
        //
        // Drained CONCURRENTLY: a pipe nobody reads blocks the child once it
        // fills, which would turn a chatty failure into a timeout. The tail
        // is bounded so a child that streams cannot grow this unboundedly.
        var stderrReader: StderrPipeReader?
        let tailBox = StderrTailBox(limit: captureStderrTail)
        if captureStderrTail > 0 {
            let pipe = Pipe()
            process.standardError = pipe
            stderrReader = StderrPipeReader(pipe.fileHandleForReading, onChunk: tailBox.append)
        } else {
            process.standardError = FileHandle.nullDevice
        }
        // Drain to EOF before anyone reads the tail. A reported exit says
        // the CHILD is gone, not that the readability handler has consumed
        // the pipe -- a child that writes a short diagnostic and exits fast
        // can be reaped before its bytes are delivered, and then the tail
        // reads empty and the diagnosis is lost exactly when it is shortest
        // and most useful. The reader signals on the zero-length read that
        // means EOF; the wait is bounded so a stuck reader cannot outlive
        // the process it was observing.
        defer { stderrReader?.close() }
        let childExit = ProcessExitObserver()
        try childExit.run(process)

        guard waitForExit(process, reportedBy: childExit, timeout: timeout) else {
            process.terminate()
            if !waitForExit(process, reportedBy: childExit, timeout: 2) {
                forceKill(process)
                guard waitForExit(process, reportedBy: childExit, timeout: 2) else {
                    throw Failure.wouldNotTerminate
                }
            }
            throw Failure.timedOut(seconds: timeout)
        }

        guard requireSuccessfulExit else { return }
        guard process.terminationReason == .exit else {
            throw Failure.signalled(signal: process.terminationStatus)
        }
        guard process.terminationStatus == 0 else {
            _ = stderrReader?.waitForEnd(timeout: 2)
            throw Failure.exited(
                status: process.terminationStatus, stderrTail: tailBox.tail())
        }
    }

    /// Waits up to `timeout` seconds for the exit report; true means the child
    /// has exited. A child that is reaped as the deadline passes counts as
    /// exited even if its report is still in flight, so a signal is only ever
    /// sent to a process that is running.
    private static func waitForExit(
        _ process: Process,
        reportedBy childExit: ProcessExitObserver,
        timeout: TimeInterval
    ) -> Bool {
        childExit.wait(timeout: timeout) || !process.isRunning
    }

    private static func forceKill(_ process: Process) {
        #if canImport(Darwin)
        _ = Darwin.kill(process.processIdentifier, SIGKILL)
        #else
        process.terminate()
        #endif
    }
}

/// Reads a child's stderr pipe as it becomes readable, handing each chunk to
/// `onChunk`. The read callback runs on a Foundation queue, so closing the
/// handle could land in the middle of one: `close()` waits for a callback that
/// is running, and one that starts after it finds the reader closed and leaves
/// the handle alone.
final class StderrPipeReader: @unchecked Sendable {
    private let handle: FileHandle
    private let onChunk: (Data) -> Void
    /// Held for each callback's whole use of `handle`, and by `close()`.
    private let lock = NSLock()
    private var closed = false
    private let ended = DispatchSemaphore(value: 0)

    init(_ handle: FileHandle, onChunk: @escaping (Data) -> Void) {
        self.handle = handle
        self.onChunk = onChunk
        // The reader keeps itself alive until `close()` or EOF clears this.
        handle.readabilityHandler = { _ in self.readAvailable() }
    }

    /// One readability callback.
    func readAvailable() {
        let reachedEnd: Bool = lock.withLock {
            guard !closed else { return false }
            // `availableData` returns autoreleased storage, and the handler's
            // queue may run many callbacks before it drains.
            let chunk = autoreleasepool { handle.availableData }
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return true
            }
            onChunk(chunk)
            return false
        }
        if reachedEnd { ended.signal() }
    }

    /// Waits up to `timeout` seconds for the pipe's EOF; true once it was read.
    func waitForEnd(timeout: TimeInterval) -> Bool {
        ended.wait(timeout: .now() + timeout) == .success
    }

    /// Stops reading and closes the handle, after any callback already running.
    func close() {
        handle.readabilityHandler = nil
        lock.withLock {
            guard !closed else { return }
            closed = true
            try? handle.close()
        }
    }
}

/// Bounded, thread-safe tail buffer for a child's stderr.
///
/// The readability handler fires on an arbitrary queue, so the buffer needs a
/// lock; and it keeps only the LAST `limit` bytes, because the useful part of
/// a failing process's stderr is the end.
private final class StderrTailBox: @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var buffer = Data()

    init(limit: Int) { self.limit = limit }

    func append(_ chunk: Data) {
        guard limit > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        buffer.append(chunk)
        buffer.keepLast(limit)
    }

    func tail() -> String? {
        guard limit > 0 else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard !buffer.isEmpty,
            let text = String(data: buffer, encoding: .utf8)
        else { return nil }
        var collapsed = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " | ")
        // The BYTE buffer is bounded, but collapsing each newline into " | "
        // is a 1 -> 3 expansion, so the rendered string can exceed the limit
        // the caller asked for. Bound what actually reaches them: this rides
        // an error description that may land in a heartbeat field.
        if collapsed.count > limit {
            collapsed = String(collapsed.suffix(limit))
        }
        return collapsed.isEmpty ? nil : collapsed
    }
}
