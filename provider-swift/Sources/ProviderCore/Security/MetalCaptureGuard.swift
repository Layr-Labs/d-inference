import Darwin
import Foundation
import MachO
import ObjectiveC
#if canImport(Metal)
import Metal
#endif

public enum MetalCaptureGuard {
    public struct VerifiedDevice: Equatable, Sendable {
        public let name: String
        public let className: String
    }

    public enum Violation: Error, Equatable, CustomStringConvertible {
        case noDevice
        case wrappedDevice
        case unknownDeviceClass
        case gpuTraceDocumentSupported
        case captureImageLoaded
        case unreadableImage

        public var description: String {
            switch self {
            case .noDevice: "no native Metal device is available"
            case .wrappedDevice: "the Metal device uses a capture, debug, or validation wrapper"
            case .unknownDeviceClass: "the Metal device class is not a recognized native driver"
            case .gpuTraceDocumentSupported: "Metal reports support for GPU trace document capture"
            case .captureImageLoaded: "a Metal capture or GPU debugging library is loaded"
            case .unreadableImage: "a loaded image could not be identified"
            }
        }
    }

    public static func evaluate(
        deviceName: String, deviceClassName: String, supportsGPUTraceDocument: Bool, loadedImagePaths: [String]
    ) throws -> VerifiedDevice {
        try evaluate(deviceName: deviceName, deviceClassName: deviceClassName,
                     supportsGPUTraceDocument: supportsGPUTraceDocument, loadedImagePaths: loadedImagePaths,
                     environment: .current)
    }

    /// `environment` selects the loaded-image rule (`refusesLoadedImage`). Production code reaches this
    /// only through the overloads without it, which pass `BuildEnvironment.current`.
    static func evaluate(
        deviceName: String, deviceClassName: String, supportsGPUTraceDocument: Bool, loadedImagePaths: [String],
        environment: BuildEnvironment
    ) throws -> VerifiedDevice {
        let className = deviceClassName.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedClass = className.lowercased()
        let wrapperNames = ["capture", "tools", "debug", "validation", "wrapper"]
        guard !wrapperNames.contains(where: { normalizedClass.contains($0) }) else {
            throw Violation.wrappedDevice
        }
        guard className.hasPrefix("AGX") || className.hasPrefix("MTLIOAccel") else {
            throw Violation.unknownDeviceClass
        }
        guard !supportsGPUTraceDocument else { throw Violation.gpuTraceDocumentSupported }

        for path in loadedImagePaths where refusesLoadedImage(path, environment: environment) {
            throw Violation.captureImageLoaded
        }
        return VerifiedDevice(name: deviceName, className: className)
    }

    /// Whether a loaded image refuses serving. The rule is the same in every build environment: an
    /// image that captures, transports or replays this process's Metal work, matched by its file name.
    /// Case-insensitive, on the file name only. That is any `GPUTools` image (`GPUToolsCapture`, `GPUToolsCaptureODIE`, `GPUToolsCaptureCoreAI`,
    /// `GPUToolsTransport`, `GPUToolsCore`, ...) or Xcode's view debugger (`libViewDebuggerSupport.dylib`).
    /// MetalTools is not refused: it is in Foundation's own dependency tree (MPSCore links it), so it is
    /// loaded in every process with capture off (macOS 27.2.1). Capture turned on is still refused by the
    /// pre-dyld environment strip, the device-wrapper and trace-document checks above and the absence
    /// of get-task-allow.
    static func refusesLoadedImage(_ path: String, environment _: BuildEnvironment) -> Bool {
        // The file system is case-insensitive by default, so any casing of these names loads the same image.
        guard let name = path.split(separator: "/").last?.lowercased() else { return false }
        return name.hasPrefix("gputools") || name == "libviewdebuggersupport.dylib"
    }

    public static func verifyNativeMetalDevice() throws -> VerifiedDevice {
        try verifyNativeMetalDevice(environment: .current)
    }

    /// The live check with a named environment's loaded-image rule; see `evaluate(environment:)`.
    static func verifyNativeMetalDevice(environment: BuildEnvironment) throws -> VerifiedDevice {
        #if canImport(Metal)
        guard let device = MTLCreateSystemDefaultDevice() else { throw Violation.noDevice }
        let className = String(cString: object_getClassName(device))
        let supportsTrace = MTLCaptureManager.shared().supportsDestination(.gpuTraceDocument)
        let paths = try (0..<_dyld_image_count()).map { index in
            guard let path = _dyld_get_image_name(index) else { throw Violation.unreadableImage }
            return String(cString: path)
        }
        return try evaluate(deviceName: device.name, deviceClassName: className,
                            supportsGPUTraceDocument: supportsTrace, loadedImagePaths: paths, environment: environment)
        #else
        throw Violation.noDevice
        #endif
    }
}
