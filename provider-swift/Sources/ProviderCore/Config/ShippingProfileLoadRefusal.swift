import Foundation

/// A load this process refuses because it applied a shipping profile at start for another model
/// (`SDKFeatureDefaults.shippingProfileRefusal`). Transient for routing: another Mac, or a new start naming the
/// model, serves it.
struct ShippingProfileLoadRefusal: LocalizedError, CustomStringConvertible, Equatable {
    /// The closed code every machine-readable surface reports for this refusal: the `error` of
    /// `model_autopilot_status` and `load_model_status`, and the local API's 503 `code`.
    static let code = "model_load_refused_profile"

    /// Why, naming the profile's process-wide keys and never their values: the serve log's line,
    /// the last model-load error and the local API's message.
    let reason: String

    /// The code, never the reason: a status reports an error's description, and the coordinator keeps only
    /// a code it knows.
    var errorDescription: String? { Self.code }

    var description: String { reason }
}
