import Foundation
import ArgumentParser
import ProviderCore

struct Models: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Manage MLX models.",
        discussion: """
        Subcommands:
          catalog   Show available models with download status (default).
          list      Show local models only.
          download  Download a catalog model into the saved model-cache location
                    (default: ~/.cache/huggingface/hub). Use models location
                    --from-env to explicitly import a Hugging Face cache path.
          remove    Delete a downloaded model.
          location  Inspect or choose the model-cache directory.

        With no subcommand, shows the full catalog.
        """,
        subcommands: [Catalog.self, List.self, Download.self, Remove.self, Location.self],
        defaultSubcommand: Catalog.self
    )
}

// MARK: - list

extension Models {
    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List locally cached MLX models."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Flag(help: "Emit JSON instead of a table.")
        var json = false

        @Flag(help: "Show every discovered local model, ignoring the config enabled_models filter.")
        var all = false

        @Flag(help: "List loaded LM Studio models on 127.0.0.1:1234 only.")
        var lmStudio = false

        @Option(help: "Compute an on-demand integrity hash for one model ID.")
        var hash: String?

        mutating func run() async throws {
            await runUpdateBannerIfEnabled()

            if lmStudio {
                guard hash == nil, !all else { throw ValidationError("Use --lm-studio alone or with --json") }
                let models = try await LMStudioClient.discoverLocalModels()
                if json { try printJSON(models) } else { for model in models { print(model.id) } }
                return
            }
            if let hash {
                try loadModelCacheConfiguration(configOptions: configOptions)
                let digest = WeightHasher.computeHash(for: hash)
                guard let digest else {
                    throw ValidationError("could not compute weight hash for '\(hash)'")
                }
                if json {
                    try printJSON(HashOutput(model: hash, weightHash: digest))
                } else {
                    print("\(hash) \(digest)")
                }
                return
            }

            let snapshot = try loadRuntimeSnapshot(configOptions: configOptions)
            let models = advertisedModels(
                from: snapshot.models,
                config: snapshot.config,
                includeDisabled: all
            )

            if json {
                let payload = ModelsOutput(
                    cacheDirectory: ModelScanner.defaultCacheDirectory()?.path,
                    filteredByConfig: !all && !snapshot.config.backend.enabledModels.isEmpty,
                    models: models
                )
                try printJSON(payload)
                return
            }

            guard !models.isEmpty else {
                print("No local MLX models found.")
                if let cache = ModelScanner.defaultCacheDirectory() {
                    print("Cache: \(cache.path)")
                }
                return
            }

            print("Local MLX models")
            printModelTable(models)
        }
    }
}

// MARK: - catalog

extension Models {
    struct Catalog: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show the coordinator's supported-model catalog."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Option(help: "Override coordinator URL.")
        var coordinator: String?

        @Flag(help: "Emit JSON instead of a table.")
        var json = false

        @Option(help: "Filter by model_type (e.g. text).")
        var type: String?

