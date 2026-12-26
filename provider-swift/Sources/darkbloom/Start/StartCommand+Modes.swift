// Start serving modes: Only me's standalone server (--local --here, or Only me's
// launchd child), launchd-foreground (coordinator + optional unified local
// endpoint), startup auto-update, and scheduled windows.
import Foundation
import ArgumentParser
import ProviderAppAttest
import ProviderCore
#if canImport(Darwin)
import Darwin
#endif

extension Start {
    /// Apply the same model gates before replacing a service and in its foreground child.
    static func foregroundSelection(
        _ models: [ModelInfo], config: ProviderConfig, overrides: [String], all: Bool,
        hardware: HardwareInfo?, capabilities: Set<ProviderRuntimeCapability>,
        local: Bool, localOnlyModelIDs: Set<String> = []
    ) -> (servable: [ModelInfo], skipped: [String]) {
        let selected = advertisedModels(from: models, config: config, modelOverrides: overrides,
            includeDisabled: all, runtimeCapabilities: capabilities, hardware: hardware,
            networkOnly: !local, localOnlyModelIDs: localOnlyModelIDs)
        if local { return locallyServable(selected, mtpMode: config.backend.mtpMode) }
        return (offeredOnNetwork(selected), [])
    }

    struct ReplacementRuntime: Sendable {
        let hardware: HardwareInfo
        let capabilities: Set<ProviderRuntimeCapability>
    }

    @TaskLocal static var testReplacementRuntime: ReplacementRuntime?

    static func replacementBlocked(_ ids: [String], config: ProviderConfig, path: URL, local: Bool) -> Bool {
        FlashNextLoadRefusal.onlyRefused(ids, config: config, path: path) { models in
            let runtime: ReplacementRuntime? = {
                #if DEBUG
                if let testReplacementRuntime { return testReplacementRuntime }
                #endif
                guard let hardware = try? HardwareDetector.detect() else { return nil }
                // Avoid binding MLX on watchdog ticks for ordinary ungated models.
                let gated = models.contains { !ModelRuntimeRequirements.requiredCapabilities(
                    for: $0.id, modelType: $0.modelType).isEmpty }
                return ReplacementRuntime(hardware: hardware, capabilities: gated
                    ? ProviderRuntimeCapabilityDetector.detectLive(hardware: hardware) : [])
            }()
            guard let runtime else { return false }
            let caps = GLM5NextLocalServing.gatingCapabilities(runtime.capabilities, mode: config.backend.mtpMode)
            // Recovery is synchronous and offline; use the last persisted catalog exclusions.
            let excluded: Set<String> = local ? [] : LocalOnlyCatalogStore.read(from: path.deletingLastPathComponent())
            let fitting = models.filter { $0.estimatedMemoryGb <= Double(runtime.hardware.memoryAvailableGb) }
            return !foregroundSelection(fitting, config: config, overrides: [], all: true,
                hardware: runtime.hardware, capabilities: caps, local: local, localOnlyModelIDs: excluded).servable.isEmpty
        }
    }

    // MARK: - Standalone (--local)

