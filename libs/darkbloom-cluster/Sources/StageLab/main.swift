import DarkbloomClusterStageServing
import Foundation

func gib(_ bytes: Int) -> String { String(format: "%.2f", Double(bytes) / 1_073_741_824) }
func mib(_ bytes: Int) -> String { String(format: "%.1f", Double(bytes) / 1_048_576) }
func ms(_ seconds: Double) -> String { String(format: "%.1f", seconds * 1000) }
func seconds(_ value: Double) -> String { String(format: "%.3f", value) }
func ratio(_ a: Double, _ b: Double) -> String { String(format: "%.2f", a / b) }
func ratio3(_ a: Double, _ b: Double) -> String { String(format: "%.3f", a / b) }

var failures = 0
@MainActor func check(_ condition: Bool, _ label: String) {
    if !condition {
        failures += 1
        print("- FAIL: \(label)")
    }
}

let qwen4 = StageModelGeometry.qwen4MoE35BA3B
let gemma4 = StageModelGeometry.gemma4_26B
let link = StageLinkModel.exampleRDMA
let workspace: Int = 4 << 30

print("# ARCH-05 two-Mac layer-stage serving prototype receipt")
print("")
print("Offline model/simulator output from `swift run arch05-stage-lab` at the pinned cluster base.")
print("Every timing below is MODELED from the reported device rates and link model; none is a new hardware")
print("measurement. The reference-model section executes real deterministic arithmetic locally.")
print("")

print("## 1. Geometry (from registered artifact configurations)")
print("")
print("| Model | Layers | Kinds | Boundary B/token | Fixed state/request | KV B/token | Est. weights |")
print("|---|---|---|---|---|---|---|")
func kindsSummary(_ geometry: StageModelGeometry) -> String {
    var counts: [StageLayerKind: Int] = [:]
    for kind in geometry.layerKinds { counts[kind, default: 0] += 1 }
    return counts.sorted { $0.key.rawValue < $1.key.rawValue }.map { "\($0.value) \($0.key.rawValue)" }.joined(separator: ", ")
}
let qwenKVPerToken = qwen4.layerKVBytesPerToken.reduce(0, +)
let gemmaKVPerTokenAt128K = (0..<gemma4.layerCount).map { gemma4.layerKVBytes(layer: $0, contextTokens: 131_072) }.reduce(0, +)
print("| Qwen4-35B-A3B | \(qwen4.layerCount) | \(kindsSummary(qwen4)) | \(qwen4.boundaryBytesPerToken) | \(mib(qwen4.totalFixedStateBytes)) MiB | \(qwenKVPerToken) (linear at 1M: \(gib(qwenKVPerToken * 1_048_576)) GiB) | \(gib(qwen4.totalWeightBytes)) GiB |")
print("| Gemma 4 26B QAT | \(gemma4.layerCount) | \(kindsSummary(gemma4)) | \(gemma4.boundaryBytesPerToken) | 0 | capped: \(gib(gemmaKVPerTokenAt128K)) GiB at 128K | \(gib(gemma4.totalWeightBytes)) GiB |")
print("")

print("## 2. Memory/context pool (modeled)")
print("")
func device(_ name: String, prefill: Double, decode: Double, memory: Int, space: Int = workspace) -> StageDeviceProfile {
    StageDeviceProfile(name: name, prefillTokensPerSecond: prefill, decodeTokensPerSecond: decode,
                       availableMemoryBytes: memory, workspaceBytes: space)
}
func printMemoryTable(title: String, available: Int, space: Int, contexts: [Int]) {
    print("### \(title) (available \(available >> 30) GiB, workspace \(space >> 30) GiB)")
    print("")
    print("| Model | Cut | Solo max context | Pair max context (min rank) | Ctx | Solo concurrent | Pair concurrent |")
    print("|---|---|---|---|---|---|---|")
    for (geometry, name, cutHint) in [(qwen4, "Qwen4-35B-A3B", 20), (gemma4, "Gemma 4 26B", 15)] {
        let devices = [device("equal-0", prefill: 8300, decode: 82, memory: available, space: space),
                       device("equal-1", prefill: 8300, decode: 82, memory: available, space: space)]
        let cut = geometry.balancedCut(contextTokens: 131_072) ?? cutHint
        let soloMax = geometry.soloMaxContextTokens(device: devices[0])
        let pairCaps = geometry.pairMaxContextTokens(devices: devices, cut: cut)
        let pairMax = pairCaps?.min() ?? 0
        for context in contexts where context <= geometry.maximumContextTokens {
            let capacity = geometry.concurrentRequestCapacity(contextTokens: context, devices: devices, cut: cut)
            print("| \(name) | \(cut) | \(soloMax) | \(pairMax) | \(context) | \(capacity.soloRequestsByDevice[0]) | \(capacity.pairRequests ?? 0) |")
        }
    }
    print("")
}
printMemoryTable(title: "Ample headroom", available: 256 << 30, space: workspace,
                 contexts: [32_768, 131_072, 262_144, 1_048_576])
