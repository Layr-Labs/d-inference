// Copyright © 2026 Eigen Labs.

import Foundation

/// Free text in a Gemma 4 tool call's string arguments, as the call grammar
/// writes it (`GemmaByteNFABuilder.utf8StringContent`).
///
/// Off, a free string may hold printable ASCII except `<`, and any other
/// valid UTF-8 scalar: no tab, no line break and no `<`, so a grammar-held
/// call (the same-Mac grammar retry, a forced call, the `auto` call grammar)
/// cannot write multi-line text, tabbed code or HTML, though the caller's
/// schema allows them. On, a free string may also hold tab, line feed and
/// carriage return, and `<` wherever it does not spell one of the Gemma
/// parser's structural markers or any Gemma 4 added token (`refusedSpellings`):
/// a string can never close early, open call structure or spell framing
/// from inside its text. A special token itself is never written under the
/// grammar, inside a string or not, except the quote that closes a string and
/// the call tags outside one (`GemmaTokenVocabulary`). Every other
/// control byte (0x00-0x08, 0x0B, 0x0C, 0x0E-0x1F) and DEL stay refused, so
/// a value holding one stays unwritable under the grammar. The grammar still
/// only narrows what the model writes; nothing is filled in.
///
/// `DARKBLOOM_GEMMA_GRAMMAR_TEXT`: on unless `0`, `off`, `false` or `no`
/// (trimmed, any letter case) since 0.11.0 (TC): the `auto` call grammar is on
/// by default (`GemmaAutoToolGrammar`), and without this a grammar-held call
/// could not write a multi-line string (a file edit, an email body). Read once
/// per process; tests set `override`.
enum GemmaGrammarText {
    static let environmentKey = "DARKBLOOM_GEMMA_GRAMMAR_TEXT"
    static let enabledInProcess = !ToolOutputLeniencySwitch.isOff(ProcessInfo.processInfo.environment[environmentKey])
    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?
    static var enabled: Bool { override ?? enabledInProcess }

    /// The markers Gemma 4's parsers read as call structure: the string quote,
    /// the older escape quote, the two tool-call tags and the two older
    /// function-call tags. A free string may contain none of them, the same
    /// list a string enum value may not contain (`gemmaString`).
    static let structuralMarkers = [
        "<|\"|>", "<escape>", "<|tool_call>", "<tool_call|>",
        "<start_function_call>", "<end_function_call>",
    ]

    /// What a free string may not spell with the switch on: the structural
    /// markers, every Gemma 4 added token's spelling (`GemmaAnswerPieces
    /// .controlSpellings`: the thought channel, turns, end of text and the
    /// rest, which the stream's parsers read as framing), and the older
    /// `<end_of_turn>`. Each starts with `<` and holds no other `<`, and none
    /// is a prefix of another (`wideUTF8StringContent` relies on both).
    static let refusedSpellings: [String] = Array(
        Set(structuralMarkers + GemmaAnswerPieces.controlSpellings + ["<end_of_turn>"])
    ).sorted()
}
