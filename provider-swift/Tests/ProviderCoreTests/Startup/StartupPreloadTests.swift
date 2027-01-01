/// Startup preload + registration readiness gate tests — live-isolated style:
/// scripted load/self-test/memory closures, temp persistence files, real
/// `ProviderLoop` instances. No model weights, no network, no MLX forward
/// passes.
///
/// Covers:
///   * `StartupPreloader`: sequential order, no-eviction memory admission
///     (largest skipped with WARN when the plan exceeds the budget — never a
///     crash), load-failure continuation, self-test fail-open vs fail-closed,
///     failure telemetry hook.
///   * `ProviderLoop.startupPreloadPlan`: configured order vs persisted
///     biggest-first default, unknown-id filtering, dedup, slot cap.
///   * `ProviderLoop.runStartupPreloadGate`: registration deferred until warm
///     within the timeout; proceeds at the timeout while loads continue in
///     the background; fail-closed self-test retires the model from the
///     advertised set.

import Foundation
import MLX
import MLXLMCommon
import MLXNN
import Testing

@testable import ProviderCore

// MARK: - Recording helpers

/// Thread-safe event recorder shared by the scripted closures.
private final class PreloadRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _loads: [String] = []
    private var _selfTests: [String] = []
    private var _events: [String] = []
    private var _retired: [String] = []
    private var _telemetry: [(model: String, message: String)] = []
    private var _logs: [String] = []

    func recordLoad(_ id: String) { lock.withLock { _loads.append(id); _events.append("load:" + id) } }
    func recordSelfTest(_ id: String) { lock.withLock { _selfTests.append(id); _events.append("selftest:" + id) } }
    func recordWarmup(_ id: String) { lock.withLock { _events.append("warmup:" + id) } }
    func recordRetire(_ id: String) { lock.withLock { _retired.append(id) } }
    func recordTelemetry(_ model: String, _ message: String) {
        lock.withLock { _telemetry.append((model, message)) }
    }
    func recordLog(_ line: String) { lock.withLock { _logs.append(line) } }

    var loads: [String] { lock.withLock { _loads } }
    var selfTests: [String] { lock.withLock { _selfTests } }
    var events: [String] { lock.withLock { _events } }
    var retired: [String] { lock.withLock { _retired } }
    var telemetry: [(model: String, message: String)] { lock.withLock { _telemetry } }
    var logs: [String] { lock.withLock { _logs } }
}

/// Minimal async gate (same shape as the ModelPrefetchCoordinatorTests helper,
/// which is file-private there).
private final class PreloadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var permits = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
            if waiters.isEmpty {
                permits += 1
                return nil
            }
            return waiters.removeFirst()
        }
        waiter?.resume()
    }

    func wait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let resumeNow: Bool = lock.withLock {
                if permits > 0 {
                    permits -= 1
                    return true
                }
                waiters.append(cont)
                return false
            }
            if resumeNow { cont.resume() }
        }
    }
}

private enum PreloadStubError: Error, LocalizedError {
    case loadExploded
    case selfTestExploded
    var errorDescription: String? {
        switch self {
        case .loadExploded: return "weights corrupted (stub)"
        case .selfTestExploded: return "decode produced no frames (stub)"
        }
    }
}

/// Free memory that a reclaim (retained KV segments, buffer pool) raises.
private final class ReclaimableMemory: @unchecked Sendable {
    private let lock = NSLock()
    private var free: Double
    private let afterReclaim: Double
    private var count = 0

    init(freeGb: Double, afterReclaimGb: Double) {
        free = freeGb
        afterReclaim = afterReclaimGb
    }

    var freeGb: Double { lock.withLock { free } }
    var reclaims: Int { lock.withLock { count } }

    func reclaim() {
        lock.withLock {
            count += 1
            free = afterReclaim
        }
    }
}

private func candidate(_ id: String, requiredGb: Double = 1.0) -> StartupPreloader.Candidate {
    StartupPreloader.Candidate(modelId: id, requiredGb: requiredGb)
}

// MARK: - StartupPreloader (component)

@Suite("StartupPreloader")
struct StartupPreloaderTests {

    private func makeDeps(
        recorder: PreloadRecorder,
        freeMemoryGb: Double = 1_000,
        loadError: @escaping @Sendable (String) -> (any Error)? = { _ in nil },
        selfTest: Bool = false,
        selfTestError: @escaping @Sendable (String) -> (any Error)? = { _ in nil },
        selfTestFailClosed: Bool = false,
        shapeWarmup: Bool = false
    ) -> StartupPreloader.Dependencies {
        var selfTestClosure: (@Sendable (String) async throws -> Duration)?
        if selfTest {
            selfTestClosure = { id in
                recorder.recordSelfTest(id)
                if let error = selfTestError(id) { throw error }
                return .milliseconds(5)
            }
        }
        var shapeWarmupClosure: (@Sendable (String) async -> Void)?
        if shapeWarmup { shapeWarmupClosure = { id in recorder.recordWarmup(id) } }
        return StartupPreloader.Dependencies(
            freeMemoryGb: { freeMemoryGb },
            load: { id in
                recorder.recordLoad(id)
                if let error = loadError(id) { throw error }
            },
            selfTest: selfTestClosure,
            shapeWarmup: shapeWarmupClosure,
            selfTestFailClosed: selfTestFailClosed,
            retire: { id in recorder.recordRetire(id) },
            onSelfTestFailed: { id, message in recorder.recordTelemetry(id, message) },
            log: { line in recorder.recordLog(line) }
        )
    }

    @Test("each load is announced with the candidate after it, a skipped one is not")
    func announcesEachLoadWithTheNextCandidate() async {
        let recorder = PreloadRecorder()
        var deps = makeDeps(recorder: recorder, freeMemoryGb: 10)
        deps.willLoad = { id, next in recorder.recordLog("\(id) then \(next ?? "none")") }
        _ = await StartupPreloader(deps: deps).run(candidates: [
            candidate("a"), candidate("too-big", requiredGb: 30), candidate("b"),
        ])
        #expect(recorder.loads == ["a", "b"])
        #expect(recorder.logs.filter { $0.contains(" then ") } == ["a then too-big", "b then none"])
    }

    @Test("loads run sequentially in the given order")
    func loadsSequentiallyInGivenOrder() async {
        let recorder = PreloadRecorder()
        let preloader = StartupPreloader(deps: makeDeps(recorder: recorder))

        let summary = await preloader.run(candidates: [
            candidate("big-26b", requiredGb: 30),
            candidate("mid-8b", requiredGb: 9),
            candidate("small-1b", requiredGb: 2),
        ])

        #expect(recorder.loads == ["big-26b", "mid-8b", "small-1b"])
        #expect(summary.loaded == ["big-26b", "mid-8b", "small-1b"])
        #expect(summary.skippedInsufficientMemory.isEmpty)
        #expect(summary.failed.isEmpty)
    }