printMemoryTable(title: "Co-resident model leaves 32 GiB free", available: 32 << 30, space: 2 << 30,
                 contexts: [131_072, 262_144, 1_048_576])

print("## 3. When the pair beats solo (modeled: equal M5-Ultra-like lab rates, output 141, example TB5 RDMA link)")
print("")
print("| Model | Prompt | Chunk | Solo TTFT ms | Pair TTFT ms | TTFT ratio | Solo decode t/s | Pair decode t/s | Solo req s | Pair req s | Decision | Reason |")
print("|---|---|---|---|---|---|---|---|---|---|---|---|")
let qwenDevice = device("M5-Ultra-like (assumed)", prefill: 8300, decode: 82, memory: 256 << 30)
let gemmaDevice = device("M5-Ultra-like (assumed)", prefill: 3600, decode: 81, memory: 256 << 30)
let prompts = [1024, 4096, 16_384, 32_768, 65_536, 131_072]
for (geometry, name, dev, chunk) in [
    (qwen4, "Qwen4-35B-A3B", qwenDevice, 4096),
    (gemma4, "Gemma 4 26B", gemmaDevice, 512),
] {
    let devices = [dev, dev]
    for prompt in prompts {
        let shape = StageRequestShape(promptTokens: prompt, outputTokens: 141, chunkTokens: chunk)
        let decision = try geometry.decidePlacement(devices: devices, link: link, shape: shape)
        let solo = decision.solo[0]
        let pair = decision.pair ?? solo
        let cut = geometry.balancedCut(contextTokens: prompt + 141) ?? 20
        let pairAtCut = try geometry.predictPair(devices: devices, cut: cut, link: link, shape: shape,
                                                 schedule: .oneChunkLookahead)
        let choice: String
        switch decision.choice {
        case let .solo(device): choice = "solo(\(device))"
        case let .pair(cut, _): choice = "pair(cut \(cut))"
        case .none: choice = "none"
        }
        print("| \(name) | \(prompt) | \(chunk) | \(ms(solo.firstTokenSeconds)) | \(ms(pairAtCut.firstTokenSeconds)) | \(ratio3(solo.firstTokenSeconds, pairAtCut.firstTokenSeconds))x | \(String(format: "%.1f", solo.decodeTokensPerSecond)) | \(String(format: "%.1f", pairAtCut.decodeTokensPerSecond)) | \(seconds(solo.requestSeconds)) | \(seconds(pairAtCut.requestSeconds)) | \(choice) | \(decision.reason.rawValue) |")
        _ = pair
    }
}
print("")
for (geometry, name, dev, chunk) in [
    (qwen4, "Qwen4-35B-A3B", qwenDevice, 4096),
    (gemma4, "Gemma 4 26B", gemmaDevice, 512),
] {
    let cut = geometry.balancedCut(contextTokens: 131_072) ?? 20
    let crossover = try geometry.firstTokenCrossoverPrompt(
        devices: [dev, dev], cut: cut, link: link, outputTokens: 141, chunkTokens: chunk)
    print("- \(name) first-token crossover (cut \(cut), chunk \(chunk)): prompt \(crossover.map(String.init) ?? "none") tokens")
}
let qwenCross = try qwen4.firstTokenCrossoverPrompt(
    devices: [qwenDevice, qwenDevice], cut: 20, link: link, outputTokens: 141, chunkTokens: 4096)
