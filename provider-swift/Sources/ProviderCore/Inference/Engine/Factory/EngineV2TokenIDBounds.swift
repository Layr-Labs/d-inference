// Copyright © 2026 Eigen Labs.
//
// Load-time token id bounds. Every id the tokenizer can emit, every token id the
// model's config files name and every id the sampler can draw indexes the
// model's token tables directly, so all must be below the smallest of those
// tables. Manifest hashes prove which bytes were installed, not that the
// tokenizer, the config and the weights agree; this check does. It runs at
// every engine construction, for fresh and cached revisions alike.

import CoreFoundation
import Foundation
import Hub
import MLXLMCommon
import MLXNN

/// A tokenizer that states the ids its model's files assign, read from the same
/// parsed files it was built from (`LocalTokenizerLoader`).
protocol EngineV2AssignedTokenIDs {
    /// Every id the tokenizer and the model's config files assign (`.success(nil)`:
    /// none), or why they cannot be read; nil when this tokenizer wraps one that
    /// states nothing.
    var assignedTokenIDs: Result<ClosedRange<Int>?, EngineV2TokenIDBounds.Refusal>? { get }
}

enum EngineV2TokenIDBounds {
    /// Why a loaded model cannot be served with its tokenizer.
    enum Refusal: Error, Equatable, CustomStringConvertible {
        /// The model has no recognisable token table to bound ids by, or an empty one.
        case noTokenTable
        /// A tokenizer file is malformed or assigns a non-integer id.
        case unreadableTokenizer(String)
        /// A config file is not JSON, or names a token id that is not null, a
        /// non-negative `Int32` integer or an array of them.
        case invalidConfigTokenID(String)
        case negativeTokenID
        case tokenIDBeyondTable(largest: Int, rows: Int)
        case logitsWidth(width: Int, rows: Int)

        var description: String {
            switch self {
            case .noTokenTable:
                "the model has no token embedding table to bound token ids by"
            case .unreadableTokenizer(let reason):
                "the tokenizer's token ids cannot be read: \(reason)"
            case .invalidConfigTokenID(let reason):
                "the config files' token ids cannot be read: \(reason)"
            case .negativeTokenID:
                "the tokenizer assigns a negative token id"
            case .tokenIDBeyondTable(_, let rows):
                // The id itself is left out, as every refusal leaves ids out.
                "the tokenizer or config files assign a token id outside the model's \(rows) embedding rows"
            case .logitsWidth(let width, let rows):
                "the model's \(width) logits columns do not fit its \(rows) embedding rows"
            }
        }
    }

    /// Validates `model` against the ids `tokenizer` states and returns the row
    /// count every prompt id must stay below. A tokenizer that states none (a
    /// test double) leaves only the tables and logits width to check.
    static func validateLoadedModel(_ model: Module, tokenizer: (any MLXLMCommon.Tokenizer)?) throws -> Int {
        let assigned = try (tokenizer as? any EngineV2AssignedTokenIDs)?.assignedTokenIDs?.get()
        return try validate(tokenizerIDs: assigned ?? nil, tables: CBv2TokenTables.of(model))
    }