    internal func runLocalStandalone(
        snapshot: RuntimeSnapshot,
        config: ProviderConfig,
        runtimeCapabilities: Set<ProviderRuntimeCapability>,
        bootSecuritySnapshot: BootSecuritySnapshot = .live(),
        serving resolved: StartServing? = nil
    ) async throws {
        let serving = resolved ?? servingFromFlags
        // The resolved address, which `[local]` may set, shadows `Start.port` and `Start.bind` (the flags alone).
        let (port, bind) = (serving.port, serving.bind)
        if serving.noAuth {
            try LocalBindPolicy.validateBind(host: bind, authRequired: false)
        }
        warnBootSecurity(snapshot: bootSecuritySnapshot, coordinatorEnforced: false)

        // v0.7.5 ONE ENGINE, fail loud: say why each model this server can't serve is skipped, and refuse to start
        // when nothing serveable remains — a silent empty catalog would 404 every request with no explanation.
        let (advertised, skipped) = Self.foregroundSelection(snapshot.models, config: config,
            overrides: model, all: all, hardware: snapshot.hardware, capabilities: runtimeCapabilities, local: true)
        for line in skipped { printError(line) }
        guard !advertised.isEmpty else {
            printError(Self.noModelToServe)
            throw ExitCode.failure
        }

        // Direct/local mode: mint (or reuse) a bearer token so the loopback
        // server isn't open to every local process / hostile webpage. --no-auth
        // opts out for trusted/airgapped loopback-only use.
        let token: String?
        if serving.noAuth {
            token = nil
        } else {
            token = try LocalEndpoint.loadOrCreateToken()
        }

        for line in localServerBanner(serving: serving, models: advertised, token: token) { print(line) }

        // A start that serves here runs under the AppKit host, which turns Ctrl-C into a drain
        // (`ProviderAppKitHost.shouldHost`); any other caller takes the same signals itself.
        #if os(macOS)
        let signals = ProviderAppKitHost.shouldHost(Darkbloom.commandLineArguments) ? nil
            : ProviderSignalHandler { _ = await ProviderTermination.shared.request() }
        defer { withExtendedLifetime(signals) {} }
        #endif

        // `--here` takes this Mac's one serving lock from the background service: say what stops.
        if here, let line = Self.hereStopsLine(DaemonStateFile.read()) { print(line) }

        // Lock acquisition and exact legacy-artifact housekeeping are one
        // ordered operation shared with coordinator-connected foreground mode.
        try await ServiceDrain.prepareForegroundReplacement(options: drain)
        try ProcessLifecycle.acquireMediaServingLock()
        ProcessLifecycle.preventSystemSleep()
        defer { ProcessLifecycle.releaseSingleInstanceLock() }

        // NOTE: no LegacyCompiledDecodeGate here anymore — the standalone
        // server constructs no legacy engine as of v0.7.5 (CBv2 compiled
        // decode has its own path and needs no process-global latch).
        let server = StandaloneServer(
            config: StandaloneServerConfig(
                port: port,
                host: bind,
                maxCachedModels: Int(clamping: config.backend.maxModelSlots),
                authToken: token,
                runtimeCapabilities: runtimeCapabilities,
                hardware: snapshot.hardware,
                engineV2MaxConcurrent: config.backend.engineV2MaxConcurrentIsExplicit
                    ? config.backend.engineV2MaxConcurrent : nil,
                engineV2MaxConcurrentByModel: config.backend.engineV2MaxConcurrentByModel,
                engineV2KVBackend: config.backend.engineV2KVBackend,
                engineV2KVBackendByModel: config.backend.engineV2KVBackendByModel,
                engineV2KVQuantization: config.backend.engineV2KVQuantization,
                engineV2KVQuantizationByModel: config.backend.engineV2KVQuantizationByModel,
                engineV2KVCheckpointQuantization: config.backend.engineV2KVCheckpointQuantization,
                engineV2KVCheckpointQuantizationByModel: config.backend.engineV2KVCheckpointQuantizationByModel,
                prefillDeadlineMode: config.backend.prefillDeadlineMode,
                mtpMode: config.backend.mtpMode,
                mtpDrafterPath: config.backend.mtpDrafterPath,
                mtpAcceptance: config.backend.mtpAcceptance,
                mtpAcceptanceByModel: config.backend.mtpAcceptanceByModel,
                coordinatorURL: config.coordinator.url,
                router: Self.onlyMeRouter(config: config, configFile: snapshot.configPath, coordinatorURL: coordinatorURL),
                regrowIdleUnload: config.backend.regrowIdleUnload
            ),
            models: advertised
        )
        guard try await startOnlyMeServer(server, config: config, serving: serving) else { return }

        // Publish discovery metadata so a same-machine client (and
        // `darkbloom local`) can find + authenticate to this server. Removed on
        // exit; the token file persists so the token survives restarts.
        let info = LocalEndpoint.Info(
            host: bind,
            port: port,
            apiKey: token ?? "",
            version: ProviderCore.version,
            pid: ProcessInfo.processInfo.processIdentifier,
            updatedAt: ISO8601DateFormatter().string(from: Date())
        )
        try? LocalEndpoint.writeInfo(info)
        defer { LocalEndpoint.removeInfo() }

        // `--opencode` / `--hermes`: set the tools up for this server, beside it; whatever happens there, it serves.
        setUpToolsBesideLocalServer(info, serving: serving, coordinatorURL: coordinatorURL ?? config.coordinator.url)

        // The optional fan helper receives a renewable activity lease only
        // after the server has successfully bound, and only for the lifetime
        // of the actual Hummingbird service task. A stopped/crashed local
        // server therefore releases fan control.
        await withFanActivityLease(providerVersion: ProviderCore.version) {
            await server.waitUntilStopped()
        }
        // On the way out of `--here`: what serves now.
        if here { print(Self.hereEndedLine(saved: (try? savedLocalSettings(configPath: configOptions.config))?.mode)) }
    }