let gemmaCross = try gemma4.firstTokenCrossoverPrompt(
    devices: [gemmaDevice, gemmaDevice], cut: 15, link: link, outputTokens: 141, chunkTokens: 512)
check(qwenCross != nil && gemmaCross != nil, "crossover prompt exists for both models")
print("")
print("### Mixed pair: M3-Ultra-like (3,500 prefill t/s, 55 decode t/s) + M5-Ultra-like (8,300 / 82), modeled")
print("")
print("| Model | Prompt | Best solo TTFT ms | Best solo req s | Pair cut | Pair TTFT ms | Pair req s | Solo decode t/s | Pair decode t/s | Decision |")
print("|---|---|---|---|---|---|---|---|---|---|")
let m3 = device("M3-Ultra-like (assumed)", prefill: 3500, decode: 55, memory: 192 << 30)
let mixedDevices = [m3, qwenDevice]
for (geometry, name, dev, chunk) in [(qwen4, "Qwen4-35B-A3B", qwenDevice, 4096),
                                      (gemma4, "Gemma 4 26B", gemmaDevice, 512)] {
    let soloDevices = [m3, dev]
    for prompt in [16_384, 32_768, 131_072] {
        let shape = StageRequestShape(promptTokens: prompt, outputTokens: 141, chunkTokens: chunk)
        let solos = try soloDevices.map { try geometry.predictSolo(device: $0, shape: shape) }
        let bestSolo = solos.filter(\.fits).min { $0.requestSeconds < $1.requestSeconds } ?? solos[0]
        var bestPair: StagePlacementPrediction?
        var bestCut: Int?
        for cut in 1..<geometry.layerCount {
            let candidate = try geometry.predictPair(devices: soloDevices, cut: cut, link: link, shape: shape,
                                                     schedule: .oneChunkLookahead)
            guard candidate.fits else { continue }
            if bestPair == nil || candidate.requestSeconds < bestPair!.requestSeconds {
                bestPair = candidate; bestCut = cut
            }
        }
        let decision = try geometry.decidePlacement(devices: soloDevices, link: link, shape: shape)
        let choice: String
        switch decision.choice {
        case let .solo(device): choice = "solo(\(device))"
        case let .pair(cut, _): choice = "pair(cut \(cut))"
        case .none: choice = "none"
        }
        let pair = bestPair ?? bestSolo
        print("| \(name) | \(prompt) | \(ms(bestSolo.firstTokenSeconds)) | \(seconds(bestSolo.requestSeconds)) | \(bestCut.map(String.init) ?? "-") | \(ms(pair.firstTokenSeconds)) | \(seconds(pair.requestSeconds)) | \(String(format: "%.1f", bestSolo.decodeTokensPerSecond)) | \(String(format: "%.1f", pair.decodeTokensPerSecond)) | \(choice) |")
    }
}
print("")

