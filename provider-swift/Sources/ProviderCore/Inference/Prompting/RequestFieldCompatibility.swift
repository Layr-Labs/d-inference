// Copyright © 2026 Eigen Labs.

import Foundation

/// `DARKBLOOM_SEED_ANY_INTEGER` (TESTAUDIT PM-1): OpenAI's `seed` is any
/// integer, and the strict request type reads it as `UInt64`, so a negative
/// seed (`-1` is a common spelling of "random") failed the whole request with
/// a 400. A negative seed that fits `Int64` is now read as its two's-complement
/// bit pattern (`UInt64(bitPattern:)`): the same seed still gives the same
/// output, and no request is refused over its seed's sign. A seed outside
/// `Int64` and `UInt64`, or one that is not an integer, is still a 400.
///
/// Read where a body's seed is read: the repair retry the coordinator path and
/// both local APIs share (`InboundChatNormalization.normalize`) and the
/// coordinator body's sampling extension (`InboundChatExtensions`). Off (`0`,
/// `false`, `no`, `off`): a negative seed is a 400, as before. On by default;
/// read once per process; the LaunchAgent forwards it.
enum SeedAnyInteger {
    static let environmentKey = "DARKBLOOM_SEED_ANY_INTEGER"
    static let enabledInProcess = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var enabled: Bool { override ?? enabledInProcess }

    /// A JSON `seed` as the sampler reads it: a `UInt64` as it is; with the
    /// switch on, a negative `Int64` as its bit pattern. Anything else throws.
    struct Value: Decodable, Equatable {
        let seed: UInt64

        init(from decoder: any Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(UInt64.self) {
                seed = value
                return
            }
            let signed = try container.decode(Int64.self)
            guard SeedAnyInteger.enabled else {
                throw DecodingError.dataCorruptedError(
                    in: container, debugDescription: "seed \(signed) is negative")
            }
            seed = UInt64(bitPattern: signed)
        }
    }

    /// The bit pattern the strict decoder should read in place of `data`'s
    /// `seed`, when the switch is on and that seed is a negative integer that
    /// fits `Int64`; nil otherwise (no seed, a `UInt64` seed, or a value the
    /// strict decoder must keep refusing).
    static func repairedSeed(in data: Data) -> UInt64? {
        struct Probe: Decodable { let seed: Int64? }
        guard enabled, let seed = (try? JSONDecoder().decode(Probe.self, from: data))?.seed, seed < 0
        else { return nil }
        return UInt64(bitPattern: seed)
    }
}

/// `DARKBLOOM_MAX_COMPLETION_TOKENS` (TESTAUDIT PM-2): `max_completion_tokens`,
/// OpenAI's newer spelling of the output limit, is honored on every chat body:
/// alone it is the limit, and with `max_tokens` the smaller of the two is.
/// Before, the coordinator path read it only for blind bodies (a body carrying
/// only it was served with the default output budget), and the local chat API
/// read it only without `max_tokens`. The request's `max_tokens` becomes the
/// effective limit at decode (`AliasedChatRequest`), so the engine's limit,
/// `usage` and a `length` finish all follow it. A value that is not a positive
/// integer is ignored, as before. Off (`0`, `false`, `no`, `off`): each path's
/// earlier reading. On by default; read once per process; the LaunchAgent
/// forwards it.
enum MaxCompletionTokens {
    static let environmentKey = "DARKBLOOM_MAX_COMPLETION_TOKENS"
    static let enabledInProcess = isEnabled(ProcessInfo.processInfo.environment)

    static func isEnabled(_ environment: [String: String]) -> Bool {
        let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !["0", "false", "no", "off"].contains(raw ?? "")
    }

    /// Tests only (nil: the process's setting).
    @TaskLocal static var override: Bool?

    static var enabled: Bool { override ?? enabledInProcess }

    /// The body's `max_completion_tokens`, when it is an integer.
    struct Probe: Decodable { let max_completion_tokens: Int? }

    /// The output limit of a body with `maxTokens` and `maxCompletionTokens`:
    /// `max_completion_tokens` when it is the only one, the smaller when both
    /// are set, `max_tokens` when `max_completion_tokens` is absent or not
    /// positive.
    static func effectiveLimit(maxTokens: Int?, maxCompletionTokens: Int?) -> Int? {
        guard let completion = maxCompletionTokens, completion > 0 else { return maxTokens }
        guard let maxTokens else { return completion }
        return min(maxTokens, completion)
    }
}
