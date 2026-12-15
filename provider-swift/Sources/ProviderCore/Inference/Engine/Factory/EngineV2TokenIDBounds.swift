// Copyright © 2026 Eigen Labs.
//
// Load-time token id bounds. Every id the tokenizer can emit and every id the
// sampler can draw indexes the model's token tables directly, so both must be
// below the smallest of those tables. Manifest hashes prove which bytes were
// installed, not that the tokenizer and the weights agree; this check does.
// It runs at every engine construction, for fresh and cached revisions alike.

import Foundation
import MLXLMCommon
import MLXNN

enum EngineV2TokenIDBounds {
    /// Why a loaded model cannot be served with its tokenizer.
    enum Refusal: Error, Equatable, CustomStringConvertible {
        /// The model has no recognisable token table to bound ids by, or an empty one.
        case noTokenTable
        /// `tokenizer.json` is missing, or a tokenizer file is malformed or assigns a non-integer id.
        case unreadableTokenizer(String)
        case negativeTokenID
        case tokenIDBeyondTable(largest: Int, rows: Int)
        case logitsWidth(width: Int, rows: Int)

        var description: String {
            switch self {
            case .noTokenTable:
                "the model has no token embedding table to bound token ids by"
            case .unreadableTokenizer(let reason):
                "the tokenizer's token ids cannot be read: \(reason)"
            case .negativeTokenID:
                "the tokenizer assigns a negative token id"
            case .tokenIDBeyondTable(_, let rows):
                // The id itself is left out, as every refusal leaves ids out.
                "the tokenizer assigns a token id outside the model's \(rows) embedding rows"
            case .logitsWidth(let width, let rows):
                "the model's \(width) logits columns do not fit its \(rows) embedding rows"
            }
        }
    }

    /// Validates `model` against the tokenizer in `modelDirectory` and returns
    /// the row count every prompt id must stay below. Without a directory only
    /// the tables and logits width are checked.
    static func validateLoadedModel(_ model: Module, modelDirectory: URL?) throws -> Int {
        try validate(
            tokenizerIDs: modelDirectory.flatMap(tokenizerIDs(modelDirectory:)),
            tables: CBv2TokenTables.of(model))
    }

    /// The row count ids must stay below, once the tokenizer's id range and
    /// the logits width are known to fit inside it.
    static func validate(tokenizerIDs: ClosedRange<Int>?, tables: CBv2TokenTables?) throws -> Int {
        guard let tables, let rows = tables.rowCount, rows > 0 else { throw Refusal.noTokenTable }
        guard tables.logitsWidth > 0, tables.logitsWidth <= rows else {
            throw Refusal.logitsWidth(width: tables.logitsWidth, rows: rows)
        }
        if let ids = tokenizerIDs {
            guard ids.lowerBound >= 0 else { throw Refusal.negativeTokenID }
            guard ids.upperBound < rows else {
                throw Refusal.tokenIDBeyondTable(largest: ids.upperBound, rows: rows)
            }
        }
        return rows
    }

    /// Every id the tokenizer files assign: the `tokenizer.json` vocabulary
    /// and added tokens, `added_tokens.json`, and `tokenizer_config.json`'s
    /// `added_tokens_decoder`. Nil for a vocabulary with no ids.
    static func tokenizerIDs(modelDirectory: URL) throws -> ClosedRange<Int>? {
        var range: ClosedRange<Int>?
        func include(_ id: Int) {
            range = range.map { min($0.lowerBound, id) ... max($0.upperBound, id) } ?? id ... id
        }
        let tokenizer = try jsonObject(modelDirectory.appendingPathComponent("tokenizer.json"), required: true)
        guard let tokenizer, let model = tokenizer["model"] as? [String: Any] else {
            throw Refusal.unreadableTokenizer("tokenizer.json has no model")
        }
        switch model["vocab"] {
        case let vocab as [String: Any]:
            for value in vocab.values { include(try integerID(value)) }
        case let pieces as [Any]:
            // Unigram vocabularies list pieces in id order.
            if !pieces.isEmpty { include(0); include(pieces.count - 1) }
        case nil:
            break
        default:
            throw Refusal.unreadableTokenizer("tokenizer.json has an unrecognised vocabulary")
        }
        for case let token as [String: Any] in tokenizer["added_tokens"] as? [Any] ?? [] {
            include(try integerID(token["id"] as Any))
        }
        if let added = try jsonObject(modelDirectory.appendingPathComponent("added_tokens.json"), required: false) {
            for value in added.values { include(try integerID(value)) }
        }
        if let config = try jsonObject(modelDirectory.appendingPathComponent("tokenizer_config.json"), required: false),
            let decoder = config["added_tokens_decoder"] as? [String: Any]
        {
            for key in decoder.keys {
                guard let id = Int(key) else {
                    throw Refusal.unreadableTokenizer("an added_tokens_decoder key is not an integer")
                }
                include(id)
            }
        }
        return range
    }

    private static func jsonObject(_ url: URL, required: Bool) throws -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            if required { throw Refusal.unreadableTokenizer("\(url.lastPathComponent) is missing") }
            return nil
        }
        return try autoreleasepool {
            guard let object = try? JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
            else { throw Refusal.unreadableTokenizer("\(url.lastPathComponent) is not a JSON object") }
            return object
        }
    }

    private static func integerID(_ value: Any) throws -> Int {
        // JSONSerialization yields NSNumber; booleans and fractions are not ids.
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            let id = Int(exactly: number.doubleValue)
        else { throw Refusal.unreadableTokenizer("a token id is not an integer") }
        return id
    }
}
