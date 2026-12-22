/// A SHA-256 of GPU code a native worker runs, which its launcher checked and
/// passes to the worker so that it can compare it with what it actually runs:
///
/// - `metallib`: the `mlx.metallib` beside the worker, whose bytes the worker
///   reads once and gives MLX;
/// - `resourceLibrary`: the paged-attention Metal source, which the worker
///   compiles from the copy built into its binary (`pagedattention.metal`
///   beside it is that source's shipped copy).
///
/// The installed owner passes the digests of the files it verified as
/// `argument`s. A member that starts the owner puts the digests it verified
/// (and registers) in the owner's environment (`environmentName`), and the
/// owner launches the worker only when they are equal. The worker refuses to
/// start when what it runs has another digest.
public enum ClusterWorkerLaunchDigest: CaseIterable, Sendable {
    case metallib
    case resourceLibrary

    /// The worker's launch argument.
    public var argument: String {
        switch self {
        case .metallib: "--metallib-sha256"
        case .resourceLibrary: "--resource-library-sha256"
        }
    }

    /// The owner's environment value, set only by the member that launches it.
    public var environmentName: String {
        switch self {
        case .metallib: "DARKBLOOM_CLUSTER_WORKER_METALLIB_SHA256"
        case .resourceLibrary: "DARKBLOOM_CLUSTER_WORKER_RESOURCE_LIBRARY_SHA256"
        }
    }

    /// The file the launcher hashes, beside the worker (the metallib is found as
    /// the worker finds it, `ProcessMetallibImage`).
    public var fileName: String {
        switch self {
        case .metallib: "mlx.metallib"
        case .resourceLibrary: "pagedattention.metal"
        }
    }

    /// Lowercase hexadecimal, 64 digits.
    public static func isValid(_ value: String) -> Bool { ClusterWorkerValidation.hash(value) }
}
