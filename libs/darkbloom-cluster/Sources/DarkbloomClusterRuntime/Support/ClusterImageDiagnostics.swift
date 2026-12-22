import DarkbloomProcessHardening

/// Before a member decodes a request image: refuses it while a Core Image or
/// ImageIO setting that writes, prints or changes what is decoded or rendered
/// is on in this process (`CoreImageDiagnostics.requestImageViolations`, read
/// afresh for each image). The error names no setting; `darkbloom doctor`
/// names a stored one.
func requireImageDiagnosticsOff() throws {
    guard CoreImageDiagnostics.requestImageViolations().isEmpty else {
        throw ProbeError(CoreImageDiagnostics.requestImageRefusal)
    }
}