    /// The coordinator-less server's banner: how it serves, where, and with which models. No start screen prints the
    /// key (`token` only says whether there is one): `darkbloom local` shows it.
    func localServerBanner(serving: StartServing, models: [ModelInfo], token: String?) -> [String] {
        let cli = BuildEnvironment.current.cliName
        var lines = ["\(cli) \(ProviderCore.version) (local / direct mode)",
                     "Serving: " + LocalFirstWords.serving(mode: .local, meFirst: false, idleMinutes: 0)]
        lines += ["Preparing local server on \(serving.bind):\(serving.port)", "Models: \(models.count)"]
        lines += models.map { "  \($0.id) (\(String(format: "%.1f", $0.estimatedMemoryGb)) GB)" }
        lines += ["", "OpenAI-compatible endpoint:", "  base URL: \(serving.baseURL)"]
        if token != nil {
            lines += ["  API key:  `\(cli) local` shows it",
                      "  Your requests: " + LocalFirstWords.requests(route: serving.route,
                                                                     accountKeySaved: serving.accountKeySaved ?? false)]
        } else {
            lines += ["  API key:  (auth disabled — --no-auth)",
                      "  Requests: this Mac only. Without a local key nothing is passed on to your other Macs or the "
                        + "network."]
        }
        return lines + ["", "  Shareable any time with: \(cli) local", ""]
    }

    /// The models this Mac's own server serves (every one through engine v2), and a line for each other one: why it
    /// is skipped.
    static func locallyServable(_ selected: [ModelInfo], mtpMode: MTPMode) -> (servable: [ModelInfo], skipped: [String]) {
        let available = selected.filter { !FlashNextLoadRefusal.blocks($0) }
        let (adapted, unsupported) = GLM5NextLocalQualification.partition(available)
        var skipped = unsupported.map { dropped in
            "Skipping \(dropped.id): " + (GLM5NextLocalQualification.localSelectionRefusal(model: dropped)
                ?? "model_type '\(dropped.modelType ?? "unknown")' has no engine-v2 adapter (v0.7.5 serves everything "
                + "through engine v2)")
        }
        for model in selected where FlashNextLoadRefusal.blocks(model) {
            skipped.append("Skipping \(model.id): \(FlashNextLoadRefusal.code): \(FlashNextLoadRefusal.message)")
        }
        let (servable, withoutNativeMTP) = GLM5NextLocalServing.partition(adapted, mode: mtpMode)
        skipped += withoutNativeMTP.map {
            "Skipping \($0.id): GLM serves only with its embedded MTP, which is on by default; remove backend mtp_mode = "
                + "\"off\" and leave DARKBLOOM_CBV2_MTP enabled"
        }
        return (servable, skipped)
    }

    /// When no model can serve: where to see them, and how to get one.
    static var noModelToServe: String {
        let cli = BuildEnvironment.current.cliName
        return "No model to serve yet. See them: `\(cli) models catalog`. Get one: `\(cli) models download <id>`, then "
            + "`\(cli) start`."
    }

    /// What `--here` stops: the background service running now; nil when none runs.
    static func hereStopsLine(_ state: DaemonState?, alive: (Int32) -> Bool = { daemonProcessAlive(pid: $0) }) -> String? {
        guard let state, state.pid != ProcessInfo.processInfo.processIdentifier, alive(state.pid) else { return nil }
        let what = state.servesOnlyItsOwner ? "Only me's background service" : "Darkbloom network serving"
        return "\(what) stops while this runs; it starts again with `\(BuildEnvironment.current.cliName) start`."
    }

