// Copyright © 2026 Eigen Labs.

import Foundation

/// One row's loop guard. The detector watches the row's generated tokens; the
/// guard is off for the rest of the row once its text shows a tool-call frame,
/// so a call's arguments (a file of repeated lines, say) are never cut.
///
/// With `exitThinking`, the guard also follows the row's reasoning channel and
/// keeps every token the row produces: a loop it finds inside the thought asks
/// the scheduler to end the thought and continue the answer
/// (`LoopExitThinkingContinuation`) instead of ending the row as `length`.
///
/// With `thoughtBudget` (Inkling 2's `InklingThoughtBudget`), the guard also
/// counts the row's tokens inside its thought and, at the budget, ends the
/// thought the same way. `loopExits` says whether a LOOP may take the exit
/// (the loop exit's own list); the budget takes it either way. Without a
/// budget, the guard behaves exactly as before.
public struct GenerationLoopGuard: Sendable {
    /// The served model's `model_type`, for the log line and the metric.
    let modelType: String
    private var detector: GenerationLoopDetector
    private let toolCallMarkers: [String]
    /// Bytes of which every marker holds at least one (`<`, `=`), or none when
    /// some marker holds neither: text without them can't contain a marker, so
    /// the search is skipped.
    private let markerBytes: [UInt8]
    private let carryLength: Int
    /// The end of the previous delta's text, so a marker split across deltas is seen.
    private var carry = ""
    /// Set by a tool-call frame, or once the guard fired: it never fires again.
    private(set) var disarmed = false
    /// The way out of a repeating thought, when this request may take it
    /// (`GenerationLoopExitThinkingPolicy`); nil keeps every stop a `length`.
    let exitThinking: GenerationLoopExitThinking?
    /// Whether the row is inside its reasoning channel (followed with `exitThinking` only).
    private(set) var insideThinking: Bool
    /// The end of the previous delta's text for the channel markers.
    private var channelCarry = ""
    /// Markers searched and carried by scalar (`ProviderScalarMarkers`): a
    /// mark next to `<think>`, `</think>` or a call marker does not hide it.
    private let byScalar = ProviderScalarMarkers.isEnabled
    /// Set when the guard's stop ended the thought rather than the answer.
    private(set) var endsThought = false
    /// A tool-call frame turned the guard off: there is no thought to end.
    private var sawToolCall = false
    /// Whether the detector watches for loops (false when only a thought
    /// budget asked for this guard).
    let detectsLoops: Bool
    /// Whether a loop inside the thought may take `exitThinking` (the loop
    /// exit's own list); false keeps a loop's stop a `length`.
    let loopExits: Bool
    /// The most tokens the row may spend inside its thought (with `exitThinking` only).
    let thoughtBudget: Int?
    /// Tokens the row has produced inside its thought so far.
    private(set) var thoughtTokens = 0
    /// The thought's close token was seen: its text may still be held back by
    /// the detokenizer, so the count stops here rather than at the text.
    private var thoughtClosed = false
    /// What the output showed before any thought opened, for a family whose
    /// thought opens only before answer text (`exitThinking.opensOnlyBeforeAnswer`);
    /// nil once the prompt or the output opened one, and for other families.
    private var beforeThought: BeforeThought?

    private enum BeforeThought: Sendable {
        /// Framing whitespace at most, then `pending`, a possible start of the open marker.
        case framing(pending: String)
        /// Answer text: an open marker in it makes every marker text.
        case answer(carry: String)
        /// The answer wrote the open marker: no marker is followed.
        case markersAreText
    }

