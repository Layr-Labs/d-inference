import ArgumentParser
import Foundation
import ProviderCore
import Testing
@testable import darkbloom

@Suite("Autopilot downloaded network inventory")
struct AutopilotInventoryTests {
    private func local(_ id: String, size: Double = 2, type: String = "gemma4") -> ModelInfo {
        ModelInfo(id: id, modelType: type, parameters: nil, quantization: "4bit",
            sizeBytes: 2_000_000_000, estimatedMemoryGb: size)
    }

    private func catalog(_ id: String, active: Bool = true,
                         capabilities: [ProviderRuntimeCapability]? = nil) -> CatalogModel {
        CatalogModel(id: id, s3Name: id, displayName: id, sizeGb: 2,
            active: active, weightHash: "verified-build", requiredProviderCapabilities: capabilities)
    }

    @Test func inventoryIsIntersectionNotAPickerOrCatalogDownload() async throws {
        let result = try await Start.verifiedAutopilotInventory(
            local: [local("z"), local("a"), local("a"), local("local-only"), local("retired"),
                    local("too-large", size: 100), local("unsupported", type: "unknown"), local("protected")],
            catalog: [catalog("a"), catalog("z"), catalog("catalog-only"), catalog("retired", active: false),
                      catalog("too-large"), catalog("unsupported"), catalog("protected", capabilities: [.mlxNAX])],
            memoryGb: 64, runtimeCapabilities: [], verify: { model in
                #expect(["a", "z"].contains(model.id))
            })
        #expect(result == ["a", "z"])
    }

    @Test func progressIdentifiesTheModelBeforeVerificationWaitsOrFails() async throws {
        var events: [String] = []
        let result = try await Start.verifiedAutopilotInventory(
            local: [local("z"), local("a"), local("local-only")],
            catalog: [catalog("a"), catalog("z")], memoryGb: 64, runtimeCapabilities: [],
            verifying: { events.append("checking \($0)") },
            verify: { model in
                events.append("verify \(model.id)")
                if model.id == "a" { throw CocoaError(.fileReadNoPermission) }
            }, excluded: { id, _ in events.append("excluded \(id)") })
        #expect(result == ["z"])
        #expect(events == ["checking a", "verify a", "excluded a", "checking z", "verify z"])
    }

    @Test func unverifiedDownloadedBuildsAreExcludedWithoutDownloading() async throws {
        var excluded: [String] = []
        let result = try await Start.verifiedAutopilotInventory(
            local: [local("good"), local("bad")], catalog: [catalog("good"), catalog("bad")],
            memoryGb: 64, runtimeCapabilities: [], verify: { model in
                if model.id == "bad" { throw CocoaError(.fileReadCorruptFile) }
            }, excluded: { id, _ in excluded.append(id) })
        #expect(result == ["good"])
        #expect(excluded == ["bad"])
    }

    @Test func savedConsentDoesNotExpandUntilExplicitInventoryRefresh() async throws {
        let models = [local("previous"), local("newly-downloaded")]
        let entries = [catalog("previous"), catalog("newly-downloaded")]
        let saved = try await Start.verifiedAutopilotInventory(local: models, catalog: entries,
            memoryGb: 64, runtimeCapabilities: [], approved: ["previous"], verify: { _ in })
        let refreshed = try await Start.verifiedAutopilotInventory(local: models, catalog: entries,
            memoryGb: 64, runtimeCapabilities: [], verify: { _ in })
        #expect(saved == ["previous"])
        #expect(refreshed == ["newly-downloaded", "previous"])
    }

