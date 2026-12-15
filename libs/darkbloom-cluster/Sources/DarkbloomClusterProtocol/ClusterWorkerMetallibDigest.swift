/// The SHA-256 of the `mlx.metallib` a native worker's launcher checked,
/// carried to the worker so that it can compare it with the bytes it gave MLX.
///
/// The installed owner passes the digest of the library it verified as
/// `argument`. A member that starts the owner puts the digest it verified (and
/// registers) in the owner's environment (`environmentName`), and the owner
/// launches the worker only when the two are equal. The worker reads its
/// library once into memory, hashes those bytes, gives them to MLX and refuses
/// to start when their digest differs from `argument`.
public enum ClusterWorkerMetallibDigest {
    /// The worker's launch argument.
    public static let argument = "--metallib-sha256"
    /// The owner's environment value, set only by the member that launches it.
    public static let environmentName = "DARKBLOOM_CLUSTER_WORKER_METALLIB_SHA256"

    /// Lowercase hexadecimal, 64 digits.
    public static func isValid(_ value: String) -> Bool { ClusterWorkerValidation.hash(value) }
}
