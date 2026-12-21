/// AttestationBuilder -- constructs signed attestation blobs for coordinator verification.
///
/// Builds a JSON blob containing the provider's hardware identity, security
/// posture, and public keys, then signs it with the Secure Enclave P-256 key.
/// The coordinator verifies the signature to confirm the attestation came from
/// a genuine Secure Enclave on the claimed hardware.
///
/// The blob is JSON-encoded with sorted keys (matching Go's encoding/json
/// map key ordering) so that both sides produce identical bytes for signature
/// verification.
///
/// Ported from `enclave/Sources/DarkbloomEnclave/Attestation.swift`.

import CryptoKit
import Foundation
import os

private let logger = Logger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "attestation")

// MARK: - Data Types

/// An attestation blob containing hardware and software security state.
///
/// Fields are in alphabetical order by JSON key name. This ordering is critical
/// because the Go coordinator must produce identical JSON for signature verification.
/// Using JSONEncoder with .sortedKeys ensures deterministic output.
public struct AttestationBlob: Codable, Sendable {
    public let authenticatedRootEnabled: Bool
    public let binaryHash: String?
    /// Structured hardware family and live runtime identity are signed here,
    /// not inferred from unsigned Register siblings at the coordinator.
    public let chipFamily: String?
    public let chipName: String
    public let encryptionPublicKey: String?
    public let hardwareModel: String
    public let metallibHash: String?
    public let osVersion: String
    public let publicKey: String
    public let rdmaDisabled: Bool
    public let runtimeCapabilities: [ProviderRuntimeCapability]?
    public let secureBootEnabled: Bool
    public let secureEnclaveAvailable: Bool
    public let serialNumber: String?
    public let sipEnabled: Bool
    public let systemVolumeHash: String?
    public let timestamp: Date

    enum CodingKeys: String, CodingKey {
        case authenticatedRootEnabled
        case binaryHash
        case chipFamily
        case chipName
        case encryptionPublicKey
        case hardwareModel
        case metallibHash
        case osVersion
        case publicKey
        case rdmaDisabled
        case runtimeCapabilities
        case secureBootEnabled
        case secureEnclaveAvailable
        case serialNumber
        case sipEnabled
        case systemVolumeHash
        case timestamp
    }
}

/// A signed attestation: the blob plus a DER-encoded P-256 ECDSA signature,
/// both base64-encoded.
///
/// The signature covers the JSON-encoded attestation blob (with sorted keys).
/// The coordinator verifies this signature using the public key embedded in
/// the attestation blob itself.
public struct SignedAttestation: Codable, Sendable {
    public let attestation: AttestationBlob
    public let signature: String  // base64 DER-encoded ECDSA signature
}

/// Fields covered by `status_signature` in an attestation challenge response.
public struct StatusCanonicalInput: Sendable, Equatable {
    public var nonce: String
    public var timestamp: String
    public var rdmaDisabled: Bool?
    public var sipEnabled: Bool?
    public var secureBootEnabled: Bool?
    public var binaryHash: String?
    public var activeModelHash: String?
    public var templateHashes: [String: String]
    public var modelHashes: [String: String]
    /// `model_artifact_hashes` (`ModelArtifactProtocol.v1`): signed only when
    /// not empty, which a challenge that did not ask for them leaves it, so
    /// the canonical bytes stay those an older coordinator rebuilds.
    public var modelArtifactHashes: [String: [String: String]]

    public init(
        nonce: String,
        timestamp: String,
        rdmaDisabled: Bool? = nil,
        sipEnabled: Bool? = nil,
        secureBootEnabled: Bool? = nil,
        binaryHash: String? = nil,
        activeModelHash: String? = nil,
        templateHashes: [String: String] = [:],
        modelHashes: [String: String] = [:],
        modelArtifactHashes: [String: [String: String]] = [:]
    ) {
        self.nonce = nonce
        self.timestamp = timestamp
        self.rdmaDisabled = rdmaDisabled
        self.sipEnabled = sipEnabled
        self.secureBootEnabled = secureBootEnabled
        self.binaryHash = binaryHash
        self.activeModelHash = activeModelHash
        self.templateHashes = templateHashes
        self.modelHashes = modelHashes
        self.modelArtifactHashes = modelArtifactHashes
    }
}

