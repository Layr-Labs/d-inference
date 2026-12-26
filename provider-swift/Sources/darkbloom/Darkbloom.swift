import Foundation
import ArgumentParser
import Logging
import ProviderCore

// NOTE: entry point lives in main.swift (not @main here). The long-running serve
// modes are hosted under an NSApplication(.accessory) run loop so the process can
// receive APNs code-identity challenges (v0.6.0); see ProviderAppKitHost. All
// other commands run through the normal async dispatch.
//
// The availability annotation is required because we invoke `Darkbloom.main()`
// from main.swift instead of via `@main` (which would synthesize it): an async
// root ParsableCommand must be annotated to run asynchronously.
@available(macOS 10.15, macCatalyst 13, iOS 13, tvOS 13, watchOS 6, *)
struct Darkbloom: AsyncParsableCommand {

    // Bootstrap swift-log to write to stderr so launchd captures output
    // in provider.log. Without this, all Logger calls go to the no-op
    // handler and produce zero output. A release build withholds free-form
    // text there (`ProviderLogRedaction`; MLX's lines from `main.swift`).
    static let _bootstrapLogging: Void = {
        let release = ServiceLaunchCheck.enforcedInThisBuild
        LoggingSystem.bootstrap { label in
            let stream = StreamLogHandler.standardError(label: label)
            return QuietShutdownLogHandler(release ? WithheldLogLineHandler(label: label, inner: stream) : stream)
        }
    }()

    static let configuration = CommandConfiguration(
        commandName: BuildEnvironment.current.cliName,
        abstract: "Swift-native provider CLI for Darkbloom.",
        discussion: """
        Runs on Apple Silicon Macs. Connects to the coordinator, serves inference requests via mlx-swift.

        Shortcuts (any `start` option can be added):
          \(BuildEnvironment.current.cliName) --opencode   Set up OpenCode (same as `start --opencode`)
          \(BuildEnvironment.current.cliName) --hermes     Set up Hermes Agent (same as `start --hermes`)
        """,
        version: ProviderCore.version,
        subcommands: [
            Start.self,
            Switch.self,
            Addon.self,
            Sandbox.self,
            Stop.self,
            Uninstall.self,
            Restart.self,
            Status.self,
            Doctor.self,
            SwitchMatrix.self,
            Models.self,
            Cache.self,
            Local.self,
            Route.self,
            Login.self,
            Logout.self,
            Benchmark.self,
            Update.self,
            Verify.self,
            Enroll.self,
            Unenroll.self,
            Logs.self,
            Report.self,
            AutoUpdate.self,
            Beta.self,
            ConfigSchema.self,
            Idle.self,
            AvailabilitySchedule.self,
            Autopilot.self,
            Fan.self,
            Watchdog.self,
            RuntimeSmoke.self,
            Cluster.self,
            Waitlist.self,
            Desktop.self,
        ] + BenchmarkHarness.registeredSubcommands
    )

    mutating func run() async throws {
        _ = Self._bootstrapLogging
        throw CleanExit.helpRequest(self)
    }

    /// Call at the start of every subcommand's run() to ensure logging is initialized.
    static func ensureLogging() {
        _ = _bootstrapLogging
    }

    /// The command `arguments` name, parsed as ArgumentParser's own `main()` parses them. A parse error (a mistyped
    /// flag, options `validate()` refuses together) ends the process with its usage block, as before (`main.swift` and
    /// the AppKit host; a command's own refusal once it runs: `exit(afterRunWithError:)`).
    static func parseAsRootOrExit(_ arguments: [String]) -> any ParsableCommand {
        do {
            return try parseAsRoot(arguments)
        } catch {
            exit(withError: error)
        }
    }

    /// What a refusal thrown by a command that already parsed and ran prints: its own words, without the root's usage
    /// block ("Usage: darkbloom <subcommand> / See 'darkbloom --help' …"), which names no step (journey 1, J-10). Nil
    /// for any other error, which `exit(withError:)` prints as before. Exit 64 either way.
    static func refusalText(afterParse error: Error) -> String? {
        (error as? ValidationError).map { "Error: " + $0.message }
    }

    /// Ends the process for an error a command's `run()` threw: a refusal in its own words (`refusalText`), else as
    /// ArgumentParser does.
    static func exit(afterRunWithError error: Error) -> Never {
        guard let text = refusalText(afterParse: error) else { exit(withError: error) }
        printError(text)
        Foundation.exit(exitCode(for: error).rawValue)
    }
}

