// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// The work a schema `pattern` costs the provider is bounded: compiling it,
/// compiling it once for concurrent checks, the checks of one verdict, and a
/// check whose task was cancelled.
@Suite("Tool schema patterns: bounded work", .timeLimit(.minutes(1)))
struct ToolPatternWorkBoundsTests {
    /// Repeated bodies that add no instruction: each compiles as its body once.
    static let emptyRepeatedBodies = [
        "((((){1000}){1000}){1000}){1000}",
        "((a{0}){1000}){1000}",
        "(?:(?:(?:){1000}){1000}){1000}",
        "^((()){1000}){1000}x$",
    ]
    /// Each copy of the body adds one instruction but visits 302 nodes.
    static let pastEmitBudget = "(?:" + String(repeating: "()", count: 300) + "a){1000}"

    @Test func aRepeatedBodyThatAddsNoInstructionCompilesOnce() throws {
        let clock = ContinuousClock()
        let started = clock.now
        for pattern in Self.emptyRepeatedBodies.dropLast() {
            let program = try #require(JSPatternRegex.compiled(pattern).program, "\(pattern)")
            #expect(program.instructions == [.match], "\(pattern)")
            #expect(JSPatternRegex.test(pattern, "anything") == true, "\(pattern)")
        }
        #expect(JSPatternRegex.test("^((()){1000}){1000}x$", "x") == true)
        #expect(JSPatternRegex.test("^((()){1000}){1000}x$", "y") == false)
        #expect(clock.now - started < .seconds(5))
    }

    @Test func aPatternPastTheEmitBudgetIsUndecided() {
        #expect(JSPatternRegex.compiled(Self.pastEmitBudget).program == nil)
        #expect(JSPatternRegex.test(Self.pastEmitBudget, "a") == nil)
        #expect(JSPatternRegex.compiled("(?:a){1000}").program != nil)
        #expect(JSPatternRegex.compiled("(?:()a){1000}").program != nil)
    }

