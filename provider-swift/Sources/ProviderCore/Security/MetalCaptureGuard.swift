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

        let captureImages = ["gputoolscapture", "metaltools", "gputoolscore", "libviewdebuggersupport"]
        for path in loadedImagePaths {
            let normalizedPath = path.lowercased()
            if captureImages.contains(where: { normalizedPath.contains($0) }) {
                throw Violation.captureImageLoaded
            }
        }
        return VerifiedDevice(name: deviceName, className: className)
    }

    public static func verifyNativeMetalDevice() throws -> VerifiedDevice {
        #if canImport(Metal)
        guard let device = MTLCreateSystemDefaultDevice() else { throw Violation.noDevice }
        let className = String(cString: object_getClassName(device))
        let supportsTrace = MTLCaptureManager.shared().supportsDestination(.gpuTraceDocument)
        let paths = try (0..<_dyld_image_count()).map { index in
            guard let path = _dyld_get_image_name(index) else { throw Violation.unreadableImage }
            return String(cString: path)
        }
        return try evaluate(deviceName: device.name, deviceClassName: className,
                            supportsGPUTraceDocument: supportsTrace, loadedImagePaths: paths)
        #else
        throw Violation.noDevice
        #endif
    }
}
