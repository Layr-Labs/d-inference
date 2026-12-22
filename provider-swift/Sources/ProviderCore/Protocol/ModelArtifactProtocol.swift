import Foundation

/// The model artifact protocol: the provider registers
/// `model_artifact_protocol` (`v1`), a coordinator that knows it asks for it in
/// each `attestation_challenge`, and the answer then carries, under the
/// status signature, the SHA-256 of each tokenizer, chat template and
/// configuration file that each loaded model's tokenizer was built from
/// (`model_artifact_hashes`, `TokenizerHandle.artifactHashes`). The
/// coordinator compares them with the catalog's files of the revision whose
/// weight hash the provider reports. Mirrors protocol.ModelArtifactProtocolV1
/// (Go).
///
/// `DARKBLOOM_MODEL_ARTIFACT_PROTOCOL`: on unless `0`, `off`, `false` or `no`
/// (trimmed, any case). Off, the provider neither offers nor answers it, as a
/// provider before 0.11.2: the registration and every signed status are that
/// provider's. Read once per process; tests set `enabled`.
public enum ModelArtifactProtocol {
    public static let v1 = 1

    static let environmentKey = "DARKBLOOM_MODEL_ARTIFACT_PROTOCOL"
    @TaskLocal static var enabled = !ToolOutputLeniencySwitch.isOff(
        ProcessInfo.processInfo.environment[environmentKey])

    /// The version a registration offers; nil omits the field.
    static var offered: Int? { enabled ? v1 : nil }

    /// Whether a challenge with this `model_artifact_protocol` gets the digests.
    static func answers(_ requested: Int?) -> Bool { enabled && requested == v1 }
}
