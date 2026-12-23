import ArgumentParser
import Foundation
import ProviderCore
#if canImport(Darwin)
import Darwin
#endif

extension Start {
    static func autopilotAnswer(_ input: String?, defaultEnabled: Bool = false) -> Bool {
        let answer = input?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return answer.isEmpty ? defaultEnabled : ["y", "yes"].contains(answer)
    }

    /// Whether this start enrolls the experimental Autopilot: `--autopilot` / `--no-autopilot` as given, else the saved
    /// answer. Autopilot is for the Darkbloom network, so only a start that serves the Darkbloom network alone asks, in
    /// a terminal. Both, me first never asks and keeps the saved answer (`darkbloom autopilot enable` enrolls it). Only
    /// me has no Autopilot: its starts don't come here, and `--autopilot` is refused for it. `mode` has no default, so
    /// a caller can't leave it out.
    func resolveAutopilotChoice(
        _ config: ProviderConfig,
        mode: LocalSettings.Mode,
        interactive: Bool = isatty(STDIN_FILENO) != 0,
        ask: (Bool) -> Bool = { Start.promptAutopilotChoice(defaultEnabled: $0) }
    ) throws -> Bool {
        if local || config.coordinator.privateOnly {
            if autopilot == true { throw ValidationError("Autopilot requires a network provider.") }
            return false
        }
        if let autopilot {
            return autopilot
        }
        let settings = config.backend.modelAutopilot
        guard interactive, !foreground, model.isEmpty, !all, mode == .network else { return settings.hasConsent }
        return ask(settings.hasConsent)
    }

    static func promptAutopilotChoice(
        defaultEnabled: Bool = false,
        readInput: () -> String? = { readLine() },
        emit: (String) -> Void = { print($0, terminator: "") }
    ) -> Bool {
        emit("Autopilot - Experimental, shadow-first rollout\n")
        emit("Shadow mode is the default: proposed model changes are recorded, not activated.\n")
        emit("Saying yes reports all downloaded models supported by our network; it does not activate live control.\n")
        emit("Choose your startup models and memory preferences in the usual selector next.\n")
        emit("When we turn Autopilot on, it will choose among those cached models to improve network utilization.\n")
        emit("While enrolled, Autopilot also downloads catalog models for you (on by default; it keeps at least "
            + "\(AutopilotDiskGuard.defaultReserveGiB) GiB of disk free and stays within any storage or model limits you set; "
            + "`\(BuildEnvironment.current.cliName) autopilot downloads disable` turns that off).\n")
        emit("Downloaded files stay on disk. You can pause or disable Autopilot at any time.\n")
        emit("Enable experimental Autopilot? \(defaultEnabled ? "[Y/n]" : "[y/N]"): ")
        return autopilotAnswer(readInput(), defaultEnabled: defaultEnabled)
    }
}

@discardableResult
func saveAutopilotEnrollment(enabled: Bool, models: [String], configPath: String?) throws -> URL {
    let selected = enabled ? try validatedAutopilotSelection(models) : []
    return try withMutableConfig(configPath: configPath) { path, config in
        var settings = config.backend.modelAutopilot
        if !enabled || !settings.hasConsent { settings.paused = false }
        settings.enabled = enabled
        settings.consentRecorded = true
        settings.selectedModels = enabled ? selected : settings.selectedModels
        settings.pinnedModels = settings.pinnedModels.filter { settings.selectedModels.contains($0) }
        settings.revision = UUID().uuidString
        config.backend.modelAutopilot = settings
        try ConfigManager.save(config, to: path)
        return path
    }
}

func validatedAutopilotSelection(_ models: [String]) throws -> [String] {
    let selected = Array(Set(models)).sorted()
    let settings = ModelAutopilotSettings(enabled: true, consentRecorded: true,
        selectedModels: selected, revision: "selection")
    guard settings.hasConsent else {
        throw ValidationError("Select 1 to 256 Autopilot models with nonempty IDs of at most 256 UTF-8 bytes.")
    }
    return selected
}

