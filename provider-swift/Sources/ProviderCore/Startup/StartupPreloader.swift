import Foundation

/// StartupPreloader -- sequential boot-time model preload with memory
/// admission, an optional per-model self-test decode and shape warmup.
///
/// Fixes the fleet-rollover cold-start failure mode: after a release restart
/// the provider used to register (and attract routing) with NOTHING loaded, so
/// first requests paid the full multi-GB weight load + engine build inside a
/// live request — and at a fleet-wide rollover every box was cold at once
/// (first_chunk_timeout storm). This component loads the configured /
/// previously-served model set BEFORE the caller opens the coordinator
/// connection.
///
/// Design rules:
///   * **Sequential.** Loads are serialized (the `ProviderLoop` load gate
///     serializes them anyway); one at a time keeps eviction decisions and
///     memory admission deterministic.
///   * **Preload never evicts.** Each candidate is admitted only if its
///     weights + serve headroom fit what is free RIGHT NOW; otherwise it is
///     skipped with a WARN. Loading a later candidate must never churn out an
///     earlier preloaded model — the lazy-load path remains the fallback for
///     skipped models.
///   * **Failures degrade, never crash.** A failed load or self-test logs,
///     optionally emits telemetry, and moves on. Fail-open is the default: a
///     model whose self-test failed stays advertised (availability beats
///     perfection); `selfTestFailClosed` opts into retiring it.
///
/// All side effects are injected so the sequencing is unit-testable with
/// scripted loaders — no model weights, no network, no MLX.
public struct StartupPreloader: Sendable {

    /// One model to preload: id + the load-gate admission requirement
    /// (weights + serve headroom, same arithmetic as `ModelLoadAdmission`).
    public struct Candidate: Sendable, Equatable {
        public let modelId: String
        public let requiredGb: Double

        public init(modelId: String, requiredGb: Double) {
            self.modelId = modelId
            self.requiredGb = requiredGb
        }
    }

    /// Collaborators the preloader drives. Production wiring lives in
    /// `ProviderLoop+StartupPreload`; tests substitute scripted closures.
    public struct Dependencies: Sendable {
        /// Memory (GB) currently free for a model load (the load-gate view).
        public var freeMemoryGb: @Sendable () async -> Double
        /// Full model load: weights + EngineV2 bridge/warmup
        /// (production: `ensureModelLoaded`).
        public var load: @Sendable (String) async throws -> Void
        /// Optional 1-token decode through the serving path after each load.
        /// nil = self-test disabled. Returns the decode duration.
        public var selfTest: (@Sendable (String) async throws -> Duration)?
        /// Optional excluded first-use shape warmup after the load and a
        /// passing self-test, before the next candidate and before the caller
        /// serves: the first routed prompt then finds its kernels compiled.
        public var shapeWarmup: (@Sendable (String) async -> Void)?
        /// When true, a failed self-test retires the model (see `retire`).
        public var selfTestFailClosed: Bool
        /// Retire a model whose self-test failed (fail-closed only):
        /// production unloads it and drops it from the advertised set.
        public var retire: @Sendable (String) async -> Void
        /// Telemetry hook for self-test failures: (modelId, error message).
        public var onSelfTestFailed: @Sendable (String, String) -> Void
        /// Human-readable progress/warning lines.
        public var log: @Sendable (String) -> Void
        /// LIVE per-candidate requirement (GB), consulted at each
        /// admission step. Candidates capture their requiredGb at PLAN
        /// time, but a fail-closed retirement mid-preload can relax the
        /// serving-set activation floor — a later candidate compared
        /// against its stale (larger) figure would be skipped on a box the
        /// refreshed load gate admits. nil (tests/legacy) keeps the
        /// planned figure; a nil RESULT for one id falls back likewise.
        public var currentRequiredGb: (@Sendable (String) async -> Double?)?
        /// Live resident-slot gate. A skipped or failed candidate must not
        /// consume a slot, so plans retain overflow candidates and stop only
        /// when the serving set is actually full.
        public var canLoadMore: (@Sendable () async -> Bool)?
        /// Called when the driver reaches a candidate, including one it later
        /// skips. Lets daemon status distinguish pending startup work from
        /// models that will need a request-time load.
        public var onCandidateStarted: (@Sendable (String) async -> Void)?
        /// Closed-category operational warning; detailed model and memory
        /// values remain in owner-only state/diagnostics, not public logs.
        public var onInsufficientMemory: (@Sendable () -> Void)?
        /// Called right before each load with the candidate after it, for work
        /// that may run beside the load (`StartupWeightReading`).
        public var willLoad: (@Sendable (_ modelId: String, _ next: String?) async -> Void)?
        /// Returns memory a load reclaims without evicting (retained free KV
        /// segments, MLX's buffer cache) before a candidate is skipped; the
        /// requirement and free memory are then sampled again.
        public var reclaimBeforeSkip: (@Sendable () async -> Void)?
        /// Sees each failed load or self-test (modelId, error); production
        /// prints the GLM wired-limit fix for a Metal out-of-memory failure.
        public var onFailure: @Sendable (String, any Error) -> Void

