import Foundation
import Logging
import MLXLMCommon

extension EngineV2Bridge {
    private static let shapeWarmupLogger = Logger(label: "darkbloom.ShapeWarmup")

    var shapeWarmupMode: ModelCalibrationPolicy.ShapeWarmupMode {
        modelCalibration.shapeWarmupModeOverride
            ?? ModelCalibrationPolicy.shapeWarmupMode(plan: modelCalibration.shapeWarmupPlan)
    }

    /// The slot serves Inkling 2: its warm-up runs on every load before the
    /// provider admits traffic (`ModelCalibrationPolicy.ShapeWarmupPlan.inkling2`),
    /// then, once, the per-depth warm-up on private engines (`depthWarmup`).
    func adoptInkling2ShapeWarmup(depthWarmup: Inkling2DepthWarmup.Runner? = nil) {
        modelCalibration.shapeWarmupPlan = .inkling2
        modelCalibration.inkling2DepthWarmup = depthWarmup
    }

    /// Ordinary engines only; MiMo-native and block engines keep their own
    /// bootstraps. Compiled kernels persist, so after a pass only a wider
    /// served width (posture recovered, or the KV grant grew) is due again,
    /// and only on a cache the probe judged cold (or `always`).
    var shapeWarmupDue: Bool {
        guard ownedEngine is EngineV2, nativeTransactionID == nil, shapeWarmupMode != .off else { return false }
        guard let warmedWidth = modelCalibration.shapeWarmupWidth else { return true }
        return modelCalibration.shaderCacheCold == true && effectiveServingConcurrency > warmedWidth
    }

    /// A warmup-only session for slots that do not calibrate (standalone serving
    /// or a reviewed deadline profile). Same idle gate, Mac-wide session and
    /// foreground preemption as `startModelCalibrationIfNeeded`.
    @discardableResult
    func startShapeWarmupIfNeeded(requireNominalPosture: Bool = true, grace: Bool = true,
        now: ContinuousClock.Instant = .now,
        onRetired: (@Sendable () async -> Void)? = nil) -> Bool {
        guard shapeWarmupDue, canSubmitWithNativeOwner(), !slotPostureClosed,
            !modelCalibration.closed, modelCalibration.task == nil, active.isEmpty,
            pendingSubmissionIDs.isEmpty, modelCalibration.nextAttempt.map({ now >= $0 }) ?? true,
            !requireNominalPosture || calibrationPosturePermitsWork(),
            let serviceBudget else { return false }
        let task = serviceBudget.idleCalibration.startIfIdle(isIdle: calibrationIdleTest(serviceBudget),
            onRetired: onRetired) { [weak self] in
            await self?.runShapeWarmupSession(requireNominalPosture: requireNominalPosture, grace: grace)
        }
        guard let task else { return false }
        modelCalibration.task = task
        return true
    }