    /// On the way out of `--here`: nothing serves now, and how to serve again.
    static func hereEndedLine(saved: LocalSettings.Mode?) -> String {
        "Only me in this terminal stopped; nothing serves on this Mac now. `\(BuildEnvironment.current.cliName) start` "
            + (saved.map { "serves it again as saved: \(LocalFirstWords.choice($0))." } ?? "serves it again.")
    }

    /// The coordinator-less server couldn't listen on its port within 5 seconds; `nextFree` is the port
    /// `start --port` would take instead, with `--solo` on a Mac in a two-Mac cluster (`paired`), which refuses it
    /// without.
    static func localServerBindFailure(bind: String, port: UInt16, nextFree: UInt16?, paired: Bool = false) -> String {
        let start = "\(BuildEnvironment.current.cliName) start\(paired ? " --solo" : "") --port"
        return "This Mac's local API couldn't listen on \(bind):\(port): another program may use port \(port). Free it, or "
            + (nextFree.map { "run `\(start) \($0)`." } ?? "name another with `\(start) <n>`.")
    }

    // MARK: - Foreground (invoked by launchd)

    internal func runForeground(
        snapshot: RuntimeSnapshot,
        hardware: HardwareInfo,
        config: ProviderConfig,
        coordinatorURL: String,
        runtimeCapabilities: Set<ProviderRuntimeCapability>,
        bootSecuritySnapshot: BootSecuritySnapshot = .live(),
        serving resolved: StartServing? = nil
    ) async throws {
        // Before anything of a running service is touched (`prepareForegroundReplacement`).
        try Self.requireServiceLaunch(.provider)
        let serving = resolved ?? servingFromFlags
        Qwen4NgramResidency.enforceMemoryResidencyForNetworkServing()
        let enforced = ServiceLaunchCheck.enforcedInThisBuild
        let panicHook = PanicHook.install(suppressCrashReports: enforced)
        if enforced, !panicHook.signalsInstalled {
            printError("Cannot serve the Darkbloom network: fatal crash handlers could not be installed.")
            throw ExitCode.failure
        }
        try Self.verifyMetalCaptureGuardIfEnforced(enforced: enforced)
        warnBootSecurity(snapshot: bootSecuritySnapshot, coordinatorEnforced: true)

        let localOnlyModelIDs = await LocalOnlyCatalogStore.resolve(
            coordinatorURL: coordinatorURL,
            configDirectory: snapshot.configPath.deletingLastPathComponent())

        // `SDKFeatureDefaults.servedModels` resolves this same selection at process start to decide the shipping
        // profile: change one, change the other.
        let usePinnedSelection = LaunchAgent.usesPinnedModelSelection(
            configPath: snapshot.configPath, launchManaged: LaunchAgent.isCurrentProcessJobOnce)
        let selectedModels = Self.foregroundSelection(snapshot.models, config: config,
            overrides: usePinnedSelection ? [] : model, all: usePinnedSelection ? false : all,
            hardware: hardware, capabilities: runtimeCapabilities, local: false, localOnlyModelIDs: localOnlyModelIDs).servable

        guard !selectedModels.isEmpty else {
            let localEligible = advertisedModels(
                from: snapshot.models,
                config: config,
                modelOverrides: usePinnedSelection ? [] : model,
                includeDisabled: usePinnedSelection ? false : all,
                runtimeCapabilities: runtimeCapabilities,
                hardware: snapshot.hardware,
                networkOnly: false
            ).filter {
                ModelRuntimeRequirements.isLocalOnly(
                    modelID: $0.id,
                    modelType: $0.modelType,
                    localOnlyModelIDs: localOnlyModelIDs)
            }
            if !localEligible.isEmpty {
                let ids = localEligible.map(\.id).joined(separator: ", ")
                printError("Selected model(s) are local-only and cannot serve on the Darkbloom network: \(ids).")
                printError("hint: serve local-only models with `\(BuildEnvironment.current.cliName) start --local`")
            } else {
                printError("No models selected.")
            }
            throw ExitCode.failure
        }

        try await ServiceDrain.prepareForegroundReplacement(options: drain)
        try ProcessLifecycle.acquireMediaServingLock()
        // A Mac whose boot security keeps Darkbloom serving off waits without
        // serving (`ProviderLoop.holdWithoutDarkbloomServing`): let it sleep.
        if bootSecuritySnapshot.servingRefusals.isEmpty { ProcessLifecycle.preventSystemSleep() }
        defer { ProcessLifecycle.finishConnectedServing() }
        // Only the lock holder is the serving process: record its start
        // (previous_exit / start_reason) before any in-place update exec.
        ProviderProcessRun.begin()
        // This process serves the network: before any slot is built, its SSD
        // caches take a key held only in memory, never the persistent one.
        SSDCacheKeyScope.useProcessKeyForNetworkServing()
        ProviderProcessRun.logAppAttestEntitlementEvidence(context: "startup")
        // Before this process writes its own daemon state, including the
        // writes of a schedule wait.
        if AppAttestVerifiedMarker.seedFromPreviousRun() != nil {
            print("App Attest: seeded the verified marker from the previous provider's state")
        }

        let selectedIDs = Set(selectedModels.map(\.id))
        let autopilot = config.backend.modelAutopilot
        let inventory = autopilot.hasConsent
            ? snapshot.models.filter {
                autopilot.allows($0.id)
                    && ModelRuntimeRequirements.isNetworkEligible(
                        modelID: $0.id, modelType: $0.modelType,
                        localOnlyModelIDs: localOnlyModelIDs, available: runtimeCapabilities)
                    && Qwen4NetworkPolicy.flashNextWithheldReason($0) == nil
            } : []
        let combined = selectedModels + inventory.filter { !selectedIDs.contains($0.id) }
        let registrationRead = Self.registrationRead(of: selectedModels, autopilot: autopilot)
        let readOnce = registrationRead == nil ? Self.readOnce(for: selectedModels) : nil
        let (verified, modelHashes, modelHashFingerprints) = registrationRead == nil
            ? attachWeightHashes(
                to: combined, verifiedWeightHashesFile: VerifiedWeightHashStore.path(),
                readOnce: readOnce, chosen: selectedIDs)
            : (combined, hashes: [:], fingerprints: [:])
        let models = verified.filter { selectedIDs.contains($0.id) }
        // Saved consent: the Autopilot set is the persisted selection plus
        // every verified catalog build in the cache this Mac can run. Builds
        // hashed above join now; the provider verifies the others after
        // registration, so start time does not grow with the cache.
        let autopilotStart: AutopilotStartInventory? = autopilot.hasConsent && !config.coordinator.privateOnly
            ? await AutopilotStartInventory.load(settings: autopilot, coordinatorURL: coordinatorURL,
                configDirectory: snapshot.configPath.deletingLastPathComponent(),
                memoryGb: Double(hardware.memoryGb), runtimeCapabilities: runtimeCapabilities)
            : nil
        let autopilotInventory = autopilotStart?.inventory(from: verified) ?? verified.filter {
            autopilot.allows($0.id) && $0.weightHash?.isEmpty == false
        }
        let autopilotPending = autopilotStart?.pending(local: snapshot.models, hashed: Set(verified.map(\.id)))
        if let autopilotStart, let autopilotPending {
            print("  Autopilot set: \(autopilotInventory.count) verified, \(autopilotPending.models.count) cached build(s) to verify"
                + (autopilotStart.catalog == nil ? " (catalog unavailable: recorded downloads only)" : ""))
        }
        let runtimeHashes = (try? RuntimeHashReporter().report().coordinatorRuntimeHashes)
        let authToken = Self.providerToken(for: coordinatorURL)
        Self.confirmRunningRelease(coordinatorURL: coordinatorURL)

        if config.provider.autoUpdate {
            try await runStartupAutoUpdate(coordinatorURL: coordinatorURL)
        }

        // Arm crash recovery for the running daemon however it was launched
        // (manual start, login, or auto-update relaunch). Idempotent (skip when
        // already loaded → no churn on restarts) + best-effort.
        if config.provider.autoRestart, !WatchdogAgent.isLoaded() {
            try? WatchdogAgent.installAndStart(
                configPath: snapshot.configPath
            )
        }

        // A crash-loop KV-backend guard binds only the binary version that
        // tripped it, and a NEW version booting here is the fleet's
        // fix-delivery event. The version check in the engine factory
        // already keeps a mismatched record inert; deleting it too keeps
        // `status`/`doctor` from describing a guard that can never bind
        // again. A matching record is deliberately left alone — this
        // binary tripped it, so `.auto` keeps resolving contiguous.
        if let cleared = KVBackendGuardStore.clearIfStale(
            runningVersion: ProviderCore.version)
        {
            print(
                "Cleared stale crash-loop KV-backend guard from "
                    + "v\(cleared.providerVersion) (this binary is "
                    + "v\(ProviderCore.version)); backend selection resolves "
                    + "normally again.")
        }

        // ----- Telemetry: configure now so reconnect/inference/panic events flow. -----
        TelemetryClient.shared.configure(TelemetryClientConfig(
            coordinatorURL: coordinatorURL,
            source: .provider,
            authToken: authToken,
            version: ProviderCore.version
        ))

        var startupFields = bootSecurityTelemetryFields(bootSecuritySnapshot)
        startupFields["backend"] = .string("mlx-swift")

        TelemetryClient.shared.emit(
            kind: .log,
            severity: bootSecuritySnapshot.issues.isEmpty ? .info : .warn,
            message: "provider starting",
            fields: startupFields
        )

        let schedule: Schedule? = config.schedule.flatMap { Schedule.from(config: $0) }

        print("\(BuildEnvironment.current.cliName) \(ProviderCore.version)")
        print("Backend: mlx-swift")
        print("Config: \(describeConfigPath(snapshot))")
        print("Coordinator: \(coordinatorURL)")
        if let schedule {
            print("Schedule: \(schedule.describe())")
        } else {
            print("Schedule: always available")
        }
        print("Advertised models: \(models.count)")
        for m in models {
            print("  \(m.id) (\(String(format: "%.1f", m.estimatedMemoryGb)) GB)")
        }

        let localEndpointConfig = try Self.unifiedLocalEndpoint(serving: serving, config: config,
                                                                 settingsFile: snapshot.configPath,
                                                                 coordinatorURL: coordinatorURL)

        // A release build serves only over a TLS coordinator connection.
        try CoordinatorTransportPolicy.requireTLS(forServingURL: coordinatorURL)
        let loopConfig = ProviderLoopConfig(
            coordinatorURL: coordinatorURL,
            hardware: hardware,
            models: models,
            config: config,
            authToken: authToken,
            runtimeHashes: runtimeHashes,
            runtimeCapabilities: runtimeCapabilities,
            modelHashes: modelHashes,
            modelHashFingerprints: modelHashFingerprints,
            localEndpoint: localEndpointConfig,
            configPath: snapshot.configPath,
            autopilotInventory: autopilotInventory,
            autopilotPendingCandidates: autopilotPending,
            apnsRelayAvailable: Self.servingAPNsAvailable,
            localOnlyModelIDs: localOnlyModelIDs,
            readOnce: readOnce,
            registrationRead: registrationRead
        )

        do {
            if let schedule {
                try await runScheduled(
                    loopConfig: loopConfig, schedule: schedule,
                    configFileExists: snapshot.configFileExists)
            } else {
                let loop = try ProviderLoop(config: loopConfig)
                try await runProviderLoopWithFanLease(loop)
            }
        } catch {
            TelemetryClient.shared.emit(
                kind: .log,
                severity: .error,
                message: "provider loop terminated: \(error.localizedDescription)"
            )
            throw error
        }

        ProviderProcessRun.finish()
        await TelemetryClient.shared.shutdown()
    }