    init(modelType: String, toolCallMarkers: [String],
         thresholds: GenerationLoopDetector.Thresholds = .init(),
         exitThinking: GenerationLoopExitThinking? = nil,
         detectsLoops: Bool = true, loopExits: Bool = true, thoughtBudget: Int? = nil) {
        self.detectsLoops = detectsLoops
        self.loopExits = loopExits
        self.thoughtBudget = exitThinking == nil ? nil : thoughtBudget
        self.modelType = modelType
        self.detector = GenerationLoopDetector(thresholds: thresholds)
        self.toolCallMarkers = toolCallMarkers.filter { !$0.isEmpty }
        let probe: [UInt8] = [UInt8(ascii: "<"), UInt8(ascii: "=")]
        self.markerBytes = self.toolCallMarkers.allSatisfy { marker in
            marker.utf8.contains { probe.contains($0) }
        } ? probe : []
        self.carryLength = max(0, (self.toolCallMarkers.map(\.count).max() ?? 1) - 1)
        self.exitThinking = exitThinking
        self.insideThinking = exitThinking?.startsInside ?? false
        if let exitThinking, exitThinking.opensOnlyBeforeAnswer, !exitThinking.startsInside {
            beforeThought = .framing(pending: "")
        }
    }

    /// A fresh guard for the same request without the exit (or a budget): the
    /// continuation's, so a loop in the answer still ends as `length`. A guard
    /// that detects no loops (a thought budget's alone) stays one that doesn't.
    func withoutExit() -> GenerationLoopGuard {
        GenerationLoopGuard(modelType: modelType, toolCallMarkers: toolCallMarkers,
                            thresholds: detector.thresholds, detectsLoops: detectsLoops)
    }

    /// One delta of the row: its text and the tokens behind it. Returns the
    /// detection that should stop the row, at most once.
    mutating func observe(text: String, tokens: [Int]) -> GenerationLoopDetector.Detection? {
        // The continuation resumes after every token the row produced, the
        // in-flight ones after a stop included, so they are all kept.
        if let exitThinking, !sawToolCall {
            exitThinking.record.append(tokens)
        }
        guard !disarmed else {
            // After a stop that ended the thought, the in-flight text still
            // says whether the row closed it itself.
            if endsThought, let exitThinking, !text.isEmpty {
                followChannel(text, markers: exitThinking)
                if !insideThinking { exitThinking.record.noteClosedAfterStop() }
            }
            return nil
        }
        if !toolCallMarkers.isEmpty, !text.isEmpty {
            let scanned = carry + text
            let bytes = markerBytes
            if bytes.isEmpty || scanned.utf8.contains(where: { bytes.contains($0) }),
               toolCallMarkers.contains(where: {
                   byScalar ? scanned.range(of: $0, options: .literal) != nil : scanned.contains($0)
               }) {
                disarmed = true
                sawToolCall = true
                return nil
            }
            carry = byScalar ? ProviderScalarMarkers.last(scanned, scalars: carryLength)
                : String(scanned.suffix(carryLength))
        }
        if let exitThinking, !text.isEmpty {
            let wasInside = insideThinking
            followChannel(text, markers: exitThinking)
            // The budget covers the row's first thought: once that closes (by
            // its text here, or by its token below), the count stops.
            if thoughtBudget != nil, wasInside, !insideThinking { thoughtClosed = true }
        }
        if let budget = thoughtBudget, let exitThinking, insideThinking, !thoughtClosed {
            // A close token means the thought has ended (its text may come a
            // delta later), so there is nothing to cut and the count stops.
            if tokens.contains(exitThinking.closeToken) {
                thoughtClosed = true
            } else {
                thoughtTokens += tokens.count
                if thoughtTokens >= budget {
                    disarmed = true
                    endsThought = true
                    let detection = GenerationLoopDetector.Detection(
                        period: 0, span: 0, generatedTokens: detector.generatedTokens + tokens.count,
                        thoughtBudget: budget)
                    exitThinking.record.requestExit(detection)
                    return detection
                }
            }
        }
        // The detector always counts (the budget's stop reports the row's
        // tokens from it); only a guard that detects loops acts on it.
        let found = detector.append(tokens)
        guard detectsLoops, let detection = found else { return nil }
        disarmed = true
        // A close token in this delta whose text the detokenizer still holds
        // back: the thought has ended, so the stop stays a `length`.
        if loopExits, let exitThinking, insideThinking, !tokens.contains(exitThinking.closeToken) {
            endsThought = true
            exitThinking.record.requestExit(detection)
        }
        return detection
    }

