/// Sealed Metal pipeline startup policy for the provider.

import DarkbloomProcessHardening
import Darwin
import Foundation
import MLX
import Metal
import ProviderCoreFoundation
import os

private let sealedLogger = Logger(
    subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "sealed-pipelines")

public enum SealedMetalPipelines {
    /// The bundle directory that the release lane fills
    /// (`scripts/build-sealed-pipelines.py`).
    public static let bundleDirectoryName = "darkbloom-mlx-sealed"
    public static let manifestName = SealedMetalArtifacts.manifestName
    public static let manifestSchema = "darkbloom-sealed-pipelines/1"
    /// The bundle wraps GPU Mach-O archives in this header for signing.
    /// Staging strips the header before handing the archive to Metal.
    public static let archiveMagic = Data("DBMTLAR1".utf8)

    /// Developer controls. Release network serving ignores them.
    public static let modeEnvironmentKey = "DARKBLOOM_MLX_SEALED_PIPELINES"
    public static let directoryEnvironmentKey = "DARKBLOOM_MLX_SEALED_PIPELINES_DIR"
    public static let recordEnvironmentKey = "DARKBLOOM_MLX_RECORD_PIPELINES"

    public typealias Mode = SealedMetalArtifacts.Mode
    public typealias Manifest = SealedMetalArtifacts.Manifest
    public typealias SealedPipelinesError = SealedMetalArtifacts.Failure

    public enum ModelPolicy: String, Sendable, Equatable {
        case enforced, excludedUncovered, report, off
    }

    /// What the process knows before the first GPU kernel.
    public struct Context: Sendable, Equatable {
        /// A release build that serves the network (not `--local`).
        public var releaseNetworkServing: Bool
        public var architecture: String?
        public var macosMajor: Int
        public var boundMetallibSHA256: String?
        /// The models this start may serve before coverage and capability filtering.
        public var candidateModels: [String]

        public init(
            releaseNetworkServing: Bool, architecture: String?, macosMajor: Int,
            boundMetallibSHA256: String?, candidateModels: [String]
        ) {
            self.releaseNetworkServing = releaseNetworkServing
            self.architecture = architecture
            self.macosMajor = macosMajor
            self.boundMetallibSHA256 = boundMetallibSHA256
            self.candidateModels = candidateModels
        }
    }

    public struct Decision: Sendable, Equatable {
        public let mode: Mode
        public let reason: String
        public let archive: Manifest.Archive?
        public let kernelPack: Manifest.File?
        public let pagedAttention: Manifest.PagedAttention?
        public let enforcedModels: [String]
        public let uncoveredModels: [String]
        public let modelPolicies: [String: ModelPolicy]
        public let preservesNAX: Bool
        public let appliesMLXSealedMode: Bool
        public let recordTo: String?

        private let coveredModelAllowlist: Set<String>?

        fileprivate init(
            mode: Mode, reason: String, models: [String], appliesMLXSealedMode: Bool,
            manifest: Manifest? = nil, archive: Manifest.Archive? = nil, recordTo: String? = nil,
            coverage: SealedMetalArtifacts.CoverageDecision? = nil
        ) {
            let candidateIDs = Set(models)
            self.mode = mode
            self.reason = reason
            self.archive = archive
            self.kernelPack = archive == nil ? nil : manifest?.kernelPack
            self.pagedAttention = manifest?.pagedAttention
            self.recordTo = recordTo
            self.appliesMLXSealedMode = appliesMLXSealedMode
            self.preservesNAX = !appliesMLXSealedMode
            self.enforcedModels = coverage?.enforcedModels ?? []
            self.uncoveredModels = coverage?.uncoveredModels ?? (mode == .report ? candidateIDs.sorted() : [])
            let allowlist = enforcedModels.isEmpty ? nil : coverage?.eligibleModels
            self.coveredModelAllowlist = allowlist
            let defaultPolicy: ModelPolicy = switch mode {
            case .off: .off
            case .report: .report
            case .enforce: .enforced
            }
            self.modelPolicies = Dictionary(uniqueKeysWithValues: candidateIDs.map { id in
                (id, allowlist?.contains(id) == false ? .excludedUncovered : defaultPolicy)
            })
        }

