import CryptoKit
import CoreFoundation
import Foundation
import Logging
import ProviderCoreFoundation

enum SpecDecStore {
    static let manifestFileName = "manifest.json"
    private static let logger = Logger(label: "darkbloom.SpecDecStore")

    private struct InlineWeightIndex: Decodable {
        // Official MLX indices may mix numeric total_size and string format
        // metadata. This reader needs only weight_map; digest the full index
        // below so ignored metadata still participates in load revalidation.
        let weightMap: [String: String]

        enum CodingKeys: String, CodingKey {
            case weightMap = "weight_map"
        }
    }

    struct Verification: Sendable {
        let manifest: ModelManifest
        let manifestSHA256: String
        let artifactBytes: UInt64
    }

    struct VerificationError: Error, Sendable, CustomStringConvertible {
        let reason: MTPFallbackReason
        let description: String
    }

    /// Inline-artifact inspection failure carrying the concrete reason and
    /// file path. Inline MTP going missing silently poisons measurement and
    /// serving sessions (the drafter simply never activates), so every
    /// rejection is BOTH returned to the caller and logged at warning level.
    struct InlineArtifactRejection: Error, Sendable, CustomStringConvertible {
        let description: String
    }

    static func defaultRoot() -> URL {
        BuildEnvironment.current.installDirectory()
            .appendingPathComponent("spec-dec", isDirectory: true)
    }

