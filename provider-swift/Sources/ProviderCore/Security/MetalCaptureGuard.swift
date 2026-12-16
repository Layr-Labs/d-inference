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

    /// Whether a loaded image refuses serving, per build environment. This switch is the only place the
    /// rule differs between environments; `BuildEnvironment.current` is fixed when the binary is compiled.
    ///
    /// - pentest: only the image that captures this process's Metal work, matched by its exact file
    ///   name: the capture layer Metal loads when capture is on (`GPUToolsCapture`) or Xcode's view
    ///   debugger. MPSCore links MetalTools, so MetalTools is loaded in every process that links
    ///   Foundation, with capture off (macOS 27.2.1); the pen-test build does not refuse it.
    /// - prod, dev, staging: any image whose path contains one of the capture or GPU tools names.
    static func refusesLoadedImage(_ path: String, environment: BuildEnvironment) -> Bool {
        switch environment {
        case .pentest:
            guard let name = path.split(separator: "/").last else { return false }
            return name == "GPUToolsCapture" || name == "libViewDebuggerSupport.dylib"
        case .prod, .dev, .staging:
            let normalizedPath = path.lowercased()
            return ["gputoolscapture", "metaltools", "gputoolscore", "libviewdebuggersupport"]
                .contains(where: { normalizedPath.contains($0) })
        }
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
