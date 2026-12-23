// Copyright © 2026 Eigen Labs.
//
// Catchable pre-JIT gate for explicit paged engines. MLX custom-kernel
// compilation failures can terminate the process rather than throw, so a
// packaged provider probes the selected native and packed kernel families in a child
// process first. The parent then runs the same smoke to populate its own
// kernel cache before allocating the physical slabs.

import Foundation
import MLXLMCommon
import os

enum PagedKernelPreflightError: Error, CustomStringConvertible {
    case childFailed(status: Int32, stderrTail: String?)
    case childSignalled(signal: Int32)
    case childTimedOut(seconds: TimeInterval)
    case childWouldNotTerminate

    var description: String {
        switch self {
        case .childFailed(let status, let tail):
            guard let tail, !tail.isEmpty else {
                return "paged kernel preflight child exited \(status)"
            }
            return "paged kernel preflight child exited \(status): \(tail)"
        case .childSignalled(let signal):
            return "paged kernel preflight child terminated by signal \(signal)"
        case .childTimedOut(let seconds):
            return "paged kernel preflight child exceeded \(seconds) seconds"
        case .childWouldNotTerminate:
            return "paged kernel preflight child survived SIGKILL"
        }
    }
}

enum PagedKernelPreflight {
    static let defaultChildTimeout: TimeInterval = 120

    struct Request {
        let nativeShapes: [PagedAttentionKernelSmokeShape]
        let packedShapes: [PagedQuantizedKernelSmokeShape]
        let precision: EngineV2KVQuantizationSelection

        var arguments: [String] {
            ["runtime-smoke", "--kv-quantization", precision.rawValue]
                + packedShapes.flatMap { ["--packed-shape", $0.argumentValue] }
                + nativeShapes.map(\.argumentValue)
        }
    }

    typealias ChildRunner = (Request) throws -> Void

    static func run(
        layerKinds: [CBv2LayerKind],
        precision: EngineV2KVQuantizationSelection = .native,
        nativeLayerIndices: Set<Int> = [],
        executableURL: URL? = Bundle.main.executableURL,
        childTimeout: TimeInterval = defaultChildTimeout,
        childRunner: ChildRunner? = nil
    ) throws {
        let plan = try PagedKernelSmokePlan(
            layerKinds: layerKinds, quantization: precision.configuration,
            nativeLayerIndices: nativeLayerIndices)
        let request = Request(
            nativeShapes: plan.nativeShapes, packedShapes: plan.packedShapes, precision: precision)
        if let childRunner {
            try childRunner(request)
        } else if let executableURL = packagedExecutable(executableURL),
            // A test that failed early is run again: its outcome decides.
            takeEarly(arguments: request.arguments, executableURL: executableURL)?.passes() != true
        {
            try runChild(
                executableURL: executableURL,
                arguments: request.arguments,
                timeout: childTimeout)
        }

        // The child makes fatal compiler/driver failures catchable. Repeat
        // in the parent to populate its process-local MLXFast kernel cache,
        // before publishing the serving pool.
        try plan.runInProcess()
    }

    /// Resolve bin/ (or operator-added) symlinks before deriving the
    /// packaged context — same rule as PagedAttentionResources.
    private static func packagedExecutable(_ url: URL?) -> URL? {
        guard let url = url?.resolvingSymlinksInPath(),
            url.lastPathComponent == BuildEnvironment.current.cliName,
            FileManager.default.isExecutableFile(atPath: url.path)
        else { return nil }
        return url
    }

    private static let early = os.OSAllocatedUnfairLock<EarlyKernelTest?>(initialState: nil)

    /// Starts the child for native KV of `layerKinds` in the background. The
    /// next `run` that asks for exactly this test of this executable uses it.
    static func startEarly(
        layerKinds: [CBv2LayerKind], executableURL: URL? = Bundle.main.executableURL
    ) {
        guard let executableURL = packagedExecutable(executableURL),
            let plan = try? PagedKernelSmokePlan(layerKinds: layerKinds, quantization: nil)
        else { return }
        let request = Request(nativeShapes: plan.nativeShapes, packedShapes: plan.packedShapes, precision: .native)
        let arguments = request.arguments
        let test = EarlyKernelTest(arguments: arguments, executableURL: executableURL) {
            try runChild(executableURL: executableURL, arguments: arguments, timeout: defaultChildTimeout)
        }
        early.withLock { $0 = test }
    }

    /// Returns when a child started early has ended, so that a load can time
    /// kernels without it.
    static func waitForEarly() {
        _ = early.withLock { $0 }?.passes()
    }

    /// Forgets a child no build asked for. Call when a load ends.
    static func dropEarly() { early.withLock { $0 = nil } }

    private static func takeEarly(arguments: [String], executableURL: URL) -> EarlyKernelTest? {
        early.withLock { test in
            defer { test = nil }
            return test.flatMap { $0.arguments == arguments && $0.executableURL == executableURL ? $0 : nil }
        }
    }

    private static func runChild(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval
    ) throws {
        do {
            var environment = try PackagedRuntimeSmoke.retainedValidationEnvironment()
            environment["DARKBLOOM_NO_UPDATE_CHECK"] = "1"
            try BoundedProcess.run(
                executableURL,
                arguments: arguments,
                environment: environment,
                timeout: timeout,
                // The child's own message is the diagnosis. A missing
                // SwiftPM resource bundle beside a relocated binary is a
                // PACKAGING fault, and without this it reads as a hardware
                // verdict on a perfectly capable machine.
                captureStderrTail: 2048)
        } catch BoundedProcess.Failure.exited(let status, let tail) {
            throw PagedKernelPreflightError.childFailed(status: status, stderrTail: tail)
        } catch BoundedProcess.Failure.signalled(let signal) {
            throw PagedKernelPreflightError.childSignalled(signal: signal)
        } catch BoundedProcess.Failure.timedOut(let seconds) {
            throw PagedKernelPreflightError.childTimedOut(seconds: seconds)
        } catch BoundedProcess.Failure.wouldNotTerminate {
            throw PagedKernelPreflightError.childWouldNotTerminate
        }
    }
}