    /// Only me's local router: `[local]` from `config`, read again from `configFile` (the provider.toml the start loaded)
    /// when it changes. `--local` never registers with the coordinator, so a `self` request can't come back to it.
    static func onlyMeRouter(config: ProviderConfig, configFile: URL, coordinatorURL: String?) -> LocalRouterConfig {
        .host(local: config.local, settingsFile: configFile, coordinatorURL: coordinatorURL ?? config.coordinator.url,
              takesCoordinatorWork: false)
    }

    /// `models` less each Flash-Next row this network start does not offer, each
    /// reported with its reason (`Qwen4NetworkPolicy.flashNextWithheldReason`:
    /// a release build offers Flash-Next only where its memory-resident quote fits).
    static func offeredOnNetwork(
        _ models: [ModelInfo],
        withheldReason: (ModelInfo) -> String? = Qwen4NetworkPolicy.flashNextWithheldReason,
        report: (String) -> Void = { print($0) }
    ) -> [ModelInfo] {
        models.filter { model in
            guard let reason = withheldReason(model) else { return true }
            report("Not offered on the Darkbloom network: \(reason).")
            return false
        }
    }

    /// Whether the loops this process serves have an APNs producer: a start the AppKit host runs registers for APNs
    /// itself (`InProcessAPNsRegistration`), so each loop it starts, solo or cluster member, waits for the device token,
    /// answers code-identity pushes and reconnects for a late token, as 0.10.28's do (`ProviderLoopConfig.apnsRelayAvailable`).
    static var servingAPNsAvailable: Bool {
        #if os(macOS)
        return InProcessAPNsRegistration.shared.isActive
        #else
        return false
        #endif
    }