    @Test("plan exceeding the memory budget: largest skipped with WARN, rest load, no crash")
    func memoryAdmissionSkipsOversizedCandidate() async {
        let recorder = PreloadRecorder()
        // 8 GB free: the 30 GB model must be skipped WITHOUT evicting anything;
        // the smaller ones still load.
        var deps = makeDeps(recorder: recorder, freeMemoryGb: 8)
        deps.onInsufficientMemory = { recorder.recordLog("public memory warning") }
        let preloader = StartupPreloader(deps: deps)

        let summary = await preloader.run(candidates: [
            candidate("big-26b", requiredGb: 30),
            candidate("mid-8b", requiredGb: 7.5),
            candidate("small-1b", requiredGb: 2),
        ])

        #expect(summary.skippedInsufficientMemory == ["big-26b"])
        #expect(recorder.loads == ["mid-8b", "small-1b"])
        #expect(summary.loaded == ["mid-8b", "small-1b"])
        let warns = recorder.logs.filter { $0.contains("WARN") && $0.contains("big-26b") }
        #expect(!warns.isEmpty)
        #expect(recorder.logs.filter { $0 == "public memory warning" }.count == 1)
    }

    @Test("a short sample reclaims what a load would, then samples again, before skipping")
    func shortSampleReclaimsBeforeSkipping() async {
        let recorder = PreloadRecorder()
        let memory = ReclaimableMemory(freeGb: 8, afterReclaimGb: 25)
        var deps = makeDeps(recorder: recorder)
        deps.freeMemoryGb = { memory.freeGb }
        deps.reclaimBeforeSkip = { memory.reclaim() }
        // The requirement is resolved again after the reclaim (Super's
        // tracks its claim room): 30 GB short, then 20 GB once reclaimed.
        deps.currentRequiredGb = { id in id == "retained" ? (memory.reclaims == 0 ? 30 : 20) : nil }

        let summary = await StartupPreloader(deps: deps).run(candidates: [
            candidate("retained", requiredGb: 30),
            candidate("too-big", requiredGb: 100),
            candidate("fits", requiredGb: 2),
        ])

        #expect(summary.loaded == ["retained", "fits"])
        #expect(summary.skippedInsufficientMemory == ["too-big"])
        // Once per short candidate; a fitting one never reclaims.
        #expect(memory.reclaims == 2)
    }

    @Test("a skipped candidate does not consume the live slot limit")
    func skippedCandidateAllowsLaterFit() async {
        let recorder = PreloadRecorder()
        var deps = makeDeps(recorder: recorder, freeMemoryGb: 8)
        deps.canLoadMore = { recorder.loads.count < 1 }
        let summary = await StartupPreloader(deps: deps).run(candidates: [
            candidate("too-big", requiredGb: 30),
            candidate("fits", requiredGb: 2),
            candidate("past-cap", requiredGb: 2),
        ])

        #expect(summary.skippedInsufficientMemory == ["too-big"])
        #expect(summary.loaded == ["fits"])
        #expect(recorder.loads == ["fits"])
    }

    @Test("a failed load logs, is recorded, and does not stop later candidates")
    func loadFailureContinues() async {
        let recorder = PreloadRecorder()
        let preloader = StartupPreloader(
            deps: makeDeps(
                recorder: recorder,
                loadError: { $0 == "broken" ? PreloadStubError.loadExploded : nil }))

        let summary = await preloader.run(candidates: [
            candidate("broken"),
            candidate("healthy"),
        ])

        #expect(summary.failed == ["broken"])
        #expect(summary.loaded == ["healthy"])
        #expect(recorder.loads == ["broken", "healthy"])
    }

    @Test("authoritative no-eviction refusal emits the public memory warning")
    func lateMemoryRefusalWarnsPublicly() async {
        for message in [
            "Insufficient memory (8.0 GB free, need 24.7 GB) to load without evicting resident models",
            "Insufficient memory for 'raced' at final load admission",
            "Insufficient memory for 'raced' at allocation: load headroom changed",
            "Model 'raced' loaded but has insufficient KV headroom under the memory cap (0.1 GB free, need 1.0 GB to serve) — unloaded",
            "Model 'raced' loaded but its engine build left insufficient KV headroom under the memory cap (0.1 GB free) — unloaded",
            "loading 'raced' would re-slice some model's KV grant below the 1.0 GB serviceability floor (fleet KV budget 123 B across 2 slots) — refused",
            "Model 'raced' MTP fallback engine construction failed: model load failed: loading 'raced' would re-slice some model's KV grant below the 1.0 GB serviceability floor (fleet KV budget 123 B across 2 slots) — refused — unloaded",
            "loading 'raced' would leave a model without its fixed request workspace, admission watermark and 1.0 GB minimum KV allowance (fleet KV budget 123 B across 2 slots) — refused",
            "Model 'raced' MTP fallback engine construction failed: model load failed: loading 'raced' would leave a model without its fixed request workspace, admission watermark and 1.0 GB minimum KV allowance (fleet KV budget 123 B across 2 slots) — refused — unloaded",
            "MiMo memory grant cannot fit one request workspace plus minimum KV",
        ] {
            let recorder = PreloadRecorder()
            var deps = makeDeps(
                recorder: recorder,
                loadError: { id in id == "raced" ? InferenceError.modelLoadFailed(message) : nil })
            deps.onInsufficientMemory = { recorder.recordLog("public memory warning") }
            let summary = await StartupPreloader(deps: deps).run(candidates: [candidate("raced")])
            #expect(summary.failed == ["raced"])
            #expect(recorder.logs.filter { $0 == "public memory warning" }.count == 1)
        }
    }

    @Test("non-memory load failures do not emit the public memory warning")
    func nonMemoryLoadFailureKeepsWarningClosed() async {
        let recorder = PreloadRecorder()
        var deps = makeDeps(
            recorder: recorder,
            loadError: { id in id == "broken" ? InferenceError.modelLoadFailed(
                "Model 'broken' MTP fallback engine construction failed: invalid tokenizer — unloaded") : nil })
        deps.onInsufficientMemory = { recorder.recordLog("public memory warning") }
        let summary = await StartupPreloader(deps: deps).run(candidates: [candidate("broken")])
        #expect(summary.failed == ["broken"])
        #expect(!recorder.logs.contains("public memory warning"))
    }

