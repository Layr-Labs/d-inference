// Copyright © 2026 Eigen Labs.
import CryptoKit
import Foundation
import MLXLMCommon

/// Token IDs of the native Qwen4 encoder's long segments, reused within one
/// prompt-cache scope.
///
/// The native encoder (`Qwen4NativeChatEncoding`) tokenizes every segment of
/// every prompt, so a re-sent conversation pays its whole tokenization again
/// (a 72K-token prompt: about 120 ms) where the template route's
/// `PromptTokenCache` reuses the pieces it has seen. Tokenizing a segment is a
/// pure function of its text and its special-token permission, so a segment
/// seen before in the same scope takes its earlier IDs: the prompt is
/// identical, only faster. Only segments of at least `minimumBytes` UTF-8
/// bytes are kept (message contents, tool schemas, tool results), keyed by
/// scoped SHA-256 digest (no plaintext retained), stored as packed `Int32`
/// token IDs, evicted least-recently-used within `capacityBytes` of source
/// text, and dropped after a sliding TTL (`PromptTokenCachePolicy.ttl()`, 30
/// minutes by default) with a periodic background sweep. Like
/// `PromptTokenCache`, it is used only with a request's prompt-cache scope,
/// entries never cross scopes, and the global `DARKBLOOM_PREFIX_CACHE=0` kill
/// switch disables it. `DARKBLOOM_QWEN4_ENCODER_TOKEN_CACHE=0` (read once per
/// process) turns it off on its own.
final class Qwen4SegmentTokenCache: @unchecked Sendable {
    static let environmentKey = "DARKBLOOM_QWEN4_ENCODER_TOKEN_CACHE"
    static let enabledInProcess = enabled(environment: ProcessInfo.processInfo.environment)
    static let sweepInterval: Duration = PromptPieceTokenStore.sweepInterval