private struct StatusCanonicalPayload: Encodable {
    let nonce: String
    let timestamp: String
    let rdmaDisabled: Bool?
    let sipEnabled: Bool?
    let secureBootEnabled: Bool?
    let binaryHash: String?
    let activeModelHash: String?
    let templateHashes: [String: String]?
    let modelHashes: [String: String]?
    let modelArtifactHashes: [String: [String: String]]?

    enum CodingKeys: String, CodingKey {
        case nonce
        case timestamp
        case rdmaDisabled = "rdma_disabled"
        case sipEnabled = "sip_enabled"
        case secureBootEnabled = "secure_boot_enabled"
        case binaryHash = "binary_hash"
        case activeModelHash = "active_model_hash"
        case templateHashes = "template_hashes"
        case modelHashes = "model_hashes"
        case modelArtifactHashes = "model_artifact_hashes"
    }
}

public enum StatusCanonical {
    public static func build(_ input: StatusCanonicalInput) throws -> Data {
        let payload = StatusCanonicalPayload(
            nonce: input.nonce,
            timestamp: input.timestamp,
            rdmaDisabled: input.rdmaDisabled,
            sipEnabled: input.sipEnabled,
            secureBootEnabled: input.secureBootEnabled,
            binaryHash: nonEmpty(input.binaryHash),
            activeModelHash: nonEmpty(input.activeModelHash),
            templateHashes: input.templateHashes.isEmpty ? nil : input.templateHashes,
            modelHashes: input.modelHashes.isEmpty ? nil : input.modelHashes,
            modelArtifactHashes: input.modelArtifactHashes.isEmpty ? nil : input.modelArtifactHashes
        )

        // JSONEncoder's sortedKeys ordering matches Go's encoding/json bytewise
        // string-key ordering, including for mixed-case keys in nested maps.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let encoded = try encoder.encode(payload)
        // Go escapes these two scalars even with HTML escaping disabled.
        // Replace actual scalars after encoding, preserving literal backslash-u
        // text and JSONEncoder's existing string escaping.
        let canonical = String(decoding: encoded, as: UTF8.self)
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
        return Data(canonical.utf8)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}

// MARK: - Builder

/// Builds and signs attestation blobs using a Secure Enclave signing key.
///
/// Accepts any `AttestationSigner` -- either the ephemeral
/// `SecureEnclaveIdentity` (CryptoKit) or the persistent
/// `PersistentEnclaveKey` (Security framework, keychain-backed).
///
/// Usage:
///   1. Create or load a signing key (ephemeral or persistent)
///   2. Create an AttestationBuilder with that signer
///   3. Call `buildAttestation()` to get a SignedAttestation
///   4. Serialize to JSON and include in the Register message
public final class AttestationBuilder: @unchecked Sendable {
    private let identity: any AttestationSigner

    public init(identity: any AttestationSigner) {
        self.identity = identity
    }

