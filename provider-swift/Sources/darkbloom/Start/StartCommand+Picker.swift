// Start interactive catalog picker: build picker entries from the catalog,
// budget/fit + rollout filtering, fallback selection, and the prompt flow.
import Foundation
import ArgumentParser
import ProviderCore
#if canImport(Darwin)
import Darwin
#endif

extension Start {
    // MARK: - Interactive Catalog Picker

    /// Entry shown in the interactive TUI model picker.
    ///
    /// `downloaded` is computed from an UNFILTERED on-disk check (not the
    /// available-memory-filtered scan) so a fully-downloaded model that exceeds
    /// available RAM still reads "downloaded (won't fit)" rather than "not
    /// downloaded". `resumable` flags a build whose foreground download was
    /// interrupted (staging on disk) so the picker can show "resuming".
    struct PickerEntry: Equatable {
        let id: String
        let catalogModel: CatalogModel
        let displayName: String
        let sizeGb: Double
        let minRamGb: Int?
        let downloaded: Bool
        var resumable: Bool = false
    }

    struct PickerCatalogRow {
        let model: CatalogModel
        let displayName: String
    }

    struct EligiblePickerCatalog {
        let models: [CatalogModel]
        let aliasDisplayByBuildID: [String: String]
        let hiddenBuildIDs: Set<String>
        let sourceHasAliases: Bool
    }

    /// Build picker entries from catalog rows and on-disk state. Pure (no IO) so
    /// the downloaded / won't-fit / resuming classification is unit-testable.
    ///
    /// - `downloadedIDs` MUST come from an UNFILTERED on-disk scan so a
    ///   present-but-too-big model still reads "downloaded".
    /// - `localMemoryByID` carries the on-disk estimated memory for sizing
    ///   downloaded rows (falls back to the catalog `size_gb` when absent).
    /// - `resumableIDs` are builds with interrupted-download staging on disk.
    /// - A not-yet-downloaded model whose declared `min_ram_gb` exceeds this box
    ///   is hidden; a downloaded one is always shown (with a won't-fit note in
    ///   the renderer).
    static func buildPickerEntries(
        rows: [PickerCatalogRow],
        downloadedIDs: Set<String>,
        localMemoryByID: [String: Double],
        resumableIDs: Set<String>,
        memoryGb: Double
    ) -> [PickerEntry] {
        var entries: [PickerEntry] = rows.compactMap { row in
            let model = row.model
            let isDownloaded = downloadedIDs.contains(model.id)
            if !isDownloaded, let minRam = model.minRamGb, Double(minRam) > memoryGb {
                return nil
            }
            let size = isDownloaded ? (localMemoryByID[model.id] ?? model.sizeGb) : model.sizeGb * 1.2 * 1e9 / Double(1 << 30)
            return PickerEntry(
                id: model.id,
                catalogModel: model,
                displayName: row.displayName,
                sizeGb: size,
                minRamGb: model.minRamGb,
                downloaded: isDownloaded,
                resumable: !isDownloaded && resumableIDs.contains(model.id)
            )
        }
        // Downloaded first, then larger first.
        entries.sort { a, b in
            if a.downloaded != b.downloaded { return a.downloaded }
            return a.sizeGb > b.sizeGb
        }
        return entries
    }

    /// Use the provider's cap, activation and minimum KV safeguards. Catalog
    /// estimates are conservative; the loader rechecks live memory before use.
    static func pickerLoadBudgetGiB(memoryGb: Double, modelIDs: [String]? = nil) -> Double {
        AutopilotBuildEligibility.loadBudgetGiB(memoryGb: memoryGb, modelIDs: modelIDs)
    }

    static func modelFitsBudget(sizeGb: Double, memoryGb: Double, modelIDs: [String]? = nil) -> Bool {
        AutopilotBuildEligibility.fitsLoadBudget(sizeGb: sizeGb, memoryGb: memoryGb, modelIDs: modelIDs)
    }

    enum PickerReserveMode {
        case selectedModels
        // Enrollment verifies a separate cached inventory after selection. Its
        // existing flat reserve must also govern the preceding picker.
        case autopilotInventory