        public init(
            freeMemoryGb: @escaping @Sendable () async -> Double,
            load: @escaping @Sendable (String) async throws -> Void,
            selfTest: (@Sendable (String) async throws -> Duration)? = nil,
            shapeWarmup: (@Sendable (String) async -> Void)? = nil,
            selfTestFailClosed: Bool = false,
            retire: @escaping @Sendable (String) async -> Void = { _ in },
            onSelfTestFailed: @escaping @Sendable (String, String) -> Void = { _, _ in },
            log: @escaping @Sendable (String) -> Void = { _ in },
            currentRequiredGb: (@Sendable (String) async -> Double?)? = nil,
            canLoadMore: (@Sendable () async -> Bool)? = nil,
            onCandidateStarted: (@Sendable (String) async -> Void)? = nil,
            onInsufficientMemory: (@Sendable () -> Void)? = nil,
            willLoad: (@Sendable (_ modelId: String, _ next: String?) async -> Void)? = nil,
            reclaimBeforeSkip: (@Sendable () async -> Void)? = nil,
            onFailure: @escaping @Sendable (String, any Error) -> Void = { modelId, error in
                GLM5NextWiredLimitNotice.report(error, modelID: modelId)
            }
        ) {
            self.freeMemoryGb = freeMemoryGb
            self.load = load
            self.selfTest = selfTest
            self.shapeWarmup = shapeWarmup
            self.selfTestFailClosed = selfTestFailClosed
            self.retire = retire
            self.onSelfTestFailed = onSelfTestFailed
            self.log = log
            self.currentRequiredGb = currentRequiredGb
            self.canLoadMore = canLoadMore
            self.onCandidateStarted = onCandidateStarted
            self.onInsufficientMemory = onInsufficientMemory
            self.willLoad = willLoad
            self.reclaimBeforeSkip = reclaimBeforeSkip
            self.onFailure = onFailure
        }
    }

    /// What happened, for logging and tests. `loaded` lists models resident
    /// at the end of the run (a retired model is moved out of `loaded`).
    public struct Summary: Sendable, Equatable {
        public var loaded: [String] = []
        public var skippedInsufficientMemory: [String] = []
        public var failed: [String] = []
        /// The subset of `failed` the load gate refused for memory.
        public var failedInsufficientMemory: [String] = []
        /// Candidates never tried: the slot cap was reached or the run stopped.
        public var notAttempted: [String] = []
        public var selfTestFailed: [String] = []
        public var retired: [String] = []

        public init() {}
    }

    private let deps: Dependencies

    public init(deps: Dependencies) {
        self.deps = deps
    }