    /// An enrolled model that is on disk and eligible but whose write lease another process holds now (an
    /// Autopilot download in progress) doesn't stop the start: the others are served, the recorded inventory is
    /// saved unchanged, and the model is named.
    @Test func anEnrolledModelThatCannotBeVerifiedNowKeepsTheStartAndTheRecordedInventory() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("provider.toml")
        var config = ProviderConfig(provider: ProviderSettings(name: "held-lease"))
        config.backend.modelAutopilot = .init(enabled: true, consentRecorded: true,
            paused: true, selectedModels: ["a", "b"], revision: "recorded")
        try ConfigManager.save(config, to: path)
        var kept: [String] = []
        let inventory = try await Start.verifiedAutopilotInventory(local: [local("a"), local("b")],
            catalog: [catalog("a"), catalog("b")], memoryGb: 64, runtimeCapabilities: [], approved: ["a", "b"],
            verify: { entry in
                if entry.id == "b" { throw SelectedModelBusy(modelID: "b", underlying: .downloadFailed("b is being downloaded, updated or verified by another process; retry verification after it finishes")) }
            }, keptUnverified: { kept.append($0) })
        #expect(inventory == ["a", "b"])
        #expect(kept == ["b"])
        var stops = 0, installs = 0
        try await Start.completeDaemonReplacement(autopilot: true, models: inventory, configPath: path.path,
            stop: { stops += 1 }, install: { installs += 1 })
        #expect(stops == 1 && installs == 1)
        #expect(try ConfigManager.load(from: path).backend.modelAutopilot.selectedModels == ["a", "b"])
    }

    /// When no enrolled model verifies, even if each is only held, the start still refuses.
    @Test func everyEnrolledModelUnverifiableStillRefuses() async {
        var kept: [String] = []
        await #expect(throws: (any Error).self) {
            try await Start.verifiedAutopilotInventory(local: [local("a"), local("b")],
                catalog: [catalog("a"), catalog("b")], memoryGb: 64, runtimeCapabilities: [], approved: ["a", "b"],
                verify: { throw SelectedModelBusy(modelID: $0.id, underlying: .downloadFailed("\($0.id) is being downloaded, updated or verified by another process; retry verification after it finishes")) },
                keptUnverified: { kept.append($0) })
        }
        #expect(kept.isEmpty)
    }

    /// Only a held write lease keeps a model: a build that fails its check (corrupt, unreadable, or not the
    /// catalog's build) refuses the start as before.
    @Test(arguments: ["corrupt", "unreadable", "mismatch", "not-current"])
    func anEnrolledBuildThatFailsItsCheckStillRefuses(failure: String) async {
        var kept: [String] = []
        await #expect(throws: (any Error).self) {
            try await Start.verifiedAutopilotInventory(local: [local("a"), local("b")],
                catalog: [catalog("a"), catalog("b")], memoryGb: 64, runtimeCapabilities: [], approved: ["a", "b"],
                verify: { entry in
                    guard entry.id == "b" else { return }
                    switch failure {
                    case "corrupt": throw CocoaError(.fileReadCorruptFile)
                    case "unreadable": throw CocoaError(.fileReadNoPermission)
                    case "not-current": throw ModelCatalogError.downloadFailed("Selected revision is not current: b")
                    default: throw ModelCatalogError.downloadFailed("Selected build verification failed: b")
                    }
                }, keptUnverified: { kept.append($0) })
        }
        #expect(kept.isEmpty)
    }

    @Test(arguments: ["transient-verification", "revision-not-current", "missing-local", "removed-catalog", "ineligible"])
    func ordinaryStartCannotPersistPartialRecordedInventory(failure: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("provider.toml")
        var config = ProviderConfig(provider: ProviderSettings(name: "fixed-inventory"))
        config.backend.modelAutopilot = .init(enabled: true, consentRecorded: true,
            paused: true, selectedModels: ["a", "b"], revision: "recorded")
        try ConfigManager.save(config, to: path)
        let before = try Data(contentsOf: path)
        let models = failure == "missing-local" ? [local("a")] : [local("a"), local("b")]
        let entries = failure == "removed-catalog" ? [catalog("a")]
            : [catalog("a"), catalog("b", capabilities: failure == "ineligible" ? [.mlxNAX] : nil)]
        await #expect(throws: (any Error).self) {
            let inventory = try await Start.verifiedAutopilotInventory(local: models, catalog: entries,
                memoryGb: 64, runtimeCapabilities: [], approved: ["a", "b"], verify: { entry in
                    guard entry.id == "b" else { return }
                    if failure == "transient-verification" { throw URLError(.timedOut) }
                    if failure == "revision-not-current" {
                        throw ModelCatalogError.downloadFailed("Selected revision is not current: b")
                    }
                })
            try await Start.completeDaemonReplacement(autopilot: true, models: inventory,
                configPath: path.path, stop: { Issue.record("Partial validation must not stop the daemon") },
                install: { Issue.record("Partial validation must not install a replacement") })
        }
        #expect(try Data(contentsOf: path) == before)
        #expect(try ConfigManager.load(from: path).backend.modelAutopilot.selectedModels == ["a", "b"])
    }

    @Test func emptyOrFailedInventoryRefusesBeforeEnrollment() async {
        await #expect(throws: (any Error).self) {
            try await Start.verifiedAutopilotInventory(local: [], catalog: [catalog("remote-only")],
                memoryGb: 64, runtimeCapabilities: [], verify: { _ in
                    Issue.record("A catalog-only model must not be verified or downloaded")
                })
        }
        await #expect(throws: (any Error).self) {
            try await Start.verifiedAutopilotInventory(local: [local("bad")], catalog: [catalog("bad")],
                memoryGb: 64, runtimeCapabilities: [], verify: { _ in throw CocoaError(.fileReadCorruptFile) })
        }
    }

    @Test func cancellationCannotBecomePartialEnrollment() async {
        await #expect(throws: CancellationError.self) {
            try await Start.verifiedAutopilotInventory(local: [local("a"), local("b")],
                catalog: [catalog("a"), catalog("b")], memoryGb: 64, runtimeCapabilities: [],
                verify: { if $0.id == "b" { throw CancellationError() } })
        }
    }

    @Test func cancellationDuringSuccessfulFinalVerificationCannotEnroll() async {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let gate = InventoryVerificationGate()
        let task = Task {
            try await Start.verifiedAutopilotInventory(local: [local("a")], catalog: [catalog("a")],
                memoryGb: 64, runtimeCapabilities: [], verify: { _ in
                    await gate.wait(signal: signal)
                })
        }
        for await _ in started { break }
        task.cancel()
        await gate.release()
        await #expect(throws: CancellationError.self) { try await task.value }
        signal.finish()
    }

    // MARK: - Refusal details, portable contract
    //
    // These use only `Start.verifiedAutopilotInventory`'s existing signature and the refusal's text, without its
    // wording, so they also apply to another patch for the same report. They fail on the base, whose refusal names
    // no model and reads the same for every cause.

    /// The refusal's text when the enrolled set does not verify; nil when it verified.
    private func refusalText(local: [ModelInfo], catalog: [CatalogModel], approved: Set<String>,
                             verify: (CatalogModel) async throws -> Void) async -> String? {
        do {
            _ = try await Start.verifiedAutopilotInventory(local: local, catalog: catalog, memoryGb: 64,
                runtimeCapabilities: [], approved: approved, verify: verify)
            return nil
        } catch {
            return "\(error)"
        }
    }

    /// A mixed enrolled set: every enrolled model that did not verify is named.
    @Test func mixedEnrolledSetRefusalNamesEveryModelThatDidNotVerify() async throws {
        let text = try #require(await refusalText(
            local: [local("alpha-ok"), local("charlie-retired"), local("delta-inactive"), local("echo-ineligible"),
                    local("foxtrot-corrupt"), local("golf-timeout")],
            catalog: [catalog("alpha-ok"), catalog("delta-inactive", active: false),
                      catalog("echo-ineligible", capabilities: [.mlxNAX]), catalog("foxtrot-corrupt"),
                      catalog("golf-timeout")],
            approved: ["alpha-ok", "bravo-missing", "charlie-retired", "delta-inactive", "echo-ineligible",
                       "foxtrot-corrupt", "golf-timeout"],
            verify: { entry in
                if entry.id == "foxtrot-corrupt" { throw CocoaError(.fileReadCorruptFile) }
                if entry.id == "golf-timeout" { throw URLError(.timedOut) }
            }))
        for id in ["bravo-missing", "charlie-retired", "delta-inactive", "echo-ineligible", "foxtrot-corrupt",
                   "golf-timeout"] {
            #expect(text.contains(id), "the refusal does not name \(id)")
        }
        // The explicit refresh path stays the suggested way out.
        #expect(text.contains("autopilot models"))
    }

    /// A withdrawn entry, a transient check failure and a build that failed its check read differently.
    @Test func withdrawnTransientAndFailedChecksReadDifferently() async throws {
        func text(_ failure: String) async throws -> String {
            let entries = failure == "withdrawn" ? [catalog("a")] : [catalog("a"), catalog("b")]
            return try #require(await refusalText(local: [local("a"), local("b")], catalog: entries,
                approved: ["a", "b"], verify: { entry in
                    guard entry.id == "b" else { return }
                    if failure == "transient" { throw URLError(.timedOut) }
                    if failure == "failed" { throw CocoaError(.fileReadCorruptFile) }
                }))
        }
        let withdrawn = try await text("withdrawn"), transient = try await text("transient")
        let failed = try await text("failed")
        #expect(withdrawn != transient)
        #expect(withdrawn != failed)
        #expect(transient != failed)
    }

    /// The refusal carries no error's own text: no path, file name, URL or server body.
    @Test func refusalCarriesNoPathURLOrErrorText() async throws {
        let path = "/Users/someone/.darkbloom/models/b/model-00001.safetensors"
        let url = "https://manifests.example.invalid/b?signature=abc123"
        let text = try #require(await refusalText(
            local: [local("alpha-ok"), local("bravo-unreadable"), local("charlie-timeout"), local("delta-unavailable")],
            catalog: [catalog("alpha-ok"), catalog("bravo-unreadable"), catalog("charlie-timeout"),
                      catalog("delta-unavailable")],
            approved: ["alpha-ok", "bravo-unreadable", "charlie-timeout", "delta-unavailable"],
            verify: { entry in
                switch entry.id {
                case "bravo-unreadable": throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: path])
                case "charlie-timeout": throw URLError(.timedOut, userInfo: [NSURLErrorFailingURLStringErrorKey: url])
                case "delta-unavailable": throw ModelCatalogError.http(503, "upstream body text")
                default: return
                }
            }))
        for leak in [path, "model-00001", "/Users/", "example.invalid", "signature", "upstream body text"] {
            #expect(!text.contains(leak), "the refusal leaks \(leak)")
        }
        for id in ["bravo-unreadable", "charlie-timeout", "delta-unavailable"] { #expect(text.contains(id)) }
    }

    /// Enrolled entries that are not printable model IDs (a path, a URL, control characters) are never echoed.
    @Test func unexpectedEnrolledEntriesAreNotEchoed() async throws {
        let unexpected = ["/Users/someone/models/local-build", "~/models/x", "../escape", "has space", "bell\u{7}id",
                          "https://example.invalid/model", String(repeating: "x", count: 200)]
        let text = try #require(await refusalText(local: [local("a")], catalog: [catalog("a")],
            approved: Set(unexpected + ["a", "hotel-gone"]), verify: { _ in }))
        for id in unexpected { #expect(!text.contains(id), "the refusal echoes \(id.debugDescription)") }
        #expect(text.contains("hotel-gone"))
    }

    /// Any refusal, whatever the mix, leaves the recorded inventory and the running daemon alone.
    @Test func mixedRefusalLeavesTheRecordedInventoryAndDaemonUnchanged() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("provider.toml")
        let recorded = ["a", "gone", "held", "slow", "/Users/someone/models/local-build"]
        var config = ProviderConfig(provider: ProviderSettings(name: "mixed-inventory"))
        config.backend.modelAutopilot = .init(enabled: true, consentRecorded: true,
            paused: true, selectedModels: recorded, revision: "recorded")
        try ConfigManager.save(config, to: path)
        let before = try Data(contentsOf: path)
        let recordedSelection = try ConfigManager.load(from: path).backend.modelAutopilot.selectedModels
        await #expect(throws: (any Error).self) {
            let inventory = try await Start.verifiedAutopilotInventory(local: [local("a"), local("held"), local("slow")],
                catalog: [catalog("a"), catalog("held"), catalog("slow")], memoryGb: 64, runtimeCapabilities: [],
                approved: Set(recorded), verify: { entry in
                    if entry.id == "held" {
                        throw SelectedModelBusy(modelID: "held", underlying: .downloadFailed("held is being downloaded, updated or verified by another process; retry verification after it finishes"))
                    }
                    if entry.id == "slow" { throw URLError(.timedOut) }
                })
            try await Start.completeDaemonReplacement(autopilot: true, models: inventory, configPath: path.path,
                stop: { Issue.record("A refused start must not stop the daemon") },
                install: { Issue.record("A refused start must not install a replacement") })
        }
        #expect(try Data(contentsOf: path) == before)
        #expect(try ConfigManager.load(from: path).backend.modelAutopilot.selectedModels == recordedSelection)
    }

    // MARK: - Refusal details, this patch's categories and wording

    @Test func refusalNamesEachModelWithItsCategory() async throws {
        let text = try #require(await refusalText(
            local: [local("valid"), local("withdrawn"), local("inactive"), local("ineligible"), local("corrupt"),
                    local("transient"), local("outdated"), local("manifest-gone"), local("held")],
            catalog: [catalog("valid"), catalog("not-downloaded"), catalog("inactive", active: false),
                      catalog("ineligible", capabilities: [.mlxNAX]), catalog("corrupt"), catalog("transient"),
                      catalog("outdated"), catalog("manifest-gone"), catalog("held")],
            approved: ["valid", "not-downloaded", "withdrawn", "inactive", "ineligible", "corrupt", "transient",
                       "outdated", "manifest-gone", "held"],
            verify: { entry in
                switch entry.id {
                case "corrupt": throw CocoaError(.fileReadCorruptFile)
                case "transient": throw URLError(.timedOut)
                case "outdated":
                    throw ModelCatalogError.downloadFailed("Selected revision is not current: outdated; run darkbloom models download outdated")
                case "manifest-gone": throw ModelCatalogError.http(404, "not found")
                case "held":
                    throw SelectedModelBusy(modelID: "held", underlying: .downloadFailed("held is being downloaded, updated or verified by another process; retry verification after it finishes"))
                default: return
                }
            }))
        #expect(text.hasPrefix("Could not validate every enrolled model: "))
        #expect(text.contains("not-downloaded (not downloaded on this Mac)"))
        #expect(text.contains("withdrawn (not offered by the network catalog now)"))
        #expect(text.contains("inactive (not offered by the network catalog now)"))
        #expect(text.contains("manifest-gone (not offered by the network catalog now)"))
        #expect(text.contains("ineligible (not runnable on this Mac)"))
        #expect(text.contains("corrupt (the downloaded build failed verification)"))
        #expect(text.contains("transient (could not be checked now; retry)"))
        #expect(text.contains("outdated (an older build; download the current one)"))
        #expect(text.contains("held (being downloaded or updated by another process)"))
        #expect(!text.contains("valid ("))
        #expect(text.contains("The recorded Autopilot inventory is unchanged"))
    }

    /// Precedence: an enrolled ID with no local build reads "not offered" when the catalog lacks it too, since
    /// downloading cannot fix it; with a catalog entry it reads "not downloaded".
    @Test func anEnrolledIDAbsentFromDiskAndCatalogReadsNotOffered() async throws {
        let text = try #require(await refusalText(local: [local("a")], catalog: [catalog("a"), catalog("listed")],
            approved: ["a", "gone-both", "listed"], verify: { _ in }))
        #expect(text.contains("gone-both (not offered by the network catalog now)"))
        #expect(text.contains("listed (not downloaded on this Mac)"))
    }

    @Test(arguments: zip([404, 410, 429, 500, 503], [true, true, false, false, false]))
    func manifestStatusTellsWithdrawnFromTransient(status: Int, withdrawn: Bool) {
        let refusal = AutopilotInventoryRefusal(verificationError: ModelCatalogError.http(status, "body"))
        #expect(refusal == (withdrawn ? .withdrawn : .checkUnavailable))
    }

    @Test func verificationErrorsMapToClosedCategories() {
        let cases: [(any Error, AutopilotInventoryRefusal)] = [
            (ModelCatalogError.unreachable("offline"), .checkUnavailable),
            (ModelCatalogError.decodeFailed("bad body"), .checkUnavailable),
            (URLError(.notConnectedToInternet), .checkUnavailable),
            (ModelCatalogError.modelNotInCatalog("a"), .withdrawn),
            (ModelCatalogError.ineligible("too large"), .notRunnableHere),
            (ModelCatalogError.downloadFailed("Selected model is missing: a"), .notOnDisk),
            (ModelCatalogError.downloadFailed("Selected revision is not current: a; run x"), .notCurrent),
            (ModelCatalogError.downloadFailed("Selected build verification failed: a; run x"), .failedCheck),
            (ModelCatalogError.downloadFailed("Selected build has no matching verified weight hash: a"), .failedCheck),
            (CocoaError(.fileReadNoPermission), .failedCheck),
            (SelectedModelBusy(modelID: "a", underlying: .downloadFailed("busy")), .busy),
        ]
        for (error, expected) in cases {
            #expect(AutopilotInventoryRefusal(verificationError: error) == expected, "\(type(of: error))")
        }
    }

    @Test func unexpectedEntriesAreCountedAndLongListsCapped() {
        let unsafe = ["/Users/someone/models/x", "~/x", "../x", "has space", "https://example.invalid/x"]
        let named = (1...15).map { String(format: "model-%02d", $0) }
        let text = AutopilotInventoryRefusal.details((unsafe + named).map { (id: $0, refusal: .notOnDisk) })
        for id in unsafe { #expect(!text.contains(id)) }
        #expect(text.contains("model-01 (not downloaded on this Mac)"))
        #expect(text.contains("model-12 (not downloaded on this Mac)"))
        #expect(!text.contains("model-13"))
        #expect(text.contains("3 more"))
        #expect(text.contains("5 enrolled entries that are not a model ID (not shown)"))
        #expect(AutopilotInventoryRefusal.displayID("mlx-community/gemma-4-26B-A4B-it-qat-4bit")
            == "mlx-community/gemma-4-26B-A4B-it-qat-4bit")
        #expect(AutopilotInventoryRefusal.displayID("/Users/someone/x") == "an enrolled entry that is not a model ID (not shown)")
    }

    /// Display is an allow pattern: catalog-style IDs only, everything else counted, never echoed.
    @Test(arguments: allowPatternRows)
    func displayIsAnAllowPattern(id: String, shown: Bool) {
        #expect(AutopilotInventoryRefusal.isSafeToShow(id) == shown, "\(id.debugDescription)")
    }

    /// An unreadable catalog checks nothing: the start refuses as transient, never as a withdrawal.
    @Test func unreadableCatalogRefusesAsTransient() {
        let message = Start.autopilotCatalogUnavailableRefusal().message
        #expect(message.contains("could not be read now"))
        #expect(message.contains("The recorded Autopilot inventory is unchanged"))
        #expect(message.contains("autopilot models"))
        #expect(!message.contains("not offered"))
    }

    /// A catalog read that throws refuses before any model is checked and names the failure's class only: an
    /// enrolled inventory is left unchanged; a first `--autopilot` start (nothing enrolled yet) enrolls nothing.
    @Test func catalogFetchFailureRefusesWithItsClassOnly() async throws {
        let first = try await refusalForFailingCatalog(enrolled: false)
        #expect(first.contains("Could not list the downloaded models for Autopilot"))
        #expect(first.contains("could not be read now (HTTP 503)"))
        #expect(first.contains("Nothing was enrolled or changed"))
        #expect(!first.contains("recorded Autopilot inventory"))
        let enrolled = try await refusalForFailingCatalog(enrolled: true)
        #expect(enrolled.contains("Could not check the enrolled Autopilot models"))
        #expect(enrolled.contains("could not be read now (HTTP 503)"))
        #expect(enrolled.contains("The recorded Autopilot inventory is unchanged"))
        for text in [first, enrolled] {
            #expect(!text.contains("upstream body text"))
            #expect(!text.contains("example.invalid"))
            #expect(!text.contains("not offered"))
        }
    }

    /// Drives `downloadedAutopilotInventory` with a catalog fetch that throws; returns the refusal's message.
    private func refusalForFailingCatalog(enrolled: Bool) async throws -> String {
        var config = ProviderConfig(provider: ProviderSettings(name: "autopilot-catalog-failure"))
        if enrolled {
            config.backend.modelAutopilot = ModelAutopilotSettings(enabled: true, consentRecorded: true,
                selectedModels: ["acme/enrolled"], revision: "r")
        }
        let snapshot = RuntimeSnapshot(
            configPath: FileManager.default.temporaryDirectory.appendingPathComponent("absent-\(UUID().uuidString).toml"),
            configFileExists: false, config: config, hardware: nil, hardwareError: nil, models: [])
        let start = try Start.parse([])
        do {
            _ = try await start.downloadedAutopilotInventory(snapshot: snapshot,
                coordinatorURL: "https://example.invalid", runtimeCapabilities: [],
                fetchCatalog: { throw ModelCatalogError.http(503, "upstream body text") })
        } catch {
            return (error as? ValidationError)?.message ?? String(describing: error)
        }
        Issue.record("a failing catalog read must refuse")
        return ""
    }
}