        func modelIDs(for entries: [PickerEntry]) -> [String]? {
            switch self {
            case .selectedModels: return entries.map(\.id)
            case .autopilotInventory: return nil
            }
        }
    }

    /// Each model must meet its catalog `min_ram_gb` and fit under the
    /// complete selection's reserve. Summed weights need not fit: runtime
    /// admission may load the models in turns.
    static func pickerSelectionFitsBudget(
        _ entries: [PickerEntry], memoryGb: Double,
        reserveMode: PickerReserveMode = .selectedModels
    ) -> Bool {
        let modelIDs = reserveMode.modelIDs(for: entries)
        return entries.allSatisfy {
            entryMeetsMinRam($0, memoryGb: memoryGb)
                && modelFitsBudget(sizeGb: $0.sizeGb, memoryGb: memoryGb, modelIDs: modelIDs)
        }
    }

    static func entryMeetsMinRam(_ entry: PickerEntry, memoryGb: Double) -> Bool {
        guard let minRam = entry.minRamGb else { return true }
        return Double(minRam) <= memoryGb
    }

    /// Outcome of resolving a non-TTY fallback-picker input line.
    enum FallbackSelection: Equatable {
        case cancelled
        case selected([String])
        case rejected(String)
    }

    /// Resolve a fallback-picker input ("all" or comma-separated 1-based indices)
    /// into model IDs, rejecting any pick that can't fit in RAM — the non-TTY
    /// equivalent of the TUI refusing to toggle a won't-fit row. Pure + testable.
    /// Without this guard a scripted/piped `darkbloom start` could select a model
    /// that is on disk but too large for this box and always OOMs on load.
    static func resolveFallbackSelection(
        input rawInput: String,
        entries: [PickerEntry],
        memoryGb: Double,
        reserveMode: PickerReserveMode = .selectedModels
    ) -> FallbackSelection {
        let input = rawInput.trimmingCharacters(in: .whitespaces)
        guard !input.isEmpty else { return .cancelled }
        if input.lowercased() == "all" {
            // An individually impossible row must not pin the reserve for the
            // remaining selection. Recheck viable rows with their shared floor.
            let candidates = entries.filter {
                pickerSelectionFitsBudget([$0], memoryGb: memoryGb, reserveMode: reserveMode)
            }
            let modelIDs = reserveMode.modelIDs(for: candidates)
            let budget = pickerLoadBudgetGiB(memoryGb: memoryGb, modelIDs: modelIDs)
            let fitting = candidates.filter {
                modelFitsBudget(sizeGb: $0.sizeGb, memoryGb: memoryGb, modelIDs: modelIDs)
            }
            guard !fitting.isEmpty else {
                return .rejected(
                    "No model fits in \(Int(memoryGb)) GB RAM (need ≤ \(String(format: "%.1f", budget)) GB per model).")
            }
            return .selected(fitting.map(\.id))
        }

        var picked: [PickerEntry] = []
        for token in input.split(separator: ",") {
            let t = token.trimmingCharacters(in: .whitespaces)
            guard let n = Int(t) else {
                return .rejected("Invalid selection: '\(t)' is not a number.")
            }
            guard n >= 1, n <= entries.count else {
                return .rejected("Invalid selection: \(n) (must be 1-\(entries.count)).")
            }
            picked.append(entries[n - 1])
        }
        let modelIDs = reserveMode.modelIDs(for: picked)
        let budget = pickerLoadBudgetGiB(memoryGb: memoryGb, modelIDs: modelIDs)
        for entry in picked {
            guard entryMeetsMinRam(entry, memoryGb: memoryGb) else {
                return .rejected(
                    "\(entry.displayName) needs at least \(entry.minRamGb ?? 0) GB RAM; this Mac has "
                        + "\(Int(memoryGb)) GB. Choose a smaller model.")
            }
            guard modelFitsBudget(sizeGb: entry.sizeGb, memoryGb: memoryGb, modelIDs: modelIDs) else {
                return .rejected(
                    "\(entry.displayName) (\(String(format: "%.1f", entry.sizeGb)) GB) needs more memory than this Mac has "
                        + "(\(Int(memoryGb)) GB RAM, ~\(String(format: "%.1f", budget)) GB usable). Choose a smaller model.")
            }
        }
        return .selected(picked.map(\.id))
    }

