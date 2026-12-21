import Foundation

/// `JSONSerialization.data(withJSONObject:options:)` raises an Objective-C
/// exception, which Swift cannot catch and which ends the process, for a value
/// it cannot write: a number that is not finite, a value of a type JSON does
/// not have, a dictionary key that is not a string, or a top-level fragment
/// without `.fragmentsAllowed`. `try?` does not stop it. Its own parser yields
/// such a value from request bytes: it reads a negative number literal past
/// the range of a double, such as `-1e400`, as negative infinity.
///
/// Every re-encode of JSON the provider parsed with Foundation (request bodies,
/// and frames it rewrites) goes through ``data(withJSONObject:options:)``,
/// which checks the value first and throws ``refusal`` instead.
enum WritableJSON {
    static let refusalMessage = "JSON holds a number outside the range of a 64-bit float or a value JSON cannot hold"

    /// A request body that holds such a value is malformed: its parse is the
    /// only way one gets in (`InferenceRefusalReason(chatDecodeFailure:)`).
    static let refusal = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: refusalMessage))

    /// `JSONSerialization.data(withJSONObject:options:)`, throwing ``refusal``
    /// where Foundation would raise.
    static func data(
        withJSONObject value: Any, options: JSONSerialization.WritingOptions = []
    ) throws -> Data {
        guard isWritable(value, options: options) else { throw refusal }
        return try JSONSerialization.data(withJSONObject: value, options: options)
    }

    /// Whether Foundation's writer takes `value` with `options` without
    /// raising: `JSONSerialization.isValidJSONObject`, which requires an array
    /// or dictionary at the top, of `value` itself or of `[value]` when
    /// fragments are allowed.
    static func isWritable(_ value: Any, options: JSONSerialization.WritingOptions = []) -> Bool {
        JSONSerialization.isValidJSONObject(options.contains(.fragmentsAllowed) ? [value] : value)
    }
}
