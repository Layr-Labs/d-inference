// Copyright © 2026 Eigen Labs.

import Testing

@testable import ProviderCore

/// Runs a suite or test with `ToolCallSchemaGuard` off
/// (`DARKBLOOM_TOOL_CALL_SCHEMA_GUARD=0`): the rules from before the guard —
/// `auto` calls streamed while generated and returned as generated once the
/// response started. Suites that pin those rules keep covering the rollback
/// path; `ToolCallSchemaGuardTests` covers the guard.
struct ToolCallSchemaGuardOff: SuiteTrait, TestTrait, TestScoping {
    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?,
                      performing function: @Sendable () async throws -> Void) async throws {
        try await ToolCallSchemaGuard.$enabled.withValue(false) { try await function() }
    }
}

extension Trait where Self == ToolCallSchemaGuardOff {
    /// The pre-guard rules (`ToolCallSchemaGuardOff`).
    static var toolCallSchemaGuardOff: Self { Self() }
}