    private static let gemmaPublicID = "gemma-4-26b"
    private static let gemmaQATID = "gemma-4-26b-qat-4bit"
    private static let gemmaRollbackID = "gemma-4-26b-8bit"

    /// Apply the shared runtime-requirements gate before resolving public aliases.
    /// The coordinator's `primary_build` is derived for the unfiltered catalog, so
    /// it must not select a protected build that this provider cannot run.
    static func evaluateEligiblePickerCatalog(
        models: [CatalogModel],
        aliases: [CatalogAlias],
        runtimeCapabilities: Set<ProviderRuntimeCapability>,
        hardware: HardwareInfo? = nil,
        includeLocalOnly: Bool = false
    ) -> EligiblePickerCatalog {
        let eligibleModels = models.filter {
            if includeLocalOnly {
                return ModelRuntimeRequirements.isLocalEligible(
                    modelID: $0.id,
                    catalogRequirements: $0.requiredProviderCapabilities,
                    hardware: hardware,
                    available: runtimeCapabilities)
            }
            return ModelRuntimeRequirements.isNetworkEligible(
                modelID: $0.id,
                catalogEntry: $0,
                available: runtimeCapabilities)
        }
        let eligibleConcreteIDs = Set(eligibleModels.map(\.id))
        var aliasDisplayByBuildID: [String: String] = [:]
        var hiddenBuildIDs = Set<String>()

        for alias in aliases {
            hiddenBuildIDs.insert(alias.desiredBuild)
            if let previous = alias.previousBuild {
                hiddenBuildIDs.insert(previous)
            }
            for retired in alias.retiredBuilds ?? [] {
                hiddenBuildIDs.insert(retired)
            }

            if eligibleConcreteIDs.contains(alias.desiredBuild) {
                aliasDisplayByBuildID[alias.desiredBuild] = alias.displayName
            } else if let previous = alias.previousBuild,
                eligibleConcreteIDs.contains(previous)
            {
                aliasDisplayByBuildID[previous] = alias.displayName
            }
        }

        return EligiblePickerCatalog(
            models: eligibleModels,
            aliasDisplayByBuildID: aliasDisplayByBuildID,
            hiddenBuildIDs: hiddenBuildIDs,
            sourceHasAliases: !aliases.isEmpty)
    }

    static func pickerCatalogRows(
        catalog: EligiblePickerCatalog,
        includeLocalOnly: Bool = false
    ) -> [PickerCatalogRow] {
        if !catalog.sourceHasAliases {
            let gemmaQATAvailable = catalog.models.contains { $0.id == Self.gemmaQATID }
            return catalog.models.compactMap { model in
                if shouldHideGemmaRolloutModel(model, qatAvailable: gemmaQATAvailable)
                    || isHiddenPickerModel(model, includeLocalOnly: includeLocalOnly)
                {
                    return nil
                }
                return PickerCatalogRow(
                    model: model,
                    displayName: gemmaRolloutDisplayName(for: model) ?? model.displayName)
            }
        }

        let aliasDisplayByBuild = catalog.aliasDisplayByBuildID
        return catalog.models.compactMap { model in
            if !includeLocalOnly, ModelRuntimeRequirements.isLocalOnly(modelID: model.id, catalogEntry: model) {
                return nil
            }
            if let displayName = aliasDisplayByBuild[model.id] {
                return PickerCatalogRow(model: model, displayName: displayName)
            }
            if catalog.hiddenBuildIDs.contains(model.id)
                || isHiddenPickerModel(model, includeLocalOnly: includeLocalOnly)
            {
                return nil
            }
            return PickerCatalogRow(model: model, displayName: model.displayName)
        }
    }

