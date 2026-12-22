// ChunkBatcher: the inference-chunk fast path's coalescing scheduler.
//
// This is the "direct send" engine that bypasses the OutboundRouter →
// AsyncStream → for-await control path for inference response chunks. Chunks
// are the hot path: under concurrent decode the cooperative thread pool that
// drives the AsyncStream consumer (CoordinatorClient.sessionLoop Task 2) is
// starved by CPU-bound MLX work for ~30-40 ms per scheduling turn, which is the
// dominant per-chunk latency. Routing chunks through a dedicated serial
// DispatchQueue keeps them off the cooperative pool entirely, so they leave for
// the kernel immediately.
//
// Responsibilities (kept narrow so it is unit-testable without a socket):
//   - Optimization 1 (Direct Send): own a dedicated serial DispatchQueue; never
//     touch the cooperative pool.
//   - Optimization 2 (Coalescing): accumulate frames that land within one
//     dispatch turn and hand them to the sink as a single batch so the sink can
//     coalesce them into one TCP write (NWConnection.batch{}). Flush early once
//     the pending bytes approach an MSS so a burst never waits a full turn.
//
// The actual transport (NWConnection.batch + reused contexts, Optimization 3)
// lives behind the injected `sink` — `ChunkFrameWriter` in production, a
// recording closure in tests. Decoupling the queue/coalescing from the socket
// is what lets the throughput test exercise the real scheduler deterministically.

import Foundation
import Network
#if canImport(os)
import os
#endif

/// Serial-queue coalescing scheduler for outbound inference chunks.
///
/// All mutable state is touched ONLY on `queue`; the serial executor is the
/// synchronization (no extra lock). `@unchecked Sendable` because that
/// invariant is upheld by construction, not by the type system.
final class ChunkBatcher: @unchecked Sendable {
    /// Flush as soon as the buffered bytes approach one MSS so a burst doesn't
    /// wait a full dispatch turn and so a coalesced write stays inside a single
    /// ~1500-byte Ethernet MTU. Encrypted chunks are ~150-400 bytes, so this
    /// lets a handful coalesce while keeping latency bounded.
    static let flushThresholdBytes = 1400

    /// Window after a completed flush during which subsequent frames coalesce
    /// across one dispatch turn. Frames arriving on an idle wire (first chunk
    /// of a response or solo decode chunks separated by > 2 ms) flush
    /// immediately on the first queue turn instead of paying an extra
    /// `queue.async` scheduling hop. Concurrent multi-request decode bursts
    /// arriving within 2 ms of a flush still coalesce into one batched write.
    static let burstCoalesceWindow: Duration = .milliseconds(2)

    private let queue: DispatchQueue
    private let now: @Sendable () -> ContinuousClock.Instant
    private let v2Encoder: (@Sendable ([WireV2Record]) -> [Data]?)?

    private enum PendingItem {
        case frame(Data)
        case v2Record(WireV2Record)
    }

    // Touched only on `queue`.
    private var sink: (@Sendable ([Data]) -> Void)?
    private var boundConnection: NWConnection?
    // Pre-allocate for typical concurrent batch size. Under solo inference
    // this holds 1 element; under B=4 concurrent it may hold up to 4. The
    // array is drained on every dispatch turn so it never grows large, but
    // reserveCapacity avoids reallocation on the first few enqueues.
    private var pending: [PendingItem] = {
        var a = [PendingItem]()
        a.reserveCapacity(8)
        return a
    }()
    private var pendingBytes = 0
    private var flushScheduled = false
    private var lastFlushCompletedAt: ContinuousClock.Instant?

    init(
        label: String = "dev.darkbloom.coordinator.chunks",
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        v2Encoder: (@Sendable ([WireV2Record]) -> [Data]?)? = nil
    ) {
        // A dedicated, non-QoS-pinned serial queue. Deliberately NOT a target
        // of the cooperative pool — that separation is the whole optimization.
        self.queue = DispatchQueue(label: label)
        self.now = now
        self.v2Encoder = v2Encoder
    }

    // MARK: - Connection lifecycle

    /// Bind the live connection's frame sink for THIS session. Called from
    /// `connectAndRun` after the outbound stream is activated. Routed through
    /// `queue` so it is ordered with respect to any in-flight flush.
    func bind(connection: NWConnection, sink: @escaping @Sendable ([Data]) -> Void) {
        queue.async {
            // An old session's deferred burst may still be queued behind this bind.
            self.pending.removeAll(keepingCapacity: true)
            self.pendingBytes = 0
            self.flushScheduled = false
            self.boundConnection = connection
            self.sink = sink
            self.lastFlushCompletedAt = nil
        }
    }

    /// Unbind on session teardown, but ONLY if `connection` is still the bound
    /// one — a concurrent reconnect may have already bound a newer connection,
    /// and the old session's `defer` must not clobber it. Drops any frames still
    /// pending: the owning inference requests are cancelled on disconnect
    /// (`cancelAllInflight`), so a queued chunk has nowhere valid to go.
    func unbind(ifCurrent connection: NWConnection) {
        queue.async {
            guard self.boundConnection === connection else { return }
            self.boundConnection = nil
            self.sink = nil
            self.pending.removeAll(keepingCapacity: true)
            self.pendingBytes = 0
            self.lastFlushCompletedAt = nil
        }
    }