/// The allow-pattern rows (enrolled ID, shown), typed up front: as one untyped tuple literal in the test's
/// arguments, the compiler could not type-check them in reasonable time.
private let allowPatternRows: [(String, Bool)] = {
    let x64: String = String(repeating: "x", count: 64)
    let x65: String = String(repeating: "x", count: 65)
    let org128: String = "o/" + String(repeating: "x", count: 128)
    let org129: String = "o/" + String(repeating: "x", count: 129)
    let shown: [String] = [
        "gemma-4-26b-qat-4bit", "mlx-community/gemma-4-26B-A4B-it-qat-4bit", "EigenLabs/Qwen3.8-27B-4bit-mtp", "a",
        x64, org128,
    ]
    let counted: [String] = [
        x65, org129, "org/team/model", "a/b/c", "/abs/model", "model/", "-model", ".hidden", "a/.hidden", "a..b",
        "a/..", "~/model", "https://example.invalid/m", "has space", "tab\tid", "caf\u{e9}", "", "x:y", "C:x", "a@b",
        "x?y", "%2F", "a+b", "back\\slash",
    ]
    let shownRows: [(String, Bool)] = shown.map { id in (id, true) }
    let countedRows: [(String, Bool)] = counted.map { id in (id, false) }
    return shownRows + countedRows
}()

private actor InventoryVerificationGate {
    private var continuation: CheckedContinuation<Void, Never>?
    func wait(signal: AsyncStream<Void>.Continuation) async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            signal.yield(())
        }
    }
    func release() { continuation?.resume(); continuation = nil }
}