    private static func isHiddenPickerModel(_ model: CatalogModel, includeLocalOnly: Bool) -> Bool {
        if model.displayName.localizedCaseInsensitiveContains("rollback") { return true }
        if ModelRuntimeRequirements.isLocalOnly(modelID: model.id, catalogEntry: model) {
            if !includeLocalOnly { return true }
            return model.metadata?["hide_standalone"] == .bool(true)
        }
        if let metadata = model.metadata {
            if metadata["hidden_from_picker"] == .bool(true) { return true }
            if metadata["hide_standalone"] == .bool(true) { return true }
        }
        return false
    }

    private static func gemmaRolloutDisplayName(for model: CatalogModel) -> String? {
        // Temporary Gemma 4 rollout shim. Remove after the coordinator alias
        // catalog contract is deployed and the picker consumes alias metadata.
        model.id == Self.gemmaQATID ? "Gemma 4 26B" : nil
    }

    private static func shouldHideGemmaRolloutModel(_ model: CatalogModel, qatAvailable: Bool) -> Bool {
        guard qatAvailable else { return model.id == Self.gemmaRollbackID }
        return model.id == Self.gemmaPublicID || model.id == Self.gemmaRollbackID
    }

    /// Fetches the model catalog from the coordinator, shows an interactive
    /// terminal picker, downloads any missing models, and returns the
    /// selected model IDs. The last three parameters default to the live
    /// network session and terminal; tests pass a stub session and input.
    /// With `isInteractive` nil, the picker checks whether stdin is a
    /// terminal after the catalog fetch.
    internal func interactiveCatalogPicker(
        snapshot: RuntimeSnapshot,
        config: ProviderConfig,
        coordinatorURL: String,
        runtimeCapabilities: Set<ProviderRuntimeCapability>,
        reserveMode: PickerReserveMode = .selectedModels,
        includeLocalOnly: Bool = false,
        whenCatalogUnreachable: (() -> [String])? = nil,
        urlSession: URLSession = CoordinatorURLSession.shared,
        isInteractive: Bool? = nil,
        readInput: () -> String? = { readLine() }
    ) async throws -> [String] {
        let client = ModelCatalogClient(coordinatorURL: coordinatorURL, urlSession: urlSession)

        let catalogSnapshot: CatalogSnapshot
        do {
            catalogSnapshot = try await client.fetchCatalogSnapshot(typeFilter: "text", includeAliases: true)
        } catch {
            if let offline = whenCatalogUnreachable?(), !offline.isEmpty {
                print(Self.catalogUnreachableOnlyMe(offline))
                return offline
            }
            printError("Could not fetch model catalog from coordinator: \(error)")
            printError("hint: check your coordinator URL or use --model to specify models directly")
            throw ExitCode.failure
        }

        LocalOnlyCatalogStore.write(
            LocalOnlyCatalogStore.localOnlyModelIDs(from: catalogSnapshot.models),
            to: snapshot.configPath.deletingLastPathComponent())

        let eligibleCatalog = Self.evaluateEligiblePickerCatalog(
            models: catalogSnapshot.models,
            aliases: catalogSnapshot.aliases,
            runtimeCapabilities: runtimeCapabilities,
            hardware: snapshot.hardware,
            includeLocalOnly: includeLocalOnly)
        let catalog = Self.pickerCatalogRows(catalog: eligibleCatalog, includeLocalOnly: includeLocalOnly)

        guard !catalog.isEmpty else {
            printError("No models in the coordinator catalog.")
            throw ExitCode.failure
        }

        let memoryGb: Double = Double(snapshot.hardware?.memoryGb ?? 16)

        // "Downloaded" must be computed from an UNFILTERED on-disk scan: the
        // memory-filtered `snapshot.models` drops models too large for available
        // RAM, which would make a fully-downloaded-but-too-big model read "not
        // downloaded" forever on a marginal-RAM box. The filtered scan is only
        // used (via the renderer's budget check) to flag "won't fit".
        let allLocal = snapshot.hardware.map { ModelScanner.scanAllModels(hardwareInfo: $0) } ?? []
        let downloadedIDs = Set(allLocal.map(\.id))
        let localMemoryByID = Dictionary(allLocal.map { ($0.id, $0.estimatedMemoryGb) }, uniquingKeysWith: { first, _ in first })
        // Builds with an interrupted foreground download staged on disk: show
        // "resuming" so re-selecting finishes rather than restarts.
        let resumableIDs = Set(catalog.compactMap { row -> String? in
            guard !downloadedIDs.contains(row.model.id), let prefix = row.model.r2Prefix else { return nil }
            return ModelDownloader.hasResumableStaging(modelID: row.model.id, r2Prefix: prefix) ? row.model.id : nil
        })

        let entries = Start.buildPickerEntries(
            rows: catalog,
            downloadedIDs: downloadedIDs,
            localMemoryByID: localMemoryByID,
            resumableIDs: resumableIDs,
            memoryGb: memoryGb
        )

        guard !entries.isEmpty else {
            printError("No supported models fit in \(Int(memoryGb)) GB RAM.")
            throw ExitCode.failure
        }

        // Fall back to simple numbered picker if stdin is not a TTY.
        guard isInteractive ?? (isatty(STDIN_FILENO) != 0) else {
            return try await fallbackPicker(
                entries: entries,
                memoryGb: memoryGb,
                client: client,
                runtimeCapabilities: runtimeCapabilities,
                hardware: snapshot.hardware,
                reserveMode: reserveMode,
                readInput: readInput)
        }

        let review = ModelSlotPolicy.enabled(ProcessInfo.processInfo.environment)
        var selectedIndices: [Int] = []
        while true {
            let lastUsed = selectedIndices.isEmpty ? config.backend.enabledModels : selectedIndices.map { entries[$0].id }
            selectedIndices = try runModelPicker(entries: entries, memoryGb: memoryGb, reserveMode: reserveMode,
                                                 lastUsed: lastUsed, initialSelection: selectedIndices,
                                                 configuredLimit: review ? config.backend.maxModelSlots : nil)
            guard review, !selectedIndices.isEmpty else { break }
            if try Self.reviewModelSlots(selectedCount: selectedIndices.count, current: config.backend.maxModelSlots,
                readInput: readInput, saveLimit: { try setModelSlotLimit($0, configPath: configOptions.config) }) {
                break
            }
        }
        guard !selectedIndices.isEmpty else { return [] }

        // Download any selected models that aren't local yet.
        let missing = selectedIndices
            .map { entries[$0] }
            .filter { !$0.downloaded }

        if !missing.isEmpty {
            print()
            let downloader = ModelDownloader(
                catalogClient: client,
                runtimeCapabilities: runtimeCapabilities,
                hardware: snapshot.hardware)
            let plan = try await downloader.selectedDownloadPlan(models: missing.map(\.catalogModel))
            print("  Download remaining: \(String(format: "%.1f GB", Double(plan.remainingBytes)/1e9))")
            if let available = plan.availableBytes { print("  Disk available: \(String(format: "%.1f GB", Double(available)/1e9))") }
            for entry in missing {
                print("  Downloading \(entry.displayName) (\(String(format: "%.1f GB", entry.catalogModel.sizeGb)))...")
                do {
                    try await downloader.download(model: entry.catalogModel)
                } catch {
                    printError("Failed to download \(entry.displayName): \(error)")
                    printError("hint: download manually with `\(BuildEnvironment.current.cliName) models download \(entry.id)`")
                    throw ExitCode.failure
                }
            }
            print()
        }

        return selectedIndices.map { entries[$0].id }
    }