    @Test("failed loads and self-tests reach the failure hook with their error")
    func failuresReachFailureHook() async {
        let recorder = PreloadRecorder()
        var deps = makeDeps(
            recorder: recorder,
            loadError: { $0 == "broken" ? PreloadStubError.loadExploded : nil },
            selfTest: true,
            selfTestError: { $0 == "flaky" ? PreloadStubError.selfTestExploded : nil })
        deps.onFailure = { id, error in recorder.recordLog("failure \(id): \(error.localizedDescription)") }
        _ = await StartupPreloader(deps: deps).run(candidates: [
            candidate("broken"), candidate("flaky"), candidate("healthy"),
        ])
        #expect(recorder.logs.filter { $0.hasPrefix("failure ") } == [
            "failure broken: weights corrupted (stub)",
            "failure flaky: decode produced no frames (stub)",
        ])
    }

    @Test("self-test runs once per LOADED model, not for skipped/failed ones")
    func selfTestRunsPerLoadedModel() async {
        let recorder = PreloadRecorder()
        let preloader = StartupPreloader(
            deps: makeDeps(
                recorder: recorder,
                freeMemoryGb: 8,
                loadError: { $0 == "broken" ? PreloadStubError.loadExploded : nil },
                selfTest: true))

        let summary = await preloader.run(candidates: [
            candidate("too-big", requiredGb: 30),
            candidate("broken", requiredGb: 1),
            candidate("healthy", requiredGb: 1),
        ])

        #expect(recorder.selfTests == ["healthy"])
        #expect(summary.loaded == ["healthy"])
    }

    @Test("self-test failure fail-open: telemetry fires, model stays loaded, no retire")
    func selfTestFailureFailOpen() async {
        let recorder = PreloadRecorder()
        let preloader = StartupPreloader(
            deps: makeDeps(
                recorder: recorder,
                selfTest: true,
                selfTestError: { $0 == "flaky" ? PreloadStubError.selfTestExploded : nil }))

        let summary = await preloader.run(candidates: [candidate("flaky"), candidate("healthy")])

        #expect(summary.selfTestFailed == ["flaky"])
        #expect(summary.loaded == ["flaky", "healthy"])  // fail-open: still advertised
        #expect(summary.retired.isEmpty)
        #expect(recorder.retired.isEmpty)
        #expect(recorder.telemetry.count == 1)
        #expect(recorder.telemetry.first?.model == "flaky")
        #expect(recorder.telemetry.first?.message.contains("no frames") == true)
    }

    @Test("self-test failure fail-closed: model retired and dropped from loaded")
    func selfTestFailureFailClosed() async {
        let recorder = PreloadRecorder()
        let preloader = StartupPreloader(
            deps: makeDeps(
                recorder: recorder,
                selfTest: true,
                selfTestError: { $0 == "flaky" ? PreloadStubError.selfTestExploded : nil },
                selfTestFailClosed: true))

        let summary = await preloader.run(candidates: [candidate("flaky"), candidate("healthy")])

        #expect(summary.selfTestFailed == ["flaky"])
        #expect(summary.retired == ["flaky"])
        #expect(summary.loaded == ["healthy"])
        #expect(recorder.retired == ["flaky"])
        #expect(recorder.telemetry.count == 1)
    }

    @Test("the shape warmup follows each passing self-test, before the next load")
    func shapeWarmupFollowsPassingSelfTests() async {
        for failClosed in [false, true] {
            let recorder = PreloadRecorder()
            let summary = await StartupPreloader(deps: makeDeps(
                recorder: recorder,
                loadError: { $0 == "broken" ? PreloadStubError.loadExploded : nil },
                selfTest: true,
                selfTestError: { $0 == "flaky" ? PreloadStubError.selfTestExploded : nil },
                selfTestFailClosed: failClosed,
                shapeWarmup: true)).run(candidates: [candidate("first"), candidate("broken"),
                    candidate("flaky"), candidate("last")])

            #expect(recorder.events == ["load:first", "selftest:first", "warmup:first", "load:broken",
                "load:flaky", "selftest:flaky", "load:last", "selftest:last", "warmup:last"])
            #expect(summary.loaded == (failClosed ? ["first", "last"] : ["first", "flaky", "last"]))
        }
    }

    @Test("without a self-test each loaded model warms right after its load")
    func shapeWarmupFollowsLoadWithoutSelfTest() async {
        let recorder = PreloadRecorder()
        _ = await StartupPreloader(deps: makeDeps(
            recorder: recorder, freeMemoryGb: 8,
            loadError: { $0 == "broken" ? PreloadStubError.loadExploded : nil },
            shapeWarmup: true)).run(candidates: [candidate("too-big", requiredGb: 30),
                candidate("broken"), candidate("healthy")])

        #expect(recorder.events == ["load:broken", "load:healthy", "warmup:healthy"])
    }

    @Test("cancellation stops the run between candidates")
    func cancellationStopsRun() async {
        let recorder = PreloadRecorder()
        let gate = PreloadGate()
        let deps = StartupPreloader.Dependencies(
            freeMemoryGb: { 1_000 },
            load: { id in
                recorder.recordLoad(id)
                gate.signal()
                // Park until cancelled.
                while true {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .milliseconds(5))
                }
            },
            log: { line in recorder.recordLog(line) }
        )
        let preloader = StartupPreloader(deps: deps)

        let driver = Task { await preloader.run(candidates: [candidate("first"), candidate("second")]) }
        await gate.wait()
        driver.cancel()
        let summary = await driver.value

        #expect(recorder.loads == ["first"])
        #expect(summary.loaded.isEmpty)
    }
}

// MARK: - ProviderLoop plan + gate

private func preloadModelInfo(_ id: String, memoryGb: Double) -> ModelInfo {
    ModelInfo(
        id: id,
        // Supported family (the v0.7.5 advertise gate drops adapterless types).
        modelType: "gemma4",
        parameters: nil,
        quantization: "4bit",
        sizeBytes: UInt64(memoryGb * 1_000_000_000),
        estimatedMemoryGb: memoryGb
    )
}

