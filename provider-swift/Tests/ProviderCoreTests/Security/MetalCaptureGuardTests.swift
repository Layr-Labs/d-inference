import Testing
@testable import ProviderCore

@Suite("Metal capture guard")
struct MetalCaptureGuardTests {
    @Test(arguments: [" AGXMetalDevice ", "MTLIOAccelDevice"])
    func recognizesNativeDrivers(className: String) throws {
        let device = try MetalCaptureGuard.evaluate(deviceName: "Apple GPU", deviceClassName: className,
            supportsGPUTraceDocument: false, loadedImagePaths: ["/System/Library/Frameworks/Metal.framework/Metal"])
        #expect(device.name == "Apple GPU")
        #expect(device.className == className.filter { $0 != " " })
    }

    @Test(arguments: ["Capture", "tOoLs", "DEBUG", "Validation", "wrapper"])
    func rejectsWrappersEvenWithANativePrefix(marker: String) {
        #expect(throws: MetalCaptureGuard.Violation.wrappedDevice) {
            try MetalCaptureGuard.evaluate(deviceName: "Apple GPU", deviceClassName: "AGX" + marker,
                supportsGPUTraceDocument: false, loadedImagePaths: [])
        }
    }

    @Test(arguments: ["", "someAGXDevice", "agxDevice", "MTLDevice"])
    func rejectsUnrecognizedClasses(className: String) {
        #expect(throws: MetalCaptureGuard.Violation.unknownDeviceClass) {
            try MetalCaptureGuard.evaluate(deviceName: "Apple GPU", deviceClassName: className,
                supportsGPUTraceDocument: false, loadedImagePaths: [])
        }
    }

    @Test func rejectsTraceDocumentSupport() {
        #expect(throws: MetalCaptureGuard.Violation.gpuTraceDocumentSupported) {
            try MetalCaptureGuard.evaluate(deviceName: "Apple GPU", deviceClassName: "AGXDevice",
                supportsGPUTraceDocument: true, loadedImagePaths: [])
        }
    }

    @Test(arguments: ["GPUToolsCapture", "MetalTools", "GPUToolsCore", "libViewDebuggerSupport"])
    func rejectsCaptureImages(path: String) {
        #expect(throws: MetalCaptureGuard.Violation.captureImageLoaded) {
            try MetalCaptureGuard.evaluate(deviceName: "Apple GPU", deviceClassName: "AGXDevice",
                supportsGPUTraceDocument: false, loadedImagePaths: ["/native.dylib", "/System/\(path).dylib"])
        }
    }

    private static let metalTools = "/System/Library/PrivateFrameworks/MetalTools.framework/Versions/A/MetalTools"

    @Test(arguments: [
        "/System/Library/PrivateFrameworks/GPUToolsCapture.framework/Versions/A/GPUToolsCapture",
        "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/Library/Debugger/libViewDebuggerSupport.dylib",
    ])
    func pentestRejectsTheCaptureLayer(path: String) {
        #expect(throws: MetalCaptureGuard.Violation.captureImageLoaded) {
            try MetalCaptureGuard.evaluate(deviceName: "Apple GPU", deviceClassName: "AGXDevice",
                supportsGPUTraceDocument: false, loadedImagePaths: ["/native.dylib", path], environment: .pentest)
        }
    }

    /// MPSCore links MetalTools, so it is loaded in a plain process with capture off (macOS 27.2.1).
    @Test func pentestAcceptsMetalTools() throws {
        let device = try MetalCaptureGuard.evaluate(deviceName: "Apple GPU", deviceClassName: "AGXDevice",
            supportsGPUTraceDocument: false, loadedImagePaths: [Self.metalTools], environment: .pentest)
        #expect(device.className == "AGXDevice")
    }

    @Test(arguments: BuildEnvironment.allCases.filter { $0 != .pentest })
    func otherEnvironmentsStillRejectMetalTools(environment: BuildEnvironment) {
        #expect(throws: MetalCaptureGuard.Violation.captureImageLoaded) {
            try MetalCaptureGuard.evaluate(deviceName: "Apple GPU", deviceClassName: "AGXDevice",
                supportsGPUTraceDocument: false, loadedImagePaths: [Self.metalTools], environment: environment)
        }
    }
}
