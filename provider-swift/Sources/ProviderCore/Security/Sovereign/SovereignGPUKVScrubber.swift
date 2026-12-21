import Foundation

public enum SovereignGPUHygieneError: Error, Sendable, Equatable {
    case metalUnavailable
    case commandQueueCreationFailed
    case sharedEventCreationFailed
    case commandBufferCreationFailed
    case blitEncoderCreationFailed
    case invalidRange(offset: Int, length: Int, bufferLength: Int)
    case gpuExecutionFailed(String)
}

#if canImport(Metal)
import Dispatch
import Metal

public struct SovereignGPUBufferSlice: @unchecked Sendable {
    public let buffer: any MTLBuffer
    public let range: Range<Int>

    public init(buffer: any MTLBuffer, range: Range<Int>? = nil) {
        self.buffer = buffer
        self.range = range ?? 0..<buffer.length
    }
}

public final class SovereignGPUKVScrubTicket: @unchecked Sendable {
    public let event: any MTLSharedEvent
    public let signalValue: UInt64
    private let reuseFence: any MTLEvent
    private let listener: MTLSharedEventListener
    private let lock = NSLock()
    private var eventReached = false
    private var commandResult: Result<Void, SovereignGPUHygieneError>?
    private var waiters: [CheckedContinuation<Void, any Error>] = []

    fileprivate init(
        event: any MTLSharedEvent, signalValue: UInt64, reuseFence: any MTLEvent,
        listener: MTLSharedEventListener
    ) {
        self.event = event
        self.signalValue = signalValue
        self.reuseFence = reuseFence
        self.listener = listener
        event.notify(self.listener, atValue: signalValue) { [weak self] _, _ in
            guard let self else { return }
            self.update { self.eventReached = true }
        }
    }

    /// Encode before the first use of the recycled buffer on the destination queue.
    public func encodeWait(on commandBuffer: any MTLCommandBuffer) {
        // A later submission can advance the shared timeline past a failed
        // scrub. Only this ticket's blit can signal its individual reuse fence.
        commandBuffer.encodeWaitForEvent(reuseFence, value: signalValue)
    }

    public var isCompleted: Bool { lock.withLock { readyResult != nil } }

    public func wait() async throws {
        try await withCheckedThrowingContinuation { continuation in
            let result: Result<Void, SovereignGPUHygieneError>? = lock.withLock {
                if let readyResult { return readyResult }
                waiters.append(continuation)
                return nil
            }
            if let result { continuation.resume(with: result) }
        }
    }

    fileprivate func finish(_ result: Result<Void, SovereignGPUHygieneError>) {
        update {
            self.commandResult = result
            self.eventReached = self.eventReached || self.event.signaledValue >= self.signalValue
        }
    }

    private var readyResult: Result<Void, SovereignGPUHygieneError>? {
        if case .failure = commandResult { return commandResult }
        return eventReached ? commandResult : nil
    }

    private func update(_ body: () -> Void) {
        let ready = lock.withLock { () -> (Result<Void, SovereignGPUHygieneError>,
                                          [CheckedContinuation<Void, any Error>])? in
            body()
            guard let result = readyResult else { return nil }
            let continuations = waiters
            waiters.removeAll()
            return (result, continuations)
        }
        if let (result, continuations) = ready {
            for continuation in continuations { continuation.resume(with: result) }
        }
    }
}

public final class SovereignGPUKVScrubber: @unchecked Sendable {
    public static let shared: SovereignGPUKVScrubber? = MTLCreateSystemDefaultDevice().flatMap {
        try? SovereignGPUKVScrubber(device: $0)
    }

    private let queue: any MTLCommandQueue
    private let event: any MTLSharedEvent
    private let listener = MTLSharedEventListener(
        dispatchQueue: DispatchQueue(label: "darkbloom.sovereign.gpu-scrub-events"))
    private let lock = NSLock()
    private var lastSignal: UInt64 = 0
    private var pending: [UInt64: SovereignGPUKVScrubTicket] = [:]
    private var firstFailure: SovereignGPUHygieneError?

    public init(device: any MTLDevice) throws {
        guard let queue = device.makeCommandQueue() else {
            throw SovereignGPUHygieneError.commandQueueCreationFailed
        }
        guard let event = device.makeSharedEvent() else {
            throw SovereignGPUHygieneError.sharedEventCreationFailed
        }
        self.queue = queue
        self.event = event
    }

    /// The caller hands over buffers after their last producer has completed.
    /// A consumer on another queue must wait on the returned ticket.
    public func scrubAsync(buffers: [any MTLBuffer]) throws -> SovereignGPUKVScrubTicket? {
        try scrubAsync(slices: buffers.map { SovereignGPUBufferSlice(buffer: $0) })
    }

