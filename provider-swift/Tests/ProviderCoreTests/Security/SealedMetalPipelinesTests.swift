import Foundation
import Testing

@testable import ProviderCore

/// The sealed Metal pipeline policy (T-068). `decide` is pure, so each case
/// gives a manifest and a context and reads the mode. No case turns sealed
/// mode on in this process: MLX accepts it only before the first GPU kernel.
@Suite("Sealed Metal pipelines policy")
struct SealedMetalPipelinesTests {
    private static let metallib = String(repeating: "a", count: 64)

    private static func manifest(
        uncovered: SealedMetalPipelines.Mode = .report,
        enforce: [(String, Int, [String])] = [("applegpu_g17s", 27, ["org/model-a"])]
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
            "enforce": enforce.map { ["architecture": $0.0, "macos_major": $0.1, "models": $0.2] },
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

    @Test("a model that the coverage does not show gives the uncovered mode, with the archive")
    func uncoveredModelReports() {
        let decision = decide(Self.context(models: ["org/model-a", "org/model-b"]))
        #expect(decision.mode == .report)
        #expect(decision.archive != nil)
        #expect(decision.reason.contains("org/model-b"))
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
        #expect(decide(Self.context(models: ["org/model-b"]), .success(manifest)).mode == .enforce)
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