    static func verifyMetalCaptureGuardIfEnforced(
        enforced: Bool, verify: () throws -> MetalCaptureGuard.VerifiedDevice = MetalCaptureGuard.verifyNativeMetalDevice
    ) throws {
        guard enforced else { return }
        do {
            _ = try verify()
        } catch {
            printError("Cannot serve the Darkbloom network: Metal capture verification failed (\(error)).")
            throw ExitCode.failure
        }
    }

    /// The unified local API of a provider that serves Darkbloom and its owner (Both); nil for the Darkbloom network
    /// only, which then binds nothing and creates no key. Reuses the same persistent bearer token and address as
    /// `--local`; `--no-auth` opts out of the token (trusted/airgapped only). Its router reads `[local] route` again
    /// from `settingsFile`, the provider.toml the start loaded, when it changes.
    static func unifiedLocalEndpoint(
        serving: StartServing, config: ProviderConfig, settingsFile: URL, coordinatorURL: String,
        loadToken: () throws -> String = { try LocalEndpoint.loadOrCreateToken() }
    ) throws -> LocalInferenceHTTPConfig? {
        guard serving.mode == .both else { return nil }
        // FAIL CLOSED: if auth is requested (no --no-auth) but the token
        // can't be created/read, abort rather than silently opening the
        // endpoint unauthenticated — otherwise an unwritable ~/.darkbloom
        // would expose it (especially under --bind 0.0.0.0). Mirrors --local.
        let token: String?
        if serving.noAuth {
            // Non-loopback `--no-auth` binds on an already-installed Both plist
            // are refused in `ProviderLoop.startLocalEndpoint`, keeping
            // coordinator serving online while recording the local API failure.
            token = nil
        } else {
            do {
                token = try loadToken()
            } catch {
                printError("Cannot start --local-endpoint: failed to create the local API token (\(error)). Fix ~/\(BuildEnvironment.current.installDirectoryName) permissions, or pass --no-auth for a trusted/airgapped setup.")
                throw ExitCode.failure
            }
        }
        print("Local endpoint: \(serving.baseURL)\(token != nil ? "  (API key from `\(BuildEnvironment.current.cliName) local`)" : "  (auth disabled: requests stay on this Mac)")")
        return LocalInferenceHTTPConfig(
            host: serving.bind, port: serving.port, authToken: token,
            router: .host(local: config.local, settingsFile: settingsFile, coordinatorURL: coordinatorURL,
                          takesCoordinatorWork: true))
    }