    /// Startup preload, before the provider registers or the local listener
    /// opens: the same session, awaited, so the first routed prompt finds its
    /// kernels compiled. It measures nothing, so posture does not gate it.
    /// Cancelling the caller cancels the session.
    func runShapeWarmupBeforeServing() async {
        // The self-test's pump releases its service charge after its stream ends.
        let settle = ContinuousClock.now.advanced(by: ModelCalibrationPolicy.shapeWarmupSettle)
        while shapeWarmupDue, !Task.isCancelled, ContinuousClock.now < settle,
            !(active.isEmpty && pendingSubmissionIDs.isEmpty && serviceBudget?.isIdle == true) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard !Task.isCancelled, startShapeWarmupIfNeeded(requireNominalPosture: false, grace: false),
            let task = modelCalibration.task else { return }
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func runShapeWarmupSession(requireNominalPosture: Bool, grace: Bool) async {
        modelCalibration.interrupted = false
        await runShapeWarmupIfNeeded(requireNominalPosture: requireNominalPosture, grace: grace)
        if shapeWarmupDue {
            modelCalibration.nextAttempt = ContinuousClock.now.advanced(by: ModelCalibrationPolicy.interruptionBackoff)
        }
        modelCalibration.task = nil
    }

    /// Runs the excluded shape cells once per loaded engine when the shader
    /// cache probe finds first-use compiles (or `always`), and the width cell
    /// again for a wider served width. Only a session the Mac could not keep
    /// (foreground arrival, other work, posture, owner) leaves the pass due;
    /// its compiled kernels persist, so a retry resumes after the probes and
    /// cells it finished. A timeout or refusal finishes the pass so a slow Mac
    /// never repeats it at that width. Every cell is `warmup`, so no rate,
    /// bucket or counter moves.
    func runShapeWarmupIfNeeded(requireNominalPosture: Bool, grace: Bool = true,
        budgetSeconds: Double = ModelCalibrationPolicy.shapeWarmupBudgetSeconds) async {
        guard shapeWarmupDue else { return }
        modelCalibration.shapeWarmupAttempts += 1
        if grace { try? await Task.sleep(for: ModelCalibrationPolicy.shapeWarmupGrace) }
        let practice = await inkling2PracticeTexts()
        let runtime = deadlineRuntimeConfiguration
        let context = [advertisedContextTokens, runtime?.configuredContextTokens].compactMap { $0 }.min()
        // The solo cell runs at any width, so every pass covers width 1.
        let width = max(1, effectiveServingConcurrency)
        var cells = modelCalibration.shapeWarmupPlan == .inkling2
            ? practice.shapeCells(ModelCalibrationPolicy.inkling2Warmup(chunkTokens: runtime?.prefillChunkSize ?? 2_048,
                width: width, contextTokens: context))
            : ModelCalibrationPolicy.shapeWarmup(stripeTokens: runtime?.soloPrefillStripeTokens,
                chunkTokens: runtime?.prefillChunkSize ?? 512, width: width, contextTokens: context)
        let warmedWidth = modelCalibration.shapeWarmupWidth
        // A later pass runs only the cell for the width the earlier one lacked.
        if let warmedWidth { cells.removeAll { $0.width <= warmedWidth } }
        if shapeWarmupMode == .always { modelCalibration.shaderCacheCold = true }
        let clock = ContinuousClock()
        let started = clock.now
        let remainingSeconds = { budgetSeconds - WedgeMonitor.seconds(clock.now - started) }
        var outcome = "complete"
        var preemption: String?
        // Tries of the current cell whose rows stopped early, and cells accepted so.
        var earlyStops = 0
        var cellsStoppedEarly = 0
        // Each pass runs the next due step: probes until the cache is judged, then cells.
        while true {
            let index = modelCalibration.shapeWarmupCellsCompleted
            guard index < cells.count else { break }
            let probing = modelCalibration.shaderCacheCold == nil
            guard probing || modelCalibration.shaderCacheCold == true else {
                outcome = "skipped (warm shader cache)"; break
            }
            let cell = probing ? ModelCalibrationPolicy.shaderCacheProbe : cells[index]
            preemption = shapeWarmupPreemption(requireNominalPosture: requireNominalPosture)
            if preemption != nil { break }
            guard remainingSeconds() >= 1 else { outcome = "budget"; break }
            // Both probes use the same prompt, so the repeat has the first run's
            // shapes. Each retry of a cell uses an example that neither the
            // probe nor another cell of this pass uses.
            let variant = probing ? cells.count : index + earlyStops * (cells.count + 1)
            let tokens = shapeWarmupPrompt(targetTokens: cell.promptTokens, variant: variant)
            preemption = shapeWarmupPreemption(requireNominalPosture: requireNominalPosture)
            if preemption != nil { break }
            guard !tokens.isEmpty else { outcome = "refused"; break }
            // Seed encoding shares the cell budget.
            let cellSeconds = remainingSeconds()
            guard cellSeconds >= 1 else { outcome = "budget"; break }
            let stepStarted = clock.now
            let result = await runModelCalibrationCell(cell, tokens: tokens,
                requireNominalPosture: requireNominalPosture, timeoutSeconds: cellSeconds)
            if result != .failed {
                if probing { recordShaderCacheProbe(clock.now - stepStarted); continue }
                // A row that stops early can retire before later rows join, so
                // the served-width and MTP shapes may not have run yet.
                if result == .stoppedEarly {
                    earlyStops += 1
                    guard earlyStops == ModelCalibrationPolicy.shapeWarmupCellTries else { continue }
                    cellsStoppedEarly += 1
                }
                earlyStops = 0
                modelCalibration.shapeWarmupCellsCompleted = index + 1
                continue
            }
            // A partial first probe may have compiled kernels the repeat would reuse.
            if probing, modelCalibration.shaderCacheProbeRuns.isEmpty { modelCalibration.shaderCacheCold = true }
            preemption = shapeWarmupPreemption(requireNominalPosture: requireNominalPosture, requireIdle: false)
            outcome = modelCalibration.interrupted ? "budget" : "refused"
            break
        }
        let finished = min(modelCalibration.shapeWarmupCellsCompleted, cells.count)
        if preemption == nil {
            // Only a wider width is due again; a narrower one never lowers the record.
            modelCalibration.shapeWarmupWidth = max(width, warmedWidth ?? 1)
            modelCalibration.shapeWarmupCellsCompleted = 0
            // A cell timer marks the session interrupted; the measured cells still run.
            modelCalibration.interrupted = false
        }
        let elapsedMs = Int((WedgeMonitor.seconds(clock.now - started) * 1_000).rounded())
        if preemption == nil, outcome == "complete" {
            if practice == .all { await runInkling2DepthWarmupIfDue(width: width) }
            resetInkling2MTPCostLearning()
        }
        let summary = preemption.map { "preempted (\($0))" } ?? outcome
        let probe = modelCalibration.shaderCacheProbeRuns.map {
            String(Int((WedgeMonitor.seconds($0) * 1_000).rounded()))
        }
        let detail = "attempt \(modelCalibration.shapeWarmupAttempts), width \(width)"
            + (probe.isEmpty ? "" : ", probe \(probe.joined(separator: "/")) ms")
            + (cellsStoppedEarly == 0 ? "" : ", \(cellsStoppedEarly) stopped early")
            + (practice == .all ? "" : ", kernel list instead of the other practice texts")
        Self.shapeWarmupLogger.info(
            "Shape warmup \(modelId): \(summary) \(finished)/\(cells.count) cells in \(elapsedMs) ms (\(detail))")
    }

    /// The shape cells above ran through this serving engine, and its MTP depth
    /// policy keeps one plain-step cost sample for the engine's life. A cold
    /// first step (first kernel use, cold caches) left that sample slow and the
    /// drafts too deep (one row, M5 Ultra: 61 vs 123 tok/s). Forget the warm-up's
    /// costs while the slot is idle so the first served request measures them.
    /// Tokens are unaffected.
    private func resetInkling2MTPCostLearning() {
        guard modelCalibration.shapeWarmupPlan == .inkling2, active.isEmpty, pendingSubmissionIDs.isEmpty,
            let engine = ownedEngine as? EngineV2, engine.resetMTPCostLearning()
        else { return }
        Self.shapeWarmupLogger.info("MTP cost learning reset after warm-up \(modelId)")
    }

    /// Asked once per loaded engine, so a later pass for a wider served width
    /// does not bring back texts the kernel list replaced.
    private func inkling2PracticeTexts() async -> Inkling2PracticeTexts {
        guard modelCalibration.shapeWarmupPlan == .inkling2 else { return .all }
        if let decided = modelCalibration.inkling2PracticeTexts { return decided }
        let decided = await modelCalibration.decideInkling2PracticeTexts(modelId)
        modelCalibration.inkling2PracticeTexts = decided
        return decided
    }

    /// Inkling 2's per-depth warm-up (`Inkling2DepthWarmup`) after its shape
    /// cells: once per loaded engine, on private engines with their own
    /// scratch pools, while this slot admits nothing (the startup preload runs
    /// before the provider registers or its local API opens). Its prompts are
    /// drawn from one short tokenized passage; nothing is persisted.
    private func runInkling2DepthWarmupIfDue(width: Int) async {
        guard modelCalibration.shapeWarmupPlan == .inkling2, !modelCalibration.inkling2DepthWarmupFinished,
            let runner = modelCalibration.inkling2DepthWarmup, Inkling2DepthWarmup.enabled(),
            active.isEmpty, pendingSubmissionIDs.isEmpty
        else { return }
        modelCalibration.inkling2DepthWarmupFinished = true
        let runtime = deadlineRuntimeConfiguration
        let context = [advertisedContextTokens, runtime?.configuredContextTokens].compactMap { $0 }.min()
        let cells = Inkling2DepthWarmup.plan(servedRows: min(width, runner.servedRows),
            speculativeRows: runner.speculativeRows, drafterAvailable: runner.drafterAvailable,
            contextTokens: context)
        let base = shapeWarmupPrompt(targetTokens: Inkling2DepthWarmup.longPromptTokens, variant: cells.count + 1)
        guard !base.isEmpty else {
            Self.shapeWarmupLogger.info("Inkling 2 depth warmup \(modelId): refused 0/\(cells.count) cells (prompt)")
            return
        }
        let outcome = await Inkling2DepthWarmup.run(cells, runner: runner, basePrompt: base)
        Self.shapeWarmupLogger.info(
            "Inkling 2 depth warmup \(modelId): \(outcome.summary) \(outcome.cellsRun)/\(outcome.cellsPlanned) cells in \(outcome.milliseconds) ms (depths 0-\(runner.drafterAvailable ? 7 : 0), width \(width))")
    }

    private func recordShaderCacheProbe(_ took: Duration) {
        modelCalibration.shaderCacheProbeRuns.append(took)
        let runs = modelCalibration.shaderCacheProbeRuns
        guard runs.count == 2 else { return }
        modelCalibration.shaderCacheCold = ModelCalibrationPolicy.shaderCacheLooksCold(
            first: runs[0], repeated: runs[1])
    }

    /// What took the Mac back from this attempt, if anything. Only these leave
    /// the warmup due; between cells the Mac must also still be idle.
    private func shapeWarmupPreemption(requireNominalPosture: Bool, requireIdle: Bool = true) -> String? {
        if Task.isCancelled { return serviceBudget?.idleCalibration.cancellationSource ?? "shutdown" }
        if !canSubmitWithNativeOwner() { return "owner" }
        if requireIdle, serviceBudget?.isIdle != true { return "busy" }
        if requireNominalPosture, !calibrationPosturePermitsWork() { return "posture" }
        return nil
    }
}