/// The CLI's log handler: every line as `StreamLogHandler` writes it, except the local server's own shutdown noise
/// when its owner ends it (journey 1, J-7: ^C on `start --local --here` printed `[HummingbirdCore] Server shutdown
/// error: Already closed` and `Waiting on child channel: CancellationError()`, which nobody has to act on).
struct QuietShutdownLogHandler: LogHandler {
    private var inner: any LogHandler

    init(_ inner: any LogHandler) { self.inner = inner }

    /// Whether a line is that noise: HummingbirdCore's two shutdown lines, exactly.
    static func drops(source: String, message: String) -> Bool {
        source == "HummingbirdCore"
            && (message == "Server shutdown error: Already closed" || message.hasPrefix("Waiting on child channel: CancellationError"))
    }

    func log(event: LogEvent) {
        guard !Self.drops(source: event.source, message: event.message.description) else { return }
        inner.log(event: event)
    }

    var metadataProvider: Logger.MetadataProvider? {
        get { inner.metadataProvider }
        set { inner.metadataProvider = newValue }
    }

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { inner[metadataKey: key] }
        set { inner[metadataKey: key] = newValue }
    }

    var metadata: Logger.Metadata {
        get { inner.metadata }
        set { inner.metadata = newValue }
    }

    var logLevel: Logger.Level {
        get { inner.logLevel }
        set { inner.logLevel = newValue }
    }
}

// MARK: - `darkbloom --opencode` and `darkbloom --hermes`

extension Darkbloom {
    /// `arguments`, as typed after `darkbloom`, with `start` put first when they are a tool shortcut:
    /// `darkbloom --opencode --me-first` runs `darkbloom start --opencode --me-first`.
    ///
    /// The root forwards to `start` when no subcommand is named (the first argument is an option) and `--opencode` or
    /// `--hermes` comes before any `--`. Every other argument then goes to `start` too, in any order, so `start`'s
    /// errors and help apply. Anything else is parsed as typed: plain `darkbloom`, `--help` or `--version` without a
    /// tool flag, a subcommand and its options (`darkbloom models --opencode` is refused), and a mistyped flag
    /// (`darkbloom --opencod` gets the root's unknown-option error). ArgumentParser's default subcommand isn't used:
    /// it would also run `start` for plain `darkbloom` and for `darkbloom --me-first`.
    static func expandingToolShortcuts(_ arguments: [String]) -> [String] {
        let toolFlags = Set(IntegrationTool.allCases.map(\.flag))
        guard arguments.first?.hasPrefix("-") == true,
              arguments.prefix(while: { $0 != "--" }).contains(where: toolFlags.contains) else { return arguments }
        return ["start"] + arguments
    }

    /// This process's arguments as `main` hosts and parses them (`expandingToolShortcuts`), for a later check that
    /// must agree with `main`, such as whether the AppKit host runs.
    static var commandLineArguments: [String] { expandingToolShortcuts(Array(CommandLine.arguments.dropFirst())) }
}

// MARK: - Update banner (best-effort, non-blocking)

/// Run the update banner before any subcommand executes. Uses a hard
/// 2-second timeout; failures are silently swallowed. Skipped when the
/// `DARKBLOOM_NO_UPDATE_CHECK` env var is set (handy for tests + CI).
///
/// Subcommands invoke this via the top-level `Darkbloom` parsable type
/// being the entry point; we hook it in `main` of each subcommand
/// indirectly by calling at the start of any `run()` that wants it.
public func runUpdateBannerIfEnabled() async {
    if ProcessInfo.processInfo.environment["DARKBLOOM_NO_UPDATE_CHECK"] != nil {
        return
    }
    // Do NOT construct ConfigOptions() directly -- its @Option property
    // wrapper is uninitialized outside ArgumentParser's decoding lifecycle
    // and accessing it causes a fatal error. Pass nil to use defaults.
    let coordinatorURL: String
    if let snapshot = try? loadRuntimeSnapshot(configPath: nil) {
        coordinatorURL = snapshot.config.coordinator.url
    } else {
        coordinatorURL = BuildEnvironment.current.coordinatorHTTPURL
    }
    await UpdateBanner.run(coordinatorURL: coordinatorURL)
}

// MARK: - Shared Options

struct ConfigOptions: ParsableArguments {
    @Option(name: [.customShort("c"), .long], help: "Path to provider TOML config.")
    var config: String? = nil
}

// MARK: - Runtime Snapshot