    /// The row count ids must stay below, once the assigned id range and the
    /// logits width are known to fit inside it.
    static func validate(tokenizerIDs: ClosedRange<Int>?, tables: CBv2TokenTables?) throws(Refusal) -> Int {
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

    /// Every id the tokenizer and `configFiles` (name and bytes) assign.
    static func assignedTokenIDs(
        tokenizerConfig: Config, tokenizerData: Config, configFiles: [(name: String, data: Data)]
    ) -> Result<ClosedRange<Int>?, Refusal> {
        Result { () throws(Refusal) -> ClosedRange<Int>? in
            var ids = IDRange()
            ids.include(try tokenizerIDs(tokenizerConfig: tokenizerConfig, tokenizerData: tokenizerData))
            for file in configFiles { ids.include(try configTokenIDs(file.data, file: file.name)) }
            return ids.range
        }
    }

    /// Every id the tokenizer's parsed files assign, read with the lookups
    /// swift-transformers builds the tokenizer with (`Config` resolves a camelCase
    /// key before its snake_case spelling): the model vocabulary, a unigram
    /// `unkId`, `addedTokens`, and the `addedTokensDecoder` keys. Nil for none.
    static func tokenizerIDs(tokenizerConfig: Config, tokenizerData: Config) throws(Refusal) -> ClosedRange<Int>? {
        var ids = IDRange()
        let model = tokenizerData["model"]
        if let vocab = model["vocab"].dictionary() {
            for value in vocab.values { ids.include(try tokenizerID(value)) }
        } else if let pieces = model["vocab"].array() {
            // Unigram vocabularies list pieces in id order.
            if !pieces.isEmpty { ids.include(0 ... pieces.count - 1) }
            if let unknown = model["unkId"].integer() { ids.include(unknown) }
        } else if !model["vocab"].isNull() {
            throw Refusal.unreadableTokenizer("tokenizer.json has an unrecognised vocabulary")
        }
        for token in tokenizerData["addedTokens"].array(or: []) {
            ids.include(try tokenizerID(token["id"]))
        }
        for key in tokenizerConfig["addedTokensDecoder"].dictionary(or: [:]).keys {
            guard let id = Int(key.string) else {
                throw Refusal.unreadableTokenizer("an added_tokens_decoder key is not an integer")
            }
            ids.include(id)
        }
        return ids.range
    }

    /// The ids a unigram tokenizer can turn back into text: its pieces, which
    /// swift-transformers indexes without a check. Nil for a vocabulary it looks
    /// ids up in, which returns nothing for an id it does not hold.
    static func unigramPieceIDs(tokenizerData: Config) throws(Refusal) -> Range<Int>? {
        guard let pieces = tokenizerData["model"]["vocab"].array() else { return nil }
        // Construction indexes the unknown piece too.
        if let unknown = tokenizerData["model"]["unkId"].integer(), !(0 ..< pieces.count).contains(unknown) {
            throw Refusal.unreadableTokenizer("the unknown piece is outside the vocabulary")
        }
        return 0 ..< pieces.count
    }

    /// The token ids a config file names, read as the catalog's registration
    /// check reads them: every key ending `token_id`, `token_ids` or
    /// `token_index`, in any object or array element, holds null, a
    /// non-negative `Int32` integer or an array of them. Nil for none.
    static func configTokenIDs(_ data: Data, file: String) throws(Refusal) -> ClosedRange<Int>? {
        guard let root = try? JSONSerialization.jsonObject(with: data) else {
            throw Refusal.invalidConfigTokenID("\(file) is not JSON")
        }
        var ids = IDRange()
        func walk(_ value: Any, path: String, depth: Int) throws(Refusal) {
            guard depth <= maximumConfigDepth else {
                throw Refusal.invalidConfigTokenID("\(file) nests deeper than \(maximumConfigDepth) levels")
            }
            if let object = value as? [String: Any] {
                for (key, member) in object {
                    let location = path.isEmpty ? key : "\(path).\(key)"
                    if tokenIDKeySuffixes.contains(where: key.hasSuffix) {
                        guard !(member is NSNull) else { continue }
                        let values = (member as? [Any]) ?? [member]
                        for value in values {
                            guard let id = configTokenID(value) else {
                                throw Refusal.invalidConfigTokenID(
                                    "\(file) \(location) is not a non-negative Int32 integer")
                            }
                            ids.include(id)
                        }
                    } else {
                        try walk(member, path: location, depth: depth + 1)
                    }
                }
            } else if let array = value as? [Any] {
                for element in array { try walk(element, path: path, depth: depth + 1) }
            }
        }
        try walk(root, path: "", depth: 0)
        return ids.range
    }

    private static let tokenIDKeySuffixes = ["token_id", "token_ids", "token_index"]
    private static let maximumConfigDepth = 128

    /// A JSON integer in `0...Int32.max`; booleans, fractions and `1.0` are not.
    private static func configTokenID(_ value: Any) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
            !CFNumberIsFloatType(number), (0 ... Int64(Int32.max)).contains(number.int64Value)
        else { return nil }
        return Int(number.int64Value)
    }

    private static func tokenizerID(_ value: Config) throws(Refusal) -> Int {
        guard let id = value.integer() else { throw Refusal.unreadableTokenizer("a token id is not an integer") }
        return id
    }

    private struct IDRange {
        var range: ClosedRange<Int>?

        mutating func include(_ id: Int) { include(id ... id) }

        mutating func include(_ other: ClosedRange<Int>?) {
            guard let other else { return }
            range = range.map { min($0.lowerBound, other.lowerBound) ... max($0.upperBound, other.upperBound) } ?? other
        }
    }
}