private func makePreloadLoop(
    models: [ModelInfo],
    backend: BackendSettings,
    loadedModelsFile: URL? = nil
) async throws -> ProviderLoop {
    let config = ProviderLoopConfig(
        coordinatorURL: "ws://127.0.0.1:0/ignored",
        hardware: HardwareInfo(
            machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
            memoryGb: 128, memoryAvailableGb: 124,
            cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
            gpuCores: 40, memoryBandwidthGbs: 546
        ),
        models: models,
        config: ProviderConfig(
            provider: ProviderSettings(name: "startup-preload-test", memoryReserveGB: 1),
            backend: backend,
            coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60)
        )
    )
    let loop = try ProviderLoop(config: config, attestationSigner: nil)
    if let loadedModelsFile {
        await loop.setLoadedModelsFileForTesting(loadedModelsFile)
    } else {
        // Point the default at a throwaway location so plan tests never read
        // the developer machine's real ~/.darkbloom/loaded-models.json.
        await loop.setLoadedModelsFileForTesting(
            FileManager.default.temporaryDirectory
                .appendingPathComponent("darkbloom-preload-tests", isDirectory: true)
                .appendingPathComponent("\(UUID().uuidString).json"))
    }
    await loop.setDaemonStateFileForTesting(
        FileManager.default.temporaryDirectory
            .appendingPathComponent("darkbloom-preload-tests", isDirectory: true)
            .appendingPathComponent("\(UUID().uuidString)-state.json"))
    // Deterministic admission for gate tests (the real probe reads live memory).
    await loop.setStartupPreloadFreeMemoryOverrideForTesting({ 1_000 })
    return loop
}

@Suite("ProviderLoop startup preload plan")
struct StartupPreloadPlanTests {

    @Test("configured preload_models keeps operator order, filters unknown ids, dedups")
    func planUsesConfiguredOrder() async throws {
        let loop = try await makePreloadLoop(
            models: [
                preloadModelInfo("small-1b", memoryGb: 2),
                preloadModelInfo("big-26b", memoryGb: 30),
            ],
            backend: BackendSettings(
                maxModelSlots: 3,
                preloadModels: ["small-1b", "not-installed", "big-26b", "small-1b"]))

        let plan = await loop.startupPreloadPlanForTesting()

        #expect(plan.map(\.modelId) == ["small-1b", "big-26b"])
        // Admission requirement = weights + serve headroom (strictly more than
        // the raw weights).
        #expect(plan.allSatisfy { $0.requiredGb > 0 })
        let small = try #require(plan.first)
        #expect(small.requiredGb > 2)
    }

    @Test("empty preload_models defaults to the persisted set, biggest first")
    func planDefaultsToPersistedBiggestFirst() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("darkbloom-preload-tests", isDirectory: true)
            .appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        LoadedModelsStore.write(["small-1b", "big-26b"], to: file)

        let loop = try await makePreloadLoop(
            models: [
                preloadModelInfo("small-1b", memoryGb: 2),
                preloadModelInfo("big-26b", memoryGb: 30),
            ],
            backend: BackendSettings(maxModelSlots: 3),
            loadedModelsFile: file)

        let plan = await loop.startupPreloadPlanForTesting()

        #expect(plan.map(\.modelId) == ["big-26b", "small-1b"])
    }

    @Test("a fresh start preloads selected models under every idle policy", arguments: [UInt64(0), 45, 60])
    func freshStartPreloadsSelection(idleMinutes: UInt64) async throws {
        let recorder = PreloadRecorder()
        let loop = try await makePreloadLoop(
            models: [
                preloadModelInfo("a", memoryGb: 2),
                preloadModelInfo("b", memoryGb: 2),
            ],
            backend: BackendSettings(idleTimeoutMins: idleMinutes, startupSelftest: false))
        await loop.setStartupPreloadLoadOverrideForTesting { recorder.recordLoad($0) }

        let outcome = await loop.runStartupPreloadGateForTesting()

        #expect(outcome == .warm)
        #expect(recorder.loads == ["a", "b"])
    }

    @Test("the default idle policy keeps previously loaded models first and fills unused slots")
    func defaultPolicyExtendsPersistedSet() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("darkbloom-preload-tests", isDirectory: true)
            .appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        LoadedModelsStore.write(["b"], to: file)

        let loop = try await makePreloadLoop(
            models: [
                preloadModelInfo("a", memoryGb: 2),
                preloadModelInfo("b", memoryGb: 2),
                preloadModelInfo("c", memoryGb: 2),
            ],
            backend: BackendSettings(maxModelSlots: 2),
            loadedModelsFile: file)

        let plan = await loop.startupPreloadPlanForTesting()
        #expect(plan.map(\.modelId) == ["b", "a", "c"])
    }

    @Test("an explicit preload list stays authoritative under the default idle policy")
    func defaultPolicyHonorsExplicitPreloadList() async throws {
        let loop = try await makePreloadLoop(
            models: [
                preloadModelInfo("a", memoryGb: 2),
                preloadModelInfo("b", memoryGb: 2),
            ],
            backend: BackendSettings(preloadModels: ["b"]))

        let plan = await loop.startupPreloadPlanForTesting()
        #expect(plan.map(\.modelId) == ["b"])
    }

    @Test("plan retains overflow candidates to backfill failed loads")
    func planKeepsOverflowCandidates() async throws {
        let loop = try await makePreloadLoop(
            models: [
                preloadModelInfo("a", memoryGb: 2),
                preloadModelInfo("b", memoryGb: 2),
            ],
            backend: BackendSettings(
                maxModelSlots: 1,
                preloadModels: ["a", "b"]))

        let plan = await loop.startupPreloadPlanForTesting()

        #expect(plan.map(\.modelId) == ["a", "b"])
    }

    @Test("no selected, persisted, or configured models means nothing to preload")
    func emptyPlanWhenNoModels() async throws {
        let loop = try await makePreloadLoop(
            models: [],
            backend: BackendSettings())

        let plan = await loop.startupPreloadPlanForTesting()
        #expect(plan.isEmpty)

        let outcome = await loop.runStartupPreloadGateForTesting()
        #expect(outcome == .nothingToPreload)
    }
}

@Suite("ProviderLoop startup preload gate")
struct StartupPreloadGateTests {