    /// Build an attestation blob from the current system state and sign it.
    ///
    /// The blob is JSON-encoded with .sortedKeys for deterministic output,
    /// then signed with the Secure Enclave P-256 key. The coordinator
    /// reproduces the same JSON encoding to verify the signature.
    ///
    /// - Parameters:
    ///   - encryptionPublicKey: Optional base64-encoded X25519 public key to bind
    ///     to this attestation.
    ///   - binaryHash: Optional SHA-256 hex hash of the provider binary. The
    ///     coordinator verifies this matches the expected blessed version.
    public func buildAttestation(
        encryptionPublicKey: String? = nil,
        binaryHash: String? = nil,
        chipFamily: ChipFamily? = nil,
        runtimeCapabilities: Set<ProviderRuntimeCapability> = [],
        metallibHash: String? = nil
    ) throws -> SignedAttestation {
        let blob = AttestationBlob(
            authenticatedRootEnabled: checkAuthenticatedRootEnabled(),
            binaryHash: binaryHash,
            chipFamily: chipFamily?.rawValue,
            chipName: detectChipName(),
            encryptionPublicKey: encryptionPublicKey,
            hardwareModel: detectHardwareModel(),
            metallibHash: metallibHash,
            osVersion: detectOSVersion(),
            publicKey: identity.publicKeyBase64,
            rdmaDisabled: checkRDMADisabled(),
            runtimeCapabilities: runtimeCapabilities.isEmpty
                ? nil
                : runtimeCapabilities.sorted(),
            secureBootEnabled: checkSecureBootEnabled(),
            secureEnclaveAvailable: SecureEnclave.isAvailable,
            serialNumber: detectSerialNumber(),
            sipEnabled: checkSIPEnabled(),
            systemVolumeHash: systemVolumeHash(),
            timestamp: Date()
        )

        // Encode with sorted keys for deterministic JSON (must match Go's encoding)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        let blobData = try encoder.encode(blob)

        // Sign the JSON bytes with the Secure Enclave key
        let signature = try identity.sign(blobData)

        logger.info("Built signed attestation blob (\(blobData.count) bytes)")
        return SignedAttestation(
            attestation: blob,
            signature: signature.base64EncodedString()
        )
    }