    /// The last channel marker seen decides whether the row is inside its
    /// thought. A marker split across deltas is seen through `channelCarry`,
    /// one character shorter than the longest marker. A shorter marker (Qwen's
    /// `<think>`) can be seen again from the carry alone; it was already the
    /// last marker then, so the state does not change.
    private mutating func followChannel(_ text: String, markers: GenerationLoopExitThinking) {
        if let before = beforeThought {
            followBeforeThought(text, before: before, markers: markers)
            return
        }
        let scanned = channelCarry + text
        if scanned.utf8.contains(UInt8(ascii: "<")) {
            let options: String.CompareOptions = byScalar ? [.backwards, .literal] : .backwards
            let opened = scanned.range(of: markers.openMarker, options: options)
            let closed = scanned.range(of: markers.closeMarker, options: options)
            switch (opened, closed) {
            case (nil, nil): break
            case (.some, nil): insideThinking = true
            case (nil, .some): insideThinking = false
            case (.some(let open), .some(let close)): insideThinking = open.lowerBound > close.lowerBound
            }
        }
        if byScalar {
            let keep = max(markers.openMarker.unicodeScalars.count, markers.closeMarker.unicodeScalars.count) - 1
            channelCarry = ProviderScalarMarkers.last(scanned, scalars: max(0, keep))
            return
        }
        let keep = max(markers.openMarker.count, markers.closeMarker.count) - 1
        channelCarry = String(scanned.suffix(max(0, keep)))
    }

    /// Before any thought opened (`beforeThought`): the open marker after
    /// framing whitespace alone opens the thought, and what follows it is
    /// followed as usual; one after answer text is that text, and so is
    /// every marker after it. A close opens nothing.
    private mutating func followBeforeThought(_ text: String, before: BeforeThought,
                                              markers: GenerationLoopExitThinking) {
        let open = markers.openMarker
        switch before {
        case .markersAreText:
            return
        case .answer(let carry):
            followAnswer(carry + text, open: open)
        case .framing(let pending):
            // A stray close is dropped from the text, as the splitter absorbs
            // it by default (`QwenStrayThinkClose`).
            var read = pending + text
            while true {
                read = String(read.unicodeScalars.drop { Self.framing.contains($0) })
                guard startsWith(read, markers.closeMarker) else { break }
                read = String(read.unicodeScalars.dropFirst(markers.closeMarker.unicodeScalars.count))
            }
            if startsWith(read, open) {
                beforeThought = nil
                insideThinking = true
                channelCarry = ""
                let rest = String(read.unicodeScalars.dropFirst(open.unicodeScalars.count))
                if !rest.isEmpty { followChannel(rest, markers: markers) }
            } else if [open, markers.closeMarker].contains(where: {
                $0.unicodeScalars.starts(with: read.unicodeScalars)
            }) {
                beforeThought = .framing(pending: read)
            } else {
                followAnswer(read, open: open)
            }
        }
    }

    private func startsWith(_ text: String, _ marker: String) -> Bool {
        byScalar ? ProviderScalarMarkers.hasPrefix(text, marker) : text.hasPrefix(marker)
    }

    /// Answer text before any thought, the previous delta's carry included:
    /// an open marker in it makes every marker text; otherwise its end, which
    /// may start one, is carried.
    private mutating func followAnswer(_ scanned: String, open: String) {
        let found = byScalar ? scanned.range(of: open, options: .literal) : scanned.range(of: open)
        guard found == nil else {
            beforeThought = .markersAreText
            return
        }
        beforeThought = .answer(carry: byScalar
            ? ProviderScalarMarkers.last(scanned, scalars: max(0, open.unicodeScalars.count - 1))
            : String(scanned.suffix(max(0, open.count - 1))))
    }

    /// `ToolChoiceEnforcementPolicy.isFramingWhitespace`'s scalars.
    private static let framing: Set<Unicode.Scalar> = [" ", "\t", "\n", "\r"]
}