    @Test("cancelling a scheduled serve leaves the preload gate before registration")
    func gateCancellationStopsRegistration() async throws {
        let releaseLoad = PreloadGate()
        defer { releaseLoad.signal() }
        let loop = try await makePreloadLoop(
            models: [preloadModelInfo("a", memoryGb: 2)],
            backend: BackendSettings(
                preloadModels: ["a"], startupPreloadTimeoutSecs: 30,
                startupSelftest: false))
        await loop.setStartupPreloadLoadOverrideForTesting { _ in
            await releaseLoad.wait()
        }

        let serve = Task { await loop.runStartupPreloadGateForTesting() }
        var waited = 0
        while !(await loop.startupPreloadTaskRunningForTesting()), waited < 100 {
            try await Task.sleep(for: .milliseconds(10))
            waited += 1
        }
        #expect(await loop.startupPreloadTaskRunningForTesting())
        serve.cancel()

        let outcome = await withTaskGroup(
            of: ProviderLoop.StartupPreloadGateOutcome?.self
        ) { group in
            group.addTask { await serve.value }
            group.addTask {
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return nil }
                releaseLoad.signal() // fail-safe: unwind a regressed gate
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        #expect(outcome == .cancelled)
    }

    @Test("startup_preload = false disables the gate entirely")
    func gateDisabledByConfig() async throws {
        let loop = try await makePreloadLoop(
            models: [preloadModelInfo("a", memoryGb: 2)],
            backend: BackendSettings(startupPreload: false, preloadModels: ["a"]))

        let outcome = await loop.runStartupPreloadGateForTesting()
        #expect(outcome == .disabled)
    }

    @Test("a short sample releases retained KV segments before the preload skips")
    func shortSampleReleasesRetainedSegmentsBeforeSkipping() async throws {
        let recorder = PreloadRecorder()
        let loop = try await makePreloadLoop(
            models: [preloadModelInfo("a", memoryGb: 2)],
            backend: BackendSettings(preloadModels: ["a"], startupSelftest: false))
        await loop.setStartupPreloadFreeMemoryOverrideForTesting({ 0 })
        await loop.setStartupPreloadLoadOverrideForTesting({ id in recorder.recordLoad(id) })
        let engine = try RetainingEngineStub()
        #expect(engine.parkedBytes > 0)
        let steps = engine.start()
        defer { steps.cancel() }

        _ = await loop.runStartupPreloadGateForTesting()
        #expect(recorder.loads.isEmpty, "the pinned sample stays short, so the candidate is skipped")
        #expect(engine.parkedBytes == 0)
    }

    @Test("registration is deferred until warm when the preload beats the timeout")
    func gateWarmWithinTimeout() async throws {
        let recorder = PreloadRecorder()
        let loop = try await makePreloadLoop(
            models: [
                preloadModelInfo("a", memoryGb: 2),
                preloadModelInfo("b", memoryGb: 2),
            ],
            backend: BackendSettings(
                preloadModels: ["a", "b"],
                startupPreloadTimeoutSecs: 30,
                startupSelftest: false))
        await loop.setStartupPreloadLoadOverrideForTesting({ id in
            try await Task.sleep(for: .milliseconds(50))
            recorder.recordLoad(id)
        })

        let outcome = await loop.runStartupPreloadGateForTesting()

        // The gate resolving IS the registration readiness signal: run()
        // creates the coordinator client (and therefore registers) strictly
        // after this call returns.
        #expect(outcome == .warm)
        #expect(recorder.loads == ["a", "b"])
    }

    @Test("gate proceeds at the timeout; loads continue in the background")
    func gateTimesOutAndContinuesInBackground() async throws {
        let recorder = PreloadRecorder()
        let releaseLoad = PreloadGate()
        let loop = try await makePreloadLoop(
            models: [preloadModelInfo("a", memoryGb: 2)],
            backend: BackendSettings(
                preloadModels: ["a"],
                startupPreloadTimeoutSecs: 1,  // minimum configurable gate
                startupSelftest: false))
        let stateFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("darkbloom-preload-tests", isDirectory: true)
            .appendingPathComponent("\(UUID().uuidString)-state.json")
        defer { try? FileManager.default.removeItem(at: stateFile) }
        await loop.setDaemonStateFileForTesting(stateFile)
        // EVENT-DRIVEN, not timer-vs-timer. This used to race a 1s gate
        // against a 3s scripted load and assert the gate's wall-clock
        // elapsed stayed under 2.8s — which measured the machine's
        // scheduler, not the gate: under full-suite load either timer's
        // wakeup could stretch past the margin and flip the outcome (the
        // elapsed bound was the suite's reliable flake). The load now PARKS
        // on an async gate the test releases only after the outcome is
        // asserted, so "the gate released while the load was still running"
        // is guaranteed by construction and no wall-clock number is
        // asserted at all. The only timer left is the gate's own 1s
        // timeout — the production code under test.
        await loop.setStartupPreloadLoadOverrideForTesting({ id in
            await releaseLoad.wait()
            recorder.recordLoad(id)
        })

        // FAIL-SAFE, independent of the code under test: the load stays
        // parked until AFTER the outcome is asserted, so if the production
        // 1s gate timeout regresses and never fires, the gate call would
        // await forever and turn that regression into a suite-level hang
        // (the CI step has no shorter timeout of its own). Race the gate
        // against a 30s deadline — comfortably above the 1s production
        // bound. When the deadline wins it releases the parked load (so the
        // hung gate can unwind through the warm path and the task group can
        // drain) and the test fails promptly with a clear message. The
        // deadline arm signals ONLY on a genuine 30s elapse: on the normal
        // path its sleep is cancelled and it exits without touching
        // releaseLoad, keeping the loads-empty assertion below race-free.
        let raced = await withTaskGroup(
            of: ProviderLoop.StartupPreloadGateOutcome?.self
        ) { group in
            group.addTask { await loop.runStartupPreloadGateForTesting() }
            group.addTask {
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch {
                    return nil  // gate resolved first; deadline cancelled
                }
                releaseLoad.signal()
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let outcome = raced else {
            Issue.record(
                "startup preload gate did not resolve within the 30s test fail-safe — the production 1s gate timeout never fired. Failing instead of hanging the suite; the parked load was force-released so the run can unwind.")
            return
        }

        // Availability beats perfection: the gate released while the load
        // (still parked on releaseLoad) provably had not finished.
        #expect(outcome == .timedOut)
        #expect(recorder.loads.isEmpty)
        #expect(DaemonStateFile.read(from: stateFile)?.startupPreloadPendingModels == ["a"])
        #expect(DaemonStateFile.read(from: stateFile)?.capacity == nil)
        #expect(DaemonStateFile.read(from: stateFile)?.loadTransitionActive == true)

        // The driver keeps warming in the background after the gate released.
        releaseLoad.signal()
        var waited = 0
        while recorder.loads.isEmpty, waited < 200 {
            try await Task.sleep(for: .milliseconds(50))
            waited += 1
        }
        #expect(recorder.loads == ["a"])

        // And the driver handle clears once done.
        waited = 0
        while await loop.startupPreloadTaskRunningForTesting(), waited < 200 {
            try await Task.sleep(for: .milliseconds(20))
            waited += 1
        }
        #expect(await loop.startupPreloadTaskRunningForTesting() == false)
        #expect(DaemonStateFile.read(from: stateFile)?.startupPreloadPendingModels == [])
        #expect(DaemonStateFile.read(from: stateFile)?.loadTransitionActive == false)
    }

    @Test("fail-closed self-test failure retires the model from the advertised set")
    func gateFailClosedSelfTestRetires() async throws {
        let loop = try await makePreloadLoop(
            models: [
                preloadModelInfo("flaky", memoryGb: 2),
                preloadModelInfo("healthy", memoryGb: 2),
            ],
            backend: BackendSettings(
                preloadModels: ["flaky", "healthy"],
                startupPreloadTimeoutSecs: 30,
                startupSelftest: true,
                startupSelftestFailClosed: true))
        await loop.setStartupPreloadLoadOverrideForTesting({ _ in })
        await loop.setStartupSelfTestOverrideForTesting({ id in
            if id == "flaky" { throw PreloadStubError.selfTestExploded }
            return .milliseconds(1)
        })

        let outcome = await loop.runStartupPreloadGateForTesting()

        #expect(outcome == .warm)
        // Registration filters loopConfig.models through the advertised set,
        // so the retired build is never announced to the coordinator.
        #expect(await loop.isModelAdvertised("flaky") == false)
        #expect(await loop.isModelAdvertised("healthy") == true)
    }

    @Test("fail-open (default) self-test failure keeps the model advertised")
    func gateFailOpenSelfTestKeepsModel() async throws {
        let loop = try await makePreloadLoop(
            models: [preloadModelInfo("flaky", memoryGb: 2)],
            backend: BackendSettings(
                preloadModels: ["flaky"],
                startupPreloadTimeoutSecs: 30,
                startupSelftest: true))
        await loop.setStartupPreloadLoadOverrideForTesting({ _ in })
        await loop.setStartupSelfTestOverrideForTesting({ _ in
            throw PreloadStubError.selfTestExploded
        })

        let outcome = await loop.runStartupPreloadGateForTesting()

        #expect(outcome == .warm)
        #expect(await loop.isModelAdvertised("flaky") == true)
    }

    @Test("self-test decode on a model without a live slot fails cleanly")
    func selfTestWithoutSlotThrows() async throws {
        let loop = try await makePreloadLoop(
            models: [preloadModelInfo("a", memoryGb: 2)],
            backend: BackendSettings())

        await #expect(throws: InferenceError.self) {
            _ = try await loop.runStartupSelfTestDecode(modelId: "a")
        }
    }
}

// MARK: - No-evict enforcement (production ensureModelLoaded path)

/// Stub tokenizer/model/container so real `ModelSlot`s can exist without
/// weights (file-private copy of the LoadedModelsStoreTests pattern).
private struct NoEvictStubTokenizer: MLXLMCommon.Tokenizer {
    func encode(text: String, addSpecialTokens: Bool) -> [Int] { [0] }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { "" }
    func convertTokenToId(_ token: String) -> Int? { nil }
    func convertIdToToken(_ id: Int) -> String? { nil }
    var bosToken: String? { nil }
    var eosToken: String? { nil }
    var unknownToken: String? { nil }
    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] { [0] }
}

private final class NoEvictStubLanguageModel: Module, LanguageModel {
    func prepare(_ input: LMInput, cache: [KVCache], state: LMOutput.State?, prefill: PrefillParameters) throws
        -> PrepareResult {
        .tokens(input.text)
    }
    func newCache(parameters: GenerateParameters?) -> [KVCache] { [] }
}

private struct NoEvictStubProcessorError: Error {}
private struct NoEvictStubProcessor: UserInputProcessor {
    func prepare(input: UserInput) async throws -> LMInput {
        throw NoEvictStubProcessorError()
    }
}

private func makeNoEvictStubContainer() -> ModelContainer {
    ModelContainer(
        context: ModelContext(
            configuration: ModelConfiguration(id: "test/stub-model"),
            model: NoEvictStubLanguageModel(),
            processor: NoEvictStubProcessor(),
            tokenizer: NoEvictStubTokenizer()
        ))
}

/// Deterministic gate inside the funnel's catalog lookup: `cachedModel`
/// blocks until released, giving load-lifecycle tests a controllable
/// suspension point inside the MTP preparation await.
private actor PreloadRaceGateCatalog: SpecDecCatalogLooking {
    private var entered: CheckedContinuation<Void, Never>?
    private var release: CheckedContinuation<CatalogModel?, Never>?
    private(set) var cachedCalls = 0

    func cachedModel(id: String) async -> CatalogModel? {
        cachedCalls += 1
        entered?.resume()
        entered = nil
        return await withCheckedContinuation { release = $0 }
    }

    func model(id: String) async throws -> CatalogModel? { nil }

    func waitUntilEntered() async {
        if cachedCalls > 0 { return }
        await withCheckedContinuation { entered = $0 }
    }

    func releaseGate() {
        release?.resume(returning: nil)
        release = nil
    }
}

/// Create a minimal fake HF-cache snapshot so `ModelScanner.resolveLocalPath`
/// resolves `modelId` (ensureModelLoaded requires an on-disk snapshot BEFORE
/// it reaches the admission gates under test). Returns the `models--...`
/// directory for cleanup.
private func makeFakeHFSnapshot(modelId: String) throws -> URL {
    let cacheDir = ModelScanner.defaultCacheDirectory()
        ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/huggingface/hub", isDirectory: true)
    let modelDir = cacheDir.appendingPathComponent(
        "models--\(modelId.replacingOccurrences(of: "/", with: "--"))", isDirectory: true)
    let snapshot = modelDir
        .appendingPathComponent("snapshots", isDirectory: true)
        .appendingPathComponent("main", isDirectory: true)
    try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: snapshot.appendingPathComponent("config.json"))
    return modelDir
}