print("## 4. Stage-aware scheduler (modeled on Qwen4 pair cut 20, equal M5-Ultra-like rates)")
print("")
print("| Workload | Policy | Makespan s | First req TTFT s | First req req s | Second req TTFT s | Second req req s | Aggregate t/s |")
print("|---|---|---|---|---|---|---|---|")
let schedDevices = [qwenDevice, qwenDevice]
func scheduleRow(_ label: String, requests: [StageRequest], configuration: StageScheduleConfiguration,
                 geometry: StageModelGeometry = qwen4, cut: Int = 20, devices: [StageDeviceProfile] = schedDevices) throws {
    let result = try StageScheduleSimulator.run(
        requests: requests, geometry: geometry, cut: cut, devices: devices, link: link, configuration: configuration)
    let totalOutputs = Double(result.requests.map(\.outputTokens).reduce(0, +))
    let aggregate = result.makespan > 0 ? totalOutputs / result.makespan : 0
    let first = result.requests.first { $0.id == requests[0].id }!
    let second = requests.count > 1 ? result.requests.first { $0.id == requests[1].id } : nil
    let secondTTFT = second.map { String(format: "%.3f", $0.firstTokenSeconds) } ?? "-"
    let secondReq = second.map { String(format: "%.3f", $0.requestSeconds) } ?? "-"
    print("| \(label) | \(configuration.policy.rawValue)/\(configuration.priority.rawValue) | \(seconds(result.makespan)) | \(String(format: "%.3f", first.firstTokenSeconds)) | \(String(format: "%.3f", first.requestSeconds)) | \(secondTTFT) | \(secondReq) | \(String(format: "%.2f", aggregate)) |")
}
let singleLong = [StageRequest(id: 1, arrivalTime: 0, promptTokens: 32_768, outputTokens: 128, chunkTokens: 4096)]
try scheduleRow("single 32K/128", requests: singleLong, configuration: .serial)
try scheduleRow("single 32K/128", requests: singleLong, configuration: .lookahead)
let mixed = [
    StageRequest(id: 1, arrivalTime: 0, promptTokens: 16_384, outputTokens: 8, chunkTokens: 1024),
    StageRequest(id: 2, arrivalTime: 0, promptTokens: 512, outputTokens: 64, chunkTokens: 512),
]
try scheduleRow("16K/8 + 512/64", requests: mixed, configuration: .lookahead)
try scheduleRow("16K/8 + 512/64", requests: mixed,
                configuration: .stageAware(maxActiveRequests: 2, prefetchChunks: 1, priority: .oldestReady))
try scheduleRow("16K/8 + 512/64", requests: mixed,
                configuration: .stageAware(maxActiveRequests: 2, prefetchChunks: 1, priority: .decodeFirst))
let lanes = (1...4).map { StageRequest(id: $0, arrivalTime: 0, promptTokens: 4096, outputTokens: 64, chunkTokens: 512) }
let laneResultLookahead = try StageScheduleSimulator.run(
    requests: lanes, geometry: qwen4, cut: 20, devices: schedDevices, link: link, configuration: .lookahead)
let laneResultAdaptive = try StageScheduleSimulator.run(
    requests: lanes, geometry: qwen4, cut: 20, devices: schedDevices, link: link,
    configuration: .stageAware(maxActiveRequests: 4, prefetchChunks: 1, priority: .oldestReady))
let laneOutputs = Double(lanes.map(\.outputTokens).reduce(0, +))
let lookaheadAggregate = laneOutputs / laneResultLookahead.makespan
let adaptiveAggregate = laneOutputs / laneResultAdaptive.makespan
print("| 4 lanes 4K/64 | lookahead/fifo | \(seconds(laneResultLookahead.makespan)) | \(String(format: "%.3f", laneResultLookahead.requests[0].firstTokenSeconds)) | \(String(format: "%.3f", laneResultLookahead.requests[0].requestSeconds)) | - | - | \(String(format: "%.2f", lookaheadAggregate)) |")
print("| 4 lanes 4K/64 | stageAware/oldestReady | \(seconds(laneResultAdaptive.makespan)) | \(String(format: "%.3f", laneResultAdaptive.requests[0].firstTokenSeconds)) | \(String(format: "%.3f", laneResultAdaptive.requests[0].requestSeconds)) | - | - | \(String(format: "%.2f", adaptiveAggregate)) |")
check(laneResultAdaptive.makespan < laneResultLookahead.makespan, "stage-aware lanes finish sooner")
print("")

