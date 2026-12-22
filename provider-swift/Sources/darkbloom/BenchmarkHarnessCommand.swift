import ArgumentParser
import Foundation
import ProviderBenchmarkHarness

struct BenchmarkHarness: ParsableCommand {
    static let environmentKey = "DARKBLOOM_BENCHMARK_HARNESS"

    static let configuration = CommandConfiguration(
        commandName: "benchmark-harness",
        abstract: "Run reproducible paired provider benchmark plans with pinned artifacts and verifiable receipts.",
        discussion: """
            Opt-in and off by default: this subcommand is registered only when \
            \(environmentKey)=1 exactly. With it unset or any other value, the CLI \
            command tree and behavior are identical to the parent build. \
            Use `plan` to validate a plan without running anything, `run` to execute \
            the ABBA sequence and write a receipt, and `verify` to re-check a receipt \
            offline. Hardware benchmark runs require an assigned hardware lane.
            """,
        subcommands: [Plan.self, Run.self, Verify.self]
    )

    static func isEnabled(environment: [String: String]) -> Bool {
        environment[environmentKey] == "1"
    }

    static func registeredSubcommands(environment: [String: String]) -> [any ParsableCommand.Type] {
        isEnabled(environment: environment) ? [BenchmarkHarness.self] : []
    }

    static var registeredSubcommands: [any ParsableCommand.Type] {
        registeredSubcommands(environment: ProcessInfo.processInfo.environment)
    }

    struct Plan: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Validate a plan and print its canonical execution order and SHA-256."
        )

        @Option(name: .long, help: "Path to a benchmark harness plan JSON file.")
        var plan: String

        func run() throws {
            try BenchmarkHarnessCLI.writeJSON(BenchmarkHarnessCLI.inspect(planPath: plan))
        }
    }

    struct Run: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Execute a plan and write a receipt."
        )

        @Option(name: .long, help: "Path to a benchmark harness plan JSON file.")
        var plan: String

        @Option(name: .long, help: "Path to write the JSON receipt atomically.")
        var out: String

        func run() throws {
            guard BenchmarkHarness.isEnabled(environment: ProcessInfo.processInfo.environment) else {
                throw ValidationError("benchmark-harness is off; set \(BenchmarkHarness.environmentKey)=1 to run it")
            }
            try BenchmarkHarnessCLI.run(planPath: plan, outputPath: out)
        }
    }

    struct Verify: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Verify a receipt offline: canonical digest, pinned checks, recomputed gates and verdict."
        )

        @Option(name: .long, help: "Path to a receipt JSON file.")
        var receipt: String

        func run() throws {
            try BenchmarkHarnessCLI.verify(receiptPath: receipt)
        }
    }
}

enum BenchmarkHarnessCLI {
    struct RunOutput: Codable {
        let verdict: String
        let receiptSHA256: String
        let out: String
    }

    static func inspect(planPath: String) throws -> BenchmarkHarnessPlanOutline {
        let plan = try loadPlan(planPath: planPath)
        do {
            return try plan.inspection()
        } catch let error as BenchmarkHarnessError {
            throw ValidationError(error.localizedDescription)
        }
    }

    static func run(planPath: String, outputPath: String) throws {
        let plan = try loadPlan(planPath: planPath)
        let receipt: BenchmarkHarnessReceipt
        do {
            receipt = try BenchmarkHarnessRunner.run(plan: plan)
        } catch let error as BenchmarkHarnessError {
            throw ValidationError(error.localizedDescription)
        }
        let data: Data
        do {
            data = try BenchmarkHarnessJSON.canonicalData(receipt, pretty: true)
        } catch let error as BenchmarkHarnessError {
            throw ValidationError(error.localizedDescription)
        }
        do {
            try data.write(to: URL(fileURLWithPath: outputPath), options: .atomic)
        } catch {
            throw ValidationError("cannot write receipt to \(outputPath): \(error.localizedDescription)")
        }
        try writeJSON(RunOutput(
            verdict: receipt.verdict,
            receiptSHA256: receipt.receiptSHA256 ?? "",
            out: outputPath
        ))
        if receipt.verdict != "PASS" { throw ExitCode(2) }
    }

    static func verify(receiptPath: String) throws {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: receiptPath))
        } catch {
            throw ValidationError("cannot read receipt \(receiptPath): \(error.localizedDescription)")
        }
        let receipt: BenchmarkHarnessReceipt
        do {
            receipt = try BenchmarkHarnessJSON.decodeReceipt(from: data)
        } catch let error as BenchmarkHarnessError {
            throw ValidationError(error.localizedDescription)
        }
        let verification = BenchmarkHarnessReceiptVerifier.verify(receipt)
        try writeJSON(verification)
        if !verification.valid || verification.verdict != "PASS" { throw ExitCode(1) }
    }

    static func loadPlan(planPath: String) throws -> BenchmarkHarnessPlan {
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: planPath))
        } catch {
            throw ValidationError("cannot read plan \(planPath): \(error.localizedDescription)")
        }
        let plan: BenchmarkHarnessPlan
        do {
            plan = try BenchmarkHarnessJSON.decodePlan(from: data)
        } catch let error as BenchmarkHarnessError {
            throw ValidationError(error.localizedDescription)
        }
        let issues = plan.validationIssues()
        guard issues.isEmpty else {
            throw ValidationError("invalid plan: " + issues.joined(separator: "; "))
        }
        return plan
    }

    static func writeJSON<T: Encodable>(_ value: T) throws {
        let data: Data
        do {
            data = try BenchmarkHarnessJSON.canonicalData(value)
        } catch let error as BenchmarkHarnessError {
            throw ValidationError(error.localizedDescription)
        }
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
}