    static func enabled(environment: [String: String]) -> Bool {
        guard PrefixCachePolicy.isGloballyEnabled(environment: environment) else { return false }
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    private struct Entry {
        let ids: [Int32]
        let size: Int
        var generation: Int
        var lastUse: ContinuousClock.Instant
    }

    let minimumBytes: Int
    let capacityBytes: Int
    let ttl: Duration?
    private let now: @Sendable () -> ContinuousClock.Instant
    private let lock = NSLock()
    private var entries: [SHA256Digest: Entry] = [:]
    /// Recency order with each entry's generation: hits append a fresh
    /// generation so LRU eviction keeps hot system prompts and tool schemas
    /// ahead of cold turn outputs, and stale positions are skipped/compacted.
    private var order: [(key: SHA256Digest, generation: Int)] = []
    private var head = 0
    private var generation = 0
    private var storedBytes = 0
    private var sweepTask: Task<Void, Never>?
    private(set) var hits = 0
    private(set) var misses = 0

    init(
        minimumBytes: Int = 256,
        capacityBytes: Int = 16 << 20,
        ttl: Duration? = PromptTokenCachePolicy.ttl(),
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        self.minimumBytes = minimumBytes
        self.capacityBytes = capacityBytes
        self.ttl = ttl
        self.now = now
    }

    deinit { sweepTask?.cancel() }

    /// `encode(text)`, or the IDs this scope's earlier identical segment got.
    func tokens(scope: String, text: String, allowSpecial: Bool, encode: (String) -> [Int]) -> [Int] {
        let size = text.utf8.count
        guard size >= minimumBytes, size <= capacityBytes else { return encode(text) }
        let key = Self.digest(scope: scope, allowSpecial: allowSpecial, text: text)
        let current = now()
        lock.lock()
        if var cached = entries[key] {
            if isLiveLocked(cached, now: current) {
                generation += 1
                cached.generation = generation
                cached.lastUse = current
                entries[key] = cached
                order.append((key, generation))
                compactOrderIfNeededLocked()
                hits += 1
                let ids = cached.ids
                lock.unlock()
                return ids.map(Int.init)
            }
            entries.removeValue(forKey: key)
            storedBytes -= cached.size
        }
        misses += 1
        lock.unlock()
        let ids = encode(text)
        let packed = ids.map { Int32(truncatingIfNeeded: $0) }
        let insertNow = now()
        lock.lock()
        defer { lock.unlock() }
        if let existing = entries[key] {
            if isLiveLocked(existing, now: insertNow) {
                return ids
            }
            entries.removeValue(forKey: key)
            storedBytes -= existing.size
        }
        generation += 1
        entries[key] = Entry(ids: packed, size: size, generation: generation, lastUse: insertNow)
        order.append((key, generation))
        storedBytes += size
        if ttl != nil, sweepTask == nil { sweepTask = makeSweepTask() }
        while storedBytes > capacityBytes, head < order.count {
            let old = order[head]
            head += 1
            if let entry = entries[old.key], entry.generation == old.generation {
                entries.removeValue(forKey: old.key)
                storedBytes -= entry.size
            }
        }
        compactOrderIfNeededLocked()
        return ids
    }

    /// Drops every segment unused for the TTL.
    func removeExpired() {
        lock.withLock {
            let current = now()
            for (key, entry) in entries where !isLiveLocked(entry, now: current) {
                entries.removeValue(forKey: key)
                storedBytes -= entry.size
            }
            if entries.isEmpty {
                order.removeAll(keepingCapacity: false)
                head = 0
                storedBytes = 0
            } else {
                compactOrderIfNeededLocked()
            }
        }
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    /// A segment tokenizer that consults this cache in `scope`.
    func scoped(_ base: some Qwen4SegmentTokenizer, scope: String) -> Scoped {
        Scoped(cache: self, scope: scope, encode: { base.encodeSegment($0, allowSpecial: $1) })
    }

    struct Scoped: Qwen4SegmentTokenizer {
        let cache: Qwen4SegmentTokenCache
        let scope: String
        let encode: (String, Bool) -> [Int]

        func encodeSegment(_ text: String, allowSpecial: Bool) -> [Int] {
            cache.tokens(scope: scope, text: text, allowSpecial: allowSpecial) { encode($0, allowSpecial) }
        }
    }

    /// Caller holds `lock`.
    private func isLiveLocked(_ entry: Entry, now: ContinuousClock.Instant) -> Bool {
        guard let ttl else { return true }
        return entry.lastUse.duration(to: now) < ttl
    }

    /// Caller holds `lock`.
    private func compactOrderIfNeededLocked() {
        if head > 1024, head * 2 > order.count {
            order.removeFirst(head)
            head = 0
        }
        let activeCount = order.count - head
        if activeCount > max(2048, entries.count * 4) {
            var live: [(key: SHA256Digest, generation: Int)] = []
            live.reserveCapacity(entries.count)
            for item in order[head...] where entries[item.key]?.generation == item.generation {
                live.append(item)
            }
            order = live
            head = 0
        }
    }

    /// Runs while the store holds segments, so an idle Mac drops expired entries.
    private func makeSweepTask() -> Task<Void, Never> {
        let interval = min(Self.sweepInterval, ttl ?? Self.sweepInterval)
        return Task.detached { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self else { return }
                self.removeExpired()
                let empty = self.lock.withLock { () -> Bool in
                    guard self.entries.isEmpty else { return false }
                    self.sweepTask = nil
                    return true
                }
                if empty { return }
            }
        }
    }

    private static func digest(scope: String, allowSpecial: Bool, text: String) -> SHA256Digest {
        var hasher = SHA256()
        hasher.update(data: Data("darkbloom.qwen4-segment.v1\u{0}".utf8))
        var flag: UInt8 = allowSpecial ? 1 : 0
        withUnsafeBytes(of: &flag) { hasher.update(bufferPointer: $0) }
        var scopeLength = UInt64(scope.utf8.count).littleEndian
        withUnsafeBytes(of: &scopeLength) { hasher.update(bufferPointer: $0) }
        hasher.update(data: Data(scope.utf8))
        var text = text
        text.withUTF8 { utf8 in
            hasher.update(bufferPointer: UnsafeRawBufferPointer(utf8))
        }
        return hasher.finalize()
    }
}
