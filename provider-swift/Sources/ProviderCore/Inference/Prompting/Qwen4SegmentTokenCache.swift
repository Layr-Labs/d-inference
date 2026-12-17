// Copyright © 2026 Eigen Labs.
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
/// bytes are kept (message contents, tool schemas, tool results), within
/// `capacityBytes` of text, oldest first out. Like `PromptTokenCache`, it is
/// used only with a request's prompt-cache scope, and entries never cross
/// scopes. `DARKBLOOM_QWEN4_ENCODER_TOKEN_CACHE=0` (read once per process)
/// turns it off.
final class Qwen4SegmentTokenCache: @unchecked Sendable {
    static let environmentKey = "DARKBLOOM_QWEN4_ENCODER_TOKEN_CACHE"
    static let enabledInProcess = enabled(environment: ProcessInfo.processInfo.environment)

    static func enabled(environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    struct Key: Hashable {
        let scope: String
        let allowSpecial: Bool
        let text: String
    }

    let minimumBytes: Int
    let capacityBytes: Int
    private let lock = NSLock()
    private var entries: [Key: (ids: [Int], generation: Int)] = [:]
    /// Insertion order with each entry's generation, so a key evicted and
    /// stored again is not evicted by its earlier, stale position.
    private var order: [(key: Key, generation: Int)] = []
    private var head = 0
    private var generation = 0
    private var storedBytes = 0
    private(set) var hits = 0
    private(set) var misses = 0

    init(minimumBytes: Int = 256, capacityBytes: Int = 16 << 20) {
        self.minimumBytes = minimumBytes
        self.capacityBytes = capacityBytes
    }

    /// `encode(text)`, or the IDs this scope's earlier identical segment got.
    func tokens(scope: String, text: String, allowSpecial: Bool, encode: (String) -> [Int]) -> [Int] {
        let size = text.utf8.count
        guard size >= minimumBytes, size <= capacityBytes else { return encode(text) }
        let key = Key(scope: scope, allowSpecial: allowSpecial, text: text)
        lock.lock()
        if let cached = entries[key] {
            hits += 1
            lock.unlock()
            return cached.ids
        }
        misses += 1
        lock.unlock()
        let ids = encode(text)
        lock.lock()
        defer { lock.unlock() }
        if entries[key] == nil {
            generation += 1
            entries[key] = (ids, generation)
            order.append((key, generation))
            storedBytes += size
            while storedBytes > capacityBytes, head < order.count {
                let old = order[head]
                head += 1
                if entries[old.key]?.generation == old.generation {
                    entries.removeValue(forKey: old.key)
                    storedBytes -= old.key.text.utf8.count
                }
            }
            if head > 1024, head * 2 > order.count {
                order.removeFirst(head)
                head = 0
            }
        }
        return ids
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
}
