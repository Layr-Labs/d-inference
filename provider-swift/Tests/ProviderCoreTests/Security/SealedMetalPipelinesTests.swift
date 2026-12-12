import DarkbloomProcessHardening
import Darwin
import Foundation
import Testing

@testable import ProviderCore

/// The sealed Metal pipeline policy. `decide` is pure, so each case
/// gives a manifest and a context and reads the mode. No case turns sealed
/// mode on in this process: MLX accepts it only before the first GPU kernel.
@Suite("Sealed Metal pipelines policy")
struct SealedMetalPipelinesTests {
    private static let metallib = String(repeating: "a", count: 64)

    private static func manifest(
        uncovered: SealedMetalPipelines.Mode = .report,
        enforce: [(String, Int, [String], Bool?)] = [("applegpu_g17s", 27, ["org/model-a"], true)]
    ) -> SealedMetalPipelines.Manifest {
        let json: [String: Any] = [
            "schema": SealedMetalPipelines.manifestSchema,
            "mlx_metallib_sha256": metallib,
            "kernel_pack": ["file": "kernels.mlxpack", "sha256": String(repeating: "b", count: 64)],
            "archives": [
                [
                    "architecture": "applegpu_g17s", "macos_major": 27,
                    "file": "applegpu_g17s-macos27.sealedarchive", "sha256": String(repeating: "c", count: 64),
                ],
                [
                    "architecture": "applegpu_g13g", "macos_major": 26,
                    "file": "applegpu_g13g-macos26.sealedarchive", "sha256": String(repeating: "d", count: 64),
                ],
            ],
            "enforce": enforce.map { entry -> [String: Any] in
                var coverage: [String: Any] = ["architecture": entry.0, "macos_major": entry.1, "models": entry.2]
                if let replay = entry.3 { coverage["nax_binary_archive_replay"] = replay }
                return coverage
            },
            "uncovered": uncovered.rawValue,
        ]
        return try! SealedMetalPipelines.Manifest.decode(JSONSerialization.data(withJSONObject: json))
    }

    private static func context(
        release: Bool = true, architecture: String? = "applegpu_g17s", macosMajor: Int = 27,
        metallib: String? = metallib, models: [String] = ["org/model-a"]
    ) -> SealedMetalPipelines.Context {
        .init(
            releaseNetworkServing: release, architecture: architecture, macosMajor: macosMajor,
            boundMetallibSHA256: metallib, candidateModels: models)
    }

    private func decide(
        _ context: SealedMetalPipelines.Context,
        _ manifest: Result<SealedMetalPipelines.Manifest, Error>? = .success(manifest()),
        environment: [String: String] = [:]
    ) -> SealedMetalPipelines.Decision {
        SealedMetalPipelines.decide(context: context, manifest: manifest, environment: environment)
    }

    @Test("release network serving enforces a covered GPU, macOS and model set")
    func coveredEnforces() {
        let decision = decide(Self.context())
        #expect(decision.mode == .enforce)
        #expect(decision.archive?.file == "applegpu_g17s-macos27.sealedarchive")
        #expect(decision.kernelPack?.file == "kernels.mlxpack")
    }

    @Test("mixed coverage enforces covered models and excludes uncovered models")
    func mixedCoverage() {
        let decision = decide(Self.context(models: ["org/model-a", "org/model-b"]))
        #expect(decision.mode == .enforce)
        #expect(decision.appliesMLXSealedMode)
        #expect(decision.archive != nil)
        #expect(decision.enforcedModels == ["org/model-a"])
        #expect(decision.uncoveredModels == ["org/model-b"])
        #expect(decision.modelPolicies == ["org/model-a": .enforced, "org/model-b": .excludedUncovered])
        #expect(decision.reason.contains("org/model-a"))
        #expect(decision.reason.contains("org/model-b"))
        let filtered = SealedMetalPipelines.filterModelsForServing(
            ["org/model-b", "org/model-a", "org/new"], id: { $0 }, decision: decision)
        #expect(filtered.permitted == ["org/model-a"])
        #expect(filtered.excluded == ["org/model-b", "org/new"])
    }

