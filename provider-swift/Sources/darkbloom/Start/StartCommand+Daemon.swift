// Start daemon install: resolve the model selection, then register + kick the
// launchd background service (the interactive-picker -> launchd path).
import Foundation
import ArgumentParser
import ProviderCore
#if canImport(Darwin)
import Darwin
#endif

extension Start {
    // MARK: - Daemon (interactive picker → launchd)

    internal mutating func launchDaemon(
        snapshot: RuntimeSnapshot,
        config: ProviderConfig,
        coordinatorURL: String,
        configPath: URL?,
        runtimeCapabilities: Set<ProviderRuntimeCapability>,
        scheduleEdit: (current: ScheduleSettings, draft: ScheduleSettings)? = nil,
        bootSecuritySnapshot: BootSecuritySnapshot = .live(),
        serving resolved: StartServing? = nil,
        enforcedReleaseNetwork: Bool = ServiceLaunchCheck.enforcedInThisBuild
    ) async throws {
        let serving = resolved ?? servingFromFlags
        try Self.refuseBothModeCoResidencyIfEnforced(serving, enforced: enforcedReleaseNetwork)
        // Run critical checks before downloading models or prompting.
        try runPreflightChecks(snapshot: snapshot, bootSecurity: bootSecuritySnapshot)

        // Offer account linking before the model picker.
        await offerInlineLogin(coordinatorURL: coordinatorURL)

        let enableAutopilot = try resolveAutopilotChoice(config, mode: serving.mode)
        let selection = try await Self.prepareModelSelection(autopilot: enableAutopilot,
            select: {
                try await selectStartupModels(snapshot: snapshot, config: config,
                    coordinatorURL: coordinatorURL, runtimeCapabilities: runtimeCapabilities,
                    autopilot: enableAutopilot)
            }, inventory: { selected in
                try await downloadedAutopilotInventory(snapshot: snapshot, coordinatorURL: coordinatorURL,
                    runtimeCapabilities: runtimeCapabilities, selectedStartupModels: selected)
            })
        let selectedModelIDs = selection.hostedModels

        var idleMinutes = config.backend.idleTimeoutMins
        _ = try await Self.installDaemonWithEnforcement(
            resolve: { serving },
            enforced: enforcedReleaseNetwork,
            save: { serving in
                // Do not persist the schedule until model selection has succeeded.
                // Reload under the config lock so unrelated edits survive the wizard.
                if let scheduleEdit {
                    try scheduleEdit.draft.save(configPath: snapshot.configPath.path, expected: scheduleEdit.current)
                }
                // How this Mac serves, likewise saved only once model selection has succeeded.
                try saveServingChoice(serving)
            },
            drain: { _ in
                // Idle-memory policy: asked on the same interactive path as the model
                // picker (never for --model/--all/relaunch), with the CURRENT policy as
                // the Enter default. `--idle-timeout` already answered it in `run()`.
                if model.isEmpty, !all, idleTimeout == nil {
                    idleMinutes = try promptIdleUnloadPolicy(
                        current: idleMinutes,
                        selectedModelIDs: selectedModelIDs,
                        snapshot: snapshot)
                }

                // Resolve selection before closing admission; a cancelled picker never
                // disturbs the existing provider. Keep the update lease through install.
                try Task.checkCancellation()
                let look = DarkbloomCommandLook.forCommand()
                let replacement = try await look.working("Draining accepted requests") {
                    try await ServiceDrain.prepare(options: drain, state: ServiceDrain.soloProviderState(), withConfigurationChange: { setup in
                        try ProviderModelSelection.withReplacement(selectedModelIDs, configPath: snapshot.configPath,
                            fallbackConfig: config, body: setup)
                    })
                }
                return { replacement.release() }
            },
            install: { serving in
                let look = DarkbloomCommandLook.forCommand()
                let endpoint = serving.launchAgentEndpoint
                try await look.working("Starting the provider service") {
                    try await Self.completeDaemonReplacement(autopilot: enableAutopilot,
                        models: selection.autopilotModels ?? selectedModelIDs,
                        configPath: configOptions.config) {
                        try LaunchAgent.installAndStart(
                            coordinatorURL: coordinatorURL,
                            models: selectedModelIDs,
                            configPath: configPath,
                            localEndpoint: endpoint
                        )
                    }
                }
            }
        )

        let autoRestartOn = config.provider.autoRestart
        Self.armRecoveryWatchdog(autoRestart: autoRestartOn, configPath: snapshot.configPath)

        let logPath = LaunchAgent.logPath().path
        print("Provider started as background service.")
        print(ScheduleSettings(config: config).summary())
        print("  Models:  \(selectedModelIDs.count)")
        for id in selectedModelIDs {
            print("    \(id)")
        }
        if enableAutopilot {
            print("  Autopilot: enrolled (Experimental; shadow rollout by default)")
            print("  Reporting downloaded network models; your selected startup and memory preferences apply.")
            print("  Enrollment is not activation. Run `\(BuildEnvironment.current.cliName) autopilot status` for the current mode.")
            print("  Manage: \(BuildEnvironment.current.cliName) autopilot status | pause | disable")
        }
        print("  Memory:  \(IdleUnloadPolicy.describe(minutes: idleMinutes)) - `\(BuildEnvironment.current.cliName) idle` to change")
        for line in serving.summaryLines { print(line) }
        print("  Logs:    \(logPath)")
        if autoRestartOn {
            print("  Recovery: auto-restart on (relaunches ~5 min after a crash)")
        }
        print()
        print("  \(BuildEnvironment.current.cliName) stop     Stop the provider")
        print("  \(BuildEnvironment.current.cliName) restart  Restart with the current selection")
        print("  \(BuildEnvironment.current.cliName) status   Check status")
    }