    /// Run the preload sequentially over `candidates` (caller-defined order:
    /// biggest-first for the persisted default, operator order for
    /// `preload_models`). Honors task cancellation between and inside steps.
    public func run(candidates: [Candidate]) async -> Summary {
        var summary = Summary()
        for (index, candidate) in candidates.enumerated() {
            if Task.isCancelled { break }
            if let canLoadMore = deps.canLoadMore, !(await canLoadMore()) {
                summary.notAttempted = candidates[index...].map(\.modelId)
                break
            }
            let modelId = candidate.modelId
            if let onCandidateStarted = deps.onCandidateStarted {
                await onCandidateStarted(modelId)
            }

            // Memory admission WITHOUT eviction (see the design rules above).
            // Requirement recomputed LIVE when the hook is wired: an earlier
            // fail-closed retirement can have relaxed the serving-set floor
            // since plan time. A short sample first gets back what the load
            // gate would reclaim without evicting, as that gate does.
            var requiredGb = await requirement(of: candidate)
            var freeGb = await deps.freeMemoryGb()
            if freeGb < requiredGb, let reclaimBeforeSkip = deps.reclaimBeforeSkip {
                await reclaimBeforeSkip()
                requiredGb = await requirement(of: candidate)
                freeGb = await deps.freeMemoryGb()
            }
            guard freeGb >= requiredGb else {
                deps.onInsufficientMemory?()
                deps.log(
                    "WARN: startup preload skipping '\(modelId)': needs "
                        + "\(Self.gb(requiredGb)) GB, \(Self.gb(freeGb)) GB free — "
                        + "will lazy-load on first request")
                summary.skippedInsufficientMemory.append(modelId)
                continue
            }

            let clock = ContinuousClock()
            let loadStart = clock.now
            await deps.willLoad?(modelId, candidates.dropFirst(index + 1).first?.modelId)
            do {
                try await deps.load(modelId)
                deps.log("startup preload: loaded '\(modelId)' in \(Self.secs(clock.now - loadStart))")
                summary.loaded.append(modelId)
            } catch is CancellationError {
                break
            } catch {
                // The fast pre-check can pass and the authoritative load gate
                // can still refuse after an interleaved load changes memory.
                // The gate and its pending-load rechecks use two bounded
                // insufficient-memory message shapes. Keep public text closed.
                if Self.isInsufficientMemoryLoad(error) {
                    deps.onInsufficientMemory?()
                    summary.failedInsufficientMemory.append(modelId)
                }
                deps.onFailure(modelId, error)
                deps.log(
                    "WARN: startup preload failed for '\(modelId)': "
                        + "\(error.localizedDescription) — will lazy-load on first request")
                summary.failed.append(modelId)
                continue
            }

            guard let selfTest = deps.selfTest else {
                await deps.shapeWarmup?(modelId)
                continue
            }
            let selfTestStart = clock.now
            do {
                let decodeTook = try await selfTest(modelId)
                deps.log(
                    "startup self-test: '\(modelId)' decoded 1 token in \(Self.secs(decodeTook)) "
                        + "(end-to-end \(Self.secs(clock.now - selfTestStart)))")
                // A failed self-test never warms; cancellation stops at the next candidate.
                await deps.shapeWarmup?(modelId)
            } catch is CancellationError {
                break
            } catch {
                summary.selfTestFailed.append(modelId)
                deps.onFailure(modelId, error)
                deps.onSelfTestFailed(modelId, error.localizedDescription)
                if deps.selfTestFailClosed {
                    await deps.retire(modelId)
                    summary.retired.append(modelId)
                    summary.loaded.removeAll { $0 == modelId }
                    deps.log(
                        "WARN: startup self-test failed for '\(modelId)': "
                            + "\(error.localizedDescription) — retired "
                            + "(startup_selftest_fail_closed=true)")
                } else {
                    deps.log(
                        "WARN: startup self-test failed for '\(modelId)': "
                            + "\(error.localizedDescription) — model stays advertised (fail-open)")
                }
            }
        }
        return summary
    }

    /// The live requirement when the hook resolves one, else the planned figure.
    private func requirement(of candidate: Candidate) async -> Double {
        guard let live = deps.currentRequiredGb, let liveGb = await live(candidate.modelId) else {
            return candidate.requiredGb
        }
        return liveGb
    }

    static func isInsufficientMemoryLoad(_ error: any Error) -> Bool {
        guard let loadError = error as? InferenceError,
              case .modelLoadFailed(let message) = loadError else { return false }
        return message.hasPrefix("Insufficient memory (")
            || message.hasPrefix("Insufficient memory for '")
            || (message.hasPrefix("Model '")
                && (message.contains("' loaded but has insufficient KV headroom under the memory cap")
                    || message.contains("' loaded but its engine build left insufficient KV headroom under the memory cap")))
            || ((message.hasPrefix("loading '")
                    || (message.hasPrefix("Model '")
                        && message.contains(" MTP fallback engine construction failed:")))
                && ((message.contains("' would re-slice some model's KV grant below the ")
                        && message.contains(" GB serviceability floor "))
                    || (message.contains("' would leave a model without its fixed request workspace, admission watermark and ")
                        && message.contains(" GB minimum KV allowance "))))
            || message.contains("MiMo memory grant cannot fit one request workspace plus minimum KV")
    }

    // MARK: - Formatting helpers

    static func secs(_ d: Duration) -> String {
        let seconds = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        return String(format: "%.1fs", seconds)
    }

    static func gb(_ v: Double) -> String {
        String(format: "%.1f", v)
    }
}