    @Test("release report preserves NAX and leaves MLX in its default mode")
    func releaseReport() {
        let decision = decide(Self.context(models: ["org/model-b"]))
        #expect(decision.mode == .report)
        #expect(decision.preservesNAX)
        #expect(!decision.appliesMLXSealedMode)
        #expect(decision.modelPolicies == ["org/model-b": .report])
        #expect(SealedMetalPipelines.filterModelsForServing(
            ["org/model-b"], id: { $0 }, decision: decision).permitted == ["org/model-b"])
    }

    @Test("NAX generations require clean-cache replay and non-NAX generations enforce directly")
    func replayGate() {
        for architecture in ["applegpu_g17g", "applegpu_g17s", "applegpu_g17d", "applegpu_g18g", "applegpu_g18p"] {
            #expect(SealedMetalPipelines.isNAXArchitecture(architecture))
        }
        for architecture in ["applegpu_g13g", "applegpu_g16s", "applegpu_g17p", "applegpu_g17", "air64_v27", nil] {
            #expect(!SealedMetalPipelines.isNAXArchitecture(architecture))
        }
        let unqualified = Self.manifest(enforce: [
            ("applegpu_g17s", 27, ["org/model-a"], nil),
            ("applegpu_g17s", 27, ["org/model-b"], false),
            ("applegpu_g13g", 26, ["org/model-a"], nil),
        ])
        let blocked = decide(Self.context(models: ["org/model-a", "org/model-b"]), .success(unqualified))
        #expect(blocked.mode == .report)
        #expect(blocked.preservesNAX)
        #expect(!blocked.appliesMLXSealedMode)
        #expect(blocked.reason.contains("clean-cache NAX binary-archive replay"))
        #expect(decide(Self.context(architecture: "applegpu_g13g", macosMajor: 26), .success(unqualified)).mode == .enforce)
        #expect(decide(Self.context()).mode == .enforce)
    }

    @Test("a GPU or macOS with no archive gives the uncovered mode")
    func noArchiveReports() {
        #expect(decide(Self.context(architecture: "applegpu_g16s")).mode == .report)
        #expect(decide(Self.context(macosMajor: 26)).mode == .report)
        #expect(decide(Self.context(architecture: nil)).mode == .report)
        #expect(decide(Self.context(architecture: "applegpu_g16s")).archive == nil)
    }

    @Test("the manifest can make uncovered serving refuse to build code")
    func uncoveredEnforceIsHonored() {
        let manifest = Self.manifest(uncovered: .enforce)
        #expect(decide(Self.context(architecture: "applegpu_g16s"), .success(manifest)).mode == .enforce)
        #expect(decide(Self.context(architecture: "applegpu_g13g", macosMajor: 26,
                                    models: ["org/model-b"]), .success(manifest)).mode == .enforce)
        #expect(decide(Self.context(models: ["org/model-b"]), .success(manifest)).mode == .report)
    }

    @Test("a different or missing bound metallib is not covered")
    func metallibMismatchReports() {
        #expect(decide(Self.context(metallib: String(repeating: "f", count: 64))).mode == .report)
        #expect(decide(Self.context(metallib: nil)).mode == .report)
    }

    @Test("no model to check is not covered")
    func noModelsReports() {
        #expect(decide(Self.context(models: [])).mode == .report)
    }

    @Test("a missing or invalid manifest reports in release network serving")
    func missingManifestReports() {
        #expect(decide(Self.context(), nil).mode == .report)
        struct Bad: Error {}
        #expect(decide(Self.context(), .failure(Bad())).mode == .report)
    }

    @Test("the developer environment cannot change release network serving")
    func environmentIgnoredInRelease() {
        let env = [
            SealedMetalPipelines.modeEnvironmentKey: "off",
            SealedMetalPipelines.recordEnvironmentKey: "/tmp/x.json",
        ]
        let decision = decide(Self.context(), environment: env)
        #expect(decision.mode == .enforce)
        #expect(decision.recordTo == nil)
    }

    @Test("other runs are off unless the developer environment asks")
    func developerRuns() {
        #expect(decide(Self.context(release: false)).mode == .off)
        let enforce = decide(
            Self.context(release: false), environment: [SealedMetalPipelines.modeEnvironmentKey: "enforce"])
        #expect(enforce.mode == .enforce)
        #expect(enforce.archive?.architecture == "applegpu_g17s")
        let record = decide(
            Self.context(release: false),
            environment: [
                SealedMetalPipelines.modeEnvironmentKey: "enforce",
                SealedMetalPipelines.recordEnvironmentKey: "/tmp/x.json",
            ])
        // A recording runs in report mode, so it records the kernels that
        // enforce mode later selects.
        #expect(record.mode == .report)
        #expect(record.appliesMLXSealedMode)
        #expect(!record.preservesNAX)
        #expect(record.recordTo == "/tmp/x.json")
    }

    @Test("the manifest decoder refuses another schema and an off uncovered mode")
    func manifestValidation() throws {
        var json: [String: Any] = [
            "schema": "other/1", "mlx_metallib_sha256": Self.metallib,
            "kernel_pack": ["file": "k", "sha256": Self.metallib], "archives": [], "enforce": [],
            "uncovered": "report",
        ]
        #expect(throws: SealedMetalPipelines.SealedPipelinesError.self) {
            try SealedMetalPipelines.Manifest.decode(JSONSerialization.data(withJSONObject: json))
        }
        json["schema"] = SealedMetalPipelines.manifestSchema
        json["uncovered"] = "off"
        #expect(throws: SealedMetalPipelines.SealedPipelinesError.self) {
            try SealedMetalPipelines.Manifest.decode(JSONSerialization.data(withJSONObject: json))
        }
    }

    @Test("release network serving reads only the manifest whose SHA-256 the build pins")
    func pinnedManifest() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("sealed-pin-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let json: [String: Any] = [
            "schema": SealedMetalPipelines.manifestSchema, "mlx_metallib_sha256": Self.metallib,
            "kernel_pack": ["file": "k", "sha256": Self.metallib], "archives": [], "enforce": [],
            "uncovered": "report",
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let url = directory.appendingPathComponent(SealedMetalPipelines.manifestName)
        let pin = sha256Hex(data)

        // No file: the bundle is not the one the lane built.
        #expect(throws: SealedMetalPipelines.SealedPipelinesError.file(SealedMetalPipelines.manifestName)) {
            try SealedMetalPipelines.loadPinnedManifest(directory: directory, pinnedSHA256: pin)
        }
        try data.write(to: url)
        let loaded = try SealedMetalPipelines.loadPinnedManifest(directory: directory, pinnedSHA256: pin)
        #expect((try? loaded.get())?.uncovered == .report)
        // One changed byte stops the start.
        var changed = data
        changed[changed.startIndex] ^= 0x01
        try changed.write(to: url)
        #expect(throws: SealedMetalPipelines.SealedPipelinesError.digest(file: SealedMetalPipelines.manifestName)) {
            try SealedMetalPipelines.loadPinnedManifest(directory: directory, pinnedSHA256: pin)
        }
        // No pin (a build outside the release lane): no archive, report.
        let unpinned = try SealedMetalPipelines.loadPinnedManifest(directory: directory, pinnedSHA256: "")
        let decision = decide(Self.context(), unpinned)
        #expect(decision.mode == .report)
        #expect(decision.archive == nil)
    }

    @Test("the source pins no manifest; only the release lane stamps one")
    func sourcePinIsEmpty() {
        #expect(SealedMetalPipelines.pinnedManifestSHA256.isEmpty)
    }

    private func withDirectory(_ run: (URL) throws -> Void) throws {
        let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("sealed-pipeline-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        try run(directory)
    }

    @Test("default staging uses the current user's caches independently of TMPDIR")
    func defaultStagingIgnoresTMPDIR() {
        let directory = SealedMetalArtifacts.defaultStagingDirectory(subsystem: "dev.darkbloom.test")
        let home = FileManager.default.homeDirectoryForCurrentUser
        #expect(directory.path == home.appendingPathComponent(
            "Library/Caches/dev.darkbloom.test/sealed-pipelines-stage").path)
        if let tmpdir = ProcessInfo.processInfo.environment["TMPDIR"], !tmpdir.isEmpty {
            #expect(directory.deletingLastPathComponent().path != URL(fileURLWithPath: tmpdir).path)
        }
    }

    @Test("a wrapped snapshot is unlinked before readback and starts at offset zero")
    func privateSnapshot() throws {
        try withDirectory { directory in
            let source = directory.appendingPathComponent("archive")
            let staging = directory.appendingPathComponent("stage")
            let payload = Data(repeating: 0x5a, count: (1 << 20) + 13)
            let data = SealedMetalPipelines.archiveMagic + payload
            try data.write(to: source)
            let snapshot = try SealedMetalPipelines.makeSealedSnapshot(
                sourceURL: source, expectedSHA256: sha256Hex(data), magic: SealedMetalPipelines.archiveMagic,
                stagingDirectory: staging,
                beforeReadbackVerification: { fd in
                    var info = stat()
                    #expect(fstat(fd, &info) == 0)
                    #expect(info.st_nlink == 0)
                    #expect(info.st_mode & 0o777 == 0o400)
                })
            #expect(lseek(snapshot.fileDescriptor, 0, SEEK_CUR) == 0)
            #expect(try FileHandle(fileDescriptor: snapshot.fileDescriptor, closeOnDealloc: false).readToEnd() == payload)
            var info = stat()
            #expect(lstat(staging.path, &info) == 0)
            #expect(info.st_mode & 0o777 == 0o700)
            #expect(info.st_uid == geteuid())
            #expect(try FileManager.default.contentsOfDirectory(atPath: staging.path).isEmpty)
        }
    }

    @Test("source and staging symlinks and a public staging directory are refused")
    func unsafePaths() throws {
        try withDirectory { directory in
            let source = directory.appendingPathComponent("archive")
            let data = Data("library".utf8)
            try data.write(to: source)
            let publicDirectory = directory.appendingPathComponent("public")
            try FileManager.default.createDirectory(at: publicDirectory, withIntermediateDirectories: false)
            try #require(chmod(publicDirectory.path, 0o755) == 0)
            let symlink = directory.appendingPathComponent("symlink")
            try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: publicDirectory)
            for staging in [publicDirectory, symlink, symlink.appendingPathComponent("child")] {
                #expect(throws: SealedMetalPipelines.SealedPipelinesError.file(staging.path)) {
                    try SealedMetalPipelines.makeSealedSnapshot(
                        sourceURL: source, expectedSHA256: sha256Hex(data), magic: nil, stagingDirectory: staging)
                }
            }
            let linkedSource = directory.appendingPathComponent("linked-source")
            try FileManager.default.createSymbolicLink(at: linkedSource, withDestinationURL: source)
            #expect(throws: SealedMetalPipelines.SealedPipelinesError.file("linked-source")) {
                try SealedMetalPipelines.makeSealedSnapshot(
                    sourceURL: linkedSource, expectedSHA256: sha256Hex(data), magic: nil,
                    stagingDirectory: directory.appendingPathComponent("safe"))
            }
        }
    }

    @Test("same-length tampering and truncation fail readback")
    func readbackTampering() throws {
        try withDirectory { directory in
            let source = directory.appendingPathComponent("archive")
            let data = Data("library".utf8)
            try data.write(to: source)
            for truncate in [false, true] {
                #expect(throws: SealedMetalPipelines.SealedPipelinesError.digest(file: "archive")) {
                    try SealedMetalPipelines.makeSealedSnapshot(
                        sourceURL: source, expectedSHA256: sha256Hex(data), magic: nil,
                        stagingDirectory: directory.appendingPathComponent("stage"),
                        beforeReadbackVerification: { fd in
                            if truncate {
                                #expect(ftruncate(fd, 1) == 0)
                            } else {
                                var byte: UInt8 = 0
                                #expect(pwrite(fd, &byte, 1, 0) == 1)
                            }
                        })
                }
            }
        }
    }

    @Test("paged library and source are checked even without a selected archive")
    func pagedAttention() throws {
        try withDirectory { root in
            let directory = root.appendingPathComponent(SealedMetalPipelines.bundleDirectoryName)
            let sourceBundle = root.appendingPathComponent(PackagedRuntimeSmoke.mlxLMCommonBundleName)
            for path in [directory, sourceBundle] {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            }
            let pagedSource = sourceBundle.appendingPathComponent("pagedattention.metal")
            let pagedLibrary = directory.appendingPathComponent("pagedattention.sealedmetallib")
            let archive = directory.appendingPathComponent("other-gpu.sealedarchive")
            let source = Data("kernel source".utf8)
            let payload = Data("MTLB paged library".utf8)
            let wrapped = SealedMetalPipelines.archiveMagic + payload
            let archiveBytes = SealedMetalPipelines.archiveMagic + Data("archive".utf8)
            try source.write(to: pagedSource)
            try wrapped.write(to: pagedLibrary)
            try archiveBytes.write(to: archive)
            try source.write(to: directory.appendingPathComponent("pack"))
            let manifest = try SealedMetalPipelines.Manifest.decode(JSONSerialization.data(withJSONObject: [
                "schema": SealedMetalPipelines.manifestSchema, "mlx_metallib_sha256": Self.metallib,
                "kernel_pack": ["file": "pack", "sha256": sha256Hex(source)],
                "archives": [["architecture": "applegpu_g13g", "macos_major": 26,
                              "file": archive.lastPathComponent, "sha256": sha256Hex(archiveBytes)]],
                "enforce": [], "uncovered": "report",
                "paged_attention": ["file": pagedLibrary.lastPathComponent, "sha256": sha256Hex(wrapped),
                                    "source_sha256": sha256Hex(source)],
            ]))
            let decision = decide(Self.context(), .success(manifest))
            #expect(decision.mode == .report)
            #expect(decision.pagedAttention?.sourceSha256 == sha256Hex(source))
            let staging = root.appendingPathComponent("stage")
            func stage() throws -> RuntimeMetallibSnapshot {
                try #require(SealedMetalPipelines.stage(
                    manifest: manifest, archive: decision.archive, directory: directory,
                    stagingDirectory: staging).pagedAttention)
            }
            let snapshot = try stage()
            #expect(try Data(contentsOf: URL(fileURLWithPath: snapshot.loaderPath)) == payload)
            for file in [archive, pagedLibrary, pagedSource] {
                let original = try Data(contentsOf: file)
                try Data("changed".utf8).write(to: file)
                #expect(throws: SealedMetalPipelines.SealedPipelinesError.digest(file: file.lastPathComponent)) {
                    try stage()
                }
                try original.write(to: file)
            }
        }
    }

    @Test("the shipped coverage file names only built targets and recorded models")
    func shippedCoverageIsConsistent() throws {
        // Fixed reading of provider-swift/sealed-pipelines/coverage.json, the
        // input of scripts/build-sealed-pipelines.py.
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let directory = root.appendingPathComponent("sealed-pipelines")
        let coverage = try JSONSerialization.jsonObject(
            with: Data(contentsOf: directory.appendingPathComponent("coverage.json"))) as! [String: Any]
        #expect(coverage["schema"] as? String == "darkbloom-sealed-coverage/1")
        #expect(["report", "enforce"].contains(coverage["uncovered"] as? String))
        var built = Set<String>()
        for target in coverage["targets"] as! [[String: Any]] {
            for architecture in target["architectures"] as! [String] {
                built.insert("\(architecture)/\(target["macos_major"] as! Int)")
            }
        }
        var recorded = Set<String>()
        for entry in coverage["recordings"] as! [[String: Any]] {
            let path = directory.appendingPathComponent(entry["file"] as! String)
            let recording = try JSONSerialization.jsonObject(with: Data(contentsOf: path)) as! [String: Any]
            #expect(recording["schema"] as? String == "mlx-metal-pipelines/1")
            recorded.insert(entry["model"] as! String)
        }
        for entry in coverage["enforce"] as! [[String: Any]] {
            #expect(built.contains("\(entry["architecture"] as! String)/\(entry["macos_major"] as! Int)"))
            for model in entry["models"] as! [String] {
                #expect(recorded.contains(model), "enforce names \(model) with no recording")
            }
            #expect((entry["evidence"] as? String)?.isEmpty == false)
        }
    }
}
