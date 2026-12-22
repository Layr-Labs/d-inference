import ArgumentParser
import Testing

@testable import darkbloom

@Suite("KV quality gate benchmark option scope")
struct BenchmarkKVQualityGateOptionsTests {
    private let base = [
        "--kv-quality-gate-reference", "/tmp/native.json",
        "--kv-quality-gate-candidate", "/tmp/k8v8.json",
    ]

    @Test func explicitGateParsesAndRequiresBothNonemptyPaths() throws {
        let selected = try Benchmark.parse(base)
        #expect(selected.kvQualityGateReference == "/tmp/native.json")
        #expect(selected.kvQualityGateCandidate == "/tmp/k8v8.json")
        #expect(selected.kvQualityGateOptionError() == nil)
        #expect(selected.benchmarkModeConflict() == nil)

        let ordinary = try Benchmark.parse([])
        #expect(ordinary.kvQualityGateReference == nil && ordinary.kvQualityGateCandidate == nil)
        #expect(ordinary.kvQualityGateOptionError() == nil)

        let missingCandidate = try Benchmark.parse([
            "--kv-quality-gate-reference", "/tmp/native.json",
        ])
        #expect(missingCandidate.kvQualityGateOptionError() != nil)
        let missingReference = try Benchmark.parse([
            "--kv-quality-gate-candidate", "/tmp/k8v8.json",
        ])
        #expect(missingReference.kvQualityGateOptionError() != nil)
        let emptyReference = try Benchmark.parse([
            "--kv-quality-gate-reference", "",
            "--kv-quality-gate-candidate", "/tmp/k8v8.json",
        ])
        #expect(emptyReference.kvQualityGateOptionError() != nil)
        #expect(try Benchmark.parse(base + ["--output", "/tmp/out"]).kvQualityGateOptionError() != nil)
        #expect(
            try Benchmark.parse(base + ["--assistant-model", "draft"]).kvQualityGateOptionError() != nil)
    }

    @Test func incompatibleBenchmarkModesAreRefused() throws {
        for option in [
            "--parity", "--sweep", "--scheduler-prefill", "--arrival-invariance",
            "--scheduler-prefill-decision", "--runtime-generation", "--prompt-prep",
        ] {
            #expect(try Benchmark.parse(base + [option]).benchmarkModeConflict() != nil)
        }
        #expect(
            try Benchmark.parse(
                base + ["--teacher-forced-input", "/tmp/input.json", "--model", "target"]
            ).benchmarkModeConflict() != nil)
    }
}