@Suite("Startup preload no-evict enforcement (production load path)")
struct StartupPreloadNoEvictTests {

    @Test("the production startup self-test never seeds a tiny-prompt performance estimate")
    func startupSelfTestDoesNotPublishThroughput() async throws {
        let model = "startup-rate-fixture"
        let loop = try await makePreloadLoop(models: [preloadModelInfo(model, memoryGb: 0.01)],
            backend: BackendSettings())
        let engine = PrefillScriptEngine()
        let tokenizer = TokenizerHandle(PrefillStubTokenizer())
        let bridge = EngineV2Bridge(engine: engine, modelId: model,
            tokenizer: tokenizer, eosTokenIds: [])
        await loop.installModelSlotForTesting(modelId: model,
            container: makeNoEvictStubContainer(), tokenizer: tokenizer, engineV2: bridge)
        let selfTest = Task { try await loop.runStartupSelfTestDecode(modelId: model) }
        let deadline = ContinuousClock.now + .seconds(5)
        while engine.continuations.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        let continuation = try #require(engine.continuations.first)
        engine.completeColdPrefill(milliseconds: 10)
        continuation.yield(.delta(text: "x", tokens: [11], logprobs: nil))
        continuation.yield(.finished(reason: .length,
            usage: CBv2Usage(promptTokens: 3, completionTokens: 1)))
        continuation.finish()
        _ = try await selfTest.value
        let capacity = await bridge.backendSlotCapacity()
        #expect(capacity.observedPrefillTps == 0)
        #expect(capacity.observedDecodeTps == 0)
        #expect(capacity.performanceMeasurements?.isolatedPrefill == nil)
        await bridge.shutdown()
    }