    /// Only me without Darkbloom's catalog: it serves the models already on this Mac.
    static func catalogUnreachableOnlyMe(_ models: [String]) -> String {
        "Darkbloom's catalog can't be reached, so Only me serves the models already on this Mac: "
            + models.joined(separator: ", ") + "."
    }

    /// The rows the picker opens with selected: the last selection (`[backend] enabled_models`) still downloaded, when
    /// it fits; else the largest downloaded model with room to spare (half its load budget or less, so long prompts
    /// have room); else the smallest downloaded one that fits; else none. Never a model only the catalog has, which
    /// selecting would download.
    static func pickerPreselection(entries: [PickerEntry], memoryGb: Double, reserveMode: PickerReserveMode,
                                   lastUsed: [String]) -> [Int] {
        let downloadedFitting = entries.indices.filter {
            entries[$0].downloaded && pickerSelectionFitsBudget([entries[$0]], memoryGb: memoryGb, reserveMode: reserveMode)
        }
        let last = downloadedFitting.filter { lastUsed.contains(entries[$0].id) }
        if !last.isEmpty,
           pickerSelectionFitsBudget(last.map { entries[$0] }, memoryGb: memoryGb, reserveMode: reserveMode) {
            return last
        }
        func leavesRoom(_ index: Int) -> Bool {
            let budget = pickerLoadBudgetGiB(memoryGb: memoryGb, modelIDs: reserveMode.modelIDs(for: [entries[index]]))
            return entries[index].sizeGb <= budget / 2
        }
        let bySize = downloadedFitting.sorted { entries[$0].sizeGb < entries[$1].sizeGb }
        if let largestWithRoom = bySize.last(where: leavesRoom) { return [largestWithRoom] }
        return bySize.first.map { [$0] } ?? []
    }

