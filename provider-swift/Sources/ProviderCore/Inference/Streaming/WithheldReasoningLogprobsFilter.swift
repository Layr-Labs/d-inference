// Copyright © 2026 Eigen Labs.

/// Relay logprobs for a request whose reasoning is withheld (exact Flint, or
/// GLM-5.3-Flash with `reasoning.exclude`). Logprobs cover every sampled token
/// and the relay attaches pending entries to the next content frame, so without
/// this filter the hidden thought would reach the client as entry tokens. Both
/// reason only in one initial `<think>…</think>` span, and the first close ends
/// it (``FlintNativeProtocolBoundary``). Flint opens the span itself; GLM's
/// prompt opens it when thinking is on, so its first entry is already
/// reasoning. Entries are matched on their bytes, so a marker assembled from
/// ordinary tokens is recognized too. Every entry of the span is dropped,
/// including the ones that open or complete a marker. As the native channel
/// splitter reads the text (`NativeChannelSplitter`), framing whitespace
/// before the span is released and keeps the span possible; any other first
/// text that does not spell `<think>` is the answer, whose later `<think>` is
/// its text.
struct WithheldReasoningLogprobsFilter: Sendable {
    private static let open = Array("<think>".utf8)
    private static let close = Array("</think>".utf8)

    private enum Phase: Sendable { case undecided, thought, visible }
    private var phase: Phase
    /// Entries that may still spell the opening marker.
    private var held: [SSETokenLogprob] = []
    /// Undecided prefix, or the bounded thought tail searched for the close.
    private var tail: [UInt8] = []

    init(startsInThought: Bool = false) {
        phase = startsInThought ? .thought : .undecided
    }

    /// The entries the client may receive. Entries still undecided at the end
    /// of a stream are never released.
    mutating func visible(_ entries: [SSETokenLogprob]) -> [SSETokenLogprob] {
        var out: [SSETokenLogprob] = []
        for entry in entries {
            switch phase {
            case .visible:
                out.append(entry)
            case .undecided:
                var bytes = Self.bytes(entry)[...]
                if tail.isEmpty {
                    // Framing whitespace before anything else is the answer's and
                    // decides nothing (a separator before the thought). Nothing is
                    // held while the tail is empty.
                    bytes = bytes.drop(while: Self.isFraming)
                    if bytes.isEmpty {
                        out.append(entry)
                        continue
                    }
                }
                held.append(entry)
                tail += bytes
                if tail.starts(with: Self.open) {
                    held = []
                    tail.removeFirst(Self.open.count)
                    phase = .thought
                    closeIfComplete()
                } else if !Self.open.starts(with: tail) {
                    out += held
                    held = []
                    tail = []
                    phase = .visible
                }
            case .thought:
                tail += Self.bytes(entry)
                closeIfComplete()
            }
        }
        return out
    }

    private mutating func closeIfComplete() {
        let width = Self.close.count
        if tail.count >= width,
           (0...(tail.count - width)).contains(where: { tail[$0..<($0 + width)].elementsEqual(Self.close) }) {
            tail = []
            phase = .visible
        } else if tail.count >= width {
            tail.removeFirst(tail.count - (width - 1))
        }
    }

    /// `ToolChoiceEnforcementPolicy.isFramingWhitespace`'s bytes.
    private static func isFraming(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private static func bytes(_ entry: SSETokenLogprob) -> [UInt8] {
        entry.bytes.map { $0.map { UInt8(truncatingIfNeeded: $0) } } ?? Array(entry.token.utf8)
    }
}
