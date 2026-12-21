import Darwin
import Foundation
import ProviderCore

/// Runs one child process for a sandbox command and waits for it from its
/// termination handler, never blocking a thread. Foundation starts the child
/// as the leader of a process group of its own, outside the terminal's
/// foreground job, so the terminal's Ctrl-C reaches only this process. While
/// the child runs, this process ignores Ctrl-C and SIGTERM and passes them on,
/// so the command can say how the child ended: Ctrl-C goes to the child's
/// process group, as a terminal would send it, and a second Ctrl-C while the
/// child still runs kills that group, so a child that ignores Ctrl-C cannot
/// hold the terminal; SIGTERM goes to the child, as `forwardingTerminationAs`
/// (SIGINT for the desktop app's setup, which has no terminal to send Ctrl-C:
/// to the child's process group, as a first Ctrl-C). The child starts with
/// default signal handling: a handler, not `SIG_IGN`, is installed here, and
/// exec resets handlers.
enum SandboxChildProcess {
    struct Exit: Equatable, Sendable {
        let status: Int32
        /// The signal that ended the child, if one did.
        let signal: Int32?
        /// The SIGKILL of a second Ctrl-C ended the child.
        var killedBySecondInterrupt = false

        var succeeded: Bool { signal == nil && status == 0 }
        /// Ctrl-C: killed by SIGINT, a shell's `exit 130` after trapping it,
        /// or killed by a second Ctrl-C.
        var interrupted: Bool {
            killedBySecondInterrupt || signal == SIGINT || (signal == nil && status == 130)
        }
    }

    enum Output: Sendable {
        case inherit
        /// Each line, without its line break, from a reader thread.
        case lines(@Sendable (String) -> Void)
        case tail(SandboxOutputTail)
    }