    /// Full SHA-256 avoids aliasing two immutable prefixes into one directory.
    static func key(forR2Prefix prefix: String) -> String {
        SHA256.hash(data: Data(prefix.utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    static func artifactDirectory(root: URL, r2Prefix: String) -> URL {
        root.appendingPathComponent(key(forR2Prefix: r2Prefix), isDirectory: true)
    }

    /// The published artifact under `root` whose manifest names `aggregateSHA256`
    /// (a cluster worker verifies every file before it reads one); nil when none
    /// is published here. Staging directories and symlinks are skipped.
    static func publishedDirectory(aggregateSHA256: String, root: URL = defaultRoot()) -> URL? {
        guard let entries = try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: [.skipsHiddenFiles]) else { return nil }
        for entry in entries.sorted(by: { $0.path < $1.path }) {
            guard (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
                  let bytes = regularFileSize(entry.appendingPathComponent(manifestFileName)),
                  bytes > 0, bytes <= UInt64(SpecDecLimits.maximumManifestBytes),
                  let data = try? Data(contentsOf: entry.appendingPathComponent(manifestFileName)),
                  data.count <= SpecDecLimits.maximumManifestBytes,
                  let manifest = try? ModelCatalogClient.manifestDecoder.decode(ModelManifest.self, from: data),
                  manifest.aggregateSHA256.lowercased() == aggregateSHA256 else { continue }
            return entry
        }
        return nil
    }

    static func stagingDirectory(root: URL, r2Prefix: String) -> URL {
        root.appendingPathComponent(
            ".staging-\(key(forR2Prefix: r2Prefix))-\(UUID().uuidString)",
            isDirectory: true)
    }

    static func verifyPublishedArtifact(
        at directory: URL,
        reference: SpecDecArtifactReference
    ) -> Result<Verification, VerificationError> {
        let fm = FileManager.default
        guard !Task.isCancelled else {
            return .failure(.init(reason: .warmArtifactCorrupt, description: "artifact verification was cancelled"))
        }
        guard isDirectoryWithoutSymlink(directory) else {
            return .failure(.init(reason: .warmArtifactCorrupt, description: "artifact directory is missing or is a symlink"))
        }
        let manifestURL = directory.appendingPathComponent(manifestFileName, isDirectory: false)
        guard let manifestSize = regularFileSize(manifestURL),
            manifestSize > 0, manifestSize <= UInt64(SpecDecLimits.maximumManifestBytes)
        else {
            return .failure(.init(reason: .warmArtifactCorrupt, description: "manifest file is missing, non-regular, or oversized"))
        }
        let manifestData: Data
        do {
            manifestData = try Data(contentsOf: manifestURL)
        } catch {
            return .failure(.init(reason: .warmArtifactCorrupt, description: "manifest file is unreadable"))
        }
        let manifest: ModelManifest
        do {
            manifest = try ModelCatalogClient.manifestDecoder.decode(ModelManifest.self, from: manifestData)
        } catch {
            return .failure(.init(reason: .manifestMalformed, description: "manifest JSON is invalid"))
        }
        switch validateManifest(manifest, data: manifestData, reference: reference) {
        case .failure(let error): return .failure(error)
        case .success: break
        }

        let expectedNames = Set(manifest.files.map(\.path) + [manifestFileName])
        guard let actualURLs = try? fm.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: []),
            Set(actualURLs.map(\.lastPathComponent)) == expectedNames
        else {
            return .failure(.init(reason: .warmArtifactCorrupt, description: "artifact contains missing or unexpected files"))
        }

        var aggregate = SHA256()
        var configDigest: String?
        for file in manifest.files.sorted(by: { $0.path < $1.path }) {
            guard !Task.isCancelled else {
                return .failure(.init(reason: .warmArtifactCorrupt, description: "artifact verification was cancelled"))
            }
            let url = directory.appendingPathComponent(file.path, isDirectory: false)
            guard let size = regularFileSize(url), size == UInt64(file.sizeBytes) else {
                return .failure(.init(reason: .warmArtifactCorrupt, description: "stored file size/type mismatch"))
            }
            guard let digest = digestRegularFile(at: url), hex(digest) == file.sha256.lowercased() else {
                return .failure(.init(reason: .fileDigestMismatch, description: "stored file digest mismatch"))
            }
            digest.withUnsafeBytes { aggregate.update(bufferPointer: $0) }
            if file.path == "config.json" {
                configDigest = hex(digest)
            }
        }
        guard hex(aggregate.finalize()) == manifest.aggregateSHA256.lowercased() else {
            return .failure(.init(reason: .fileDigestMismatch, description: "stored aggregate digest mismatch"))
        }
        guard configDigest == reference.configSHA256 else {
            return .failure(.init(reason: .fileDigestMismatch, description: "assistant config digest mismatch"))
        }
        return .success(
            Verification(
                manifest: manifest,
                manifestSHA256: sha256Hex(manifestData),
                artifactBytes: UInt64(manifest.totalSizeBytes)))
    }

    static func validateManifest(
        _ manifest: ModelManifest,
        data: Data,
        reference: SpecDecArtifactReference
    ) -> Result<Void, VerificationError> {
        guard data.count <= SpecDecLimits.maximumManifestBytes, manifest.schemaVersion == 1 else {
            return .failure(.init(reason: .manifestMalformed, description: "unsupported or oversized manifest"))
        }
        let manifestDigest = sha256Hex(data)
        if manifestDigest != reference.manifestSHA256 {
            return .failure(.init(reason: .manifestDigestMismatch, description: "manifest digest does not match catalog metadata"))
        }
        guard manifest.r2Prefix == reference.r2Prefix,
            reference.revision == manifest.version,
            !manifest.modelID.isEmpty, manifest.modelID.utf8.count <= 512,
            !manifest.version.isEmpty,
            manifest.version.utf8.count <= SpecDecLimits.maximumRevisionBytes,
            manifest.modelID.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ SpecDecMetadata.validIdentifier(String($0)) }),
            SpecDecMetadata.validIdentifier(manifest.version)
        else {
            return .failure(.init(reason: .manifestBindingMismatch, description: "manifest identity does not match metadata"))
        }
        guard manifest.fileCount == manifest.files.count,
            manifest.fileCount > 0,
            manifest.fileCount <= reference.maximumFileCount,
            manifest.fileCount <= SpecDecLimits.maximumFileCount,
            reference.expectedFileCount == manifest.fileCount
        else {
            return .failure(.init(reason: .fileCountInvalid, description: "manifest file count is invalid"))
        }
        guard manifest.totalSizeBytes > 0,
            UInt64(manifest.totalSizeBytes) <= SpecDecLimits.maximumArtifactBytes,
            reference.expectedTotalBytes == UInt64(manifest.totalSizeBytes)
        else {
            return .failure(.init(reason: .artifactOversize, description: "manifest total size is invalid"))
        }
        guard SpecDecMetadata.isSHA256(manifest.aggregateSHA256) else {
            return .failure(.init(reason: .manifestMalformed, description: "aggregate digest is invalid"))
        }

        var names = Set<String>()
        var total: UInt64 = 0
        var hasConfig = false
        var hasWeights = false
        for file in manifest.files {
            guard let safe = try? ModelDownloader.validatedManifestRelativePath(file.path),
                safe == file.path, !safe.contains("/"),
                safe.utf8.count <= SpecDecLimits.maximumFileNameBytes,
                SpecDecMetadata.validIdentifier(safe),
                names.insert(safe).inserted
            else {
                return .failure(.init(reason: .pathInvalid, description: "manifest path is unsafe or duplicated"))
            }
            guard file.sizeBytes > 0, SpecDecMetadata.isSHA256(file.sha256),
                file.role.utf8.count <= 32
            else {
                return .failure(.init(reason: .manifestMalformed, description: "manifest file facts are invalid"))
            }
            guard SpecDecLimits.allowedRoles.contains(file.role),
                reference.allowedFileRoles.contains(file.role)
            else {
                return .failure(.init(reason: .fileTypeDisallowed, description: "manifest file role is disallowed"))
            }
            if file.role == "config" {
                guard file.path == "config.json",
                    UInt64(file.sizeBytes) <= SpecDecLimits.maximumConfigBytes
                else {
                    return .failure(.init(reason: .fileTypeDisallowed, description: "config role must be config.json"))
                }
                hasConfig = true
            } else if file.role == "weight" {
                guard file.path.hasSuffix(".safetensors") else {
                    return .failure(.init(reason: .fileTypeDisallowed, description: "weight role must be safetensors"))
                }
                hasWeights = true
            }
            let (sum, overflow) = total.addingReportingOverflow(UInt64(file.sizeBytes))
            guard !overflow, sum <= SpecDecLimits.maximumArtifactBytes else {
                return .failure(.init(reason: .artifactOversize, description: "manifest file sizes overflow the artifact bound"))
            }
            total = sum
        }
        guard hasConfig, hasWeights, total == UInt64(manifest.totalSizeBytes) else {
            return .failure(.init(reason: .manifestMalformed, description: "manifest totals or required files are invalid"))
        }
        return .success(())
    }