    public func scrubAsync(slices: [SovereignGPUBufferSlice]) throws -> SovereignGPUKVScrubTicket? {
        guard !slices.isEmpty else { return nil }
        for slice in slices {
            let range = slice.range
            guard range.lowerBound >= 0, range.upperBound <= slice.buffer.length, !range.isEmpty else {
                let (length, overflow) = range.upperBound.subtractingReportingOverflow(range.lowerBound)
                throw SovereignGPUHygieneError.invalidRange(
                    offset: range.lowerBound, length: overflow ? Int.max : length, bufferLength: slice.buffer.length)
            }
            guard slice.buffer.device === queue.device else {
                throw SovereignGPUHygieneError.gpuExecutionFailed("Scrub buffer belongs to a different Metal device")
            }
        }

        // Signal allocation and commit share the lock so timeline order
        // matches queue submission order even with concurrent producers.
        return try lock.withLock {
            if let firstFailure { throw firstFailure }
            guard lastSignal < UInt64.max else {
                throw SovereignGPUHygieneError.gpuExecutionFailed("Scrub event timeline exhausted")
            }
            guard let reuseFence = queue.device.makeEvent() else {
                throw SovereignGPUHygieneError.sharedEventCreationFailed
            }
            guard let command = queue.makeCommandBuffer() else {
                throw SovereignGPUHygieneError.commandBufferCreationFailed
            }
            guard let blit = command.makeBlitCommandEncoder() else {
                throw SovereignGPUHygieneError.blitEncoderCreationFailed
            }
            for slice in slices {
                blit.fill(buffer: slice.buffer, range: slice.range, value: 0)
            }
            blit.endEncoding()

            lastSignal += 1
            let value = lastSignal
            let ticket = SovereignGPUKVScrubTicket(
                event: event, signalValue: value, reuseFence: reuseFence, listener: listener)
            command.encodeSignalEvent(reuseFence, value: value)
            command.encodeSignalEvent(event, value: value)
            command.addCompletedHandler { [weak self] command in
                let result: Result<Void, SovereignGPUHygieneError> = command.status == .completed
                    ? .success(())
                    : .failure(.gpuExecutionFailed(command.error?.localizedDescription ?? "Metal scrub did not complete"))
                if let self {
                    self.retire(ticket, result: result)
                } else {
                    ticket.finish(result)
                }
            }
            pending[value] = ticket
            command.commit()
            return ticket
        }
    }

    private func retire(
        _ ticket: SovereignGPUKVScrubTicket, result: Result<Void, SovereignGPUHygieneError>
    ) {
        lock.withLock {
            if case .failure(let error) = result, firstFailure == nil { firstFailure = error }
            pending.removeValue(forKey: ticket.signalValue)
        }
        ticket.finish(result)
    }

    public func drainPendingScrubs() async throws {
        while true {
            let (tickets, failure) = lock.withLock { (Array(pending.values), firstFailure) }
            if tickets.isEmpty {
                if let failure { throw failure }
                return
            }
            // The completion handler retains a failure even after its ticket
            // leaves the pending set, so every other in-flight scrub can drain.
            for ticket in tickets { try? await ticket.wait() }
        }
    }

    public func scrubForSandboxHandoff(
        buffers: [any MTLBuffer], isolation: isolated (any Actor)? = #isolation
    ) async throws {
        do {
            try await scrubAsync(buffers: buffers)?.wait()
        } catch {
            try? await drainPendingScrubs()
            throw error
        }
        try await drainPendingScrubs()
    }

    public static func scrubSharedBufferCPU(_ buffer: any MTLBuffer) {
        guard buffer.storageMode == .shared, buffer.length > 0 else { return }
        _ = memset_s(buffer.contents(), buffer.length, 0, buffer.length)
    }
}

public final class SovereignGPUKVBlockRecycler: @unchecked Sendable {
    private struct Block {
        let buffer: any MTLBuffer
        let ticket: SovereignGPUKVScrubTicket
    }

    private let scrubber: SovereignGPUKVScrubber
    private let lock = NSLock()
    private var blocks: [Block] = []

    public init(scrubber: SovereignGPUKVScrubber) { self.scrubber = scrubber }

    public func releaseForScrub(_ buffer: any MTLBuffer) throws {
        guard let ticket = try scrubber.scrubAsync(buffers: [buffer]) else { return }
        lock.withLock { blocks.append(Block(buffer: buffer, ticket: ticket)) }
    }

    public func acquireForGPUWork() -> (buffer: any MTLBuffer, ticket: SovereignGPUKVScrubTicket)? {
        lock.withLock { blocks.popLast().map { ($0.buffer, $0.ticket) } }
    }

    public func acquireVerifiedZeroed() async throws -> sending (any MTLBuffer)? {
        guard let (buffer, ticket) = acquireForGPUWork() else { return nil }
        try await ticket.wait()
        return buffer
    }
}
#endif
