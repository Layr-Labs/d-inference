// Copyright © 2026 Eigen Labs.

import CKernelLists
import Foundation
import Logging
import MLX
import ProviderBuildEnvironment

/// Compiles the GPU kernels a model load will ask for on background threads,
/// from the start of the load, while its files are still read and verified.
/// Without it each kernel compiles when it is first used, one after another,
/// which takes most of the first load after an update.
///
/// A list only says what to compile early. MLX uses a result for a request
/// with exactly the same source text, options, function and constants and
/// compiles every other request itself (`GPU.warmKernels`), so an old list
/// costs time and never changes a kernel. The kernel checks of a load are the
/// same either way.
///
/// Gemma 4's list also holds what only requests use, such as the image
/// encoder: macOS keeps a compiled kernel, so the first image after an update
/// does not stop the GPU work of every loaded model while it compiles.
///
/// Inkling 2's list holds what its practice texts compile and what the first
/// answers use. Its kernels stay ready after the load (`KeptKernels`), so those
/// texts are not needed where the list is complete
/// (`preparedInsteadOfPracticeTexts`).
final class KernelWarmup: Sendable {
    /// On unless exactly `0`, which compiles each kernel when it is first used.
    static let environmentKey = "DARKBLOOM_KERNEL_WARMUP"
    /// On unless exactly `0`, which leaves Inkling 2 without its list and with
    /// all its practice texts.
    static let inkling2Key = "DARKBLOOM_INKLING2_KERNEL_LIST"

    private static let logger = Logger(label: "darkbloom.KernelWarmup")

    private let started: Bool
    /// The model whose kernels stay ready after its load.
    private let keptFor: String?
    private let freeAll: @Sendable () -> Void

    init(started: Bool, keptFor: String? = nil, free: @escaping @Sendable () -> Void = { KernelWarmup.free() }) {
        self.started = started
        self.keptFor = keptFor
        freeAll = free
    }

    var isStarted: Bool { started }

    /// Call after the runtime metallib is bound to MLX. A list begun before
    /// this load for its model goes on as this load's (`EarlyKernelList`).
    static func start(
        modelID: String, modelType: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment, early: EarlyKernelList = .shared
    ) -> KernelWarmup {
        record(environment)
        if let begun = early.takeOver(modelID: modelID, modelType: modelType) { return begun }
        KeptKernels.shared.free()
        guard
            let list = list(
                modelType: modelType, architecture: GPU.deviceInfo().architecture,
                environment: environment)
        else { return KernelWarmup(started: false) }
        do {
            try GPU.warmKernels(list)
            return KernelWarmup(
                started: true, keptFor: modelType == ServedModelType.inkling2.rawValue ? modelID : nil)
        } catch {
            // Another load's warm-up is active, or the list is not a recording.
            logger.warning("Kernels of \(modelID) compile as they are used: \(error)")
            return KernelWarmup(started: false)
        }
    }

    /// Returns when no listed kernel compiles any more, so a load can time
    /// kernels without that work beside it.
    func waitUntilCompiled() {
        if started { GPU.waitForKernelWarmup() }
    }

    /// Whether the kernels on `modelID`'s list are compiled and still kept, so
    /// its first answers wait for none; the call waits for the last ones. False
    /// without a list for this GPU, with either switch at `0`, and once another
    /// load began: the practice texts then run as before.
    ///
    /// It cannot tell a list older than the code, whose kernels nobody asks for:
    /// `Inkling2KernelListAgeTests` fails when the library, MLX or Inkling 2's
    /// settings changed since the recording.
    static func preparedInsteadOfPracticeTexts(modelID: String) async -> Bool {
        await KeptKernels.shared.areReady(for: modelID)
    }

    /// Frees what the load did not use, or keeps it for the first answers. Call
    /// when the load ends, also when it failed.
    func finish() {
        guard started else { return }
        if let keptFor { KeptKernels.shared.keep(for: keptFor) } else { freeAll() }
    }

    /// Ends a list no load goes on with.
    func abandon() {
        if started { freeAll() }
    }

    fileprivate static func free() {
        guard let done = GPU.finishKernelWarmup() else { return }
        let seconds = { (value: Double) in String(format: "%.2f", value) }
        logger.info(
            "Kernel warm-up: \(done.librariesUsed) of \(done.libraries) libraries and \(done.pipelinesUsed) of \(done.pipelines) pipelines used, \(done.librariesMissed) and \(done.pipelinesMissed) compiled on demand; compiled in \(seconds(done.compileSeconds)) s, waited \(seconds(done.waitSeconds)) s"
        )
    }