    /// Simple numbered fallback picker for non-TTY environments.
    private func fallbackPicker(
        entries: [PickerEntry],
        memoryGb: Double,
        client: ModelCatalogClient,
        runtimeCapabilities: Set<ProviderRuntimeCapability>,
        hardware: HardwareInfo? = nil,
        reserveMode: PickerReserveMode,
        readInput: () -> String?
    ) async throws -> [String] {
        print()
        print("  Models (from coordinator catalog):")
        print()
        for (i, entry) in entries.enumerated() {
            let status: String
            if entry.downloaded {
                status = "downloaded"
            } else if entry.resumable {
                status = "resuming"
            } else {
                status = "not downloaded"
            }
            let sizeStr = String(format: "%.1f GB", entry.sizeGb)
            let ramStr = entry.minRamGb.map { " (>= \($0) GB RAM)" } ?? ""
            // Parity with the TUI: a downloaded-but-too-big model is shown but
            // flagged so a non-interactive caller knows it can't be served here.
            let fitStr = Start.pickerSelectionFitsBudget([entry], memoryGb: memoryGb, reserveMode: reserveMode)
                ? "" : "  [won't fit]"
            print("    [\(i + 1)] \(entry.displayName)  \(sizeStr)\(ramStr)  [\(status)]\(fitStr)")
        }
        print()
        print("  Select models (comma-separated numbers, or 'all'): ", terminator: "")

        let selected: [PickerEntry]
        switch Start.resolveFallbackSelection(
            input: readInput() ?? "", entries: entries, memoryGb: memoryGb, reserveMode: reserveMode
        ) {
        case .cancelled:
            return []
        case .rejected(let message):
            printError(message)
            printError("hint: pick a model that fits, or run on a Mac with more RAM")
            throw ExitCode.failure
        case .selected(let ids):
            let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            selected = ids.compactMap { byID[$0] }
        }

        let localIDs = Set(entries.filter(\.downloaded).map(\.id))
        let missing = selected.filter { !localIDs.contains($0.id) }
        if !missing.isEmpty {
            print()
            print("  Downloading \(missing.count) model(s)...")
            print()
            let downloader = ModelDownloader(
                catalogClient: client,
                runtimeCapabilities: runtimeCapabilities,
                hardware: hardware)
            for entry in missing {
                print("  Downloading \(entry.displayName) (\(String(format: "%.1f GB", entry.catalogModel.sizeGb)))...")
                do {
                    try await downloader.download(model: entry.catalogModel)
                } catch {
                    printError("Failed to download \(entry.displayName): \(error)")
                    printError("hint: download manually with `\(BuildEnvironment.current.cliName) models download \(entry.id)`")
                    throw ExitCode.failure
                }
            }
            print()
        }

        return selected.map(\.id)
    }

}
