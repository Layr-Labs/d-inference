// Copyright © 2026 Eigen Labs.

import Foundation

/// The call grammar read over the text a response generated, apart from the
/// sampler that enforced it.
///
/// The parser reads calls from text the sampler never saw as such: a marker
/// joined where channel framing was removed (`<tool_</think>call>`), a frame
/// written after the grammar released (`QwenStrictToolConstraint.releasedState`),
/// a token outside its vocabulary. The replay names the calls the grammar did
/// hold, each byte for byte, so a caller can require one before it trusts a
/// frame. It interns no state, so it never releases.
struct QwenStrictToolReplay: Sendable {
    private let schema: QwenStrictToolSchema
    private let markers: QwenStrictToolMarkers
    private var boundary: QwenStrictToolBoundary

    /// The text so far is one the grammar admits. Once false, it stays false.
    private(set) var agrees = true
    /// Calls whose declared name is complete, the open one included.
    private(set) var openedCalls = 0
    /// The name of the last of them.
    private(set) var lastName: [UInt8] = []

    init(schema: QwenStrictToolSchema, markers: QwenStrictToolMarkers, boundary: QwenStrictToolBoundary) {
        self.schema = schema
        self.markers = markers
        self.boundary = boundary
    }

    /// A call's name is complete and its frame is not.
    var hasOpenCall: Bool { agrees && boundary.tool >= 0 }

    /// The last call wrote its `</function>`: nothing of its arguments is
    /// missing, though the frame's own close may be.
    var lastCallIsWhole: Bool {
        guard agrees, openedCalls > 0 else { return false }
        guard boundary.tool >= 0 else { return true }
        if case .fixed(.callClose, let written) = boundary.step {
            return Int(written) >= QwenStrictToolBoundary.functionClose.count
        }
        return false
    }

    /// Reads `text` up to the end of the first `<tool_call>` or of the first
    /// call that closes in it, or all of it, and removes what it read. The
    /// parser then reads each piece before the next: a name it completes in a
    /// piece is never one from before the grammar's own opening marker.
    mutating func read(_ text: inout Substring) -> String {
        guard agrees else {
            defer { text = "" }
            return String(text)
        }
        let bytes = text.utf8
        var index = bytes.startIndex
        while index != bytes.endIndex {
            let wasOpen = boundary.tool >= 0, wasOpening = boundary.isOpening
            let byte = bytes[index]
            index = bytes.index(after: index)
            guard boundary.consume(byte, schema: schema, markers: markers) else {
                agrees = false
                break
            }
            if !wasOpen, boundary.tool >= 0 {
                openedCalls += 1
                lastName = schema.tools[Int(boundary.tool)].name
            }
            if (!wasOpening && boundary.isOpening) || (wasOpen && boundary.tool < 0) {
                let read = String(text[..<index])
                text = text[index...]
                return read
            }
        }
        defer { text = "" }
        return String(text)
    }
}