struct RuntimeSnapshot {
    let configPath: URL
    let configFileExists: Bool
    let config: ProviderConfig
    let hardware: HardwareInfo?
    let hardwareError: Error?
    let models: [ModelInfo]
    var configuredModelCacheDirectory: String? = nil
}

func loadRuntimeSnapshot(configOptions: ConfigOptions) throws -> RuntimeSnapshot {
    Darkbloom.ensureLogging()
    let snapshot = try loadRuntimeSnapshot(configPath: configOptions.config)
    ModelScanner.configureCacheDirectory(snapshot.configuredModelCacheDirectory)
    return snapshot
}

func loadRuntimeSnapshot(configPath rawPath: String?) throws -> RuntimeSnapshot {
    let loaded = try loadRuntimeConfiguration(configPath: rawPath)
    // Before the scan quotes any model: the n-gram residency the SDK will load
    // a native Qwen4 model with decides how much memory it is quoted.
    Qwen4NgramResidency.apply(byModel: loaded.config.backend.qwen4NgramResidencyByModel)
    let configuredDirectory = try ConfigManager.modelCacheDirectory(
        in: loaded.config, relativeTo: loaded.configPath)
    let cacheDirectory = ModelScanner.resolveCache(configuredDirectory: configuredDirectory).url
    let models = loaded.hardware.map {
        ModelScanner.scanModels(in: cacheDirectory, availableMemoryGB: $0.memoryAvailableGb)
    } ?? []
    return RuntimeSnapshot(
        configPath: loaded.configPath,
        configFileExists: loaded.configFileExists,
        config: loaded.config,
        hardware: loaded.hardware,
        hardwareError: loaded.hardwareError,
        models: models,
        configuredModelCacheDirectory: configuredDirectory)
}


func describeConfigPath(_ snapshot: RuntimeSnapshot) -> String {
    if snapshot.configFileExists {
        return snapshot.configPath.path
    }
    return "\(snapshot.configPath.path) (missing, using defaults)"
}

func advertisedModels(
    from models: [ModelInfo],
    config: ProviderConfig,
    modelOverrides: [String] = [],
    includeDisabled: Bool = false,
    runtimeCapabilities: Set<ProviderRuntimeCapability>? = nil,
    hardware: HardwareInfo? = nil,
    networkOnly: Bool = false,
    localOnlyModelIDs: Set<String> = []
) -> [ModelInfo] {
    let selected: [ModelInfo]
    if !modelOverrides.isEmpty {
        let byID = Dictionary(uniqueKeysWithValues: models.map { ($0.id, $0) })
        selected = modelOverrides.compactMap { byID[$0] }
    } else if includeDisabled || config.backend.enabledModels.isEmpty {
        selected = models
    } else {
        let enabled = Set(config.backend.enabledModels)
        selected = models.filter { enabled.contains($0.id) }
    }
    guard let runtimeCapabilities else { return selected }
    return selected.filter {
        if FlashNextLoadRefusal.blocks($0) {
            printError("Skipping \($0.id): \(FlashNextLoadRefusal.code): \(FlashNextLoadRefusal.message)")
            return false
        }
        if networkOnly {
            return ModelRuntimeRequirements.isNetworkEligible(
                modelID: $0.id, modelType: $0.modelType,
                localOnlyModelIDs: localOnlyModelIDs, available: runtimeCapabilities)
        }
        return ModelRuntimeRequirements.isLocalEligible(
            modelID: $0.id, modelType: $0.modelType, hardware: hardware, available: runtimeCapabilities)
    }
}

private let weightHashLogger = Logger(label: "darkbloom.WeightHasher")