    private func installStubSlot(_ loop: ProviderLoop, _ id: String) async {
        await loop.installModelSlotForTesting(
            modelId: id,
            container: makeNoEvictStubContainer(),
            tokenizer: TokenizerHandle(NoEvictStubTokenizer()),
            engineV2: makeInertStubBridge(modelId: id).bridge
        )
    }

    @Test("termination wakes the startup gate and tears down earlier warm slots")
    func preRegistrationDrainUnloadsCompletedPreloads() async throws {
        let releaseLoad = PreloadGate()
        defer { releaseLoad.signal() }
        let loop = try await makePreloadLoop(
            models: [
                preloadModelInfo("warm", memoryGb: 0.01),
                preloadModelInfo("pending", memoryGb: 0.01),
            ],
            backend: BackendSettings(
                maxModelSlots: 2, preloadModels: ["pending"],
                startupPreloadTimeoutSecs: 30, startupSelftest: false))
        await installStubSlot(loop, "warm")
        await loop.setStartupPreloadLoadOverrideForTesting { _ in
            await releaseLoad.wait()
        }

        let gate = Task { await loop.runStartupPreloadGateForTesting() }
        var waited = 0
        while !(await loop.startupPreloadTaskRunningForTesting()), waited < 100 {
            try await Task.sleep(for: .milliseconds(10))
            waited += 1
        }
        #expect(await loop.startupPreloadTaskRunningForTesting())
        let stop = Task { await loop.drainAndShutdown(timeoutSeconds: 2) }

        // The lifecycle drain wakes the gate before the parked load is
        // released; the stop then awaits that load and unloads the warm slot.
        #expect(await gate.value == .cancelled)
        releaseLoad.signal()
        #expect(await stop.value)
        #expect(await loop.modelSlots.isEmpty)
        #expect(await loop.state.warmModels.isEmpty)
    }

    @Test("provider concurrent same-model load rechecks residency after MTP preparation")
    func providerPreparationRaceRechecksResidency() async throws {
        let fakeId = "darkbloom-tests/loop-race-\(UUID().uuidString.prefix(8))"
        let fakeDir = try makeFakeHFSnapshot(modelId: fakeId)
        defer { try? FileManager.default.removeItem(at: fakeDir) }

        let loop = try await makePreloadLoop(
            models: [preloadModelInfo(fakeId, memoryGb: 0.01)],
            backend: BackendSettings(maxModelSlots: 3, mtpMode: .on))
        let gate = PreloadRaceGateCatalog()
        await loop.setSpecDecFunnelForTesting(SpecDecArtifactFunnel(
            resolver: SpecDecResolver(), catalog: gate))

        let load = Task { try await loop.ensureModelLoaded(modelId: fakeId) }
        await gate.waitUntilEntered()

        // The load task is now suspended inside the MTP preparation await,
        // PAST the initial residency/loading checks. Install the slot exactly
        // as a concurrent same-model load that ran to completion would.
        await installStubSlot(loop, fakeId)
        await gate.releaseGate()

        // Without the post-preparation recheck, the continuation starts a
        // SECOND load of the resident model and throws on the fake
        // snapshot's unloadable weights.
        try await load.value
        #expect(await loop.outstandingKVReservationBytesForTesting() == 0)
        let resident = await loop.modelSlots.keys.sorted()
        #expect(resident == [fakeId])
    }

    @Test("slot-cap: no-evict load refuses instead of evicting an idle resident model")
    func slotCapNoEvictRefuses() async throws {
        let fakeId = "darkbloom-tests/noevict-slot-\(UUID().uuidString.prefix(8))"
        let fakeDir = try makeFakeHFSnapshot(modelId: fakeId)
        defer { try? FileManager.default.removeItem(at: fakeDir) }

        let loop = try await makePreloadLoop(
            models: [
                preloadModelInfo("stub-a", memoryGb: 0.01),
                preloadModelInfo("stub-b", memoryGb: 0.01),
                preloadModelInfo(fakeId, memoryGb: 0.01),
            ],
            backend: BackendSettings(maxModelSlots: 2))
        await installStubSlot(loop, "stub-a")
        await installStubSlot(loop, "stub-b")

        // Both resident models are idle and WOULD be evictable — the no-evict
        // load must refuse (503-shaped "slot" capacity error), not churn one.
        do {
            try await loop.ensureModelLoaded(modelId: fakeId, allowEviction: false)
            Issue.record("expected the no-evict load to throw at the slot cap")
        } catch let InferenceError.invalidModelDirectory(message) {
            #expect(message.contains("slot"))
            #expect(ProviderLoop.loadErrorStatusCode(for: InferenceError.invalidModelDirectory(message)) == 503)
        }

        let resident = await loop.modelSlots.keys.sorted()
        #expect(resident == ["stub-a", "stub-b"])

        // Contrast: the default (live-traffic) path evicts the idle LRU slot.
        // The load then proceeds and fails on the fake weights — irrelevant
        // here; the point is that eviction HAPPENED with the default policy
        // and did NOT with allowEviction: false.
        do {
            try await loop.ensureModelLoaded(modelId: fakeId)
            Issue.record("expected the fake-weights load to fail after eviction")
        } catch {
            // expected: fake snapshot has no loadable weights
        }
        let after = await loop.modelSlots.keys.sorted()
        #expect(after.count == 1, "default policy should have evicted one idle model, got \(after)")
    }

    @Test("memory: no-evict load fails with a WARN-able error, resident model untouched")
    func memoryNoEvictRefuses() async throws {
        let fakeId = "darkbloom-tests/noevict-mem-\(UUID().uuidString.prefix(8))"
        let fakeDir = try makeFakeHFSnapshot(modelId: fakeId)
        defer { try? FileManager.default.removeItem(at: fakeDir) }

        let loop = try await makePreloadLoop(
            models: [
                preloadModelInfo("stub-a", memoryGb: 0.01),
                // Impossible footprint: the memory gate must refuse without
                // touching the idle (evictable) resident model.
                preloadModelInfo(fakeId, memoryGb: 100_000),
            ],
            backend: BackendSettings(maxModelSlots: 3))
        await installStubSlot(loop, "stub-a")

        do {
            try await loop.ensureModelLoaded(modelId: fakeId, allowEviction: false)
            Issue.record("expected the no-evict load to throw at the memory gate")
        } catch let InferenceError.modelLoadFailed(message) {
            #expect(message.contains("without evicting"))
        }

        let resident = await loop.modelSlots.keys.sorted()
        #expect(resident == ["stub-a"])
    }
}

