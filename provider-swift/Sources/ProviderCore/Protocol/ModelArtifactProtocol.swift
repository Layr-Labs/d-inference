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
public enum ModelArtifactProtocol {
    public static let v1 = 1
}