/// Registration weight hashes for the startup model set. A model whose
/// managed load SHA-256-verifies every file before serving reuses its
/// `VerifiedWeightHashStore` record while every file identity still matches,
/// instead of reading its weights before the load reads them again; other
/// models, and every changed snapshot, are hashed in full.
///
/// `readOnce` makes that read for each model in `chosen` whose load may take
/// it (`mayTakeRegistrationRead`), and keeps it for the load of this start.
func attachWeightHashes(
    to models: [ModelInfo], verifiedWeightHashesFile: URL? = nil, readOnce: StartupReadOnce? = nil,
    chosen: Set<String> = [], resolveLocalPath: (String) -> URL? = { ModelScanner.resolveLocalPath(modelID: $0) }
) -> (
    [ModelInfo], hashes: [String: String], fingerprints: [String: String]
) {
    var hashes: [String: String] = [:]
    var fingerprints: [String: String] = [:]
    let withHashes = models.map { model -> ModelInfo in
        var updated = model
        guard let snapshotDir = resolveLocalPath(model.id) else {
            return updated
        }
        let once = chosen.contains(model.id) && model.mayTakeRegistrationRead ? readOnce : nil
        // Capture before hashing so a concurrent change invalidates the observation.
        let fingerprint = WeightHasher.snapshotFingerprint(snapshotDir: snapshotDir)
        if let hash = registrationWeightHash(
            for: model, snapshotDir: snapshotDir, verifiedWeightHashesFile: verifiedWeightHashesFile,
            computeHash: { directory, modelID in
                if let once { return once.computeHash(snapshotDir: directory, modelID: modelID) }
                return WeightHasher.computeHash(snapshotDir: directory, modelID: modelID)
            })
        {
            updated.weightHash = hash
            hashes[model.id] = hash
            if let fingerprint {
                fingerprints[model.id] = fingerprint
            }
        }
        return updated
    }
    return (withHashes, hashes, fingerprints)
}

/// One model's registration hash: a matching verified record for a model the
/// managed load verifies, otherwise a full hash (recorded for such models).
/// Record identities are captured before hashing, like the fingerprint.
func registrationWeightHash(
    for model: ModelInfo, snapshotDir: URL, verifiedWeightHashesFile: URL?,
    computeHash: (URL, String) -> String? = { WeightHasher.computeHash(snapshotDir: $0, modelID: $1) }
) -> String? {
    let recordFile = model.weightsVerifiedByManagedLoad ? verifiedWeightHashesFile : nil
    let identities = recordFile == nil ? nil : VerifiedWeightHashStore.fileIdentities(snapshotDir: snapshotDir)
    if let recordFile, let recorded = VerifiedWeightHashStore.verifiedHash(
        modelID: model.id, identities: identities, at: recordFile)
    {
        weightHashLogger.info(
            "Weight hash for \(model.id): \(recorded.prefix(16)) (recorded by its last full verification; file identities unchanged, the load verifies again before serving)")
        return recorded
    }
    let hash = computeHash(snapshotDir, model.id)
    if let recordFile, let hash, let identities {
        VerifiedWeightHashStore.record(
            modelID: model.id, aggregateSHA256: hash, identities: identities, at: recordFile)
    }
    return hash
}

// MARK: - Output Helpers

struct ModelsOutput: Encodable {
    let cacheDirectory: String?
    let filteredByConfig: Bool
    let models: [ModelInfo]
}

struct HashOutput: Encodable {
    let model: String
    let weightHash: String
}

func printModelTable(_ models: [ModelInfo]) {
    let rows = models.map { model in
        [
            model.id,
            model.modelType ?? "-",
            model.quantization ?? "-",
            formatParameters(model.parameters),
            formatBytes(model.sizeBytes),
            String(format: "%.1f GB", model.estimatedMemoryGb),
        ]
    }

    printTable(
        headers: ["ID", "TYPE", "QUANT", "PARAMS", "SIZE", "EST MEM"],
        rows: rows
    )
}

private func printTable(headers: [String], rows: [[String]]) {
    let widths = headers.enumerated().map { index, header in
        rows.reduce(header.count) { max($0, $1[index].count) }
    }

    func line(_ columns: [String]) -> String {
        columns.enumerated().map { index, value in
            value.padding(toLength: widths[index], withPad: " ", startingAt: 0)
        }.joined(separator: "  ")
    }

    print(line(headers))
    print(line(widths.map { String(repeating: "-", count: $0) }))
    for row in rows {
        print(line(row))
    }
}

private func formatParameters(_ value: UInt64?) -> String {
    guard let value else { return "-" }
    if value >= 1_000_000_000 {
        return String(format: "%.1fB", Double(value) / 1_000_000_000.0)
    }
    if value >= 1_000_000 {
        return String(format: "%.1fM", Double(value) / 1_000_000.0)
    }
    return "\(value)"
}

private func formatBytes(_ bytes: UInt64) -> String {
    let gib = Double(bytes) / 1_073_741_824.0
    if gib >= 1 {
        return String(format: "%.1f GB", gib)
    }
    let mib = Double(bytes) / 1_048_576.0
    return String(format: "%.1f MB", mib)
}

func printJSON<T: Encodable>(_ value: T) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let data = try encoder.encode(value)
    guard let string = String(data: data, encoding: .utf8) else {
        throw ValidationError("failed to encode JSON output")
    }
    print(string)
}

func printError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}
