import CryptoKit
import Foundation
@testable import MLXLMCommon
import Testing

@testable import ProviderCore

/// Opt-in CPU measurement of the default-off fast checkpoint codec against the
/// parent codec. Constructs no model, arrays, files or I/O; both arms produce
/// the same bytes and exact parity is re-proved before every timed batch.
@Suite("Complete checkpoint fast codec benchmark", .serialized)
struct SSDCheckpointFastCodecBenchmarkTests {
    private struct Sample: Codable {
        let iterations: Int
        let seconds: Double
        let nanosecondsPerOperation: Double
        let checksum: UInt64
    }
    private struct Pair: Codable {
        let parent: Sample
        let fast: Sample
        let fastTimeReductionPercent: Double
    }
    private struct Cell: Codable {
        let name: String
        let tokens: Int
        let parentBytes: Int
        let rangeOffset: Int
        let rangeCount: Int
        let exactParity: Bool
        let checksumPerOperation: UInt64
        let pairs: [Pair]
        let medianPairedTimeReductionPercent: Double
    }
    private struct Report: Codable {
        let schemaVersion: Int
        let startedUTC: String
        let endedUTC: String
        let pairsPerCell: Int
        let cells: [Cell]
        let scope: String
        let limitations: [String]
    }

    private static let pairsPerCell = 8

