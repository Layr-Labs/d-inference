import CryptoKit
import Foundation
import ProviderCore

/// A dotted numeric add-on version (`1.2.3`: one to four components of at
/// most six digits, no leading zeros), ordered component by component;
/// missing components are zero. The add-on's own rule (`ReleaseVersion`).
struct SandboxReleaseVersion: Comparable, Sendable, CustomStringConvertible {
    let components: [Int]

    init?(_ text: String) {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count), parts.allSatisfy({ part in
            (1...6).contains(part.count) && part.utf8.allSatisfy { (48...57).contains($0) }
                && (part.count == 1 || part.first != "0")
        }) else { return nil }
        components = parts.map { Int($0)! }
    }

    var description: String { components.map(String.init).joined(separator: ".") }

    static func == (lhs: Self, rhs: Self) -> Bool { compare(lhs, rhs) == 0 }
    static func < (lhs: Self, rhs: Self) -> Bool { compare(lhs, rhs) < 0 }

    private static func compare(_ lhs: Self, _ rhs: Self) -> Int {
        for index in 0..<max(lhs.components.count, rhs.components.count) {
            let a = index < lhs.components.count ? lhs.components[index] : 0
            let b = index < rhs.components.count ? rhs.components[index] : 0
            if a != b { return a < b ? -1 : 1 }
        }
        return 0
    }
}

/// One Darkbloom Sandbox add-on release, from a signed `addon_release`
/// document: the envelope `{"version":1,"kind":"addon_release","key_id":…,
/// "payload":<base64>,"signature":<base64>}`, whose Ed25519 signature covers
/// `darkbloom.sandbox.v1 NUL addon_release NUL <key_id> NUL <payload bytes>`.
/// The envelope and the payload are decoded strictly: an unknown or missing
/// member, a wrong type or a value out of bounds refuses the document.
struct SandboxRelease: Equatable, Sendable {
    struct Archive: Equatable, Sendable {
        /// Lowercase hex SHA-256 of `DarkbloomSandbox.zip`.
        var sha256: String
        var bytes: Int64
    }

    /// The only app and team a release may name: the identity its app's
    /// signature must carry (`AddonPeerPolicy.sandbox`).
    static let bundleID = AddonPeerPolicy.sandbox.identifier
    static let teamID = AddonPeerPolicy.sandbox.teamID
    static let kind = "addon_release"
    static let maxEnvelopeBytes = 49_152
    static let maxPayloadBytes = 32_768
    static let maxArchiveBytes: Int64 = 1 << 30
    static let workerProfiles: Set<String> = ["linux_arm64", "macos_arm64"]

    var version: SandboxReleaseVersion
    var minimumMacOS: SandboxReleaseVersion
    var archive: Archive
    /// The agent's full SHA-256 code directory hash: the build the app's
    /// bundle must be.
    var agentCodeDirectorySHA256: String
    /// The key that signed it.
    var keyID: String

    enum Failure: Error, Equatable {
        /// No pinned key has its key ID, or the signature does not verify.
        case untrusted
        /// The envelope or the payload is not a valid release document.
        case malformed
        /// It names another app or team than Darkbloom Sandbox's.
        case otherApp
    }

    /// The release that `envelope` signs under one of `keys`.
    static func verify(_ envelope: Data, keys: [String: Curve25519.Signing.PublicKey]) throws -> SandboxRelease {
        guard envelope.count <= maxEnvelopeBytes,
              let object = try? JSONSerialization.jsonObject(with: envelope) as? [String: Any],
              Set(object.keys) == ["version", "kind", "key_id", "payload", "signature"],
              integer(object["version"]) == 1, object["kind"] as? String == kind,
              let keyID = object["key_id"] as? String, isIdentifier(keyID),
              let payload = (object["payload"] as? String).flatMap(canonicalBase64),
              payload.count <= maxPayloadBytes,
              let signature = (object["signature"] as? String).flatMap(canonicalBase64) else {
            throw Failure.malformed
        }
        guard let key = keys[keyID], signature.count == 64,
              key.isValidSignature(signature, for: signedBytes(keyID: keyID, payload: payload)) else {
            throw Failure.untrusted
        }
        return try decode(payload, keyID: keyID)
    }