    /// The recording for this model and GPU, or nil. A list holds the kernels
    /// of the GPU it was recorded on (M5 Ultra, M5 Max, M3 Ultra): another GPU
    /// compiles others. Inkling 2's list for an M3 Ultra was recorded without the
    /// layer step that chip starts with now, so it is used only where that is taken back.
    static func list(
        modelType: String?, architecture: String, environment: [String: String]
    ) -> Data? {
        guard environment[environmentKey] != "0" else { return nil }
        var size = 0
        let embedded: UnsafePointer<UInt8>?
        switch (modelType, architecture) {
        case ("qwen4_moe", "applegpu_g17d"), ("qwen4_moe_text", "applegpu_g17d"):
            embedded = darkbloom_qwen4_m5_ultra_kernel_list(&size)
        case ("qwen4_moe", "applegpu_g17s"), ("qwen4_moe_text", "applegpu_g17s"):
            embedded = darkbloom_qwen4_m5_max_kernel_list(&size)
        case ("gemma4", "applegpu_g17d"):
            embedded = darkbloom_gemma4_m5_ultra_kernel_list(&size)
        case ("gemma4", "applegpu_g15d"):
            embedded = darkbloom_gemma4_m3_ultra_kernel_list(&size)
        case ("inkling2_loop", "applegpu_g17d") where environment[inkling2Key] != "0":
            embedded = darkbloom_inkling2_m5_ultra_kernel_list(&size)
        case ("inkling2_loop", "applegpu_g15d")
            where environment[inkling2Key] != "0"
                && environment[SDKFeatureDefaults.inklingLayerOutputsKey] != SDKFeatureDefaults.inklingLayerOutputs:
            embedded = darkbloom_inkling2_m3_ultra_kernel_list(&size)
        default: return nil
        }
        guard let bytes = embedded else { return nil }
        let packed = NSData(
            bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes), length: size,
            freeWhenDone: false)
        guard let list = try? packed.decompressed(using: .lzma) as Data, !list.isEmpty else { return nil }
        return list
    }

    private static func record(_ environment: [String: String]) {
        guard let path = DeveloperSwitch.kernelRecording.value(environment: environment), !path.isEmpty
        else { return }
        do {
            try GPU.recordKernels(to: URL(fileURLWithPath: path))
        } catch {
            logger.warning("Kernels are not recorded: \(error)")
        }
    }
}

/// Compiled kernels a load leaves ready for the first answers: one model's at a
/// time, until the next load needs the warm-up or `keptFor` has passed. MLX takes
/// each one when it is first used, as during the load.
final class KeptKernels: @unchecked Sendable {
    static let shared = KeptKernels(wait: { GPU.waitForKernelWarmup() }, free: { KernelWarmup.free() })
    static let keptFor: Duration = .seconds(600)

    private let waitUntilCompiled: @Sendable () -> Void
    private let freeAll: @Sendable () -> Void
    private let lock = NSLock()
    private var modelID: String?
    /// Counts what was kept, so a timer frees only its own.
    private var turn = 0

    init(wait: @escaping @Sendable () -> Void, free: @escaping @Sendable () -> Void) {
        waitUntilCompiled = wait
        freeAll = free
    }

    func keep(for modelID: String, _ duration: Duration = KeptKernels.keptFor) {
        let turn = lock.withLock {
            self.modelID = modelID
            self.turn += 1
            return self.turn
        }
        Task.detached(priority: .utility) { [weak self] in
            try? await Task.sleep(for: duration)
            self?.free(turn: turn)
        }
    }

    func areReady(for modelID: String) async -> Bool {
        guard lock.withLock({ self.modelID == modelID }) else { return false }
        await Task.detached { [waitUntilCompiled] in waitUntilCompiled() }.value
        return lock.withLock { self.modelID == modelID }
    }

    /// Nothing happens when none are kept, or others than those of `turn`.
    func free(turn: Int? = nil) {
        lock.withLock {
            guard modelID != nil, turn == nil || turn == self.turn else { return }
            modelID = nil
            freeAll()
        }
    }
}
