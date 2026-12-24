import Foundation

/// Work bounds, never a throughput/concurrency qualification. The production
/// engine, KV gate, actual context and existing concurrency cap remain final.
enum ModelCalibrationPolicy {
    static let refreshAge: Duration = .seconds(90)
    static let failureBackoff: Duration = .seconds(120)
    static let interruptionBackoff: Duration = .seconds(30)
    static let maximumGroupSeconds = 15.0

    /// An ordinary engine's interrupted first bootstrap retries once the Mac
    /// has been idle this long (on the next capacity tick that finds it so)
    /// instead of after `interruptionBackoff`. Until that bootstrap finishes,
    /// a slot without a reviewed deadline profile has no isolated prefill rate,
    /// and deadline admission admits coordinator requests unprojected.
    static let fastRetryIdleGap: Duration = .milliseconds(500)
    /// `0` / `false` / `no` / `off` restores `interruptionBackoff` for it.
    static let fastRetryEnvironmentKey = "DARKBLOOM_CALIBRATION_FAST_RETRY"
    /// Read once per process.
    static let fastRetry = fastRetryEnabled()

    static func fastRetryEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let raw = environment[fastRetryEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return true }
        return !["0", "false", "no", "off"].contains(raw)
    }

    struct Cell: Sendable, Equatable {
        let promptTokens: Int
        let outputTokens: Int
        let width: Int
        var warmup = false
        /// Draw with the artifact's default sampling instead of greedy.
        var sampled = false
        /// A turn continuation: prefill only, cancelled by any arrival.
        var continuation = false
        /// A continuation runs only when the prefix tiers restore at least
        /// this many tokens of its prompt; 0 asks for nothing.
        var restoreFloor = 0
    }

    /// How a cell's rows retired, worst first. Measured cells accept a row the
    /// sampler stopped early; a shape cell needs every row at full length.
    enum CellOutcome: Sendable, Comparable {
        /// Interrupted, refused or failed; the cell published nothing.
        case failed
        /// Every row finished, but at least one stopped before `outputTokens`.
        case stoppedEarly
        case reachedLength
    }

    /// `0` / `false` / `no` / `off` restores the plain startup cells; `always`
    /// runs the shape cells without the shader-cache probe.
    static let shapeWarmupEnvironmentKey = "DARKBLOOM_TTFT_SHAPE_WARMUP"
    /// Wall bound for the probe and shape cells together, prompt rendering
    /// included; each cell's timer gets the remainder.
    static let shapeWarmupBudgetSeconds = 20.0
    /// A request that triggered the load submits during this pause and
    /// preempts the session before any stripe-sized step is in flight.
    static let shapeWarmupGrace: Duration = .milliseconds(500)
    /// MLX switches softmax rows to the looped kernel above this many keys.
    static let attentionLoopedKeys = 4_096
    /// Bound on waiting for the startup self-test's service charge to retire.
    static let shapeWarmupSettle: Duration = .seconds(2)
    /// Prompts a shape cell gets while its default sampler stops rows early.
    /// The last try is accepted, so an artifact that always stops early
    /// cannot keep the warmup due.
    static let shapeWarmupCellTries = 3

    enum ShapeWarmupMode: Sendable, Equatable {
        case off
        /// Shape cells only when the shader-cache probe finds compiles.
        case probed
        case always
    }

    /// Which shape cells a loaded engine warms.
    enum ShapeWarmupPlan: Sendable, Equatable {
        /// `shapeWarmup`, gated by the shader-cache probe.
        case standard
        /// Inkling 2 Mini (`inkling2Warmup`): every load, probe or not. Its
        /// first full prefill chunk in a process cost 26 % more than warm ones
        /// (977 vs 774 ms for 2,048 tokens on a quiet M5 Max) with a warm
        /// shader cache, which the probe would call warm and skip.
        case inkling2
    }

    /// The mode for a plan: Inkling 2 warms on every load unless the switch
    /// is off; every other model keeps the switch's own mode.
    static func shapeWarmupMode(
        plan: ShapeWarmupPlan, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> ShapeWarmupMode {
        let mode = shapeWarmupMode(environment: environment)
        guard plan == .inkling2 else { return mode }
        return mode == .off ? .off : .always
    }

    /// Inkling 2's warm-up: one full prefill chunk with a few greedy decode
    /// steps at one row (greedy, so the drafter's rounds and the verify window
    /// run with MTP on), then short greedy decodes at two and eight rows where
    /// the served width allows. Every cell is `warmup` and submitted with the
    /// cache off (`runModelCalibrationCell`): no checkpoint, no tenant state.
    static func inkling2Warmup(chunkTokens: Int, width: Int, contextTokens: Int?) -> [Cell] {
        let chunk = max(1, chunkTokens)
        var cells = [Cell(promptTokens: chunk, outputTokens: 16, width: 1, warmup: true)]
        for rows in [2, 8] where rows <= width {
            cells.append(Cell(promptTokens: 256, outputTokens: 16, width: rows, warmup: true))
        }
        return cells.compactMap { cell in
            let fitting = min(cell.promptTokens, (contextTokens ?? Int.max) - cell.outputTokens)
            guard fitting >= min(chunk, 256) else { return nil }
            return Cell(promptTokens: fitting, outputTokens: cell.outputTokens, width: cell.width, warmup: true)
        }
    }

    static func shapeWarmupMode(
        environment: [String: String] = ProcessInfo.processInfo.environment) -> ShapeWarmupMode {
        guard let raw = environment[shapeWarmupEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty
        else { return .probed }
        if ["0", "false", "no", "off"].contains(raw) { return .off }
        return raw == "always" ? .always : .probed
    }

    /// Run twice before the shape cells. MLX compiles each kernel from source
    /// on first use in a process; the OS caches the result per app, keyed by
    /// source and GPU compiler. With a warm cache the first run costs about as
    /// much as the repeat and the shape cells would only spend GPU time.
    /// Greedy, so both runs decode the same tokens; one decode step reaches
    /// the decode kernels while prefill dominates the probe's cost.
    static let shaderCacheProbe = Cell(promptTokens: 128, outputTokens: 2, width: 1, warmup: true)
    /// The first probe must exceed the repeat by this much and by the repeat
    /// itself. Cold caches cost 1.1-1.5 s on an M3 Ultra and 2.3-2.6 s on an
    /// M5 Ultra; a fresh engine's other first-use work under a warm cache cost
    /// at most ~340 ms.
    static let shaderCacheColdMargin: Duration = .milliseconds(750)

    static func shaderCacheLooksCold(first: Duration, repeated: Duration) -> Bool {
        first - repeated > max(shaderCacheColdMargin, repeated)
    }

    /// Excluded first-use shapes for an ordinary engine, before its measured
    /// cells. MLX JIT-compiles one kernel per specialization on first use, and
    /// the 128/512-token cells never reach stripe-height expert tiles, keys past
    /// the looped-softmax limit, a plain chunk beside decoding rows, decode or
    /// MTP verify at the served width, or the default-sampling kernels.
    static func shapeWarmup(stripeTokens: Int?, chunkTokens: Int, width: Int,
        contextTokens: Int?) -> [Cell] {
        let chunk = max(1, chunkTokens)
        // Stripe-wide chunks up to and past the looped-softmax key limit,
        // then an unaligned tail chunk.
        var cells = [Cell(promptTokens: max(stripeTokens ?? chunk, attentionLoopedKeys) + chunk + 188,
            outputTokens: 16, width: 1, warmup: true, sampled: true)]
        if width > 1 {
            // Each later row prefills a plain chunk plus a tail beside the
            // decoding rows; the first row is still decoding when the last joins.
            cells.append(Cell(promptTokens: chunk + 64, outputTokens: 2 * width + 8,
                width: width, warmup: true, sampled: true))
        }
        return cells.compactMap { cell in
            let fitting = min(cell.promptTokens, (contextTokens ?? Int.max) - cell.outputTokens)
            guard fitting >= chunk else { return nil }
            return Cell(promptTokens: fitting, outputTokens: cell.outputTokens, width: cell.width,
                warmup: true, sampled: true)
        }
    }

    /// One bounded solo bootstrap for native models. The tiny first-use run is
    /// excluded, then two cold requests measure both prefill and decode. MiMo
    /// keeps its existing wider bootstrap and periodic maintenance below.
    static let startup = [Cell(promptTokens: 128, outputTokens: 8, width: 1, warmup: true),
        Cell(promptTokens: 512, outputTokens: 32, width: 1),
        Cell(promptTokens: 512, outputTokens: 32, width: 1)]

    /// The startup's measured solo cell, alone: an ordinary engine re-runs it
    /// after refusals that stale isolated prefill evidence explains
    /// (`DeadlineRefusalStreak`), at most once per its interval.
    static let evidenceRefresh = [Cell(promptTokens: 512, outputTokens: 32, width: 1)]

    static func bootstrap(maximumConcurrency: Int) -> [Cell] {
        var cells = [Cell(promptTokens: 128, outputTokens: 8, width: 1, warmup: true),
            Cell(promptTokens: 512, outputTokens: 32, width: 1),
            Cell(promptTokens: 512, outputTokens: 32, width: 1),
            Cell(promptTokens: 4_096, outputTokens: 32, width: 1),
            Cell(promptTokens: 4_096, outputTokens: 32, width: 1)]
        for width in [2, 4, 8, 16] where width <= maximumConcurrency {
            cells.append(Cell(promptTokens: 512, outputTokens: 32, width: width))
        }
        // Leave a fresh solo decode estimate after the contention sweep.
        cells.append(Cell(promptTokens: 512, outputTokens: 32, width: 1))
        return cells
    }

    // Keep the longer prompt bucket fresh too, when the measured work fits.
    // Finish short so the ordinary aggregate remains the solo baseline.
    static let maintenance = [Cell(promptTokens: 512, outputTokens: 32, width: 1),
        Cell(promptTokens: 4_096, outputTokens: 32, width: 1),
        Cell(promptTokens: 512, outputTokens: 32, width: 1)]

    static func affordable(_ cell: Cell, prefill: Double?, decode: Double?) -> Bool {
        guard cell.promptTokens > 512 || cell.width > 1 else { return true }
        guard let prefill, let decode, prefill.isFinite, decode.isFinite,
            prefill > 0, decode > 0 else { return false }
        // A refusal/skip never expands a deadline or lowers a memory floor.
        return Double(cell.width) * (Double(cell.promptTokens) / prefill
            + Double(cell.outputTokens) / decode) <= maximumGroupSeconds
    }
}

struct ModelCalibrationState {
    var task: Task<Void, Never>?
    var requests: [String: ModelCalibrationPolicy.Cell] = [:]
    var pendingObservations: [String: [EngineRateObservation]] = [:]
    /// Continuations refused before submission because the prefix tiers
    /// restored less than their floor, with the tokens they did restore. The
    /// session that owns the request takes its entry when the request ends.
    var unrestoredContinuations: [String: Int] = [:]
    var bootstrapCompleted = false
    /// Widest served width a finished pass covered; nil until one finishes.
    /// Only preemption leaves a pass unfinished; a timeout or refusal finishes it.
    var shapeWarmupWidth: Int?
    /// Cells of the current pass already run; a preempted attempt resumes after them.
    var shapeWarmupCellsCompleted = 0
    /// Attempts started on this engine, for the outcome log.
    var shapeWarmupAttempts = 0
    /// Finished shader-cache probe runs on this engine: first, then repeat.
    var shaderCacheProbeRuns: [Duration] = []
    /// Undecided until both probes finish. A first probe interrupted after it
    /// was submitted may have compiled kernels, so it decides cold.
    var shaderCacheCold: Bool?
    /// Tests pin the mode; production reads the process environment.
    var shapeWarmupModeOverride: ModelCalibrationPolicy.ShapeWarmupMode?
    /// The loaded model's warm-up (`adoptInkling2ShapeWarmup`).
    var shapeWarmupPlan: ModelCalibrationPolicy.ShapeWarmupPlan = .standard
    /// Inkling 2's per-depth warm-up (`Inkling2DepthWarmup`), run once per
    /// loaded engine after its shape cells; nil for every other model.
    var inkling2DepthWarmup: Inkling2DepthWarmup.Runner?
    var inkling2DepthWarmupFinished = false
    /// Inkling 2's practice texts, decided once per loaded engine before the
    /// first one runs.
    var inkling2PracticeTexts: Inkling2PracticeTexts?
    /// Tests pin the decision; production asks the kernel list.
    var decideInkling2PracticeTexts: @Sendable (String) async -> Inkling2PracticeTexts = {
        await Inkling2PracticeTexts.forStart(modelID: $0)
    }
    var nextAttempt: ContinuousClock.Instant?
    /// The next attempt is a fast retry: it starts only once the Mac has been
    /// idle for `fastRetryIdleGap`, not between two requests of a burst.
    var retryNeedsIdleGap = false
    /// Tests pin the fast retry; production reads `ModelCalibrationPolicy.fastRetry`.
    var fastRetryOverride: Bool?
    var interrupted = false
    var closed = false
}
