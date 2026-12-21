import Darwin
import Foundation
import Metal
import Testing
import ProviderCore

/// The live Metal capture guard (`MetalCaptureGuard.verifyNativeMetalDevice`) on this Mac's own GPU, run by the
/// `metal-capture-guard-fixture` helper in a child process with a named build environment's loaded-image rule and
/// the Metal environment each test names. The child inherits this process's environment without its `MTL_*` and
/// `METAL_*` settings. A virtual machine (CI) has no native Apple GPU, so the suite is skipped there.
@Suite("Metal capture guard on the native GPU", .serialized,
       .enabled(if: NativeAppleGPU.present, "needs a native Apple-silicon GPU; virtual machines (CI) have none"))
struct MetalCaptureGuardLiveTests {
    @Test("pentest: a plain process with MetalTools loaded and capture off has a native device")
    func pentestPlainProcessPasses() throws {
        let result = try Self.run(.pentest, [:])
        #expect(result["metal_tools_loaded"] as? Bool == true, "MetalTools is loaded, as in every Foundation process")
        #expect(result["verdict"] as? String == "native", "\(result)")
        #expect((result["device_class"] as? String)?.hasPrefix("AGX") == true, "\(result)")
    }

    @Test("pentest: Metal capture turned on by the environment is refused")
    func pentestCaptureEnabledRefuses() throws {
        let result = try Self.run(.pentest, ["MTL_CAPTURE_ENABLED": "1"])
        #expect(result["verdict"] as? String == "refused", "\(result)")
        let captureViolations: [MetalCaptureGuard.Violation] = [.wrappedDevice, .gpuTraceDocumentSupported,
                                                                 .captureImageLoaded]
        #expect(captureViolations.map(\.description).contains(result["violation"] as? String ?? ""), "\(result)")
    }

    @Test("pentest: the Metal API validation layer is refused for the wrapped device")
    func pentestDebugLayerRefuses() throws {
        let result = try Self.run(.pentest, ["MTL_DEBUG_LAYER": "1"])
        #expect(result["verdict"] as? String == "refused", "\(result)")
        #expect(result["violation"] as? String == MetalCaptureGuard.Violation.wrappedDevice.description, "\(result)")
    }

    @Test("prod, dev, staging: a plain process with MetalTools loaded is still refused",
          arguments: BuildEnvironment.allCases.filter { $0 != .pentest })
    func otherEnvironmentsRefuseMetalTools(environment: BuildEnvironment) throws {
        let result = try Self.run(environment, [:])
        #expect(result["metal_tools_loaded"] as? Bool == true, "\(result)")
        #expect(result["verdict"] as? String == "refused", "\(result)")
        #expect(result["violation"] as? String == MetalCaptureGuard.Violation.captureImageLoaded.description,
                "\(result)")
    }

    private static func fixture() -> URL {
        let bundle = Bundle(for: MetalCaptureGuardFixtureAnchor.self).bundleURL
        let products = bundle.pathExtension == "xctest" ? bundle.deletingLastPathComponent() : bundle
        return products.appendingPathComponent("metal-capture-guard-fixture")
    }

    private static func run(_ build: BuildEnvironment, _ metalEnvironment: [String: String]) throws -> [String: Any] {
        let process = Process()
        process.executableURL = fixture()
        process.arguments = [build.rawValue]
        process.environment = ProcessInfo.processInfo.environment
            .filter { !$0.key.hasPrefix("MTL_") && !$0.key.hasPrefix("METAL_") }
            .merging(metalEnvironment) { $1 }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        // The JSON is far smaller than the pipe buffer, so the child never waits on this reader.
        guard exited.wait(timeout: .now() + 60) == .success else {
            kill(process.processIdentifier, SIGKILL)
            throw FixtureDidNotExit()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        #expect(process.terminationReason == .exit && process.terminationStatus == 0)
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

/// This Mac has a native Apple-silicon GPU: an arm64 host that is not a virtual machine and has a Metal device.
enum NativeAppleGPU {
    static let present: Bool = {
        #if arch(arm64)
        var inVM: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("kern.hv_vmm_present", &inVM, &size, nil, 0) == 0, inVM != 0 { return false }
        return MTLCreateSystemDefaultDevice() != nil
        #else
        return false
        #endif
    }()
}

private final class MetalCaptureGuardFixtureAnchor {}

private struct FixtureDidNotExit: Error, CustomStringConvertible {
    var description: String { "metal-capture-guard-fixture did not exit within 60 s" }
}