extension Start {
    func downloadedAutopilotInventory(snapshot: RuntimeSnapshot, coordinatorURL: String,
                                     runtimeCapabilities: Set<ProviderRuntimeCapability>,
                                     selectedStartupModels: [String] = [],
                                     fetchCatalog: (() async throws -> CatalogSnapshot)? = nil) async throws -> [String] {
        let client = ModelCatalogClient(coordinatorURL: coordinatorURL)
        // nil = no recorded inventory to check (a first `--autopilot` start, or no consent yet): enrollment lists
        // every eligible downloaded model instead.
        let approved = autopilot == true || !snapshot.config.backend.modelAutopilot.hasConsent
            ? nil : Set(snapshot.config.backend.modelAutopilot.selectedModels).union(selectedStartupModels)
        let catalog: CatalogSnapshot
        do {
            if let fetchCatalog {
                catalog = try await fetchCatalog()
            } else {
                catalog = try await client.fetchCatalogSnapshot(typeFilter: "text", includeAliases: true)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The catalog itself could not be read: nothing was checked, so nothing is withdrawn.
            try Task.checkCancellation()
            throw Self.autopilotCatalogUnavailableRefusal(enrolled: approved != nil, error: error)
        }
        let local = snapshot.hardware.map { ModelScanner.scanAllModels(hardwareInfo: $0) } ?? []
        let verifier = ModelDownloader(catalogClient: client,runtimeCapabilities: runtimeCapabilities)
        print("  Checking downloaded network models (no model downloads)...")
        return try await Self.verifiedAutopilotInventory(local: local, catalog: catalog.models,
            memoryGb: Double(snapshot.hardware?.memoryGb ?? 0), runtimeCapabilities: runtimeCapabilities,
            approved: approved, verifying: { print("    Verifying \(AutopilotInventoryRefusal.displayID($0))...") },
            verify: { try await verifier.verifySelectedModel($0) },
            // The category only: an error's own text can carry a file name, a server body or a URL.
            excluded: { printError("Not reporting \(AutopilotInventoryRefusal.displayID($0)): "
                + "\(AutopilotInventoryRefusal(verificationError: $1).text).") },
            keptUnverified: { printError("Keeping \(AutopilotInventoryRefusal.displayID($0)) in the recorded Autopilot "
                + "inventory: an Autopilot download or update holds it now; the provider hashes it again when it starts, "
                + "before it reports it.") })
    }

    static func verifiedAutopilotInventory(
        local: [ModelInfo], catalog: [CatalogModel], memoryGb: Double,
        runtimeCapabilities: Set<ProviderRuntimeCapability>, approved: Set<String>? = nil,
        verifying: (String) -> Void = { _ in },
        verify: (CatalogModel) async throws -> Void,
        excluded: (String, any Error) -> Void = { _, _ in },
        keptUnverified: (String) -> Void = { _ in }
    ) async throws -> [String] {
        let byID = Dictionary(catalog.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var verified: [String] = []
        var held = Set<String>()
        var seen = Set<String>()
        // Why each local candidate did not verify. An enrolled ID with no entry here has no local build: it reads
        // "not offered by the network catalog now" when the catalog lacks it (whatever the disk), else "not downloaded".
        var refusals: [String: AutopilotInventoryRefusal] = [:]
        for model in local.sorted(by: { $0.id < $1.id }) {
            // The same rules decide which cached builds a running provider
            // adds to the Autopilot set.
            guard seen.insert(model.id).inserted, approved?.contains(model.id) ?? true else { continue }
            guard let entry = byID[model.id] else {
                refusals[model.id] = .withdrawn
                continue
            }
            guard AutopilotBuildEligibility.allowsCachedBuild(model, entry: entry, memoryGb: memoryGb,
                      runtimeCapabilities: runtimeCapabilities) else {
                refusals[model.id] = (entry.active == false || entry.isLocalOnly) ? .withdrawn : .notRunnableHere
                continue
            }
            do {
                try Task.checkCancellation()
                verifying(model.id)
                try await verify(entry)
                try Task.checkCancellation()
                verified.append(model.id)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if error is SelectedModelBusy { held.insert(model.id) }
                refusals[model.id] = AutopilotInventoryRefusal(verificationError: error)
                excluded(model.id, error)
            }
        }
        try Task.checkCancellation()
        if let approved, Set(verified) != approved {
            // An enrolled build that is on disk and eligible but whose write lease another process holds now (an
            // Autopilot download or update in progress, `SelectedModelBusy`) doesn't stop the start while another
            // enrolled model verified: the recorded inventory is saved unchanged, and the provider's own start
            // hashes that build again before it joins the Autopilot set it reports. A build that fails its check,
            // or a model missing from disk or the catalog, or no longer eligible, still refuses.
            let unchecked = approved.subtracting(verified)
            if !verified.isEmpty, unchecked.isSubset(of: held) {
                for id in unchecked.sorted() { keptUnverified(id) }
                return try validatedAutopilotSelection(Array(approved))
            }
            throw ValidationError("Could not validate every enrolled model: "
                + AutopilotInventoryRefusal.details(unchecked.map { id in
                    (id: id, refusal: refusals[id] ?? (byID[id] == nil ? AutopilotInventoryRefusal.withdrawn : .notOnDisk))
                })
                + ". The recorded Autopilot inventory is unchanged; retry start, or explicitly refresh it with \(BuildEnvironment.current.cliName) autopilot models.")
        }
        guard !verified.isEmpty else {
            throw ValidationError("No verified downloaded models supported by the network are available. Autopilot was not enrolled; download a supported model separately or use --no-autopilot.")
        }
        return try validatedAutopilotSelection(verified)
    }

    /// The catalog could not be read, so no model was checked: the start refuses as transient, never as a
    /// withdrawal, and names the failure's class only (`catalogFailureClass`). With an enrolled inventory
    /// (`enrolled`), that inventory is left alone; on a first `--autopilot` start, nothing is enrolled.
    static func autopilotCatalogUnavailableRefusal(enrolled: Bool = true, error: (any Error)? = nil) -> ValidationError {
        let failure = error.map { " (\(catalogFailureClass($0)))" } ?? ""
        let cli = BuildEnvironment.current.cliName
        guard enrolled else {
            return ValidationError("Could not list the downloaded models for Autopilot: the network catalog could not be "
                + "read now\(failure). Nothing was enrolled or changed; retry start, or start with --no-autopilot.")
        }
        return ValidationError("Could not check the enrolled Autopilot models: the network catalog could not be read "
            + "now\(failure). The recorded Autopilot inventory is unchanged; retry start, or explicitly refresh it with "
            + "\(cli) autopilot models.")
    }

    /// A catalog read failure's class, never its text (a server body, a host or a URL): "HTTP 503", "coordinator
    /// unreachable", "unreadable catalog response", "network error -1009", or "unexpected error".
    static func catalogFailureClass(_ error: any Error) -> String {
        switch error {
        case let catalog as ModelCatalogError:
            switch catalog {
            case .http(let status, _): return "HTTP \(status)"
            case .unreachable: return "coordinator unreachable"
            case .decodeFailed: return "unreadable catalog response"
            case .modelNotInCatalog, .downloadFailed, .insufficientDiskSpace, .ineligible: return "catalog error"
            }
        case let network as URLError:
            return "network error \(network.code.rawValue)"
        default:
            return "unexpected error"
        }
    }
}

/// Why an enrolled Autopilot model did not verify at start, as a closed category. The text never carries an error's
/// own description (a file name, a server body or a URL), and an enrolled ID is shown only when it is safe to print.
enum AutopilotInventoryRefusal: Equatable, Sendable {
    /// Not among this Mac's downloaded models.
    case notOnDisk
    /// Not offered by the catalog now: absent from it, marked inactive, or its build manifest is gone (404 / 410).
    case withdrawn
    /// In the catalog, but this Mac's memory, capabilities or engine cannot run the build.
    case notRunnableHere
    /// The local build is an older revision than the catalog's current one.
    case notCurrent
    /// The local build did not verify against the catalog's current build, or could not be read.
    case failedCheck
    /// The check itself could not complete now (network, catalog or manifest service): retry.
    case checkUnavailable
    /// Another process holds the build's write lease (an Autopilot download or update in progress).
    case busy

    var text: String {
        switch self {
        case .notOnDisk: "not downloaded on this Mac"
        case .withdrawn: "not offered by the network catalog now"
        case .notRunnableHere: "not runnable on this Mac"
        case .notCurrent: "an older build; download the current one"
        case .failedCheck: "the downloaded build failed verification"
        case .checkUnavailable: "could not be checked now; retry"
        case .busy: "being downloaded or updated by another process"
        }
    }

    init(verificationError error: any Error) {
        switch error {
        case is SelectedModelBusy:
            self = .busy
        case is URLError:
            self = .checkUnavailable
        case let catalog as ModelCatalogError:
            switch catalog {
            case .unreachable, .decodeFailed: self = .checkUnavailable
            case .http(let status, _): self = [404, 410].contains(status) ? .withdrawn : .checkUnavailable
            case .modelNotInCatalog: self = .withdrawn
            case .ineligible: self = .notRunnableHere
            case .insufficientDiskSpace: self = .failedCheck
            case .downloadFailed(let detail):
                // `ModelDownloader.verifySelectedModel`'s fixed openings.
                if detail.hasPrefix("Selected model is missing") { self = .notOnDisk }
                else if detail.hasPrefix("Selected revision is not current") { self = .notCurrent }
                else { self = .failedCheck }
            }
        default:
            self = .failedCheck
        }
    }

    /// At most this many models are named; the rest are counted.
    static let maximumNamed = 12

    /// The enrolled ID when it is safe to print (`isSafeToShow`). Anything else is never echoed.
    static func displayID(_ id: String) -> String {
        isSafeToShow(id) ? id : "an enrolled entry that is not a model ID (not shown)"
    }

    /// An ALLOW pattern for catalog-style model IDs, `^[A-Za-z0-9][A-Za-z0-9._-]{0,63}(/[A-Za-z0-9][A-Za-z0-9._-]{0,127})?$`
    /// without "..": a name, or an organization and a name, each starting with a letter or digit. A path, a URL, an
    /// address, whitespace, control or non-ASCII characters never match.
    static func isSafeToShow(_ id: String) -> Bool {
        let segments = id.split(separator: "/", omittingEmptySubsequences: false)
        guard (1...2).contains(segments.count), !id.contains("..") else { return false }
        for (index, segment) in segments.enumerated() {
            let bytes = Array(segment.utf8)
            guard (1...(index == 0 ? 64 : 128)).contains(bytes.count), isAlphanumeric(bytes[0]),
                  bytes.allSatisfy({ isAlphanumeric($0) || [UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "-")].contains($0) })
            else { return false }
        }
        return true
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    /// "a (not offered by the network catalog now); b (could not be checked now; retry)", safe IDs sorted, then
    /// one count for unsafe IDs and one for any past `maximumNamed`.
    static func details(_ refusals: [(id: String, refusal: AutopilotInventoryRefusal)]) -> String {
        let safe = refusals.filter { isSafeToShow($0.id) }.sorted { $0.id < $1.id }
        var parts = safe.prefix(maximumNamed).map { "\($0.id) (\($0.refusal.text))" }
        if safe.count > maximumNamed { parts.append("\(safe.count - maximumNamed) more") }
        let hidden = refusals.count - safe.count
        if hidden > 0 {
            parts.append("\(hidden) enrolled \(hidden == 1 ? "entry" : "entries") that \(hidden == 1 ? "is" : "are") "
                + "not a model ID (not shown)")
        }
        return parts.joined(separator: "; ")
    }
}