    /// Resolves and validates the serving mode before any config persistence, provider drain, or service replacement.
    /// In release builds (`enforced`), single-Mac `Both` mode is refused before `save`, `drain`, or `install` run.
    @discardableResult
    static func installDaemonWithEnforcement(
        resolve: () throws -> StartServing,
        enforced: Bool = ServiceLaunchCheck.enforcedInThisBuild,
        save: (StartServing) throws -> Void,
        drain: (StartServing) async throws -> (() -> Void),
        install: (StartServing) async throws -> Void
    ) async throws -> StartServing {
        let serving = try resolve()
        try refuseBothModeCoResidencyIfEnforced(serving, enforced: enforced)
        try save(serving)
        let releaseDrain = try await drain(serving)
        defer { releaseDrain() }
        try await install(serving)
        return serving
    }

    /// Arms the crash-recovery watchdog (relaunches ~5 min after a crash; `stop` disarms, `auto_restart = false` opts
    /// out, including disarming a watchdog left loaded by a previous opted-in config). Best-effort.
    static func armRecoveryWatchdog(autoRestart: Bool, configPath: URL) {
        switch WatchdogAgent.rearmAction(autoRestartEnabled: autoRestart, isLoaded: WatchdogAgent.isLoaded()) {
        case .arm:
            do {
                try WatchdogAgent.installAndStart(configPath: configPath)
            } catch {
                printError("note: could not install crash-recovery watchdog: \(error)")
            }
        case .disarm:
            try? WatchdogAgent.stop()
        case nil:
            break
        }
    }

    // MARK: - Idle-memory policy prompt

    /// Three-way menu (always ready / free after 60 min / custom window). Enter
    /// keeps the current policy. Persists only when the answer differs from the
    /// pinned config value, then returns the effective minutes. Non-TTY stdin
    /// or stdout skips the prompt and keeps `current`: scripts never block here,
    /// nor does `darkbloom local | …`, whose menu nobody would see.
    internal func promptIdleUnloadPolicy(
        current: UInt64,
        selectedModelIDs: [String],
        snapshot: RuntimeSnapshot,
        readInput: () -> String? = { readLine() }
    ) throws -> UInt64 {
        guard isatty(STDIN_FILENO) != 0, isatty(STDOUT_FILENO) != 0 else { return current }

        // Resident footprint of the selection (upper bound: max_model_slots may
        // keep fewer resident). Unfiltered scan so a too-big-for-RAM model still
        // has a size; nil when any selected model is unknown on disk.
        let allLocal = snapshot.hardware.map { ModelScanner.scanAllModels(hardwareInfo: $0) } ?? []
        let memoryByID = Dictionary(
            allLocal.map { ($0.id, $0.estimatedMemoryGb) }, uniquingKeysWith: { first, _ in first })
        let sizes = selectedModelIDs.compactMap { memoryByID[$0] }
        let holdsGb: Double? = sizes.count == selectedModelIDs.count && !sizes.isEmpty
            ? sizes.reduce(0, +) : nil

        print(IdleUnloadPolicy.menu(holdsGb: holdsGb, currentMinutes: current))

        let minutes = Self.resolveIdlePolicyAnswer(
            current: current,
            readInput: readInput,
            emit: { print($0, terminator: "") })

        let result = try setIdleUnloadMinutes(minutes, configPath: configOptions.config)
        print("  Memory when idle: \(IdleUnloadPolicy.describe(minutes: minutes))"
            + (result.changed ? " (saved)" : ""))
        print()
        return minutes
    }

    /// The menu dialogue after the menu text is on screen, as a pure function
    /// of the operator's keystrokes: `readInput` yields one line per prompt
    /// (nil = EOF), `emit` receives every prompt/complaint. Rules:
    ///   * blank answer keeps the current policy (Enter = the bracketed default)
    ///   * 1 → always ready (0), 2 → free after 60 min, 3 → ask for minutes
    ///   * the custom default is the current window, or 60 when the box is
    ///     currently always-ready (there is no "current window" to keep)
    ///   * three bad answers, or EOF, fall back to the default in force
    static func resolveIdlePolicyAnswer(
        current: UInt64,
        readInput: () -> String?,
        emit: (String) -> Void
    ) -> UInt64 {
        let fallback = IdleUnloadPolicy.defaultChoice(currentMinutes: current)
        var choice: IdleUnloadPolicy.MenuChoice = fallback
        for attempt in 0..<3 {
            emit("  Choice [\(IdleUnloadPolicy.menuNumber(fallback))]: ")
            guard let line = readInput() else { break } // EOF: keep current
            if let parsed = IdleUnloadPolicy.parseChoice(line, fallback: fallback) {
                choice = parsed
                break
            }
            if attempt < 2 { emit("  Please enter 1, 2 or 3.\n") }
        }

        switch choice {
        case .alwaysReady:
            return IdleUnloadPolicy.alwaysReadyMinutes
        case .freeWhenIdle:
            return IdleUnloadPolicy.defaultMinutes
        case .custom:
            let customDefault = current == IdleUnloadPolicy.alwaysReadyMinutes
                ? IdleUnloadPolicy.defaultMinutes : current
            for attempt in 0..<3 {
                emit("  Minutes without requests before unloading [\(customDefault)]: ")
                guard let line = readInput() else { break }
                if let parsed = IdleUnloadPolicy.parseMinutes(line, fallback: customDefault) {
                    return parsed
                }
                if attempt < 2 {
                    emit("  Please enter a whole number of minutes (1–\(IdleUnloadPolicy.maxMinutes)).\n")
                }
            }
            return customDefault
        }
    }

}