        mutating func run() async throws {
            let snapshot = try loadRuntimeSnapshot(configOptions: configOptions)
            let coordinatorURL = coordinator ?? snapshot.config.coordinator.url
            let client = ModelCatalogClient(coordinatorURL: coordinatorURL)

            // The table's request also asks for the public aliases, which the
            // note under the table needs; the `--json` request is as before.
            let entries: [CatalogModel]
            let aliases: [CatalogAlias]
            do {
                let catalog = try await client.fetchCatalogSnapshot(typeFilter: type, includeAliases: !json)
                (entries, aliases) = (catalog.models, catalog.aliases)
            } catch let error as ModelCatalogError {
                printError("\(error)")
                throw ExitCode.failure
            }

            if json {
                try printJSON(entries)
                return
            }

            // UNFILTERED on-disk scan: a downloaded model that exceeds available
            // RAM is still on disk, so it must show the "downloaded" checkmark
            // (and appear under "Local only" when off-catalog) rather than reading
            // as not-downloaded on a marginal-RAM box. The memory filter only
            // governs loadability, not presence.
            let localModels: [ModelInfo]
            if let hardware = snapshot.hardware {
                localModels = ModelScanner.scanAllModels(hardwareInfo: hardware)
            } else {
                localModels = []
            }
            // Bind the metallib and run the GPU diagnostic only when some entry
            // is gated: `catalog` is the default `models` subcommand and the
            // verdict is never printed otherwise. nil when hardware detection
            // failed, so the lines say "unknown" rather than wrongly reporting
            // every gated model ineligible.
            let anyGated = entries.contains {
                !ModelRuntimeRequirements.requiredCapabilities(
                    for: $0.id, catalogRequirements: $0.requiredProviderCapabilities
                ).isEmpty
            }
            let runtimeCapabilities: Set<ProviderRuntimeCapability>? = anyGated
                ? snapshot.hardware.map { ProviderRuntimeCapabilityDetector.detectLive(hardware: $0) }
                : nil
            let downloadedIDs = Set(localModels.map(\.id))
            let catalogIDs = Set(entries.map(\.id))

            // -- Supported models (from coordinator catalog) --
            print("Supported models")
            print()

            if entries.isEmpty {
                print("  (none)")
            } else {
                for entry in entries {
                    print(Self.catalogEntryLine(entry: entry, downloaded: downloadedIDs.contains(entry.id)))
                    // Same gate `start` applies silently; here it is explained.
                    for line in ModelRequirementLine.lines(
                        modelID: entry.id,
                        catalogRequirements: entry.requiredProviderCapabilities,
                        available: runtimeCapabilities,
                        isLocalOnly: entry.isLocalOnly,
                        hardware: snapshot.hardware
                    ) {
                        print("      \(line)")
                    }
                }
            }

            // -- Local-only models (downloaded but not in current catalog) --
            let localOnly = localModels.filter { !catalogIDs.contains($0.id) }
            if !localOnly.isEmpty {
                print()
                print("Other local models (not in displayed catalog)")
                print()
                for m in localOnly {
                    print("  \(m.id)  \(String(format: "%.1f", m.estimatedMemoryGb)) GB")
                    // An older or other variant of a public alias: name the build that alias serves now.
                    if let hint = ModelsLocalOnlyHint.line(
                        forLocalBuild: m.id, aliases: aliases, catalogIDs: catalogIDs,
                        cliName: BuildEnvironment.current.cliName)
                    {
                        print("      \(hint)")
                    }
                }
                print()
                print("  These IDs are absent from the displayed catalog. Filters can hide other supported models.")
                print("  Remove with: \(BuildEnvironment.current.cliName) models remove <id>")
            }

            // -- Not downloaded, selectable on this Mac --
            // Skipped when hardware detection failed, so nothing is guessed.
            // `runtimeCapabilities` is nil only when no entry is gated.
            if let hardware = snapshot.hardware {
                let candidates = ModelsCatalogHint.candidates(
                    entries: entries, aliases: aliases, downloadedIDs: downloadedIDs,
                    memoryGb: Double(hardware.memoryGb), runtimeCapabilities: runtimeCapabilities ?? [])
                for line in ModelsCatalogHint.lines(
                    candidates: candidates, cliName: BuildEnvironment.current.cliName)
                {
                    print(line)
                }
            }
        }

        static func catalogEntryLine(entry: CatalogModel, downloaded: Bool) -> String {
            let mark = downloaded ? "✓" : " "
            let mem = entry.minRamGb.map { " (≥ \($0) GB RAM)" } ?? ""
            let localOnly = entry.isLocalOnly ? "  (local only)" : ""
            // An inactive entry is listed but gets no work: say so rather than show it like the others.
            let inactive = entry.active == false ? "  (inactive: not served now)" : ""
            return "  \(mark) \(entry.displayName)  [\(entry.id)]  ~\(String(format: "%.1f", entry.sizeGb)) GB\(mem)\(localOnly)\(inactive)"
        }
    }
}

// MARK: - download

extension Models {
    struct Download: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Download a model from the coordinator catalog."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "Model ID (or s3 name) to download.")
        var modelID: String

