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

    private static let metalTools = "/System/Library/PrivateFrameworks/MetalTools.framework/Versions/A/MetalTools"

    /// Every capture, transport or replay image, by file name, in every build environment.
    static let captureImages = [
        "/System/Library/PrivateFrameworks/GPUToolsCapture.framework/Versions/A/GPUToolsCapture",
        "/System/Library/PrivateFrameworks/GPUToolsCaptureODIE.framework/Versions/A/GPUToolsCaptureODIE",
        "/System/Library/PrivateFrameworks/GPUToolsCaptureCoreAI.framework/Versions/A/GPUToolsCaptureCoreAI",
        "/System/Library/PrivateFrameworks/GPUToolsTransport.framework/Versions/A/GPUToolsTransport",
        "/System/Library/PrivateFrameworks/GPUToolsCore.framework/Versions/A/GPUToolsCore",
        "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/Library/Debugger/libViewDebuggerSupport.dylib",
    ]

    @Test(arguments: BuildEnvironment.allCases, Self.captureImages)
    func rejectsTheCaptureLayer(environment: BuildEnvironment, path: String) {
        #expect(throws: MetalCaptureGuard.Violation.captureImageLoaded) {
            try MetalCaptureGuard.evaluate(deviceName: "Apple GPU", deviceClassName: "AGXDevice",
                supportsGPUTraceDocument: false, loadedImagePaths: [Self.metalTools, "/native.dylib", path],
                environment: environment)
        }
    }

    /// MetalTools is in Foundation's own dependency tree (MPSCore links it), so it is loaded in every
    /// process with capture off (macOS 27.2.1). No build environment refuses it.
    @Test(arguments: BuildEnvironment.allCases)
    func acceptsMetalTools(environment: BuildEnvironment) throws {
        let device = try MetalCaptureGuard.evaluate(deviceName: "Apple GPU", deviceClassName: "AGXDevice",
            supportsGPUTraceDocument: false,
            loadedImagePaths: ["/System/Library/Frameworks/Metal.framework/Versions/A/Metal", Self.metalTools],
            environment: environment)
        #expect(device.className == "AGXDevice")
    }

    /// The rule matches file names, not substrings of a path.
    @Test(arguments: BuildEnvironment.allCases)
    func matchesTheFileNameOnly(environment: BuildEnvironment) throws {
        _ = try MetalCaptureGuard.evaluate(deviceName: "Apple GPU", deviceClassName: "AGXDevice",
            supportsGPUTraceDocument: false,
            loadedImagePaths: ["/tmp/GPUToolsCapture.framework/Versions/A/Native", "/opt/MyGPUToolsCapture",
                               "/opt/libViewDebuggerSupport.dylib.bak"],
            environment: environment)
    }

    /// The default file system is case-insensitive, so a differently cased name loads the same image.
    @Test(arguments: BuildEnvironment.allCases, [
        "/System/Library/PrivateFrameworks/GPUToolsCapture.framework/Versions/A/gputoolscapture",
        "/System/Library/PrivateFrameworks/GPUToolsCapture.framework/Versions/A/GPUTOOLSCAPTURE",
        "/opt/gpuToolsTransport",
        "/opt/LIBVIEWDEBUGGERSUPPORT.DYLIB",
        "/opt/libviewdebuggersupport.dylib",
    ])
    func matchesAnyCasing(environment: BuildEnvironment, path: String) {
        #expect(throws: MetalCaptureGuard.Violation.captureImageLoaded) {
            try MetalCaptureGuard.evaluate(deviceName: "Apple GPU", deviceClassName: "AGXDevice",
                supportsGPUTraceDocument: false, loadedImagePaths: [Self.metalTools, path],
                environment: environment)
        }
    }
}
