import MLXLMCommon

/// The Metal sources this runtime compiles at run time are built into the
/// binary (MLXLMCommon's embedded sources); none is read from a file.
public enum ClusterKernelSources {
    /// The SHA-256 of the paged-attention source this binary compiles: the
    /// worker's `resourceLibrary` launch digest (`ClusterWorkerLaunchDigest`).
    public static var pagedAttentionSHA256: String { EmbeddedMetalSourceDigests.pagedAttentionSHA256 }
}