    /// A provider that launchd runs relaunches through launchd, as the
    /// background update does; a foreground provider keeps the in-place exec.
    private func runStartupAutoUpdate(coordinatorURL: String) async throws {
        if ProcessInfo.processInfo.environment["DARKBLOOM_NO_UPDATE_CHECK"] != nil {
            return
        }
        print("Checking for provider update...")
        let updater = SelfUpdater(coordinatorBaseURL: coordinatorURL)
        switch await updater.update() {
        case .alreadyUpToDate:
            return
        case .updated(let from, let to):
            print("Updated provider: v\(from) -> v\(to). Restarting into new binary...")
            do {
                try updater.prepareCandidateLaunch(
                    operation: "startup-update-exec"
                )
                try ProcessLifecycle.restartAfterUpdate()
            } catch {
                try? updater.cancelPendingCandidateAttempt(
                    operation: "startup-exec-failure")
                throw error
            }
        case .restartRequired(let from, let to):
            print("Provider v\(to) is already installed (running v\(from)); restarting into it...")
            do {
                try updater.prepareCandidateLaunch(
                    operation: "startup-candidate-exec"
                )
                try ProcessLifecycle.restartAfterUpdate()
            } catch {
                try? updater.cancelPendingCandidateAttempt(
                    operation: "startup-exec-failure")
                throw error
            }
        case .quarantined(let version, let reason):
            printError("auto-update skipped: v\(version) is quarantined on this Mac (\(reason))")
        case .busy(let reason):
            printError("auto-update skipped: another update/recovery operation is active (\(reason))")
        case .cancelled(let reason):
            printError("auto-update cancelled: \(reason)")
        case .checkFailed(let failure):
            printError("auto-update skipped: update check failed: \(failure.reason)")
        case .downloadFailed(let reason):
            printError("auto-update skipped: \(reason)")
        case .hashMismatch(let expected, let got):
            printError("auto-update skipped: bundle hash mismatch (expected \(expected), got \(got))")
        case .replaceFailed(let reason):
            printError("auto-update skipped: \(reason)")
        }
    }