print("## 5. Hand-off sizes and example transfer cost (modeled)")
print("")
print("| Model | Activation bytes/token | Chunk activation (chunk) | 16 MiB frames/chunk | Chunk hop ms | Decode step link ms |")
print("|---|---|---|---|---|---|")
for (geometry, name, chunk) in [(qwen4, "Qwen4-35B-A3B", 4096), (gemma4, "Gemma 4 26B", 512)] {
    let chunkBytes = chunk * geometry.boundaryBytesPerToken
    let frames = (chunkBytes + StageHandoffHeader.maximumPayloadBytes - 1) / StageHandoffHeader.maximumPayloadBytes
    print("| \(name) | \(geometry.boundaryBytesPerToken) | \(mib(chunkBytes)) MiB | \(frames) | \(String(format: "%.2f", link.hopSeconds(bytes: chunkBytes) * 1000)) | \(String(format: "%.3f", link.decodeStepSeconds(boundaryBytesPerToken: geometry.boundaryBytesPerToken) * 1000)) |")
}
print("")
print("| Model | Context | Cut | Rank 0 state | Rank 1 state | Frames (16 MiB) max | Example transfer s (single hop) |")
print("|---|---|---|---|---|---|---|")
for (geometry, name, context, cut) in [
    (qwen4, "Qwen4-35B-A3B", 262_144, 20),
    (qwen4, "Qwen4-35B-A3B", 1_048_576, 20),
    (gemma4, "Gemma 4 26B", 131_072, 15),
    (gemma4, "Gemma 4 26B", 262_144, 15),
] {
    let quote = try geometry.quote(cut: cut, contextTokens: context)
    let maxBytes = max(quote.ranks[0].stateBytes, quote.ranks[1].stateBytes)
    let frames = (maxBytes + StageHandoffHeader.maximumPayloadBytes - 1) / StageHandoffHeader.maximumPayloadBytes
    print("| \(name) | \(context) | \(cut) | \(gib(quote.ranks[0].stateBytes)) GiB | \(gib(quote.ranks[1].stateBytes)) GiB | \(frames) | \(String(format: "%.2f", link.hopSeconds(bytes: maxBytes))) |")
}
print("")

print("## 6. Reference-model exactness and fallback checks (executed locally, CPU)")
print("")
let refConfig = StageReferenceConfig()
var referenceChecks = 0, referencePassed = 0
@MainActor func record(_ condition: Bool, _ label: String) {
    referenceChecks += 1
    if condition { referencePassed += 1 }
    check(condition, "reference: \(label)")
}
do {
    let prompt = [3, 11, 4, 27, 9]
    for cut in 1..<refConfig.layers {
        let solo = StageReferenceSoloModel(config: refConfig)
        let staged = try StageReferenceStagedModel(config: refConfig, cut: cut, maxFramePayload: 7)
        var soloLogits = try solo.prefill(prompt)
        var stagedLogits = try staged.prefill(prompt, chunkTokens: 2)
        var equal = soloLogits.map(\.bitPattern) == stagedLogits.map(\.bitPattern)
        var token = solo.greedy(soloLogits)
        for _ in 0..<7 {
            let a = try solo.decode(token)
            let b = try staged.decode(token)
            equal = equal && a.map(\.bitPattern) == b.map(\.bitPattern)
            token = solo.greedy(a)
        }
        record(equal, "cut \(cut) logits bit-equal to solo")
    }
    for chunk in 1...4 {
        let solo = StageReferenceSoloModel(config: refConfig)
        let staged = try StageReferenceStagedModel(config: refConfig, cut: 3, maxFramePayload: 13)
        let a = try solo.prefill(prompt)
        let b = try staged.prefill(prompt, chunkTokens: chunk)
        record(a.map(\.bitPattern) == b.map(\.bitPattern), "chunk \(chunk) prefill equal")
    }
    let key = UUID()
    let solo = StageReferenceSoloModel(config: refConfig)
    _ = try solo.prefill(prompt)
    let staged = try StageReferenceStagedModel(config: refConfig, cut: 3, maxFramePayload: 11)
    let f0 = try solo.stateFrames(layers: 0..<3, boundary: 3, streamID: key, epoch: 77, maxPayloadBytes: 11)
    let f1 = try solo.stateFrames(layers: 3..<refConfig.layers, boundary: 3, streamID: key, epoch: 78, maxPayloadBytes: 11)
    try staged.loadState(stage: 0, frames: f0, streamID: key, epoch: 77)
    try staged.loadState(stage: 1, frames: f1, streamID: key, epoch: 78)
    let a = try solo.decode(2)
    let b = try staged.decode(2)
    record(a.map(\.bitPattern) == b.map(\.bitPattern), "KV/recurrent state hand-off continuation bit-equal")
    var s = StageReferenceSoloModel(config: refConfig)
    var expected: [Int] = []
    var logits = try s.prefill(prompt)
    var tok = s.greedy(logits)
    expected.append(tok)
    for _ in 1..<12 {
        logits = try s.decode(tok)
        tok = s.greedy(logits)
        expected.append(tok)
    }
    let staged2 = try StageReferenceStagedModel(config: refConfig, cut: 3, maxFramePayload: 17)
    var session = try StageServingSession(
        promptTokenIDs: prompt, outputCount: 12,
        capacity: StageSoloFallbackCapacity(featureEnabled: true, maximumSoloContextTokens: 4096,
                                            canReplayColdPrefix: true))
    try session.admit()
    try session.finishPrefill()
    var l = try staged2.prefill(prompt)
    var t = staged2.greedy(l)
    try session.observePairedToken(ordinal: 0, token: t, committed: true)
    for ordinal in 1..<4 {
        l = try staged2.decode(t)
        t = staged2.greedy(l)
        try session.observePairedToken(ordinal: ordinal, token: t, committed: true)
    }
    let decision = session.fault(.handoffStall(sequence: 9, waitedSeconds: 1.5))
    if case let .continueSolo(_, committed, remaining, _) = decision.action {
        let replay = StageReferenceSoloModel(config: refConfig)
        var rl = try replay.prefill(prompt + committed)
        var rt = replay.greedy(rl)
        for _ in 0..<remaining {
            try session.acceptSoloToken(rt)
            rl = try replay.decode(rt)
            rt = replay.greedy(rl)
        }
        record(session.committedTokenIDs == expected, "fallback after 4 tokens reaches solo tokens")
    } else {
        record(false, "fallback decision continueSolo")
    }
    var corruptRefused = false
    do {
        let s2 = StageReferenceSoloModel(config: refConfig)
        _ = try s2.prefill(prompt)
        var frames = try s2.stateFrames(layers: 2..<refConfig.layers, boundary: 2, streamID: key, epoch: 5, maxPayloadBytes: 32)
        frames[1] = Data(frames[1].reversed())
        let target = try StageReferenceStagedModel(config: refConfig, cut: 2, maxFramePayload: 32)
        try target.loadState(stage: 1, frames: frames, streamID: key, epoch: 5)
    } catch is StageError {
        corruptRefused = true
    } catch {}
    record(corruptRefused, "corrupt state frame refused")
} catch {
    record(false, "reference checks threw: \(error)")
}
print("- reference checker: \(referencePassed)/\(referenceChecks) checks passed")
print("")