    /// Inspect an operator-provided local assistant without trusting names or
    /// directory aggregate size. Only the exact files consumed by the engine
    /// loader are allowed and charged.
    static func inspectLocalArtifact(path: String) -> SpecDecArtifact? {
        guard path.utf8.count <= 4096 else { return nil }
        let expanded = (path as NSString).expandingTildeInPath
        let directory = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        let canonicalDirectory = directory.resolvingSymlinksInPath()
        guard isDirectoryWithoutSymlink(directory),
            let urls = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil, options: []),
            !urls.isEmpty, urls.count <= SpecDecLimits.maximumFileCount
        else { return nil }

        var total: UInt64 = 0
        var hasConfig = false
        var configDigest: String?
        var weightDigests: [String: String] = [:]
        for url in urls {
            guard !Task.isCancelled else { return nil }
            let name = url.lastPathComponent
            let standardized = url.standardizedFileURL
            guard !isSymbolicLink(standardized),
                standardized.resolvingSymlinksInPath().deletingLastPathComponent()
                    == canonicalDirectory,
                let size = regularFileSize(standardized), size > 0,
                let digest = digestRegularFile(at: standardized)
            else { return nil }
            let digestHex = hex(digest)
            if name == "config.json" {
                guard size <= SpecDecLimits.maximumConfigBytes else { return nil }
                hasConfig = true
                configDigest = digestHex
            } else if name.hasSuffix(".safetensors") {
                weightDigests[name] = digestHex
            } else {
                return nil
            }
            let (sum, overflow) = total.addingReportingOverflow(size)
            guard !overflow, sum <= SpecDecLimits.maximumArtifactBytes else { return nil }
            total = sum
        }
        guard hasConfig, !weightDigests.isEmpty, let configDigest,
            let identity = localIdentityDigest(configSHA256: configDigest, weightSHA256: weightDigests)
        else { return nil }
        return SpecDecArtifact(
            directory: directory,
            source: .local,
            revision: "local-\(identity.prefix(16))",
            artifactBytes: total,
            residentBytes: SpecDecLimits.residentEstimate(artifactBytes: total),
            manifestSHA256: nil,
            localWeightSHA256: weightDigests,
            localConfigSHA256: configDigest)
    }

    /// One digest over a local assistant's config and every weight file by
    /// name, so a changed weight file changes the assistant's label and its
    /// serving-profile identity (`ServingMTPConfiguration.artifactDigest`).
    /// Serving profiles record it as `artifact_sha256`, so the encoding below
    /// must stay byte-stable.
    static func localIdentityDigest(configSHA256: String, weightSHA256: [String: String]) -> String? {
        struct Identity: Encodable {
            let config_sha256: String
            let weights_sha256: [String: String]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(Identity(config_sha256: configSHA256, weights_sha256: weightSHA256))
        else { return nil }
        return sha256Hex(data)
    }

    /// Inspect an inline Qwen MTP payload without copying or re-hashing the
    /// combined target shards. The target model manifest/weight hash already
    /// authenticates those files; this inspection pins the config + index,
    /// validates every selected key/path, and charges the index's declared
    /// MTP payload bytes rather than the whole 20 GiB checkpoint.
    ///
    /// Symlinked members are RESOLVED, not rejected: HF-cache snapshots store
    /// every shard as a symlink into `blobs/`, and that is the layout the
    /// already-verified target checkpoint normally arrives in. (Operator
    /// -provided local overrides — `inspectLocalArtifact` — still reject
    /// symlinks: there the directory itself is untrusted input.) Every
    /// rejection names its concrete reason and file path; nothing here fails
    /// status-only.
    static func inspectInlineArtifact(
        directory: URL
    ) -> Result<SpecDecArtifact, InlineArtifactRejection> {
        let directory = directory.standardizedFileURL
        guard isDirectoryResolvingSymlinks(directory) else {
            return rejectInline(
                "checkpoint directory is missing or not a directory: \(directory.path)")
        }
        let configURL = directory.appendingPathComponent("config.json")
        let indexURL = directory.appendingPathComponent("model.safetensors.index.json")
        guard let configSize = resolvedRegularFileSize(configURL), configSize > 0 else {
            return rejectInline(
                "config.json is missing, empty, not a regular file, or a broken symlink: \(configURL.path)")
        }
        guard configSize <= SpecDecLimits.maximumConfigBytes else {
            return rejectInline(
                "config.json exceeds the \(SpecDecLimits.maximumConfigBytes)-byte cap: \(configURL.path)")
        }
        guard let indexSize = resolvedRegularFileSize(indexURL), indexSize > 0 else {
            return rejectInline(
                "model.safetensors.index.json is missing, empty, not a regular file, or a broken symlink: \(indexURL.path)")
        }
        guard indexSize <= UInt64(SpecDecLimits.maximumManifestBytes) else {
            return rejectInline(
                "model.safetensors.index.json exceeds the \(SpecDecLimits.maximumManifestBytes)-byte cap: \(indexURL.path)")
        }
        guard let configData = try? Data(contentsOf: configURL) else {
            return rejectInline("config.json is unreadable: \(configURL.path)")
        }
        guard let indexData = try? Data(contentsOf: indexURL) else {
            return rejectInline(
                "model.safetensors.index.json is unreadable: \(indexURL.path)")
        }
        guard let root = try? JSONSerialization.jsonObject(with: configData) as? [String: Any]
        else {
            return rejectInline("config.json is not a JSON object: \(configURL.path)")
        }
        guard let index = try? JSONDecoder().decode(InlineWeightIndex.self, from: indexData)
        else {
            return rejectInline(
                "model.safetensors.index.json does not decode (weight_map): \(indexURL.path)")
        }

        if declaresInkling2DSparkMTP(root) {
            return inspectInkling2DSpark(directory: directory, configDigest: sha256Hex(configData))
        }

        let prefix: String
        if let inline = root["mtplx_mtp"] as? [String: Any],
            inline["included"] as? Bool == true
        {
            guard root["mtplx_mtp_quantization"] as? [String: Any] != nil else {
                return rejectInline(
                    "config.json is missing the mtplx_mtp_quantization object: \(configURL.path)")
            }
            prefix = (inline["prefix"] as? String) ?? "mtp."
        } else if let nativePrefix = nativeQwen4InlinePrefix(root: root, index: index) {
            prefix = nativePrefix
        } else if declaresNemotronLightningMTP(root) {
            prefix = "mtp."
        } else {
            return rejectInline(
                "config.json does not declare mtplx_mtp.included=true, native Qwen4 MTP, or retained Nemotron Lightning MTP — not an inline-MTP checkpoint: \(configURL.path)")
        }
        guard !prefix.isEmpty, prefix.utf8.count <= 128,
            prefix.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || $0 == 46 || $0 == 95
            })
        else {
            return rejectInline(
                "mtplx_mtp.prefix is empty, oversized, or carries disallowed characters: \(configURL.path)")
        }

        var shardNames = Set<String>()
        var inlineCount = 0
        for (key, shard) in index.weightMap where key.hasPrefix(prefix) {
            guard key.utf8.count <= 1024 else {
                return rejectInline("inline tensor key exceeds 1024 bytes in \(indexURL.path)")
            }
            guard shard == URL(fileURLWithPath: shard).lastPathComponent,
                shard.hasSuffix(".safetensors"),
                shard.utf8.count <= SpecDecLimits.maximumFileNameBytes
            else {
                return rejectInline(
                    "weight_map entry '\(key)' names an invalid shard '\(shard)' in \(indexURL.path)")
            }
            guard resolvedRegularFileSize(directory.appendingPathComponent(shard)) != nil
            else {
                return rejectInline(
                    "inline shard is missing, not a regular file, or a broken symlink: \(directory.appendingPathComponent(shard).path)")
            }
            inlineCount += 1
            shardNames.insert(shard)
        }
        guard inlineCount > 0 else {
            return rejectInline(
                "weight_map declares no tensors with prefix '\(prefix)': \(indexURL.path)")
        }
        guard inlineCount <= 512 else {
            return rejectInline(
                "weight_map declares \(inlineCount) inline tensors — above the 512 cap: \(indexURL.path)")
        }

        guard let declaredBytes = inlineTensorBytes(
            directory: directory,
            prefix: prefix,
            weightMap: index.weightMap),
            declaredBytes > 0,
            declaredBytes <= SpecDecLimits.maximumArtifactBytes
        else {
            return rejectInline(
                "inline tensor payload is unreadable or outside (0, \(SpecDecLimits.maximumArtifactBytes)] bytes (safetensors headers): \(directory.path)")
        }

        let configDigest = sha256Hex(configData)
        let indexDigest = sha256Hex(indexData)
        return .success(
            SpecDecArtifact(
                directory: directory,
                source: .inline,
                revision: "inline-\(configDigest.prefix(8))-\(indexDigest.prefix(8))",
                artifactBytes: declaredBytes,
                residentBytes: SpecDecLimits.residentEstimate(artifactBytes: declaredBytes),
                manifestSHA256: nil,
                localConfigSHA256: configDigest,
                inlineIndexSHA256: indexDigest))
    }

    /// Cheap tri-state discriminator used before inline inspection. Ordinary
    /// Qwen targets can pair with separately published MTP artifacts, so a
    /// config that parses and carries no `mtplx_mtp.included=true` must fall
    /// through to the catalog resolver without being logged as an invalid
    /// inline payload — but "no declaration" and "declaration could not be
    /// validated" are different answers. A config the probe cannot read (or
    /// one that declares a head but exceeds the inspection's strict byte cap)
    /// must reach `inspectInlineArtifact`, whose named rejection surfaces as
    /// `inline_artifact_invalid` instead of being misreported as
    /// config-disabled or silently skipped.
    enum InlineDeclarationProbe: Equatable {
        /// Config parsed and declares a supported embedded assistant.
        case declared
        /// Config parsed and declares nothing (or an explicit `false`).
        case absent
        /// Config missing, unparseable, or beyond even the loose probe bound
        /// — an embedded head cannot be ruled out.
        case undeterminable

        /// Whether the funnel/auto gate must run full inline inspection.
        var mayDeclareEmbeddedArtifact: Bool { self != .absent }
    }

    /// The probe reads with a deliberately looser bound than the inspection's
    /// `maximumConfigBytes`: an oversized config may still carry a
    /// declaration, and that case must be REJECTED loudly by inspection, not
    /// classified as absent because the probe refused to look.
    static let inlineProbeMaximumConfigBytes = 64 * 1024 * 1024

    static func inlineDeclarationProbe(directory: URL) -> InlineDeclarationProbe {
        let configURL = directory.standardizedFileURL
            .appendingPathComponent("config.json")
        guard let data = try? Data(contentsOf: configURL),
            data.count <= Self.inlineProbeMaximumConfigBytes,
            let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .undeterminable }
        if let inline = root["mtplx_mtp"] as? [String: Any],
            inline["included"] as? Bool == true
        {
            return .declared
        }
        if declaresNativeQwen4MTP(root) || declaresNemotronLightningMTP(root) || declaresInkling2DSparkMTP(root) {
            return .declared
        }
        return .absent
    }

    /// The native checkpoint declares its trained head through the Qwen4
    /// architecture and an integral 1...4 head count. Its source organization,
    /// model ID, and quantization label do not establish this contract.
    static func declaresNativeQwen4MTP(_ root: [String: Any]) -> Bool {
        guard SpecDecArtifactFunnel.isQwen4ExpTarget(modelType: root["model_type"] as? String)
        else { return false }
        let text: [String: Any]?
        if let rawText = root["text_config"] {
            guard let configuration = rawText as? [String: Any] else { return false }
            text = configuration
        } else {
            text = nil
        }
        if let rawTextType = text?["model_type"] {
            guard let textType = rawTextType as? String,
                SpecDecArtifactFunnel.isQwen4ExpTarget(modelType: textType)
            else { return false }
        }
        guard let layers = (text?["mtp_num_hidden_layers"] ?? root["mtp_num_hidden_layers"]) as? NSNumber,
            CFGetTypeID(layers) != CFBooleanGetTypeID()
        else { return false }
        let value = layers.doubleValue
        return value.isFinite && value >= 1 && value <= 4 && value.rounded(.towardZero) == value
    }

    private static func nativeQwen4InlinePrefix(
        root: [String: Any], index: InlineWeightIndex
    ) -> String? {
        guard declaresNativeQwen4MTP(root) else { return nil }
        // Keep the same prefix order as Qwen4ExpInlineMTPAssistant's loader.
        if index.weightMap.keys.contains(where: { $0.hasPrefix("language_model.mtp.") }) {
            return "language_model.mtp."
        }
        if index.weightMap.keys.contains(where: { $0.hasPrefix("mtp.") }) {
            return "mtp."
        }
        return nil
    }

    /// Lightning must explicitly declare the retained attention/MoE MTP head.
    static func declaresNemotronLightningMTP(_ root: [String: Any]) -> Bool {
        guard root["model_type"] as? String == "nemotron_h",
            let declaration = root["darkbloom_embedded_mtp"] as? [String: Any],
            declaration["architecture"] as? String == "nemotron_h_attention_moe",
            let version = declaration["version"] as? NSNumber,
            CFGetTypeID(version) != CFBooleanGetTypeID(), version.doubleValue == 1,
            let layers = root["num_nextn_predict_layers"] as? NSNumber,
            CFGetTypeID(layers) != CFBooleanGetTypeID(), layers.doubleValue == 1,
            root["mtp_layers_block_type"] as? [String] == ["attention", "moe"]
        else { return false }
        return true
    }
    /// Inkling 2 Mini's trained DSpark drafter: the native looped target and
    /// an `mtp_config` with its block geometry and the target visits it
    /// reads. Its weights are `mtp.safetensors` beside the target, outside the
    /// target's index.
    static func declaresInkling2DSparkMTP(_ root: [String: Any]) -> Bool {
        guard Inkling2ModelIdentity.declaresNativeTextTower(root),
            let mtp = root["mtp_config"] as? [String: Any],
            let block = integralValue(mtp["block_size"]), (2...32).contains(block),
            let layers = integralValue(mtp["num_hidden_layers"]), (1...8).contains(layers),
            let targets = mtp["target_layer_ids"] as? [Any], (1...16).contains(targets.count),
            targets.allSatisfy({ integralValue($0).map { $0 >= 0 } == true })
        else { return false }
        return true
    }

    static let inkling2DSparkFileName = "mtp.safetensors"

    /// The drafter file's own safetensors header, read with the inline bound:
    /// every tensor's range lies in the file, and the payload is their sum.
    /// The file is an integrity file of the target checkpoint
    /// (`ModelScanner.isIntegrityFile`), whose verification owns its bytes; the
    /// header digest pins its tensor selection as `inlineIndexSHA256` pins an
    /// indexed head's.
    private static func inspectInkling2DSpark(
        directory: URL, configDigest: String
    ) -> Result<SpecDecArtifact, InlineArtifactRejection> {
        let url = directory.appendingPathComponent(inkling2DSparkFileName)
        guard let fileSize = resolvedRegularFileSize(url), fileSize > 8 else {
            return rejectInline("DSpark drafter is missing, empty, not a regular file, or a broken symlink: \(url.path)")
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return rejectInline("DSpark drafter is unreadable: \(url.path)")
        }
        defer { try? handle.close() }
        guard let lengthData = try? handle.read(upToCount: 8), lengthData.count == 8 else {
            return rejectInline("DSpark drafter has no safetensors header: \(url.path)")
        }
        let headerLength = lengthData.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian }
        guard headerLength > 0, headerLength <= 16 * 1024 * 1024, 8 + headerLength <= fileSize,
            let headerData = try? handle.read(upToCount: Int(headerLength)), headerData.count == Int(headerLength),
            let header = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any]
        else {
            return rejectInline("DSpark drafter safetensors header is unreadable or out of bounds: \(url.path)")
        }
        let payloadBytes = fileSize - 8 - headerLength
        var total: UInt64 = 0
        var count = 0
        for (key, value) in header where key != "__metadata__" {
            guard key.utf8.count <= 1024, let entry = value as? [String: Any],
                let offsets = entry["data_offsets"] as? [NSNumber], offsets.count == 2,
                CFGetTypeID(offsets[0]) != CFBooleanGetTypeID(), CFGetTypeID(offsets[1]) != CFBooleanGetTypeID(),
                offsets[0].int64Value >= 0, offsets[1].int64Value > offsets[0].int64Value,
                UInt64(offsets[1].int64Value) <= payloadBytes
            else {
                return rejectInline("DSpark drafter tensor '\(key.prefix(128))' has an invalid range: \(url.path)")
            }
            let (sum, overflow) = total.addingReportingOverflow(UInt64(offsets[1].int64Value - offsets[0].int64Value))
            guard !overflow else { return rejectInline("DSpark drafter payload overflows: \(url.path)") }
            total = sum
            count += 1
        }
        guard count > 0, count <= 512, total > 0, total <= SpecDecLimits.maximumArtifactBytes else {
            return rejectInline(
                "DSpark drafter declares \(count) tensors / \(total) bytes, outside (0, 512] / (0, \(SpecDecLimits.maximumArtifactBytes)]: \(url.path)")
        }
        let headerDigest = sha256Hex(headerData)
        return .success(
            SpecDecArtifact(
                directory: directory,
                source: .inline,
                revision: "inline-\(configDigest.prefix(8))-\(headerDigest.prefix(8))",
                artifactBytes: total,
                residentBytes: SpecDecLimits.residentEstimate(artifactBytes: total),
                manifestSHA256: nil,
                localConfigSHA256: configDigest,
                inlineIndexSHA256: headerDigest))
    }

    /// An integral JSON number, not a Boolean.
    private static func integralValue(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double.rounded(.towardZero) == double, abs(double) < 1e15 else { return nil }
        return Int(double)
    }

    private static func rejectInline(
        _ reason: String
    ) -> Result<SpecDecArtifact, InlineArtifactRejection> {
        logger.warning("inline MTP artifact rejected: \(reason)")
        return .failure(InlineArtifactRejection(description: reason))
    }

    /// Sum only selected tensor payload ranges from safetensors headers. This
    /// reads at most 16 MiB of metadata per shard and never maps/evaluates the
    /// multi-GiB target arrays merely to size the inline assistant.
    private static func inlineTensorBytes(
        directory: URL,
        prefix: String,
        weightMap: [String: String]
    ) -> UInt64? {
        let selected = weightMap.filter { $0.key.hasPrefix(prefix) }
        var headers: [String: [String: Any]] = [:]
        var total: UInt64 = 0
        for (key, shard) in selected {
            let header: [String: Any]
            if let cached = headers[shard] {
                header = cached
            } else {
                let url = directory.appendingPathComponent(shard)
                guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                defer { try? handle.close() }
                guard let lengthData = try? handle.read(upToCount: 8),
                    lengthData.count == 8
                else { return nil }
                let headerLength = lengthData.withUnsafeBytes { raw -> UInt64 in
                    raw.loadUnaligned(as: UInt64.self).littleEndian
                }
                guard headerLength > 0, headerLength <= 16 * 1024 * 1024,
                    let data = try? handle.read(upToCount: Int(headerLength)),
                    data.count == Int(headerLength),
                    let object = try? JSONSerialization.jsonObject(with: data)
                        as? [String: Any]
                else { return nil }
                headers[shard] = object
                header = object
            }
            guard let entry = header[key] as? [String: Any],
                let offsets = entry["data_offsets"] as? [NSNumber], offsets.count == 2
            else { return nil }
            let start = offsets[0].uint64Value
            let end = offsets[1].uint64Value
            guard end > start else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(end - start)
            guard !overflow else { return nil }
            total = sum
        }
        return total
    }

    /// Re-inspect the exact bytes immediately before assistant construction.
    /// Catalog artifacts are verified against their retained immutable trust
    /// reference; mutable local overrides must still match the inspected size
    /// and config revision used for admission.
    static func revalidateForLoad(_ artifact: SpecDecArtifact) -> SpecDecResolution {
        switch artifact.source {
        case .catalog:
            guard let reference = artifact.catalogReference else {
                return .fallback(
                    .warmArtifactCorrupt,
                    detail: "catalog artifact has no retained trust reference")
            }
            switch verifyPublishedArtifact(at: artifact.directory, reference: reference) {
            case .failure(let error):
                return .fallback(.warmArtifactCorrupt, detail: error.description)
            case .success(let verification):
                let refreshed = SpecDecArtifact(
                    directory: artifact.directory,
                    source: .catalog,
                    revision: reference.revision,
                    sourceRevision: artifact.sourceRevision,
                    artifactBytes: verification.artifactBytes,
                    residentBytes: SpecDecLimits.residentEstimate(
                        artifactBytes: verification.artifactBytes),
                    manifestSHA256: verification.manifestSHA256,
                    catalogReference: reference)
                guard refreshed.artifactBytes == artifact.artifactBytes,
                    refreshed.residentBytes == artifact.residentBytes,
                    refreshed.revision == artifact.revision,
                    refreshed.manifestSHA256 == artifact.manifestSHA256
                else {
                    return .fallback(
                        .warmArtifactCorrupt,
                        detail: "catalog artifact facts changed after admission")
                }
                return .resolved(refreshed)
            }
        case .local:
            guard let refreshed = inspectLocalArtifact(path: artifact.directory.path),
                refreshed.directory == artifact.directory,
                refreshed.artifactBytes == artifact.artifactBytes,
                refreshed.residentBytes == artifact.residentBytes,
                refreshed.revision == artifact.revision,
                refreshed.localWeightSHA256 == artifact.localWeightSHA256,
                refreshed.localConfigSHA256 == artifact.localConfigSHA256
            else {
                return .fallback(
                    .localArtifactInvalid,
                    detail: "local assistant changed after admission")
            }
            if let sourceRevision = artifact.sourceRevision {
                return .resolved(refreshed.recordingSourceRevision(sourceRevision))
            }
            return .resolved(refreshed)
        case .inline:
            let refreshed: SpecDecArtifact
            switch inspectInlineArtifact(directory: artifact.directory) {
            case .failure(let rejection):
                return .fallback(.inlineArtifactInvalid, detail: rejection.description)
            case .success(let inspected):
                refreshed = inspected
            }
            guard refreshed.directory == artifact.directory,
                refreshed.artifactBytes == artifact.artifactBytes,
                refreshed.residentBytes == artifact.residentBytes,
                refreshed.revision == artifact.revision,
                refreshed.localConfigSHA256 == artifact.localConfigSHA256,
                refreshed.inlineIndexSHA256 == artifact.inlineIndexSHA256
            else {
                return .fallback(
                    .inlineArtifactInvalid,
                    detail: "inline assistant metadata changed after admission")
            }
            return .resolved(refreshed)
        }
    }

    /// The `config.json` and `*.safetensors` files (in name order) of a catalog or
    /// local assistant, each read once and checked against the digest that admitted
    /// it, so a load uses exactly the bytes that were checked instead of reading the
    /// directory again.
    static func readVerifiedFiles(
        of artifact: SpecDecArtifact
    ) throws -> (configuration: Data, safetensors: [Data]) {
        func failure(_ description: String) -> VerificationError {
            .init(reason: .fileDigestMismatch, description: description)
        }
        let digests: [String: String]
        switch artifact.source {
        case .catalog:
            guard let reference = artifact.catalogReference, let manifestSHA256 = artifact.manifestSHA256 else {
                throw failure("catalog artifact has no retained manifest digest")
            }
            let manifestData = try readRegularFile(
                artifact.directory.appendingPathComponent(manifestFileName, isDirectory: false),
                maximumBytes: UInt64(SpecDecLimits.maximumManifestBytes))
            guard sha256Hex(manifestData) == manifestSHA256,
                let manifest = try? ModelCatalogClient.manifestDecoder.decode(ModelManifest.self, from: manifestData),
                case .success = validateManifest(manifest, data: manifestData, reference: reference)
            else { throw failure("manifest changed after admission") }
            digests = Dictionary(manifest.files.map { ($0.path, $0.sha256.lowercased()) }) { first, _ in first }
            guard digests["config.json"] == reference.configSHA256 else {
                throw failure("assistant config digest mismatch")
            }
        case .local:
            guard let config = artifact.localConfigSHA256, let weights = artifact.localWeightSHA256 else {
                throw failure("local artifact has no retained digests")
            }
            digests = weights.merging(["config.json": config]) { first, _ in first }
        case .inline:
            throw failure("an inline assistant is part of its target's checkpoint")
        }
        func read(_ name: String, digest: String, maximumBytes: UInt64) throws -> Data {
            let data = try readRegularFile(
                artifact.directory.appendingPathComponent(name, isDirectory: false), maximumBytes: maximumBytes)
            guard sha256Hex(data) == digest else { throw failure("stored file digest mismatch") }
            return data
        }
        guard let configDigest = digests["config.json"] else { throw failure("artifact has no config.json") }
        let configuration = try read(
            "config.json", digest: configDigest, maximumBytes: SpecDecLimits.maximumConfigBytes)
        let safetensors = try digests.filter { $0.key.hasSuffix(".safetensors") }.sorted { $0.key < $1.key }
            .map { try read($0.key, digest: $0.value, maximumBytes: SpecDecLimits.maximumArtifactBytes) }
        return (configuration, safetensors)
    }

    private static func readRegularFile(_ url: URL, maximumBytes: UInt64) throws -> Data {
        guard let size = regularFileSize(url), size <= maximumBytes else {
            throw VerificationError(
                reason: .warmArtifactCorrupt, description: "stored file is missing, non-regular, or oversized")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: Int(maximumBytes) + 1), data.count <= Int(maximumBytes) else {
            throw VerificationError(reason: .warmArtifactCorrupt, description: "stored file is unreadable or oversized")
        }
        return data
    }

    static func publishImmutable(
        staging: URL,
        destination: URL,
        reference: SpecDecArtifactReference
    ) -> Result<Verification, VerificationError> {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            return verifyPublishedArtifact(at: destination, reference: reference)
        }
        do {
            try fm.moveItem(at: staging, to: destination)
        } catch {
            // Another process may have won the immutable publication race.
            if fm.fileExists(atPath: destination.path) {
                return verifyPublishedArtifact(at: destination, reference: reference)
            }
            return .failure(.init(reason: .publicationFailed, description: "atomic directory publication failed"))
        }
        return verifyPublishedArtifact(at: destination, reference: reference)
    }

    private static func isDirectoryWithoutSymlink(_ url: URL) -> Bool {
        guard !isSymbolicLink(url),
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
            let type = attrs[.type] as? FileAttributeType
        else { return false }
        return type == .typeDirectory
    }

    private static func regularFileSize(_ url: URL) -> UInt64? {
        guard !isSymbolicLink(url),
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
            let type = attrs[.type] as? FileAttributeType, type == .typeRegular,
            let number = attrs[.size] as? NSNumber
        else { return nil }
        return number.uint64Value
    }

    /// Size of a regular file, RESOLVING symlinks — `attributesOfItem` does
    /// not follow a symlink in the last path component, so resolve first. A
    /// broken link keeps its unresolvable component and the attribute read
    /// then reports `.typeSymbolicLink` → nil. Used only by the inline
    /// inspection path; local-override inspection stays symlink-rejecting.
    private static func resolvedRegularFileSize(_ url: URL) -> UInt64? {
        let resolved = url.resolvingSymlinksInPath()
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path),
            let type = attrs[.type] as? FileAttributeType, type == .typeRegular,
            let number = attrs[.size] as? NSNumber
        else { return nil }
        return number.uint64Value
    }

    /// Directory check that FOLLOWS symlinks (inline inspection only).
    private static func isDirectoryResolvingSymlinks(_ url: URL) -> Bool {
        let resolved = url.resolvingSymlinksInPath()
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.path),
            let type = attrs[.type] as? FileAttributeType
        else { return false }
        return type == .typeDirectory
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
    }

    /// Hash once per file, in bounded chunks, checking cancellation between
    /// chunks. The resulting digest serves both the per-file manifest check and
    /// aggregate digest, avoiding the prior second full artifact read.
    static func digestRegularFile(at url: URL) -> SHA256Digest? {
        guard regularFileSize(url) != nil,
            let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            guard !Task.isCancelled else { return nil }
            do {
                guard let chunk = try handle.readDrained(upToCount: 1024 * 1024) else {
                    return hasher.finalize()
                }
                if chunk.isEmpty { return hasher.finalize() }
                hasher.update(data: chunk)
            } catch {
                return nil
            }
        }
    }

    private static func hex(_ digest: SHA256Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