    private func runScheduled(
        loopConfig: ProviderLoopConfig,
        schedule: Schedule,
        configFileExists: Bool
    ) async throws {
        var selection = ScheduledWindowSelection(startup: loopConfig, configFileExists: configFileExists)
        while !Task.isCancelled {
            await installIdleScheduleTerminationHandler()
            if await ProviderTermination.shared.terminationRequested {
                _ = await ProviderTermination.shared.request()
                return
            }
            if !schedule.isActiveNow() {
                selection.noteWaitsForWindow()
                let wait = schedule.durationUntilNextActive()
                print("Outside availability schedule; next window opens in \(formatDuration(wait)).")
                if try await waitOutsideSchedule(seconds: wait, coordinatorURL: loopConfig.coordinatorURL) { return }
                continue
            }

            let windowStart = Date()
            guard let timing = ScheduledWindowTiming(schedule: schedule, at: windowStart) else { continue }
            let windowEnd = timing.end
            let windowConfig = try selection.nextWindowConfiguration()
            // Selection validation may hash several large models. Keep the
            // original window end rather than starting a full timer afterward.
            guard schedule.isActiveNow(), windowEnd.map({ $0.timeIntervalSinceNow > 0 }) ?? true else { continue }
            let loop = try ProviderLoop(config: windowConfig)
            guard schedule.isActiveNow(), windowEnd.map({ $0.timeIntervalSinceNow > 0 }) ?? true else { continue }
            if let windowEnd {
                print("Availability window active for \(formatDuration(windowEnd.timeIntervalSinceNow)).")
            } else {
                print("Availability windows cover the full week; serving continuously.")
            }
            let outcome = try await ScheduledWindowServing.run(until: windowEnd) {
                try await runProviderLoopWithFanLease(loop)
            }
            if outcome == .windowClosed {
                print("Availability window closed; disconnected until the next scheduled window.")
            }
            if await loop.hasPersistedModelSwitch { selection.notePersistedSwitch() }
            if let numbers = await loop.registrationNumbers { selection.noteRegistrationNumbers(numbers) }
            selection.noteAutopilotCachedBuilds(await loop.autopilotCachedBuildHashes)
        }
    }

    private func runProviderLoopWithFanLease(_ loop: ProviderLoop) async throws {
        await ProviderTermination.shared.install {
            // CLI drains already disarmed recovery. A late old-process signal
            // must not stop a watchdog newly armed by the replacement CLI.
            let commandDriven = await loop.lifecycleIsCommandDriven()
            if !commandDriven { try? WatchdogAgent.stop() }
            // Preserve configured login startup for ordinary OS termination;
            // only explicit CLI stop/restart disables it persistently.
            let drained = await loop.drainAndShutdown(timeoutSeconds: ProviderTermination.timeoutSeconds)
            // AppKit may terminate as soon as this returns true; record the
            // clean exit here rather than only after `run()` unwinds.
            if drained {
                if await loop.lifecycleIsCommandDriven() { ProviderProcessRun.noteLifecycleCommand() }
                ProviderProcessRun.finish()
            }
            return drained
        }
        try await withFanActivityLease(providerVersion: ProviderCore.version) {
            try await loop.run()
        }
        if await loop.lifecycleIsCommandDriven() { ProviderProcessRun.noteLifecycleCommand() }
    }

}
