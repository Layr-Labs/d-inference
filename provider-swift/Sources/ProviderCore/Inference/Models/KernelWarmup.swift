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
final class KernelWarmup: Sendable {
    /// On unless exactly `0`, which compiles each kernel when it is first used.
    static let environmentKey = "DARKBLOOM_KERNEL_WARMUP"

    private static let logger = Logger(label: "darkbloom.KernelWarmup")

    private let started: Bool

    private init(started: Bool) { self.started = started }

    /// Call after the runtime metallib is bound to MLX.
    static func start(
        modelID: String, modelType: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> KernelWarmup {
        record(environment)
        guard
            let list = list(
                modelType: modelType, architecture: GPU.deviceInfo().architecture,
                environment: environment)
        else { return KernelWarmup(started: false) }
        do {
            try GPU.warmKernels(list)
            return KernelWarmup(started: true)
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

    /// Frees what the load did not use. Call when the load ends, also when it failed.
    func finish() {
        guard started, let done = GPU.finishKernelWarmup() else { return }
        let seconds = { (value: Double) in String(format: "%.2f", value) }
        Self.logger.info(
            "Kernel warm-up: \(done.librariesUsed) of \(done.libraries) libraries and \(done.pipelinesUsed) of \(done.pipelines) pipelines used, \(done.librariesMissed) and \(done.pipelinesMissed) compiled on demand; compiled in \(seconds(done.compileSeconds)) s, waited \(seconds(done.waitSeconds)) s"
        )
    }

    /// The recording for this model and GPU, or nil. A list holds the kernels
    /// of the GPU it was recorded on (M5 Ultra, M5 Max): another GPU compiles
    /// others.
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
        default: return nil
        }
        guard let bytes = embedded else { return nil }
        let packed = NSData(
            bytesNoCopy: UnsafeMutableRawPointer(mutating: bytes), length: size,
            freeWhenDone: false)
        return try? packed.decompressed(using: .lzma) as Data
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