        fileprivate func permits(_ id: String) -> Bool {
            coveredModelAllowlist?.contains(id) ?? true
        }
    }

    // MARK: - Policy

    public static func isNAXArchitecture(_ architecture: String?) -> Bool {
        SealedMetalArtifacts.isNAXArchitecture(architecture)
    }

    /// Release coverage selects an enforce allowlist or a process-wide fallback.
    /// Developer runs use their explicit mode or recording request.
    public static func decide(
        context: Context,
        manifest: Result<Manifest, Error>?,
        environment: [String: String]
    ) -> Decision {
        if !context.releaseNetworkServing {
            return developerDecision(context: context, manifest: manifest, environment: environment)
        }
        let loaded: Manifest
        switch manifest {
        case .none:
            return Decision(
                mode: .report, reason: "the bundle has no sealed pipeline manifest",
                models: context.candidateModels, appliesMLXSealedMode: false)
        case .failure(let error):
            return Decision(
                mode: .report, reason: "the sealed pipeline manifest cannot be used: \(error)",
                models: context.candidateModels, appliesMLXSealedMode: false)
        case .success(let value):
            loaded = value
        }
        let coverage = SealedMetalArtifacts.releaseCoverage(
            manifest: loaded, architecture: context.architecture, macosMajor: context.macosMajor,
            metallibSHA256: context.boundMetallibSHA256, candidateModels: context.candidateModels)
        return Decision(
            mode: coverage.mode, reason: coverage.reason, models: context.candidateModels,
            appliesMLXSealedMode: coverage.mode == .enforce, manifest: loaded, archive: coverage.archive,
            coverage: coverage)
    }

    private static func developerDecision(
        context: Context, manifest: Result<Manifest, Error>?, environment: [String: String]
    ) -> Decision {
        let recordTo = environment[recordEnvironmentKey].flatMap { $0.isEmpty ? nil : $0 }
        let requested = environment[modeEnvironmentKey].flatMap(Mode.init(rawValue:))
        let mode: Mode = if recordTo != nil, requested != .off { .report } else { requested ?? .off }
        let reason = recordTo == nil ? (requested == nil ? "default developer mode" : modeEnvironmentKey)
            : recordEnvironmentKey
        guard mode != .off else {
            return Decision(mode: .off, reason: reason, models: context.candidateModels, appliesMLXSealedMode: false)
        }
        let loaded = try? manifest?.get()
        let archive = loaded?.archives.first {
            $0.architecture == context.architecture && $0.macosMajor == context.macosMajor
        }
        return Decision(
            mode: mode, reason: reason, models: context.candidateModels,
            appliesMLXSealedMode: true, manifest: loaded, archive: archive, recordTo: recordTo)
    }

    // MARK: - Process state

    /// The snapshots stay open for the life of the process so their
    /// `/dev/fd` paths remain valid for loaders.
    nonisolated(unsafe) private static var retained: [RuntimeMetallibSnapshot] = []
    nonisolated(unsafe) private static var recordingPath: String?
    nonisolated(unsafe) private static var servingDecision: Decision?
    nonisolated(unsafe) private static var pagedAttentionPath: String?
    private static let stateLock = NSLock()

    /// A release (not DEBUG) build. It does not depend on where the
    /// executable runs from: a release executable copied out of its bundle
    /// still uses the pinned manifest, or `report` without it, never `off`.
    public static func isReleaseBuild() -> Bool {
        #if DEBUG
        return false
        #else
        return true
        #endif
    }