    /// The bytes an `addon_release` signature covers.
    private static func signedBytes(keyID: String, payload: Data) -> Data {
        var data = Data("darkbloom.sandbox.v1\0\(kind)\0\(keyID)\0".utf8)
        data.append(payload)
        return data
    }

    /// A verified payload: `version`, `bundle_id`, `team_id`,
    /// `minimum_macos`, `archive` {`sha256`, `bytes`}, `agent`
    /// {`code_directory_sha256`} and `workers` (`linux_arm64`,
    /// `macos_arm64`: {`code_directory_sha256`, `runtime_digest`}).
    private static func decode(_ payload: Data, keyID: String) throws -> SandboxRelease {
        guard let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              Set(object.keys) == ["version", "bundle_id", "team_id", "minimum_macos", "archive", "agent", "workers"],
              let version = (object["version"] as? String).flatMap(SandboxReleaseVersion.init),
              let minimum = (object["minimum_macos"] as? String).flatMap(SandboxReleaseVersion.init),
              let bundleID = object["bundle_id"] as? String, let teamID = object["team_id"] as? String,
              let archive = object["archive"] as? [String: Any], Set(archive.keys) == ["sha256", "bytes"],
              let archiveSHA256 = archive["sha256"] as? String, lowercaseHex(archiveSHA256)?.count == 32,
              let archiveBytes = integer(archive["bytes"]), (1...maxArchiveBytes).contains(archiveBytes),
              let agent = object["agent"] as? [String: Any], Set(agent.keys) == ["code_directory_sha256"],
              let agentHash = agent["code_directory_sha256"] as? String, lowercaseHex(agentHash)?.count == 32,
              let workers = object["workers"] as? [String: Any], !workers.isEmpty,
              Set(workers.keys).isSubset(of: workerProfiles),
              workers.values.allSatisfy(isWorker) else {
            throw Failure.malformed
        }
        guard bundleID == Self.bundleID, teamID == Self.teamID else { throw Failure.otherApp }
        return SandboxRelease(version: version, minimumMacOS: minimum,
                              archive: Archive(sha256: archiveSHA256, bytes: archiveBytes),
                              agentCodeDirectorySHA256: agentHash, keyID: keyID)
    }

    private static func isWorker(_ value: Any) -> Bool {
        guard let worker = value as? [String: Any], Set(worker.keys) == ["code_directory_sha256", "runtime_digest"]
        else { return false }
        return worker.values.allSatisfy { ($0 as? String).flatMap(lowercaseHex)?.count == 32 }
    }

    /// A JSON integer, not a boolean or a fraction.
    private static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              !CFNumberIsFloatType(number as CFNumber) else { return nil }
        return number.int64Value
    }

    /// Standard base64 that re-encodes to the same text.
    private static func canonicalBase64(_ text: String) -> Data? {
        guard let data = Data(base64Encoded: text), data.base64EncodedString() == text else { return nil }
        return data
    }

    /// 1 to 128 of `A-Z a-z 0-9 . _ : -`, as key IDs are.
    static func isIdentifier(_ text: String) -> Bool {
        (1...128).contains(text.utf8.count) && text.utf8.allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [46, 95, 58, 45].contains($0)
        }
    }

    /// The bytes of lowercase hex text.
    static func lowercaseHex(_ text: String) -> Data? {
        let digits = Array(text.utf8)
        guard digits.count.isMultiple(of: 2), digits.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        func value(_ digit: UInt8) -> UInt8 { digit <= 57 ? digit - 48 : digit - 87 }
        return Data(stride(from: 0, to: digits.count, by: 2).map { value(digits[$0]) << 4 | value(digits[$0 + 1]) })
    }
}