        @Option(help: "Override coordinator URL.")
        var coordinator: String?

        @Option(help: "Override the R2 CDN base URL.")
        var r2CDN: String?

        mutating func run() async throws {
            let snapshot = try loadRuntimeSnapshot(configOptions: configOptions)
            let runtimeCapabilities = snapshot.hardware.map {
                ProviderRuntimeCapabilityDetector.detectLive(hardware: $0)
            } ?? []
            let coordinatorURL = coordinator ?? snapshot.config.coordinator.url
            let client = ModelCatalogClient(coordinatorURL: coordinatorURL)

            let catalog: [CatalogModel]
            do {
                catalog = try await client.fetchCatalog(typeFilter: nil)
            } catch let error as ModelCatalogError {
                printError("could not fetch catalog: \(error)")
                throw ExitCode.failure
            }
            LocalOnlyCatalogStore.write(
                LocalOnlyCatalogStore.localOnlyModelIDs(from: catalog),
                to: snapshot.configPath.deletingLastPathComponent())

            guard let entry = catalog.first(where: { $0.id == modelID || $0.s3Name == modelID }) else {
                printError("model '\(modelID)' is not in the coordinator catalog")
                printError("hint: list available IDs with `\(BuildEnvironment.current.cliName) models catalog`")
                throw ExitCode.failure
            }

            if let refusal = Self.refusalReason(
                entry: entry, hardware: snapshot.hardware, runtimeCapabilities: runtimeCapabilities) {
                printError(refusal)
                printError("hint: choose a model this Mac can run with `\(BuildEnvironment.current.cliName) models catalog`")
                throw ExitCode.failure
            }

            print("Downloading \(entry.displayName) (\(entry.id))…")
            let downloader = ModelDownloader(
                r2CDNURL: r2CDN,
                catalogClient: client,
                runtimeCapabilities: runtimeCapabilities,
                hardware: snapshot.hardware)
            do {
                try await downloader.download(model: entry)
            } catch let error as ModelCatalogError {
                printError("\(error)")
                throw ExitCode.failure
            }

            print("Cached at \(ModelDownloader.cacheModelDirectory(for: entry.id).path)")
        }

        static func refusalReason(
            entry: CatalogModel,
            hardware: HardwareInfo?,
            runtimeCapabilities: Set<ProviderRuntimeCapability>
        ) -> String? {
            if let hardware, let minRam = entry.minRamGb, minRam > 0, Double(minRam) > Double(hardware.memoryGb) {
                return "model '\(entry.id)' needs at least \(minRam) GB RAM; this Mac has \(hardware.memoryGb) GB"
            }
            let eligibility = ModelRuntimeRequirements.evaluate(
                modelID: entry.id,
                catalogRequirements: entry.requiredProviderCapabilities,
                available: runtimeCapabilities)
            if !eligibility.isEligible, let verdict = ModelRequirementLine.ineligible(missing: eligibility.missing) {
                return "model '\(entry.id)' is \(verdict)"
            }
            return nil
        }
    }
}

// MARK: - remove

extension Models {
    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Delete a downloaded model from the local cache."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "Model ID to remove.")
        var modelID: String

        @Flag(help: "Skip the confirmation prompt.")
        var force = false

        mutating func run() async throws {
            try loadModelCacheConfiguration(configOptions: configOptions)
            let dir = ModelDownloader.cacheModelDirectory(for: modelID)
            guard FileManager.default.fileExists(atPath: dir.path) else {
                printError("no local copy of '\(modelID)' (looked at \(dir.path))")
                throw ExitCode.failure
            }

            if !force {
                print("Will remove: \(dir.path)")
                print("Type 'yes' to confirm:")
                let line = readLine()?.trimmingCharacters(in: .whitespaces) ?? ""
                if line.lowercased() != "yes" {
                    print("Skipped.")
                    return
                }
            }

            do {
                try ModelDownloader.remove(modelID: modelID)
                print("Removed \(modelID).")
            } catch {
                printError("failed to remove: \(error.localizedDescription)")
                throw ExitCode.failure
            }
        }
    }
}
