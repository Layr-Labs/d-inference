// Copyright © 2026 Eigen Labs.

import Foundation

/// A Gemma 4 prompt that does not render because of a declared tool's
/// `parameters`.
///
/// `Gemma4ToolSchemaEnforcement` repairs what the template cannot print, within
/// a bound on the schema nodes one request may cost. A tool past the bound
/// keeps its schema as sent. Most such tools still render; one that also has a
/// shape the template cannot print (`"type": [42, "string"]`) ended the request
/// as a template failure that named neither the tools nor what to change.
///
/// The template's own error does not say which input it failed on, so the
/// cause is established by rendering once more: when the same messages render
/// with the tools' schemas left out, the schemas are the cause. Any other
/// failure keeps its error. Only a failed render pays for this.
///
/// The coordinator gets the failure code and reason it had (`template_render`,
/// `jinja_template`: the same body fails on every Mac, so it is not retried)
/// with the refusal reason `invalid_tool_schema` beside it.
///
/// `DARKBLOOM_GEMMA_TOOL_SCHEMA_REFUSAL`: on unless `0`, `off`, `false` or `no`
/// (trimmed, any case). Read once per process; tests set `enabled`.
struct Gemma4UnsupportedToolSchema: Error, Equatable, LocalizedError {
    static let environmentKey = "DARKBLOOM_GEMMA_TOOL_SCHEMA_REFUSAL"
    @TaskLocal static var enabled = !ToolOutputLeniencySwitch.isOff(
        ProcessInfo.processInfo.environment[environmentKey])

    /// The local API's `code`, the coordinator's for the same refusal.
    static let code = "tool_schema_unsupported"
    static let message = "Tool schema not supported: a tool's parameters are too large or malformed for this model."

    var errorDescription: String? { Self.message }

    /// This refusal when `error`, thrown rendering `tools`, is the template
    /// failing on their schemas; `error` itself otherwise. `render` renders the
    /// same prompt with the tools it is given.
    static func explaining(
        _ error: any Error, tools: [[String: any Sendable]]?, modelType: String?,
        render: ([[String: any Sendable]]) throws -> Void
    ) -> any Error {
        guard enabled, let tools, !tools.isEmpty, Gemma4ToolConstraintContract.supports(modelType: modelType)
        else { return error }
        switch classifyInferenceErrorReason(error) {
        case .jinjaTemplate?, .jinjaNullBridge?: break
        default: return error
        }
        let withoutSchemas = tools.map { tool in
            var tool = tool
            if var function = tool["function"] as? [String: any Sendable] {
                function["parameters"] = nil
                tool["function"] = function
            }
            return tool
        }
        do {
            try render(Gemma4ToolSchemaEnforcement.normalizeToolSpecs(withoutSchemas))
            return Self()
        } catch {
            return error
        }
    }
}