    /// `<App>.app/Contents/Resources/darkbloom-mlx-sealed` beside the running
    /// executable, or the developer directory.
    public static func manifestDirectory(
        releaseNetworkServing: Bool, environment: [String: String]
    ) -> URL? {
        if !releaseNetworkServing, let dir = environment[directoryEnvironmentKey], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true)
        }
        guard let path = executablePath() else { return nil }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath()
            .deletingLastPathComponent()  // MacOS
            .deletingLastPathComponent()  // Contents
            .appendingPathComponent("Resources/\(bundleDirectoryName)", isDirectory: true)
    }

    /// The GPU architecture name that `metal-tt` and MLX use (for example
    /// `applegpu_g17s`), read from Metal without touching MLX.
    public static func gpuArchitecture() -> String? {
        MTLCreateSystemDefaultDevice()?.architecture.name
    }

    static func loadManifest(directory: URL?) -> Result<Manifest, Error>? {
        guard let directory else { return nil }
        let url = directory.appendingPathComponent(manifestName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return Result { try Manifest.decode(Data(contentsOf: url)) }
    }

    static func loadPinnedManifest(
        directory: URL?, pinnedSHA256: String
    ) throws -> Result<Manifest, Error> {
        guard !pinnedSHA256.isEmpty else { return .failure(SealedPipelinesError.unpinned) }
        return .success(try SealedMetalArtifacts.loadPinnedManifest(directory: directory, pin: pinnedSHA256))
    }

    public static func filterModelsForServing<T>(
        _ models: [T], id: (T) -> String, decision: Decision? = nil
    ) -> (permitted: [T], excluded: [T]) {
        let policy = decision ?? stateLock.withLock { servingDecision }
        var permitted: [T] = []
        var excluded: [T] = []
        for model in models {
            if policy?.permits(id(model)) == false {
                excluded.append(model)
            } else {
                permitted.append(model)
            }
        }
        return (permitted, excluded)
    }

    public static func isModelPermittedForServing(_ modelID: String) -> Bool {
        stateLock.withLock { servingDecision?.permits(modelID) ?? true }
    }

    public static func requireModelPermittedForServing(_ modelID: String) throws {
        guard isModelPermittedForServing(modelID) else { throw SealedPipelinesError.uncoveredModel(modelID) }
    }

    public static func pagedAttentionLibraryPath() -> String? {
        stateLock.withLock { pagedAttentionPath }
    }

    /// Call after the metallib is bound and before the first MLX GPU access.
    @discardableResult
    public static func prepare(
        context: Context,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Decision {
        if context.releaseNetworkServing {
            try SealedMetalArtifacts.publishPagedAttentionPath(nil)
        }
        let directory = manifestDirectory(
            releaseNetworkServing: context.releaseNetworkServing, environment: environment)
        let manifest = try context.releaseNetworkServing
            ? loadPinnedManifest(directory: directory, pinnedSHA256: pinnedManifestSHA256)
            : loadManifest(directory: directory)
        let decision = decide(context: context, manifest: manifest, environment: environment)
        var archive: RuntimeMetallibSnapshot?
        var pack: RuntimeMetallibSnapshot?
        var paged: RuntimeMetallibSnapshot?
        if decision.mode != .off, let directory, case .success(let loaded)? = manifest {
            let staged = try stage(
                manifest: loaded, archive: decision.archive, directory: directory)
            archive = staged.archive
            pack = staged.pack
            paged = staged.pagedAttention
        }
        if decision.appliesMLXSealedMode {
            if decision.recordTo != nil { GPU.startPipelineRecording() }
            let gpuMode: GPU.SealedPipelinesMode = switch decision.mode {
            case .off: .off
            case .report: .report
            case .enforce: .enforce
            }
            do {
                try GPU.setSealedPipelines(gpuMode, archives: archive.map { [$0.loaderPath] } ?? [],
                                           kernelPack: decision.archive == nil ? nil : pack?.loaderPath)
            } catch {
                throw SealedPipelinesError.mlx(String(describing: error))
            }
        }
        if let paged {
            try SealedMetalArtifacts.publishPagedAttentionPath(paged.loaderPath)
        }
        let retainedSnapshots = (decision.appliesMLXSealedMode ? [archive, pack] : []) + [paged]
        stateLock.withLock {
            retained += retainedSnapshots.compactMap { $0 }
            servingDecision = decision
            recordingPath = decision.recordTo
            pagedAttentionPath = paged?.loaderPath
        }
        if decision.mode != .off {
            sealedLogger.notice(
                "Sealed Metal pipelines: \(decision.mode.rawValue, privacy: .public) (\(decision.reason, privacy: .public))")
            FileHandle.standardError.write(
                Data("sealed Metal pipelines: \(decision.mode.rawValue) (\(decision.reason))\n".utf8))
        }
        if decision.appliesMLXSealedMode {
            atexit { SealedMetalPipelines.finishAtExit() }
            if decision.mode == .report { startMissLog() }
        }
        return decision
    }

    static func stage(
        manifest: Manifest, archive: Manifest.Archive?, directory: URL, stagingDirectory: URL? = nil
    ) throws -> (archive: RuntimeMetallibSnapshot?, pack: RuntimeMetallibSnapshot,
                 pagedAttention: RuntimeMetallibSnapshot?) {
        let source = directory.deletingLastPathComponent()
            .appendingPathComponent(PackagedRuntimeSmoke.mlxLMCommonBundleName)
            .appendingPathComponent("pagedattention.metal")
        return try SealedMetalArtifacts.stageLibraries(
            manifest: manifest, archive: archive, directory: directory, pagedSource: source, magic: archiveMagic
        ) { file, digest, magic in
            try makeSealedSnapshot(sourceURL: SealedMetalArtifacts.artifactURL(in: directory, file: file),
                                   expectedSHA256: digest, magic: magic, stagingDirectory: stagingDirectory)
        }
    }

    static func makeSealedSnapshot(
        sourceURL: URL, expectedSHA256: String, magic: Data?, stagingDirectory: URL? = nil,
        beforeReadbackVerification: ((Int32) -> Void)? = nil
    ) throws -> RuntimeMetallibSnapshot {
        let descriptor = try SealedMetalArtifacts.makeSnapshotDescriptor(
            sourceURL: sourceURL, expectedSHA256: expectedSHA256, magic: magic,
            subsystem: BuildEnvironment.current.serviceLogSubsystem, stagingDirectory: stagingDirectory,
            beforeReadbackVerification: beforeReadbackVerification)
        return RuntimeMetallibSnapshot(
            fileDescriptor: descriptor, sourceURL: sourceURL, digest: expectedSHA256)
    }

    public static func status() -> (mode: Mode, counts: GPU.SealedPipelinesCounts) {
        stateLock.withLock { (servingDecision?.mode ?? .off, GPU.sealedPipelinesCounts()) }
    }

    // MARK: - Recording and miss log

    private static func finishAtExit() {
        stateLock.lock()
        let path = recordingPath
        recordingPath = nil
        stateLock.unlock()
        let counts = GPU.sealedPipelinesCounts()
        FileHandle.standardError.write(
            Data(
                ("sealed Metal pipelines: archive hits \(counts.archiveHits), archive misses "
                    + "\(counts.archiveMisses), library hits \(counts.libraryHits), library misses "
                    + "\(counts.libraryMisses)\n").utf8))
        let misses = GPU.sealedPipelinesMisses()
        if !misses.isEmpty {
            FileHandle.standardError.write(
                Data("sealed Metal pipelines: missed \(misses.prefix(20).joined(separator: ", "))\n".utf8))
        }
        guard let path, let json = GPU.stopPipelineRecording() else { return }
        do {
            try Data(json.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
            FileHandle.standardError.write(Data("sealed Metal pipelines: recorded to \(path)\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("sealed Metal pipelines: cannot write \(path): \(error)\n".utf8))
        }
    }

    /// Report mode builds a miss at run time. Log every new miss, so that a
    /// miss is never silent.
    private static func startMissLog() {
        Thread.detachNewThread {
            var logged = 0
            while true {
                Thread.sleep(forTimeInterval: 30)
                let misses = GPU.sealedPipelinesMisses()
                guard misses.count > logged else { continue }
                for miss in misses[logged...] {
                    sealedLogger.error(
                        "Sealed Metal pipelines (report): built at run time: \(miss, privacy: .public)")
                }
                logged = misses.count
            }
        }
    }
}