    // MARK: - Hot path

    /// Enqueue one pre-encoded text frame for direct delivery.
    ///
    /// - First content chunk / idle wire (`lastFlushCompletedAt == nil`, idle
    ///   for at least ``burstCoalesceWindow``, or `flushImmediately == true`):
    ///   flushes immediately on this serial-queue turn with zero extra
    ///   `queue.async` scheduling hop.
    /// - Subsequent decode chunks arriving during a burst (within
    ///   ``burstCoalesceWindow`` of the previous flush): coalesces across one
    ///   dispatch turn so concurrent frames from the same decode step share
    ///   one batched TCP write, flushing early once ``flushThresholdBytes`` is
    ///   reached.
    func enqueue(_ frame: Data, flushImmediately: Bool = false) {
        queue.async {
            self.enqueueOnQueue(.frame(frame), bytes: frame.count, flushImmediately: flushImmediately)
        }
    }

    /// Enqueue one wire v2 record for direct delivery. Consecutive records in a
    /// flush are grouped into one v2 chunk-batch frame by `v2Encoder`, so a
    /// decode step's chunks share one WebSocket message and one frame MAC.
    func enqueueV2Record(_ record: WireV2Record, flushImmediately: Bool = false) {
        let bytes: Int
        switch record.type {
        case .encryptedChunk:
            bytes = record.requestID.utf8.count + record.ciphertext.count + 8
        case .plaintextChunk:
            bytes = record.requestID.utf8.count + record.data.count + 8
        }
        queue.async {
            self.enqueueOnQueue(.v2Record(record), bytes: bytes, flushImmediately: flushImmediately)
        }
    }

    // MUST run on `queue`.
    private func enqueueOnQueue(_ item: PendingItem, bytes: Int, flushImmediately: Bool) {
        // A deferred flush can run after the next connection binds. Drop
        // disconnected frames here so they cannot enter that session.
        guard sink != nil else { return }
        let wasEmpty = pending.isEmpty
        pending.append(item)
        pendingBytes += bytes
        let idleForImmediateFlush: Bool
        if flushImmediately || pendingBytes >= Self.flushThresholdBytes {
            idleForImmediateFlush = true
        } else if wasEmpty && !flushScheduled {
            if let lastFlush = lastFlushCompletedAt {
                idleForImmediateFlush = (now() - lastFlush) >= Self.burstCoalesceWindow
            } else {
                idleForImmediateFlush = true
            }
        } else {
            idleForImmediateFlush = false
        }

        if idleForImmediateFlush {
            flushPendingOnQueue()
        } else if !flushScheduled {
            // Defer to the next dispatch turn so concurrent enqueues from
            // other requests at the same decode step accumulate and flush
            // together (one batched write).
            flushScheduled = true
            let owner = boundConnection
            queue.async {
                guard self.boundConnection === owner else { return }
                self.flushPendingOnQueue()
            }
        }
    }

    /// Synchronously drain everything pending to the sink. Used as an ORDERING
    /// BARRIER before a terminal control message (`inference_complete` /
    /// `inference_error`) is routed through the slower AsyncStream path: the
    /// coordinator drops any chunk that arrives after `inference_complete`
    /// (it `RemovePending`s on complete), so a terminal must never overtake a
    /// chunk on the wire. `queue.sync` guarantees every chunk enqueued before
    /// this call (FIFO on the serial queue) is handed to the sink first.
    ///
    /// Safe from any non-queue thread (the inference task / actor executor); it
    /// is never called from within `queue`, so there is no sync-deadlock.
    func flush() {
        queue.sync { self.flushPendingOnQueue() }
    }

    // MUST run on `queue`.
    private func flushPendingOnQueue() {
        flushScheduled = false
        guard !pending.isEmpty else { return }
        guard let sink else {
            // No live session (reconnect window). Drop — see `unbind`.
            pending.removeAll(keepingCapacity: true)
            pendingBytes = 0
            return
        }
        var frames: [Data] = []
        var records: [WireV2Record] = []
        func flushRecords() {
            guard !records.isEmpty else { return }
            if let encoded = v2Encoder?(records) {
                frames.append(contentsOf: encoded)
            }
            records.removeAll(keepingCapacity: true)
        }
        for item in pending {
            switch item {
            case .frame(let data):
                flushRecords()
                frames.append(data)
            case .v2Record(let record):
                records.append(record)
            }
        }
        flushRecords()
        pending.removeAll(keepingCapacity: true)
        pendingBytes = 0
        if !frames.isEmpty {
            sink(frames)
            lastFlushCompletedAt = now()
        }
    }

    // MARK: - Test seam

    /// Install a recording sink without a real connection. Test-only: lets the
    /// throughput/coalescing tests drive the REAL queue + coalescing logic
    /// while observing flushes deterministically. Not used in production.
    func installSinkForTesting(_ sink: @escaping @Sendable ([Data]) -> Void) {
        queue.async { self.sink = sink }
    }
}
