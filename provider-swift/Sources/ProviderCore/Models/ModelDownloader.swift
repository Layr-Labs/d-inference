/// ModelDownloader -- on-disk model download/removal core.
///
/// Struct declaration, init, the `download` entry point, `remove`, and
/// the cache-path / staging-name / R2-path helpers. The bigger flows live
/// in companion extensions:
///   - ModelDownloader+Download.swift  verified-manifest download orchestration
///   - ModelDownloader+Prefetch.swift  resume-aware background prefetch
///   - ModelDownloader+HTTP.swift       low-level file fetch/stream/hash/publish
///   - ModelDownloader+Segments.swift   ranged transfer of one large file

import Foundation
import ProviderCoreFoundation

// MARK: - Downloader

public struct ModelDownloader: Sendable {

    public struct ProgressEvent: Sendable {
        public let file: String
        public let bytesDownloaded: Int64
        public let bytesTotal: Int64?
    }

    /// Build-default CDN root for model artifacts (`BuildEnvironment.current`).
    public static let defaultR2CDNURL = BuildEnvironment.current.modelCDNURL

    /// The CDN this process downloads from: the explicit value, then
    /// `LocationOverride.modelCDN` (`DARKBLOOM_R2_CDN_URL`, read only by a debug
    /// build), then `defaultR2CDNURL`. Trailing slashes are trimmed from the overrides.
    public static func resolveCDNURL(
        explicit: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        let slash = CharacterSet(charactersIn: "/")
        if let explicit { return explicit.trimmingCharacters(in: slash) }
        if let value = LocationOverride.modelCDN.value(environment: environment) {
            return value.trimmingCharacters(in: slash)
        }
        return defaultR2CDNURL
    }

    internal let r2CDNURL: String
    internal let urlSession: URLSession
    internal let catalogClient: ModelCatalogClient?
    internal let concurrency: Int
    internal let runtimeCapabilities: Set<ProviderRuntimeCapability>
    internal let hardware: HardwareInfo?
    internal let specDecStoreRoot: URL?
    /// Retry `n` of one file waits `n` times this after a failed attempt.
    internal let retryBackoff: Duration
    /// When set, the foreground download reports (bytes so far, total bytes) here about four times a second, and once
    /// more when every byte arrived, instead of drawing its own progress line (a caller that owns the screen, like
    /// `darkbloom cluster`, shows the progress).
    public var byteProgress: (@Sendable (Int64, Int64) -> Void)?
    /// Where the foreground download draws its progress line when `byteProgress` is nil.
    var progressTerminal = DownloadProgressTerminal.standardOutput
    /// When true, downloaded bytes are written and verified with the file cache off (F_NOCACHE writes, uncached
    /// per-file and aggregate hashing), as the cluster's model copy over the cable does, so fetching a model does not
    /// take memory from a model load. Off by default: single-Mac downloads keep their behaviour.
    public var uncachedWrites = false
    /// Byte ranges, each over its own connection, that one large manifest file is fetched over
    /// (`DARKBLOOM_DOWNLOAD_SEGMENTS`, `ModelDownloadSegments`); 1 fetches every file over one connection.
    var segmentsPerFile = ModelDownloadSegments.count()
    /// Files below this size are fetched over one connection.
    var segmentMinimumFileBytes = ModelDownloadSegments.minimumFileBytes
    /// Range requests take the background network service type, so they yield to the Mac's
    /// other traffic; `prefetch` (Autopilot placements, revisions, background prefetch) sets it.
    var backgroundRanges = false
    /// Whether a directory's volume keeps a pre-sized `.part` sparse; ranges need it.
    var sparseFilesSupported: @Sendable (URL) -> Bool = { ModelDownloadSegments.volumeSupportsSparseFiles($0) }
    /// Tests observe the writer each ranged transfer opens.
    var segmentedWriterOpened: (@Sendable (SegmentedPartWriter) -> Void)?
    // Injectable for deterministic low-disk integration tests.
    internal var capacityCheck: @Sendable (URL, Int64) throws -> Void = {
        try ModelDownloader.ensureAvailableCapacity(at: $0, requiredBytes: $1)
    }

    public init(
        r2CDNURL: String? = nil,
        urlSession: URLSession = .shared,
        catalogClient: ModelCatalogClient? = nil,
        concurrency: Int = 4,
        runtimeCapabilities: Set<ProviderRuntimeCapability> = [],
        hardware: HardwareInfo? = nil,
        specDecStoreRoot: URL? = nil,
        retryBackoff: Duration = .seconds(1)
    ) {
        self.r2CDNURL = Self.resolveCDNURL(explicit: r2CDNURL)
        self.urlSession = urlSession
        self.catalogClient = catalogClient
        self.concurrency = max(1, concurrency)
        self.runtimeCapabilities = runtimeCapabilities
        self.hardware = hardware
        self.specDecStoreRoot = specDecStoreRoot
        self.retryBackoff = retryBackoff
    }

