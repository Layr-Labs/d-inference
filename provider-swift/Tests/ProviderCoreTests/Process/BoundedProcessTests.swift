import Foundation
import Testing
@testable import ProviderCore

@Suite("Bounded child process")
struct BoundedProcessTests {
    private let exitsAtOnce = URL(fileURLWithPath: "/usr/bin/true")

    /// `Process.waitUntilExit()` runs the calling thread's run loop for at
    /// least one 62.5 ms slice once the child is gone. Anything scheduled on
    /// that run loop then fires inside the call, and the call returns late.
    @Test("Waiting for a child does not run the calling thread's run loop")
    func callersRunLoopIsLeftAlone() throws {
        let probe = RunLoopServiceProbe()
        defer { probe.cancel() }

        try BoundedProcess.run(exitsAtOnce, arguments: [], timeout: 10)

        #expect(!probe.runLoopWasServiced)
    }

    /// Polling `isRunning` every 50 ms and then calling `waitUntilExit()` took
    /// about 120 ms to report an exited child, and never less than the 62.5 ms
    /// run-loop slice. Taking the fastest of several runs keeps a busy
    /// machine from failing this.
    @Test("A child that has exited is reported without a polling or run-loop delay")
    func exitedChildIsReportedPromptly() {
        let fastest = (0..<10).map { _ in
            outcome(of: { try BoundedProcess.run(exitsAtOnce, arguments: [], timeout: 10) }).seconds
        }.min() ?? .infinity
        #expect(fastest < 0.06)
    }

    @Test("A child that outlives its timeout is sent SIGTERM and reported as timed out")
    func timeoutSendsSIGTERM() {
        let run = outcome(of: {
            try BoundedProcess.run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"], timeout: 0.3)
        })
        #expect(run.timeoutLimit == 0.3)
        // SIGTERM ended it, so the two-second wait before SIGKILL never ran out.
        #expect(run.seconds >= 0.3 && run.seconds < 2)
    }

    @Test("A child that ignores SIGTERM gets it once and SIGKILL two seconds later")
    func ignoredSIGTERMEscalatesToSIGKILL() throws {
        let received = FileManager.default.temporaryDirectory
            .appendingPathComponent("darkbloom-bounded-process-\(UUID().uuidString).signals")
        defer { try? FileManager.default.removeItem(at: received) }
        // `$0` is the file the shell appends to each time SIGTERM arrives.
        let script = "trap 'echo TERM >> \"$0\"' TERM; while :; do /bin/sleep 0.05; done"

        // One second lets a slow machine start the shell and set the trap first.
        let run = outcome(of: {
            try BoundedProcess.run(
                URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script, received.path], timeout: 1)
        })

        #expect(run.timeoutLimit == 1)
        #expect(run.seconds >= 3 && run.seconds < 5)
        #expect(try String(contentsOf: received, encoding: .utf8) == "TERM\n")
    }

    @Test("A failing child's stderr tail is reported after the pipe drains")
    func failingChildReportsItsStderrTail() {
        let run = outcome(of: {
            try BoundedProcess.run(URL(fileURLWithPath: "/bin/sh"),
                                   arguments: ["-c", "echo 'resource bundle missing' >&2; exit 3"],
                                   timeout: 10, captureStderrTail: 256)
        })
        guard case .exited(let status, let tail)? = run.failure as? BoundedProcess.Failure else {
            Issue.record("expected an exit failure, got \(String(describing: run.failure))")
            return
        }
        #expect(status == 3)
        #expect(tail == "resource bundle missing")
    }

    /// The read callback runs on a Foundation queue, so cleanup can reach the pipe while one is running: closing
    /// waits for it, and a callback that starts after the close leaves the closed handle alone.
    @Test("Closing the stderr pipe waits for a read callback that is running")
    func closingTheStderrPipeWaitsForARunningRead() throws {
        let pipe = Pipe()
        let entered = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        let reader = StderrPipeReader(pipe.fileHandleForReading) { _ in
            entered.signal()
            proceed.wait()
        }
        defer { try? pipe.fileHandleForWriting.close() }
        try pipe.fileHandleForWriting.write(contentsOf: Data("diagnostic".utf8))
        #expect(entered.wait(timeout: .now() + 30) == .success)

        // A thread of its own, so a busy shared dispatch pool can't delay the close past the deadline below.
        let closed = DispatchSemaphore(value: 0)
        Thread {
            reader.close()
            closed.signal()
        }.start()
        #expect(closed.wait(timeout: .now() + 0.3) == .timedOut, "closed under a running read")
        proceed.signal()
        #expect(closed.wait(timeout: .now() + 30) == .success)

        // A callback that was already queued finds the reader closed: reading the closed handle would raise.
        reader.readAvailable()
    }

    @Test("The stderr reader hands on what the child wrote and reports the pipe's end")
    func stderrReaderReportsThePipesEnd() throws {
        let pipe = Pipe()
        let received = ReceivedBytes()
        let reader = StderrPipeReader(pipe.fileHandleForReading, onChunk: received.append)
        defer { reader.close() }
        try pipe.fileHandleForWriting.write(contentsOf: Data("child failed".utf8))
        try pipe.fileHandleForWriting.close()
        #expect(reader.waitForEnd(timeout: 30))
        #expect(received.bytes == Data("child failed".utf8))
    }

    private struct Outcome {
        var failure: (any Error)?
        var seconds: TimeInterval

        /// The limit carried by a `.timedOut` failure; nil for anything else.
        var timeoutLimit: TimeInterval? {
            guard case .timedOut(let limit)? = failure as? BoundedProcess.Failure else { return nil }
            return limit
        }
    }

    private func outcome(of body: () throws -> Void) -> Outcome {
        let started = ProcessInfo.processInfo.systemUptime
        var failure: (any Error)?
        do { try body() } catch { failure = error }
        return Outcome(failure: failure, seconds: ProcessInfo.processInfo.systemUptime - started)
    }
}

private final class ReceivedBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    var bytes: Data { lock.withLock { data } }

    func append(_ chunk: Data) { lock.withLock { data.append(chunk) } }
}