    /// Counts calls from several threads.
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
    }

    @Test func concurrentChecksOfOnePatternCompileItOnce() {
        let compiles = Counter()
        let compiled = Counter()
        let cache = JSPatternRegex.ProgramCache(capacity: 4) { pattern in
            compiles.increment()
            Thread.sleep(forTimeInterval: 0.05)
            return JSPatternRegex.compiled(pattern)
        }
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            if cache.compiled(for: "^[a-z]+$").program != nil { compiled.increment() }
        }
        #expect(compiled.value == 16)
        #expect(compiles.value == 1)
        _ = cache.compiled(for: "^[0-9]+$")
        #expect(compiles.value == 2)
    }

    /// A check pays its pattern's compilation, cached or not, then its run,
    /// each before it starts.
    @Test func aCheckIsChargedToItsBudgetBeforeItRuns() throws {
        let pattern = "^[a-z]+$"
        let value = "abcdef"
        let compiled = JSPatternRegex.compiled(pattern)
        let program = try #require(compiled.program)
        #expect(compiled.cost > pattern.unicodeScalars.count)
        let run = (value.unicodeScalars.count + 1) * program.instructions.count
        var steps = compiled.cost + run - 1
        #expect(JSPatternRegex.test(pattern, value, steps: &steps) == nil)
        #expect(steps == run - 1)
        steps = compiled.cost + run
        #expect(JSPatternRegex.test(pattern, value, steps: &steps) == true)
        #expect(steps == 0)
        steps = compiled.cost - 1
        #expect(JSPatternRegex.test(pattern, value, steps: &steps) == nil)
        #expect(steps == 0)
        #expect(JSPatternRegex.test(pattern, value, steps: &steps) == nil)
    }

    /// A pattern that does not compile still pays the work of trying, so a
    /// schema of many such patterns runs out of its verdict's budget.
    @Test func aPatternOutsideTheSubsetPaysItsCompilation() {
        let compiled = JSPatternRegex.compiled(Self.pastEmitBudget)
        #expect(compiled.program == nil)
        #expect(compiled.cost > JSPatternRegex.maxEmits)
        var steps = 3 * compiled.cost
        for _ in 0 ..< 3 { #expect(JSPatternRegex.test(Self.pastEmitBudget, "a", steps: &steps) == nil) }
        #expect(steps == 0)
        #expect(JSPatternRegex.compiled("(").cost == 2)
    }

    /// A check made while its task is cancelled is undecided; a running check
    /// sees the cancellation at its next input position.
    @Test func aCheckInACancelledTaskIsUndecided() async {
        let value = String(repeating: "a", count: 10_000)
        let task = Task { () -> Bool? in
            while !Task.isCancelled { await Task.yield() }
            return JSPatternRegex.test("^[a-z]+$", value)
        }
        task.cancel()
        #expect(await task.value == nil)
        #expect(JSPatternRegex.test("^[a-z]+$", value) == true)
    }

    @Test func oneVerdictSpendsABoundedNumberOfSteps() throws {
        #expect(ToolConstraintValidation.maxVerdictPatternSteps == 4 * JSPatternRegex.maxSteps)
        let pattern = "^(?:[a-z]|[0-9]){1,40}$"
        let item = String(repeating: "a", count: 30)
        let compiled = JSPatternRegex.compiled(pattern)
        let program = try #require(compiled.program)
        let cost = compiled.cost + (item.unicodeScalars.count + 1) * program.instructions.count
        let schema: MLXLMCommon.JSONValue = .object([
            "type": .string("array"),
            "items": .object(["type": .string("string"), "pattern": .string(pattern)]),
        ])
        func verdict(_ count: Int) -> ToolConstraintValidation.SchemaVerdict {
            JSPatternRegex.$override.withValue(true) {
                ToolConstraintValidation.$schemaTriState.withValue(true) {
                    ToolConstraintValidation.jsonSchemaVerdict(
                        .array(Array(repeating: .string(item), count: count)), jsonSchema: schema,
                        patternSteps: 5 * cost)
                }
            }
        }
        #expect(verdict(5) == .pass)
        #expect(verdict(6) == .undecided)
    }

    @Test func emptyRepeatedBodiesAreDecidedAsPatternAndPatternPropertiesKeys() {
        for pattern in Self.emptyRepeatedBodies.dropLast() {
            let byValue: MLXLMCommon.JSONValue = .object([
                "type": .string("string"), "pattern": .string(pattern),
            ])
            let byName: MLXLMCommon.JSONValue = .object([
                "type": .string("object"),
                "patternProperties": .object([pattern: .object(["type": .string("integer")])]),
            ])
            JSPatternRegex.$override.withValue(true) {
                ToolConstraintValidation.$schemaTriState.withValue(true) {
                    #expect(ToolConstraintValidation.jsonSchemaVerdict(.string("x"), jsonSchema: byValue) == .pass)
                    #expect(ToolConstraintValidation.jsonSchemaVerdict(
                        .object(["n": .int(1)]), jsonSchema: byName) == .pass)
                    #expect(ToolConstraintValidation.jsonSchemaVerdict(
                        .object(["n": .string("x")]), jsonSchema: byName) == .fail)
                }
            }
        }
    }

    @Test func ordinaryPatternsAreStillDecided() {
        let schema: MLXLMCommon.JSONValue = .object([
            "type": .string("object"),
            "properties": .object(["code": .object(["type": .string("string"), "pattern": .string("^[a-z]+$")])]),
            "patternProperties": .object(["^[A-Z_]+$": .object(["type": .string("integer")])]),
        ])
        JSPatternRegex.$override.withValue(true) {
            ToolConstraintValidation.$schemaTriState.withValue(true) {
                #expect(ToolConstraintValidation.jsonSchemaVerdict(
                    .object(["code": .string("abc"), "MAX_ITEMS": .int(3)]), jsonSchema: schema) == .pass)
                #expect(ToolConstraintValidation.jsonSchemaVerdict(
                    .object(["code": .string("ABC")]), jsonSchema: schema) == .fail)
                #expect(ToolConstraintValidation.jsonSchemaVerdict(
                    .object(["MAX_ITEMS": .string("three")]), jsonSchema: schema) == .fail)
            }
        }
    }
}
