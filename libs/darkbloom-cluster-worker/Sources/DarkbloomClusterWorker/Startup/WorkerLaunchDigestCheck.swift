import DarkbloomClusterProtocol

/// Compares the GPU code this worker runs with the digests its launcher checked
/// (`ClusterWorkerLaunchDigest`), before any GPU work.
enum WorkerLaunchDigestCheck {
    /// Returns the line reporting the result. A difference always refuses. The
    /// installed owner always passes every digest, so a release worker
    /// (`required`) refuses to start without one; a local build started by hand
    /// may omit them and then runs what it has, whose digest the line names.
    static func require(_ digest: ClusterWorkerLaunchDigest, running: String, expected: String?,
                        required: Bool) throws -> String {
        let line = "darkbloom-\(digest.reportName)-v1 sha256=\(running)"
        guard let expected else {
            guard !required else {
                throw WorkerFailure.invalid("A release worker needs the \(digest.fileName) digest its launcher checked (\(digest.argument))")
            }
            return line + " launcher=none"
        }
        guard expected == running else {
            throw WorkerFailure.invalid("The worker's \(digest.fileName) differs from the digest its launcher checked")
        }
        return line + " launcher=matched"
    }
}

private extension ClusterWorkerLaunchDigest {
    var reportName: String {
        switch self {
        case .metallib: "metallib"
        case .resourceLibrary: "resource-library"
        }
    }
}