// MARK: - Post-registration fail-closed retirement (end-to-end)

@Suite("Startup preload post-registration retirement", .serialized)
struct StartupPreloadPostRegistrationRetirementTests {

    @Test("fail-closed retirement after registration re-registers without the retired model")
    func postRegistrationRetirementReRegistersWithoutModel() async throws {
        let mock = MockCoordinator()
        let baseURL = try await mock.start()
        defer { Task { await mock.shutdown() } }

        // A REAL CoordinatorClient connected to the mock — the same
        // registration path production uses. Its advertised store is what
        // sendRegistration reads, so the retirement must shrink it AND force
        // a reconnect for the coordinator to learn about the removal.
        let keys = NodeKeyPair.generate()
        let client = CoordinatorClient(
            config: CoordinatorClientConfig(
                url: baseURL.mockProviderWebSocketURL(),
                hardware: HardwareInfo(
                    machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
                    memoryGb: 128, memoryAvailableGb: 124,
                    cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
                    gpuCores: 40, memoryBandwidthGbs: 546
                ),
                models: [
                    preloadModelInfo("flaky", memoryGb: 2),
                    preloadModelInfo("healthy", memoryGb: 2),
                ],
                backendName: "mlx-swift",
                heartbeatInterval: 60,
                publicKey: keys.publicKeyBase64
            ),
            stats: AtomicProviderStats(),
            state: ProviderState()
        )
        let (events, _) = await client.start()
        for await event in events { if case .connected = event { break } }
        defer { Task { await client.shutdown() } }

        let first = try await mock.awaitFirstRegister(timeout: .seconds(10))
        let firstRegister = try #require(first)
        #expect(firstRegister.models.map(\.id).sorted() == ["flaky", "healthy"])

        // Simulate the timed-out-gate world: the client is live (registration
        // already announced flaky) when the self-test retires it fail-closed.
        let loop = try await makePreloadLoop(
            models: [
                preloadModelInfo("flaky", memoryGb: 2),
                preloadModelInfo("healthy", memoryGb: 2),
            ],
            backend: BackendSettings(
                preloadModels: ["flaky", "healthy"],
                startupPreloadTimeoutSecs: 30,
                startupSelftest: true,
                startupSelftestFailClosed: true))
        await loop.setCoordinatorClientForTesting(client)
        await loop.finishPlannedReconnect()
        let reader = Task {
            for await event in events {
                switch event {
                case .drainAck(let id): await client.completeDrainAcknowledgement(id)
                case .connected: await loop.finishPlannedReconnect()
                default: break
                }
            }
        }
        defer { reader.cancel() }
        await loop.setStartupPreloadLoadOverrideForTesting({ _ in })
        await loop.setStartupSelfTestOverrideForTesting({ id in
            if id == "flaky" { throw PreloadStubError.selfTestExploded }
            return .milliseconds(1)
        })

        _ = await loop.runStartupPreloadGateForTesting()

        // Retirement must have shrunk the client's advertised store and
        // forced a reconnect whose fresh register no longer announces flaky.
        let snap = try await mock.waitForSnapshot(timeout: .seconds(10)) { $0.registers.count >= 2 }
        let registers = try #require(snap).registers
        #expect(snap?.drainBarriers.count == 1)
        let second = try #require(registers.last)
        #expect(!second.models.map(\.id).contains("flaky"))
        #expect(second.models.map(\.id).contains("healthy"))
        #expect(await client.currentAdvertisedModels().map(\.id) == ["healthy"])
    }
}

@Test("selected MiMo full LOAD price closes only the causal 182.85–199.67 GiB preload gap")
func mimoStartupUsesFullLoadNotSteadyResidencyAndStillRejectsOverBudget() async {
    let info = MiMoDiscoveryFixture.selectedArithmeticInfo()
    let headroom = 6.5
    let oldRequired = ModelLoadAdmission.requiredToLoadGb(
        weightsGb: MiMoDiscoveryFixture.oldLoadGiB, headroomGb: headroom)
    let required = ModelLoadAdmission.requiredToLoadGb(weightsGb: info.estimatedMemoryGb, headroomGb: headroom)
    #expect(abs(required - 182.85009114444256) < 0.000000001)
    #expect(abs(oldRequired - 199.6718770172447) < 0.000000001)
    for free in [179.0, 182.0, 183.0, 190.0, 199.0, 200.0] {
        let oldRecord = PreloadRecorder(), actualRecord = PreloadRecorder()
        let old = StartupPreloader(deps: .init(freeMemoryGb: { free },
            load: { oldRecord.recordLoad($0) }))
        let actual = StartupPreloader(deps: .init(freeMemoryGb: { free },
            load: { actualRecord.recordLoad($0) }))
        let oldResult = await old.run(candidates: [.init(modelId: info.id, requiredGb: oldRequired)])
        let result = await actual.run(candidates: [.init(modelId: info.id, requiredGb: required)])
        #expect(oldRecord.loads == (free >= oldRequired ? [info.id] : []))
        #expect(actualRecord.loads == (free >= required ? [info.id] : []))
        #expect(oldResult.skippedInsufficientMemory == (free < oldRequired ? [info.id] : []))
        #expect(result.skippedInsufficientMemory == (free < required ? [info.id] : []))
        #expect(result.failed.isEmpty)
    }
    // Same full LOAD quote, still a new live headroom decision; never preserve
    // a stale lower floor or replace load-transient bytes with steady weights.
    let record = PreloadRecorder()
    let raised = StartupPreloader(deps: .init(freeMemoryGb: { 183 },
        load: { record.recordLoad($0) },
        currentRequiredGb: { _ in ModelLoadAdmission.requiredToLoadGb(weightsGb: info.estimatedMemoryGb, headroomGb: 8) }))
    let result = await raised.run(candidates: [.init(modelId: info.id, requiredGb: required)])
    #expect(result.skippedInsufficientMemory == [info.id])
    #expect(record.loads.isEmpty)
}

@Test("ProviderLoop startup consumes the genuine strict scanner quote")
func mimoProviderStartupPlanUsesScannerNativeLoad() async throws {
    let root = try MiMoDiscoveryFixture.copyTiny()
    defer { try? FileManager.default.removeItem(at: root) }
    let info = try MiMoDiscoveryFixture.scan(root)
    let loop = try await makePreloadLoop(models: [info], backend: BackendSettings())
    let plan = await loop.startupPreloadPlanForTesting()
    #expect(plan.count == 1)
    #expect(plan.first?.modelId == info.id)
    #expect(plan.first?.requiredGb == ModelLoadAdmission.requiredToLoadGb(
        weightsGb: info.estimatedMemoryGb, headroomGb: 6.5))
}
