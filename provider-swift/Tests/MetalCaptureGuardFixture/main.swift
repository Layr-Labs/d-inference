// Test-only: runs the live Metal capture guard (`MetalCaptureGuard.verifyNativeMetalDevice`) in this
// process with the loaded-image rule of the build environment named by its argument (`pentest`, `prod`,
// `dev`, `staging`), and with the Metal environment the test starts it with. Prints the result as JSON
// for `MetalCaptureGuardLiveTests`: `verdict` (`native` or `refused`), `device_class` or `violation`,
// and `metal_tools_loaded` (MetalTools is among this process's images). Release builds name their
// products, so none builds or ships it.
import Foundation
import MachO
@testable import ProviderCore

guard let environment = CommandLine.arguments.dropFirst().first.flatMap(BuildEnvironment.init(rawValue:)) else {
    FileHandle.standardError.write(Data("usage: metal-capture-guard-fixture prod|dev|staging|pentest\n".utf8))
    exit(2)
}
var result: [String: Any] = [:]
do {
    let device = try MetalCaptureGuard.verifyNativeMetalDevice(environment: environment)
    result["verdict"] = "native"
    result["device_class"] = device.className
} catch {
    result["verdict"] = "refused"
    result["violation"] = String(describing: error)
}
let images = (0..<_dyld_image_count()).compactMap { _dyld_get_image_name($0).map { String(cString: $0) } }
result["metal_tools_loaded"] = images.contains("/System/Library/PrivateFrameworks/MetalTools.framework/Versions/A/MetalTools")
FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]))