    @Test(.enabled(if: ProcessInfo.processInfo.environment["DARKBLOOM_SSD_FAST_CHECKPOINT_BENCHMARK"] == "1"))
    func parentVersusFastCodec() throws {
        guard let output = ProcessInfo.processInfo.environment["DARKBLOOM_SSD_FAST_CHECKPOINT_BENCHMARK_OUTPUT"],
            output.hasPrefix("/"), !FileManager.default.fileExists(atPath: output)
        else { throw CocoaError(.fileWriteInvalidFileName) }
        let started = Date().ISO8601Format()
        let kek = SymmetricKey(size: .bits256)
        let parentKeys = SSDLookupKeys(kek: kek)
        let fastKeys = SSDLookupKeys(kek: kek, fastCheckpointCodec: true)
        var cells: [Cell] = []

        for size in [4_096, 65_792, 87_040] {
            let tokens = (0..<size).map { 100 + $0 % 2_000 }[...]
            let parent = parentKeys.checkpointPrefixDigest(tokens: tokens)
            let fast = fastKeys.checkpointPrefixDigest(tokens: tokens)
            let checksum = Self.consume(parent)
            precondition(parent == fast && Self.consume(fast) == checksum, "digest parity")
            let pIters = Self.calibrate {
                precondition(Self.consume(parentKeys.checkpointPrefixDigest(tokens: tokens)) == checksum)
            }
            let fIters = Self.calibrate {
                precondition(Self.consume(fastKeys.checkpointPrefixDigest(tokens: tokens)) == checksum)
            }
            var pairs: [Pair] = []
            for index in 0..<Self.pairsPerCell {
                let parentFirst = index.isMultiple(of: 2)
                var p: Sample?, f: Sample?
                for fastArm in parentFirst ? [false, true] : [true, false] {
                    let sample = Self.measure(iterations: fastArm ? fIters : pIters) {
                        let digest = (fastArm ? fastKeys : parentKeys).checkpointPrefixDigest(tokens: tokens)
                        precondition(Self.consume(digest) == checksum)
                    }
                    if fastArm { f = sample } else { p = sample }
                }
                let pSample = p!, fSample = f!
                pairs.append(Pair(parent: pSample, fast: fSample, fastTimeReductionPercent:
                    (1 - fSample.nanosecondsPerOperation / pSample.nanosecondsPerOperation) * 100))
            }
            cells.append(Cell(name: "prefix-digest", tokens: size, parentBytes: size * 4,
                rangeOffset: 0, rangeCount: 0, exactParity: true, checksumPerOperation: checksum,
                pairs: pairs, medianPairedTimeReductionPercent:
                    Self.median(pairs.map(\.fastTimeReductionPercent))))
        }

        for position in [65_792, 87_040] {
            let tensor = try CBv2CheckpointTensorDescriptor(
                role: .assistantTokens, shape: [1, position - 1], dtype: .int32)
            let manifest = CBv2CompleteCheckpointManifest(
                identity: .init(modelAggregateHash: String(repeating: "a", count: 64),
                    promptContractID: String(repeating: "b", count: 64),
                    buildID: String(repeating: "c", count: 64),
                    numericsFingerprint: String(repeating: "d", count: 64)),
                position: position, chunkSize: 256, prefixTokens: (0..<position).map { 100 + $0 % 2_000 },
                cacheSalt: "tenant-a", assistantCodecID: "fixture-assistant", tensors: [tensor])
            let bytes = tensor.byteCount
            for (offset, count) in [(0, bytes), (bytes / 4, bytes / 2)] {
                let parentData = try #require(try SSDHybridCheckpointEnvelope.tokenTensorBytes(
                    manifest: manifest, tensor: 0, offset: offset, count: count))
                let fastData = try #require(try SSDHybridCheckpointEnvelope.tokenTensorBytes(
                    manifest: manifest, tensor: 0, offset: offset, count: count, fast: true))
                let checksum = Self.consume(parentData)
                precondition(parentData == fastData && Self.consume(fastData) == checksum, "token tensor parity")
                let pIters = Self.calibrate {
                    let data = try? SSDHybridCheckpointEnvelope.tokenTensorBytes(
                        manifest: manifest, tensor: 0, offset: offset, count: count)
                    precondition(data != nil && Self.consume(data!) == checksum)
                }
                let fIters = Self.calibrate {
                    let data = try? SSDHybridCheckpointEnvelope.tokenTensorBytes(
                        manifest: manifest, tensor: 0, offset: offset, count: count, fast: true)
                    precondition(data != nil && Self.consume(data!) == checksum)
                }
                var pairs: [Pair] = []
                for index in 0..<Self.pairsPerCell {
                    let parentFirst = index.isMultiple(of: 2)
                    var p: Sample?, f: Sample?
                    for fastArm in parentFirst ? [false, true] : [true, false] {
                        let sample = Self.measure(iterations: fastArm ? fIters : pIters) {
                            let data = try? SSDHybridCheckpointEnvelope.tokenTensorBytes(
                                manifest: manifest, tensor: 0, offset: offset, count: count, fast: fastArm)
                            precondition(data != nil && Self.consume(data!) == checksum)
                        }
                        if fastArm { f = sample } else { p = sample }
                    }
                    let pSample = p!, fSample = f!
                    pairs.append(Pair(parent: pSample, fast: fSample, fastTimeReductionPercent:
                        (1 - fSample.nanosecondsPerOperation / pSample.nanosecondsPerOperation) * 100))
                }
                cells.append(Cell(name: "assistant-token-range", tokens: position, parentBytes: bytes,
                    rangeOffset: offset, rangeCount: count, exactParity: true, checksumPerOperation: checksum,
                    pairs: pairs, medianPairedTimeReductionPercent:
                        Self.median(pairs.map(\.fastTimeReductionPercent))))
            }
        }

        let report = Report(schemaVersion: 1, startedUTC: started, endedUTC: Date().ISO8601Format(),
            pairsPerCell: Self.pairsPerCell, cells: cells,
            scope: "CPU complete-checkpoint prefix digest and assistant token tensor range, parent vs default-off fast codec; synthetic tokens, no model, MLX, disk or network.",
            limitations: ["Not end-to-end checkpoint load or save, stage, TTFT, TPS, RSS or disk throughput.",
                          "Single process on a shared machine; paired alternating order reduces drift but does not isolate CPU frequency or contention.",
                          "No encrypted file, fsync, cache hit or restore path is exercised; byte parity is proved for these two functions only."])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(report).write(to: URL(fileURLWithPath: output), options: .atomic)
    }

    private static func consume(_ data: Data) -> UInt64 {
        UInt64(data.count) &+ (UInt64(data.first ?? 0) &<< 8) &+ UInt64(data.last ?? 0)
    }

    private static func measure(iterations: Int, _ body: () -> Void) -> Sample {
        let clock = ContinuousClock(), started = clock.now
        for _ in 0..<iterations { body() }
        let duration = started.duration(to: clock.now).components
        let seconds = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        return Sample(iterations: iterations, seconds: seconds,
            nanosecondsPerOperation: seconds * 1e9 / Double(iterations), checksum: UInt64(iterations))
    }

    private static func calibrate(_ body: () -> Void) -> Int {
        var iterations = 1
        while measure(iterations: iterations, body).seconds < 0.1 {
            iterations *= 2
            precondition(iterations <= 1 << 20)
        }
        let sample = measure(iterations: iterations, body)
        return max(1, Int(Double(iterations) * 0.15 / sample.seconds))
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted(), middle = sorted.count / 2
        return (sorted[middle - 1] + sorted[middle]) / 2
    }
}
