/// Sealed Metal pipelines (threat model T-068).
///
/// MLX builds GPU code at run time through the process's Metal compiler
/// service. In sealed mode MLX uses only GPU code that the release lane built
/// offline: Metal binary archives for each GPU architecture and macOS major,
/// and a kernel pack of the generated kernel sources. `compile` runs unfused
/// and MLX uses the non-NAX kernels (`metal-tt` cannot build them).
///
/// - `enforce`: a pipeline or source that is not shipped is an error. MLX does
///   not call the Metal compiler.
/// - `report`: a miss builds the code as before. MLX counts it and this file
///   logs each new miss.
/// - `off`: MLX builds GPU code at run time.
///
/// Only release network serving decides the mode from the bundle's manifest
/// (`decide`), and only from the manifest whose SHA-256 the release lane
/// compiled into the executable (`pinnedManifestSHA256`). Other runs are off,
/// unless a developer sets `DARKBLOOM_MLX_SEALED_PIPELINES` for a local check.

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
    public static let manifestName = "manifest.json"
    public static let manifestSchema = "darkbloom-sealed-pipelines/1"
    /// A Metal binary archive is a Mach-O file for the GPU. The bundle holds
    /// each one behind this header, so the bundle has no Mach-O file that is
    /// not a signed arm64 executable; `prepare` removes it.
    public static let archiveMagic = Data("DBMTLAR1".utf8)
    static let maximumFileBytes = 512 << 20

    /// Developer controls. Release network serving ignores them.
    public static let modeEnvironmentKey = "DARKBLOOM_MLX_SEALED_PIPELINES"
    public static let directoryEnvironmentKey = "DARKBLOOM_MLX_SEALED_PIPELINES_DIR"
    public static let recordEnvironmentKey = "DARKBLOOM_MLX_RECORD_PIPELINES"

    public enum Mode: String, Sendable, Equatable, Codable {
        case off
        case report
        case enforce

        var gpuMode: GPU.SealedPipelinesMode {
            switch self {
            case .off: .off
            case .report: .report
            case .enforce: .enforce
            }
        }
    }

    public struct Manifest: Decodable, Sendable, Equatable {
        public struct File: Decodable, Sendable, Equatable {
            public let file: String
            public let sha256: String
        }

        public struct Archive: Decodable, Sendable, Equatable {
            public let architecture: String
            public let macosMajor: Int
            public let file: String
            public let sha256: String
        }

        /// A GPU architecture, macOS major and model set that a check showed
        /// with no miss. Release network serving enforces only these.
        public struct Coverage: Decodable, Sendable, Equatable {
            public let architecture: String
            public let macosMajor: Int
            public let models: [String]
        }

        public let schema: String
        public let mlxMetallibSha256: String
        public let kernelPack: File
        public let archives: [Archive]
        public let enforce: [Coverage]
        /// The mode for release network serving that the coverage does not
        /// show: `report` (the default) or `enforce` (refuse to build code).
        public let uncovered: Mode

        public static func decode(_ data: Data) throws -> Manifest {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let manifest = try decoder.decode(Manifest.self, from: data)
            guard manifest.schema == SealedMetalPipelines.manifestSchema else {
                throw SealedPipelinesError.manifest("schema is not \(SealedMetalPipelines.manifestSchema)")
            }
            guard manifest.uncovered != .off else {
                throw SealedPipelinesError.manifest("uncovered must be report or enforce")
            }
            return manifest
        }
    }

    public enum SealedPipelinesError: Error, Equatable, CustomStringConvertible {
        case manifest(String)
        case unpinned
        case file(String)
        case digest(file: String)
        case mlx(String)

        public var description: String {
            switch self {
            case .manifest(let detail): "sealed pipeline manifest: \(detail)"
            case .unpinned: "this build pins no sealed pipeline manifest"
            case .file(let name): "sealed pipeline file \(name) cannot be read"
            case .digest(let file): "sealed pipeline file \(file) does not match the manifest SHA-256"
            case .mlx(let detail): "MLX refused the sealed pipelines: \(detail)"
            }
        }
    }

    /// What the process knows before the first GPU kernel.
    public struct Context: Sendable, Equatable {
        /// A release build that serves the network (not `--local`).
        public var releaseNetworkServing: Bool
        public var architecture: String?
        public var macosMajor: Int
        public var boundMetallibSHA256: String?
        /// The models this start can serve. Coverage must hold all of them.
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
        /// Record the pipelines of this run to the file (developer runs).
        public let recordTo: String?
    }

    // MARK: - Policy

    /// The mode for this process. A pure function of its inputs.
    ///
    /// Release network serving uses the bundle manifest: `enforce` where the
    /// manifest's coverage holds this GPU architecture, macOS major and every
    /// candidate model; otherwise the manifest's `uncovered` mode. With no
    /// readable manifest, no archive for this GPU or a metallib that the
    /// archives were not built from, it is `uncovered` too (`report` unless the
    /// manifest says `enforce`; `report` when there is no manifest).
    /// Other runs are off unless the developer environment asks.
    public static func decide(
        context: Context,
        manifest: Result<Manifest, Error>?,
        environment: [String: String]
    ) -> Decision {
        let label = "\(context.architecture ?? "unknown GPU") on macOS \(context.macosMajor)"
        if !context.releaseNetworkServing {
            return developerDecision(
                context: context, manifest: manifest, environment: environment, label: label)
        }
        let loaded: Manifest
        switch manifest {
        case .none:
            return Decision(
                mode: .report, reason: "the bundle has no sealed pipeline manifest",
                archive: nil, kernelPack: nil, recordTo: nil)
        case .failure(let error):
            return Decision(
                mode: .report, reason: "the sealed pipeline manifest cannot be used: \(error)",
                archive: nil, kernelPack: nil, recordTo: nil)
        case .success(let value):
            loaded = value
        }
        let uncovered = { (why: String) in
            Decision(mode: loaded.uncovered, reason: why, archive: nil, kernelPack: nil, recordTo: nil)
        }
        guard let metallib = context.boundMetallibSHA256, metallib == loaded.mlxMetallibSha256 else {
            return uncovered("the archives were not built from the bound mlx.metallib")
        }
        guard let architecture = context.architecture,
            let archive = loaded.archives.first(where: {
                $0.architecture == architecture && $0.macosMajor == context.macosMajor
            })
        else {
            return uncovered("no archive for \(label)")
        }
        let partial = { (mode: Mode, why: String) in
            Decision(mode: mode, reason: why, archive: archive, kernelPack: loaded.kernelPack, recordTo: nil)
        }
        let candidates = Set(context.candidateModels)
        guard !candidates.isEmpty else {
            return partial(loaded.uncovered, "no model to check against the coverage")
        }
        let covered = loaded.enforce
            .filter { $0.architecture == architecture && $0.macosMajor == context.macosMajor }
            .reduce(into: Set<String>()) { $0.formUnion($1.models) }
        let missing = candidates.subtracting(covered).sorted()
        guard missing.isEmpty else {
            return partial(
                loaded.uncovered,
                "coverage on \(label) does not show \(missing.joined(separator: ", "))")
        }
        return partial(.enforce, "coverage on \(label) shows every served model")
    }

    private static func developerDecision(
        context: Context, manifest: Result<Manifest, Error>?, environment: [String: String],
        label: String
    ) -> Decision {
        let recordTo = environment[recordEnvironmentKey].flatMap { $0.isEmpty ? nil : $0 }
        let requested = environment[modeEnvironmentKey].flatMap(Mode.init(rawValue:))
        let mode = requested ?? (recordTo == nil ? .off : .report)
        guard mode != .off else {
            return Decision(
                mode: .off, reason: "not release network serving", archive: nil, kernelPack: nil,
                recordTo: nil)
        }
        // A recording records what report mode builds: the non-NAX, unfused
        // kernels that enforce mode later uses.
        let effective: Mode = recordTo == nil ? mode : .report
        guard case .success(let loaded)? = manifest,
            let archive = loaded.archives.first(where: {
                $0.architecture == context.architecture && $0.macosMajor == context.macosMajor
            })
        else {
            return Decision(
                mode: effective, reason: "\(modeEnvironmentKey) with no archive for \(label)",
                archive: nil, kernelPack: nil, recordTo: recordTo)
        }
        return Decision(
            mode: effective, reason: "\(modeEnvironmentKey) with the archive for \(label)",
            archive: archive, kernelPack: loaded.kernelPack, recordTo: recordTo)
    }

    // MARK: - Process state

    /// The snapshots stay open for the life of the process: MLX loads the
    /// archives from their `/dev/fd` paths.
    nonisolated(unsafe) private static var retained: [RuntimeMetallibSnapshot] = []
    nonisolated(unsafe) private static var recordingPath: String?
    nonisolated(unsafe) private static var appliedMode: Mode = .off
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

    /// The manifest for release network serving: the bytes read are the bytes
    /// hashed and decoded. With a pinned digest, a missing, changed or invalid
    /// manifest throws: the bundle is not the one the release lane built, and
    /// the process must not start. Without one (a build outside the release
    /// lane), the result is a failure, so `decide` loads no archive.
    static func loadPinnedManifest(
        directory: URL?, pinnedSHA256: String
    ) throws -> Result<Manifest, Error> {
        guard !pinnedSHA256.isEmpty else { return .failure(SealedPipelinesError.unpinned) }
        guard let directory,
            let data = try? Data(contentsOf: directory.appendingPathComponent(manifestName))
        else {
            throw SealedPipelinesError.file(manifestName)
        }
        guard sha256Hex(data) == pinnedSHA256 else {
            throw SealedPipelinesError.digest(file: manifestName)
        }
        return .success(try Manifest.decode(data))
    }

    /// Decide the mode and give it to MLX. Call it after the metallib is bound
    /// and before the first GPU kernel. A file that does not match the
    /// manifest, or a refusal by MLX, throws: the process must not start.
    @discardableResult
    public static func prepare(
        context: Context,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Decision {
        let directory = manifestDirectory(
            releaseNetworkServing: context.releaseNetworkServing, environment: environment)
        let manifest: Result<Manifest, Error>?
        if context.releaseNetworkServing {
            manifest = try loadPinnedManifest(directory: directory, pinnedSHA256: pinnedManifestSHA256)
        } else {
            manifest = loadManifest(directory: directory)
        }
        let decision = decide(context: context, manifest: manifest, environment: environment)
        guard decision.mode != .off else {
            if context.releaseNetworkServing {
                sealedLogger.notice("Sealed Metal pipelines: off (\(decision.reason, privacy: .public))")
            }
            return decision
        }
        // Read each file once, check its SHA-256 and give MLX an unlinked copy
        // of exactly those bytes, as for the metallib.
        var snapshots: [RuntimeMetallibSnapshot] = []
        func snapshot(_ file: String, _ expected: String, magic: Data?) throws -> String {
            guard let directory else { throw SealedPipelinesError.file(file) }
            let copy = try makeSealedSnapshot(
                sourceURL: directory.appendingPathComponent(file), expectedSHA256: expected,
                magic: magic, environment: environment)
            snapshots.append(copy)
            return copy.loaderPath
        }
        let archives =
            try decision.archive.map { [try snapshot($0.file, $0.sha256, magic: archiveMagic)] } ?? []
        let pack = try decision.kernelPack.map { try snapshot($0.file, $0.sha256, magic: nil) }
        // Record from before MLX builds its device: the device loads some
        // pipelines while it is built.
        if let recordTo = decision.recordTo {
            stateLock.lock()
            recordingPath = recordTo
            stateLock.unlock()
            GPU.startPipelineRecording()
        }
        do {
            try GPU.setSealedPipelines(decision.mode.gpuMode, archives: archives, kernelPack: pack)
        } catch {
            throw SealedPipelinesError.mlx(String(describing: error))
        }
        stateLock.lock()
        retained += snapshots
        appliedMode = decision.mode
        stateLock.unlock()
        sealedLogger.notice(
            "Sealed Metal pipelines: \(decision.mode.rawValue, privacy: .public) (\(decision.reason, privacy: .public))")
        FileHandle.standardError.write(
            Data("sealed Metal pipelines: \(decision.mode.rawValue) (\(decision.reason))\n".utf8))
        atexit {
            SealedMetalPipelines.finishAtExit()
        }
        if decision.mode == .report {
            startMissLog()
        }
        return decision
    }

    /// An unlinked, read-only copy of a sealed file for MLX. The bytes read are
    /// the bytes hashed; with `magic`, the file must start with it and the copy
    /// holds the rest.
    static func makeSealedSnapshot(
        sourceURL: URL, expectedSHA256: String, magic: Data?,
        environment: [String: String]
    ) throws -> RuntimeMetallibSnapshot {
        let name = sourceURL.lastPathComponent
        guard let handle = FileHandle(forReadingAtPath: sourceURL.path) else {
            throw SealedPipelinesError.file(name)
        }
        defer { try? handle.close() }
        var data = Data()
        do {
            while let chunk = try handle.readDrained(upToCount: 1 << 20), !chunk.isEmpty {
                data.append(chunk)
                guard data.count <= maximumFileBytes else { throw SealedPipelinesError.file(name) }
            }
        } catch {
            throw SealedPipelinesError.file(name)
        }
        guard sha256Hex(data) == expectedSHA256 else { throw SealedPipelinesError.digest(file: name) }
        var payload = data
        if let magic {
            guard data.starts(with: magic) else { throw SealedPipelinesError.file(name) }
            payload = data.dropFirst(magic.count)
        }
        let directory = environment["TMPDIR"].flatMap { $0.hasPrefix("/") ? $0 : nil } ?? NSTemporaryDirectory()
        var template = Array(
            URL(fileURLWithPath: directory, isDirectory: true)
                .appendingPathComponent("darkbloom-mlx-sealed.XXXXXX").path.utf8CString)
        let descriptor = template.withUnsafeMutableBufferPointer { mkstemp($0.baseAddress) }
        guard descriptor >= 0 else { throw SealedPipelinesError.file(name) }
        guard unlink(String(cString: template)) == 0 else {
            Darwin.close(descriptor)
            throw SealedPipelinesError.file(name)
        }
        let destination = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        do {
            try destination.write(contentsOf: payload)
            try destination.synchronize()
            _ = fchmod(descriptor, S_IRUSR)
            try destination.seek(toOffset: 0)
        } catch {
            Darwin.close(descriptor)
            throw SealedPipelinesError.file(name)
        }
        return RuntimeMetallibSnapshot(
            fileDescriptor: descriptor, sourceURL: sourceURL, digest: expectedSHA256)
    }

    /// Counts and misses for status and benchmark output.
    public static func status() -> (mode: Mode, counts: GPU.SealedPipelinesCounts) {
        stateLock.lock()
        defer { stateLock.unlock() }
        return (appliedMode, GPU.sealedPipelinesCounts())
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