print("## 7. Fallback fault matrix (state machine, executed locally)")
print("")
print("| Fault | Feature on, fits | Feature on, too long | Feature off |")
print("|---|---|---|---|")
let faults: [StageFailure] = [
    .handoffStall(sequence: 1, waitedSeconds: 2), .handoffCorrupt(sequence: 2),
    .handoffOffsetOrOrder(sequence: 3), .peerAbort(rank: 1), .peerLost, .deadlineExceeded,
]
for fault in faults {
    func outcome(_ capacity: StageSoloFallbackCapacity) throws -> String {
        var session = try StageServingSession(promptTokenIDs: [1, 2, 3], outputCount: 4, capacity: capacity)
        try session.admit()
        try session.finishPrefill()
        try session.observePairedToken(ordinal: 0, token: 7, committed: true)
        let decision = session.fault(fault)
        switch decision.action {
        case .continueSolo(_, let committed, let remaining, _):
            return "solo from \(committed.count), \(remaining) left"
        case .failClosed:
            return "fail closed"
        case .parentBehaviour:
            return "parent"
        }
    }
    let fit = try outcome(StageSoloFallbackCapacity(featureEnabled: true, maximumSoloContextTokens: 64, canReplayColdPrefix: true))
    let tooLong = try outcome(StageSoloFallbackCapacity(featureEnabled: true, maximumSoloContextTokens: 4, canReplayColdPrefix: true))
    let off = try outcome(.disabled)
    print("| \(fault) | \(fit) | \(tooLong) | \(off) |")
    check(fit.hasPrefix("solo from 1"), "fallback fits for \(fault)")
    check(tooLong == "fail closed", "fallback refuses for \(fault)")
    check(off == "parent", "rollback off for \(fault)")
}
print("")
print("## Result")
print("")
print(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")
if failures != 0 { exit(1) }
