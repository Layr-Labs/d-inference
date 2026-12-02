import Foundation
#if canImport(Metal)
import Metal
#endif

/// Fail-closed Metal GPU capture and debug-wrapper guard (ZTEP v0).
///
/// Empirically verified on M5 Max (macOS 27.0): because Apple's
/// `GPUToolsCapture.framework` and `MetalTools.framework` are Apple-signed,
/// Library Validation under Hardened Runtime admits them when
/// `METAL_CAPTURE_ENABLED=1`, `MTL_CAPTURE_ENABLED=1`, or `MTL_DEBUG_LAYER=1`
/// are present at first `MTLCreateSystemDefaultDevice()` call — wrapping the
/// native `AGX*` device in `CaptureMTLDevice` or `MTLDebugDevice` and allowing
/// raw `MTLBuffer` plaintext capture to `.gputrace/store0`.
///
/// `StartupEnvironmentScrubber` removes those variables at process entry before
/// any Metal initialization; `MetalCaptureGuard` verifies fail-closed that the
/// live Metal device is an authentic unwrapped `AGX*` hardware device and that
/// GPU trace document capture is unavailable.
public enum MetalCaptureGuard: Sendable {
    public struct VerifiedDevice: Sendable, Equatable {
        public let deviceName: String
        public let deviceClassName: String
        public let supportsGPUTraceDocument: Bool

        public init(deviceName: String, deviceClassName: String, supportsGPUTraceDocument: Bool) {
            self.deviceName = deviceName
            self.deviceClassName = deviceClassName
            self.supportsGPUTraceDocument = supportsGPUTraceDocument
        }
    }

    public enum Violation: Error, Equatable, Sendable, LocalizedError, CustomStringConvertible {
        case metalUnavailable
        case wrappedOrCapturedDevice(className: String)
        case nonNativeDeviceClass(className: String)
        case gpuTraceDocumentSupported(className: String)

        public var description: String {
            switch self {
            case .metalUnavailable:
                return "sovereign metal guard: no system Metal device available"
            case .wrappedOrCapturedDevice(let className):
                return "sovereign metal guard: refusing wrapped/capture Metal device class '\(className)'"
            case .nonNativeDeviceClass(let className):
                return "sovereign metal guard: refusing non-AGX Metal device class '\(className)'"
            case .gpuTraceDocumentSupported(let className):
                return "sovereign metal guard: MTLCaptureManager supports gpuTraceDocument on '\(className)'"
            }
        }

        public var errorDescription: String? { description }
    }

    /// Substrings that identify capture, debug, or instrumentation Metal wrappers.
    private static let forbiddenClassSubstrings: [String] = [
        "capture",
        "debug",
        "tools",
        "wrapper",
        "validation",
    ]

    /// Pure class-name check verifying authentic unwrapped Apple Silicon `AGX*`
    /// hardware driver class (no capture/debug/tools/wrapper subclasses).
    public static func isAuthenticNativeAGXClassName(_ deviceClassName: String) -> Bool {
        let trimmed = deviceClassName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        guard trimmed.hasPrefix("AGX") else { return false }
        return !forbiddenClassSubstrings.contains(where: { lowered.contains($0) })
    }

    /// Pure fail-closed evaluator for unit testing and live verification.
    public static func evaluate(
        deviceName: String,
        deviceClassName: String,
        supportsGPUTraceDocument: Bool
    ) throws -> VerifiedDevice {
        let trimmedClass = deviceClassName.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmedClass.lowercased()

        for forbidden in forbiddenClassSubstrings {
            if lowered.contains(forbidden) {
                throw Violation.wrappedOrCapturedDevice(className: trimmedClass)
            }
        }

        guard trimmedClass.hasPrefix("AGX") else {
            throw Violation.nonNativeDeviceClass(className: trimmedClass)
        }

        guard !supportsGPUTraceDocument else {
            throw Violation.gpuTraceDocumentSupported(className: trimmedClass)
        }

        return VerifiedDevice(
            deviceName: deviceName,
            deviceClassName: trimmedClass,
            supportsGPUTraceDocument: false
        )
    }

    /// Queries the live Metal default device and fails closed unless it is an
    /// authentic unwrapped Apple Silicon `AGX*` hardware device with
    /// `MTLCaptureManager.shared().supportsDestination(.gpuTraceDocument) == false`.
    public static func verifyNativeMetalDevice() throws -> VerifiedDevice {
        #if canImport(Metal)
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw Violation.metalUnavailable
        }
        let className = String(describing: type(of: device))
        let supportsTrace = MTLCaptureManager.shared().supportsDestination(.gpuTraceDocument)
        return try evaluate(
            deviceName: device.name,
            deviceClassName: className,
            supportsGPUTraceDocument: supportsTrace
        )
        #else
        throw Violation.metalUnavailable
        #endif
    }
}
