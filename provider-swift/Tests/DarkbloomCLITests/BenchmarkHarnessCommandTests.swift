import ArgumentParser
import Testing
@testable import darkbloom

@Suite("benchmark harness CLI")
struct BenchmarkHarnessCommandTests {
    @Test func registrationIsExactOptIn() {
        #expect(!BenchmarkHarness.isEnabled(environment: [:]))
        #expect(!BenchmarkHarness.isEnabled(environment: ["DARKBLOOM_BENCHMARK_HARNESS": "true"]))
        #expect(!BenchmarkHarness.isEnabled(environment: ["DARKBLOOM_BENCHMARK_HARNESS": "0"]))
        #expect(!BenchmarkHarness.isEnabled(environment: ["DARKBLOOM_BENCHMARK_HARNESS": " 1"]))
        #expect(BenchmarkHarness.isEnabled(environment: ["DARKBLOOM_BENCHMARK_HARNESS": "1"]))
        #expect(BenchmarkHarness.registeredSubcommands(environment: [:]).isEmpty)
        #expect(BenchmarkHarness.registeredSubcommands(environment: ["DARKBLOOM_BENCHMARK_HARNESS": "1"]).count == 1)
    }

    @Test func parsesPlanRunAndVerifySubcommands() throws {
        let plan = try BenchmarkHarness.Plan.parse(["--plan", "/tmp/plan.json"])
        #expect(plan.plan == "/tmp/plan.json")
        let run = try BenchmarkHarness.Run.parse(["--plan", "/tmp/plan.json", "--out", "/tmp/receipt.json"])
        #expect(run.plan == "/tmp/plan.json")
        #expect(run.out == "/tmp/receipt.json")
        let verify = try BenchmarkHarness.Verify.parse(["--receipt", "/tmp/receipt.json"])
        #expect(verify.receipt == "/tmp/receipt.json")
        let rooted = try #require(
            try BenchmarkHarness.parseAsRoot(["plan", "--plan", "/tmp/plan.json"]) as? BenchmarkHarness.Plan
        )
        #expect(rooted.plan == "/tmp/plan.json")
    }

    @Test func rejectsMissingRequiredOptions() {
        #expect(throws: (any Error).self) {
            _ = try BenchmarkHarness.Run.parse(["--plan", "/tmp/plan.json"])
        }
        #expect(throws: (any Error).self) {
            _ = try BenchmarkHarness.Verify.parse([])
        }
    }
}