    static func run(
        _ executable: URL, _ arguments: [String], currentDirectory: URL? = nil,
        closeStandardInput: Bool = false, standardOutput: Output = .inherit, standardError: Output = .inherit,
        forwardingTerminationAs forwarded: Int32 = SIGTERM
    ) async throws -> Exit {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        if closeStandardInput { process.standardInput = FileHandle.nullDevice }
        var captured: [(Pipe, Output)] = []
        if case .inherit = standardOutput {} else {
            let pipe = Pipe()
            process.standardOutput = pipe
            captured.append((pipe, standardOutput))
        }
        if case .inherit = standardError {} else {
            let pipe = Pipe()
            process.standardError = pipe
            captured.append((pipe, standardError))
        }

        SignalHandlers.shared.retain()
        let child = ChildReference(process)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        // `data` counts the signals since the last call: two quick Ctrl-Cs arrive as one call.
        interrupt.setEventHandler { child.interrupt(times: interrupt.data) }
        interrupt.resume()
        let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        terminate.setEventHandler { child.signal(forwarded) }
        terminate.resume()
        defer {
            interrupt.cancel()
            terminate.cancel()
            SignalHandlers.shared.release()
        }

        // Output is complete only when every reader reaches end of file; enter
        // the group before launch so a quick exit cannot finish first.
        let readers = DispatchGroup()
        captured.forEach { _ in readers.enter() }
        // A child writing to the same stdout must come after what is printed.
        fflush(stdout)
        fflush(stderr)
        return try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { process in
                let signal = process.terminationReason == .uncaughtSignal ? process.terminationStatus : nil
                let exit = Exit(status: process.terminationStatus, signal: signal,
                                killedBySecondInterrupt: signal == SIGKILL && child.killed)
                readers.notify(queue: .global()) { continuation.resume(returning: exit) }
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                captured.forEach { _ in readers.leave() }
                continuation.resume(throwing: error)
                return
            }
            for (pipe, output) in captured {
                try? pipe.fileHandleForWriting.close()
                let handle = pipe.fileHandleForReading
                DispatchQueue(label: "dev.darkbloom.sandbox.child-output").async {
                    defer { readers.leave() }
                    read(handle, into: output)
                }
            }
        }
    }

    private static func read(_ handle: FileHandle, into output: Output) {
        var splitter = SandboxLineSplitter()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        // read(2) returns what has arrived; `FileHandle.read(upToCount:)` waits
        // on a pipe for the whole count or end of file, which would hold back
        // a line such as the approval link while the installer waits.
        while true {
            let count = Darwin.read(handle.fileDescriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            let chunk = Data(buffer[..<count])
            switch output {
            case .inherit: return
            case .tail(let tail): tail.append(chunk)
            case .lines(let line): splitter.append(chunk).forEach(line)
            }
        }
        if case .lines(let line) = output, let rest = splitter.finish() { line(rest) }
        try? handle.close()
    }

    /// Signals go only to a child that has not been collected, whose
    /// identifier cannot name another process or process group yet.
    private final class ChildReference: @unchecked Sendable {
        private let process: Process
        private let lock = NSLock()
        private var interrupts = 0
        private var sentKill = false

        init(_ process: Process) { self.process = process }

        /// SIGTERM passed on as `number` (`forwardingTerminationAs`): SIGINT
        /// goes to the child's process group, as a terminal's first Ctrl-C
        /// would; any other signal goes to the child.
        func signal(_ number: Int32) {
            lock.withLock {
                guard process.isRunning else { return }
                _ = number == SIGINT
                    ? killpg(process.processIdentifier, SIGINT) : kill(process.processIdentifier, number)
            }
        }

        /// The first Ctrl-C goes to the child's process group, whose leader
        /// the child is; any later one kills the group.
        func interrupt(times: UInt) {
            lock.withLock {
                guard process.isRunning else { return }
                interrupts += Int(times)
                sentKill = interrupts > 1
                _ = killpg(process.processIdentifier, sentKill ? SIGKILL : SIGINT)
            }
        }

        var killed: Bool { lock.withLock { sentKill } }
    }

    /// No-op SIGINT and SIGTERM handlers while any child runs; the first run
    /// saves the previous handlers and the last one restores them.
    private final class SignalHandlers: @unchecked Sendable {
        static let shared = SignalHandlers()

        private let lock = NSLock()
        private var children = 0
        private var interrupt: sig_t?
        private var terminate: sig_t?

        func retain() {
            lock.withLock {
                if children == 0 {
                    interrupt = signal(SIGINT) { _ in }
                    terminate = signal(SIGTERM) { _ in }
                }
                children += 1
            }
        }

        func release() {
            lock.withLock {
                children -= 1
                guard children == 0 else { return }
                signal(SIGINT, interrupt)
                signal(SIGTERM, terminate)
            }
        }
    }
}

/// Splits output into lines; a line longer than `maximumBytes` is cut there.
struct SandboxLineSplitter {
    var maximumBytes = 64 * 1024
    private var pending = Data()

    mutating func append(_ chunk: Data) -> [String] {
        pending.append(chunk)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            lines.append(Self.text(pending[pending.startIndex..<newline]))
            pending.removeSubrange(pending.startIndex...newline)
        }
        if pending.count > maximumBytes {
            lines.append(Self.text(pending))
            pending.removeAll()
        }
        return lines
    }

    mutating func finish() -> String? {
        defer { pending.removeAll() }
        return pending.isEmpty ? nil : Self.text(pending)
    }

    private static func text(_ bytes: Data) -> String {
        var text = String(decoding: bytes, as: UTF8.self)
        if text.hasSuffix("\r") { text.removeLast() }
        return text
    }
}

/// The last `limit` bytes a child wrote, for an error report.
final class SandboxOutputTail: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()

    init(limit: Int = 32 * 1024) { self.limit = limit }

    func append(_ chunk: Data) {
        lock.withLock {
            data.append(chunk)
            data.keepLast(limit)
        }
    }

    /// The last `count` non-empty lines.
    func lastLines(_ count: Int) -> [String] {
        let text = lock.withLock { String(decoding: data, as: UTF8.self) }
        return Array(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.suffix(count))
    }
}