    /// Build the attestation and return it as raw JSON bytes.
    ///
    /// Returns the signed attestation as deterministic JSON (sorted keys),
    /// suitable for embedding in a WebSocket Register message. The raw bytes
    /// preserve the exact encoding needed for signature verification.
    public func buildAttestationJSON(
        encryptionPublicKey: String? = nil,
        binaryHash: String? = nil,
        chipFamily: ChipFamily? = nil,
        runtimeCapabilities: Set<ProviderRuntimeCapability> = [],
        metallibHash: String? = nil
    ) throws -> Data {
        let signed = try buildAttestation(
            encryptionPublicKey: encryptionPublicKey,
            binaryHash: binaryHash,
            chipFamily: chipFamily,
            runtimeCapabilities: runtimeCapabilities,
            metallibHash: metallibHash
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(signed)
    }

    /// Verify a signed attestation's signature against the embedded public key.
    ///
    /// This re-encodes the attestation blob with the same encoder settings
    /// (.sortedKeys, .iso8601) and verifies the P-256 ECDSA signature.
    /// Used for local verification; the coordinator has its own Go
    /// implementation of this verification.
    public static func verify(_ signed: SignedAttestation) -> Bool {
        guard let pubKeyData = Data(base64Encoded: signed.attestation.publicKey),
              let sigData = Data(base64Encoded: signed.signature)
        else {
            return false
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        guard let blobData = try? encoder.encode(signed.attestation) else {
            return false
        }

        return SecureEnclaveIdentity.verify(
            signature: sigData,
            for: blobData,
            publicKey: pubKeyData
        )
    }
}

// MARK: - Challenge-Response

/// An attestation challenge that is not the coordinator's shape, or whose
/// timestamp is not current; nothing was signed.
public struct AttestationChallengeRefused: Error, CustomStringConvertible, Equatable {
    public var description: String { "attestation challenge is not a current coordinator challenge" }
}

extension AttestationBuilder {

    /// Sign an attestation challenge from the coordinator.
    ///
    /// The coordinator sends periodic `attestation_challenge` messages with
    /// a random nonce and timestamp. The provider signs them with its Secure
    /// Enclave key to prove the same hardware is still running.
    ///
    /// Returns a base64-encoded DER ECDSA signature of
    /// `signingProtocol.challengeBytes`: the UTF-8 bytes of `nonce + timestamp`,
    /// behind the challenge label when the coordinator asked for labels.
    ///
    /// The same key signs the registration attestation, so only a challenge of
    /// the coordinator's shape with a current timestamp is signed
    /// (`SealedChallengeShape.isAttestationChallenge`); anything else throws
    /// `AttestationChallengeRefused` before the key is used.
    public func signChallenge(
        nonce: String, timestamp: String, signingProtocol: AttestationSigningProtocol, now: Date = Date()
    ) throws -> String {
        guard SealedChallengeShape.isAttestationChallenge(nonce: nonce, timestamp: timestamp, now: now) else {
            throw AttestationChallengeRefused()
        }
        let sigData = try identity.sign(signingProtocol.challengeBytes(nonce: nonce, timestamp: timestamp))
        return sigData.base64EncodedString()
    }

    /// Build a full attestation response for a coordinator challenge.
    ///
    /// Includes the signed nonce, current security state, and the signed
    /// canonical status for the coordinator to verify provider state. Both
    /// signatures follow `signingProtocol`: under ``AttestationSigningProtocol/purposeLabelled``
    /// each carries its own label.
    public func buildChallengeResponse(
        nonce: String,
        timestamp: String,
        signingProtocol: AttestationSigningProtocol,
        providerPublicKey: String,
        binaryHash: String? = nil,
        activeModelHash: String? = nil,
        runtimeHashes: RuntimeHashes? = nil,
        modelHashes: [String: String] = [:],
        modelArtifactHashes: [String: [String: String]] = [:],
        now: Date = Date(),
        securityCommands: SecurityCommandRunner = BootSecuritySnapshot.liveRunner
    ) throws -> ProviderMessage.AttestationResponse {
        // First: a refused challenge signs nothing, the status below included.
        let signature = try signChallenge(
            nonce: nonce, timestamp: timestamp, signingProtocol: signingProtocol, now: now)

        // Each command is bounded (`securityCommands`, 5 s live), so a hung tool can't hold the reply past the
        // coordinator's 30 s: at most rdma_ctl, csrutil status (only when the kernel's SIP value can't be read),
        // csrutil authenticated-root and diskutil, 20 s in all. One that doesn't answer reports not confirmed.
        let rdmaDisabled = checkRDMADisabled(runner: securityCommands)
        let sipEnabled = checkSIPEnabled(runner: securityCommands)
        let secureBootEnabled = checkSecureBootEnabled(runner: securityCommands)
        let statusData = try StatusCanonical.build(StatusCanonicalInput(
            nonce: nonce,
            timestamp: timestamp,
            rdmaDisabled: rdmaDisabled,
            sipEnabled: sipEnabled,
            secureBootEnabled: secureBootEnabled,
            binaryHash: binaryHash,
            activeModelHash: activeModelHash,
            templateHashes: runtimeHashes?.templateHashes ?? [:],
            modelHashes: modelHashes,
            modelArtifactHashes: modelArtifactHashes
        ))
        let statusSignature = try identity.sign(signingProtocol.statusBytes(statusData)).base64EncodedString()

        return ProviderMessage.AttestationResponse(
            nonce: nonce,
            signature: signature,
            statusSignature: statusSignature,
            publicKey: providerPublicKey,
            rdmaDisabled: rdmaDisabled,
            sipEnabled: sipEnabled,
            secureBootEnabled: secureBootEnabled,
            binaryHash: binaryHash,
            activeModelHash: activeModelHash,
            templateHashes: runtimeHashes?.templateHashes ?? [:],
            modelHashes: modelHashes,
            modelArtifactHashes: modelArtifactHashes
        )
    }
}

// MARK: - System Info Helpers

/// Get the machine model identifier (e.g., "Mac16,1") via sysctl.
private func detectHardwareModel() -> String {
    var size: Int = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    guard size > 0 else { return "Unknown" }
    var model = [CChar](repeating: 0, count: size)
    sysctlbyname("hw.model", &model, &size, nil, 0)
    return String(cString: model)
}

/// Get the chip name (e.g., "Apple M4 Max") from system_profiler.
///
/// Parses the "Chip:" line from SPHardwareDataType output. Returns "Unknown"
/// if the chip name cannot be determined.
private func detectChipName() -> String {
    guard let output = try? SecurityCommandRunner.live.run(
        "/usr/sbin/system_profiler", ["SPHardwareDataType"]).stdout
    else { return "Unknown" }

    for line in output.components(separatedBy: "\n") {
        if line.contains("Chip:") {
            return line.components(separatedBy: ":").last?
                .trimmingCharacters(in: .whitespaces) ?? "Unknown"
        }
    }
    return "Unknown"
}

/// Get the OS version string (e.g., "15.3.0").
private func detectOSVersion() -> String {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
}

/// Get the hardware serial number. It is a signed self-report, not
/// Apple-certified; the coordinator uses it in machine identity and requires
/// it of a pair member.
private func detectSerialNumber() -> String? {
    if let serial = detectSerialNumberFromIOReg() {
        return serial
    }
    return detectSerialNumberFromSystemProfiler()
}

private func detectSerialNumberFromIOReg() -> String? {
    guard let output = try? SecurityCommandRunner.live.run(
        "/usr/sbin/ioreg", ["-c", "IOPlatformExpertDevice", "-d", "2"]).stdout
    else { return nil }
    return parseSerialNumberFromIOReg(output)
}

/// The fallback when `ioreg` gives none: `system_profiler`'s JSON report, whose
/// `serial_number` key is the same in every language (its text report labels the
/// serial in the Mac's primary language). Bounded like the Secure Boot read.
private func detectSerialNumberFromSystemProfiler() -> String? {
    let runner = SecurityCommandRunner.bounded(timeout: SecureBootPolicy.commandTimeout,
                                               outputLimit: SecureBootPolicy.outputLimit)
    if let json = try? runner.run("/usr/sbin/system_profiler", ["-json", "SPHardwareDataType"]),
       json.terminationStatus == 0,
       let serial = parseSerialNumberFromSystemProfilerJSON(Data(json.stdout.utf8)) {
        return serial
    }
    guard let output = try? runner.run("/usr/sbin/system_profiler", ["SPHardwareDataType"]).stdout
    else { return nil }
    return parseSerialNumberFromSystemProfiler(output)
}

/// `serial_number` of the first `SPHardwareDataType` entry, or nil: a missing,
/// empty or malformed value (whitespace, control characters, over 64 bytes) is
/// never reported.
private func boundedSerialNumber(_ raw: String) -> String? {
    let serial = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !serial.isEmpty, serial.utf8.count <= 64,
          serial.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII })
    else { return nil }
    return serial
}

func parseSerialNumberFromSystemProfilerJSON(_ data: Data) -> String? {
    guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let items = root["SPHardwareDataType"] as? [Any],
          let first = items.first as? [String: Any],
          let value = first["serial_number"] as? String
    else { return nil }
    return boundedSerialNumber(value)
}

func parseSerialNumberFromIOReg(_ output: String) -> String? {
    for line in output.components(separatedBy: "\n") {
        guard line.contains("IOPlatformSerialNumber") else { continue }
        let parts = line.split(separator: "\"", omittingEmptySubsequences: false)
        guard parts.count >= 4 else { return nil }
        return boundedSerialNumber(String(parts[3]))
    }
    return nil
}

func parseSerialNumberFromSystemProfiler(_ output: String) -> String? {
    for line in output.components(separatedBy: "\n") {
        if line.contains("Serial Number") {
            guard let candidate = line.components(separatedBy: ":").last else { return nil }
            return boundedSerialNumber(candidate)
        }
    }
    return nil
}