    /// Download a catalog model into the local HuggingFace cache from its
    /// verified R2 manifest (per-file and aggregate SHA-256 checked). A
    /// catalog entry without `r2_prefix`/`aggregate_sha256` is refused.
    ///
    /// On success, the model is laid out under
    /// an immutable `{hf-cache}/models--{org}--{name}/snapshots/.revision-…/` (see
    /// `cacheModelDirectory(for:)` for how the cache root is resolved)
    /// with a `refs/main` pointer so `ModelScanner` discovers it the next
    /// time `darkbloom status` runs.
    public func download(
        model: CatalogModel,
        onProgress: (@Sendable (ProgressEvent) -> Void)? = nil,
        includeSpecDec: Bool = true
    ) async throws {
        let lease = try await ModelArtifactWriteLease.acquire(modelID: model.id)
        defer { lease.release() }
        if model.isLocalOnly {
            if let refusal = ModelRuntimeRequirements.localEligibilityRefusal(
                modelID: model.id,
                catalogRequirements: model.requiredProviderCapabilities,
                hardware: hardware,
                available: runtimeCapabilities)
            {
                throw ModelCatalogError.ineligible(
                    "Model '\(model.id)' is \(ModelRuntimeIneligibleError.permanentFailureMarker): \(refusal)")
            }
        } else {
            let eligibility = ModelRuntimeRequirements.evaluate(
                modelID: model.id,
                catalogRequirements: model.requiredProviderCapabilities,
                available: runtimeCapabilities)
            guard eligibility.isEligible else {
                throw ModelCatalogError.ineligible(
                    ModelRuntimeIneligibleError(eligibility: eligibility).localizedDescription)
            }
        }
        // Fail closed: every served catalog version carries a verified
        // manifest (`r2_prefix` + `aggregate_sha256`, NOT NULL in the
        // coordinator's model_versions). An entry without one has no hash to
        // verify against, so it is never downloaded.
        guard model.r2Prefix != nil, model.aggregateSHA256 != nil else {
            throw ModelCatalogError.downloadFailed(
                "\(model.id) has no verified manifest (r2_prefix/aggregate_sha256); refusing an unverified download")
        }
        let manifest = try await resolveManifest(model: model)
        try await downloadManifestModel(model: model, manifest: manifest, onProgress: onProgress)
        // Fetch and verify any catalog-declared speculative drafter in the same
        // download so first load does not trigger an unexpected background fetch.
        // Target weights are already verified and published; a partial drafter
        // failure cleans up staging and leaves the target intact.
        if includeSpecDec, SpecDecResolver.specDecR2Prefix(for: model) != nil {
            let resolver = SpecDecResolver(
                storeRoot: specDecStoreRoot,
                cdnBaseURL: r2CDNURL,
                urlSession: urlSession)
            let resolution = await resolver.prefetch(model: model)
            try Task.checkCancellation()
            if resolution.artifact == nil {
                let reason = resolution.reason?.rawValue ?? "unknown"
                let detail = resolution.detail.map { " (\($0))" } ?? ""
                FileHandle.standardError.write(
                    Data("Warning: target model \(model.id) downloaded, but speculative drafter fetch did not complete (\(reason)\(detail)); it will retry automatically on load.\n".utf8))
            }
        }
    }

    /// Remove a downloaded model from the cache. Returns true if anything was
    /// removed, false if the model was not present. An active download or
    /// revision activation must finish before removal can acquire its lease.
    @discardableResult
    public static func remove(modelID: String) throws -> Bool {
        let lease = try ModelArtifactWriteLease.acquireIfAvailable(modelID: modelID)
        defer { lease.release() }
        let modelDir = cacheModelDirectory(for: modelID)
        guard FileManager.default.fileExists(atPath: modelDir.path) else { return false }
        try FileManager.default.removeItem(at: modelDir)
        return true
    }

    // MARK: - Internals

    /// Where a downloaded model is written.
    ///
    /// Discovery, hashing, removal, and downloads share one cache resolver.
    public static func cacheModelDirectory(for modelID: String) -> URL {
        ModelScanner.cacheModelDirectory(for: modelID)
    }

    static func cacheSnapshotDirectory(for modelID: String) -> URL {
        cacheModelDirectory(for: modelID)
            .appendingPathComponent("snapshots", isDirectory: true)
            .appendingPathComponent("local", isDirectory: true)
    }

    /// Stable foreground-download staging dir name, keyed by the manifest's
    /// `r2Prefix` so an interrupted download resumes into the SAME dir instead of
    /// a throwaway UUID. `r2Prefix` is path-like (e.g. "v2/org__name/version");
    /// flatten it to a single safe component.
    static func localStagingDirName(r2Prefix: String) -> String {
        ".local-staging-" + r2Prefix
            .replacingOccurrences(of: "/", with: "__")
            .replacingOccurrences(of: "\\", with: "__")
    }

    static func validatedManifestRelativePath(_ path: String) throws -> String {
        guard !path.isEmpty else {
            throw ModelCatalogError.downloadFailed("manifest contains empty file path")
        }
        guard !path.hasPrefix("/"), !path.contains("\\") else {
            throw ModelCatalogError.downloadFailed("unsafe manifest path: \(path)")
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ModelCatalogError.downloadFailed("unsafe manifest path: \(path)")
        }
        return path
    }

    static func escapeR2Path(_ path: String) -> String {
        path.split(separator: "/", omittingEmptySubsequences: false)
            .map { segment in
                String(segment).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String(segment)
            }
            .joined(separator: "/")
    }

}
