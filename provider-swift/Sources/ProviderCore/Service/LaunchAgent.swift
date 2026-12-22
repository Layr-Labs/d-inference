/// LaunchAgent -- launchd user agent management for the Darkbloom provider.
///
/// The provider runs only after the user explicitly starts it (`darkbloom start`
/// or the app's "Go Online"). It auto-starts at login (RunAtLoad) so a rebooted
/// box re-attests without a manual start; crash recovery is delegated to the
/// separate `WatchdogAgent`. `darkbloom stop` unloads it AND persistently
/// disables it (`launchctl disable`), so a reboot/re-login does not resurrect a
/// provider the user explicitly stopped; `start` re-enables it.

import Foundation
import MLXLMCommon
import ProviderAppAttest

public enum LaunchAgent: Sendable {

    public static let label = BuildEnvironment.current.launchAgentLabel

    // MARK: - Paths

    /// Path to the launchd plist: ~/Library/LaunchAgents/io.darkbloom.provider.plist
    public static func plistPath() -> URL {
        LaunchctlControl.homeDirectory()
            .appendingPathComponent("Library/LaunchAgents")
            .appendingPathComponent("\(label).plist")
    }

    /// Path to the provider log file: ~/.darkbloom/provider.log
    public static func logPath() -> URL {
        BuildEnvironment.current.installDirectory(home: LaunchctlControl.homeDirectory())
            .appendingPathComponent("provider.log")
    }

    // MARK: - Queries

    /// Whether the plist file exists on disk.
    public static func isInstalled() -> Bool {
        FileManager.default.fileExists(atPath: plistPath().path)
    }

    /// Whether the launchd service is currently loaded (registered with launchd).
    public static func isLoaded() -> Bool {
        isLoaded(label: label)
    }

    /// Single-Mac serving is set up on this Mac: its job is loaded (`stop` disables and unloads it; the plist stays on
    /// disk for `restart`), and it isn't a cluster member's job.
    public static func singleMacSetUp() -> Bool { isLoaded() && !installedJobIsClusterMember() }

    private static func isLoaded(label: String) -> Bool {
        LaunchctlControl.printSucceeds(label: label)
    }

    // MARK: - Install & Start

    /// Write the plist, load the service, and kickstart the process.
    ///
    /// If the service is already loaded it is unloaded first to pick up
    /// any plist changes. The plist is written with:
    ///   - KeepAlive = false (no auto-restart on crash; avoids racing the updater)
    ///   - RunAtLoad = true (auto-start when the GUI session loads, i.e. at login —
    ///     at boot on an auto-login box — so a rebooted provider re-attests via APNs
    ///     without a manual `darkbloom start`)
    ///   - ProcessType = Interactive (high priority for real-time inference)
    ///   - Nice = -5 (slight scheduling boost)
    ///
    /// - Parameters:
    ///   - coordinatorURL: WebSocket URL for the coordinator (ws:// or wss://).
    ///   - models: Model IDs to serve (passed as --model flags to `serve`).
    ///
    /// The idle-unload policy is deliberately NOT an argv flag: it lives in
    /// `[backend] idle_timeout_mins` so `darkbloom idle` + `darkbloom restart`
    /// can change it without rewriting this plist. (Pre-v0.8.14 plists carried
    /// `--idle-timeout`; `start --foreground` still parses it as a fallback.)
    /// Options for the unified local OpenAI endpoint (serve the public fleet AND
    /// a local endpoint off the same loaded models). `enabled == false` keeps the
    /// daemon coordinator-only.
    public struct LocalEndpointOptions: Sendable {
        public let enabled: Bool
        public let port: UInt16
        public let bind: String
        public let noAuth: Bool
        public init(enabled: Bool = false, port: UInt16 = BuildEnvironment.current.defaultLocalPort, bind: String = "127.0.0.1", noAuth: Bool = false) {
            self.enabled = enabled
            self.port = port
            self.bind = bind
            self.noAuth = noAuth
        }
    }

    public static func installAndStart(
        coordinatorURL: String,
        models: [String] = [],
        configPath: URL? = nil,
        localEndpoint: LocalEndpointOptions = LocalEndpointOptions(),
        clusterMember: Bool = false
    ) throws {
        // Determine the binary path (current executable)
        let binaryPath = currentExecutablePath()

        // If already loaded, unload first so we pick up plist changes.
        if isLoaded() {
            try unloadService()
        }

        try writePlist(
            binaryPath: binaryPath,
            coordinatorURL: coordinatorURL,
            models: models,
            configPath: configPath,
            localEndpoint: localEndpoint,
            clusterMember: clusterMember
        )
        try loadService()
    }

    /// Whether the installed provider job runs a cluster member (S18): its
    /// supervisor owns restarts' backoff and the coordinated update, so the
    /// watchdog must not update its binary on its own.
    public static func installedJobIsClusterMember(at path: URL = plistPath()) -> Bool {
        guard let data = try? Data(contentsOf: path),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let arguments = plist["ProgramArguments"] as? [String] else { return false }
        return isClusterMemberJob(arguments)
    }

    static func isClusterMemberJob(_ programArguments: [String]) -> Bool {
        programArguments.dropFirst().contains("--cluster-member")
    }

    /// The local-only selection is owned by the installed CLI arguments.
    public static func installedLocalModels() -> [String]? {
        guard let data = try? Data(contentsOf: plistPath()),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let arguments = plist["ProgramArguments"] as? [String], arguments.contains("--local") else { return nil }
        return arguments.indices.compactMap { index in
            arguments[index] == "--model" && index + 1 < arguments.count ? arguments[index + 1] : nil
        }
    }

    /// The port the installed single-Mac job serves its local API on (`localAPIPort(ofJob:)`); nil without a job, or
    /// for one that serves none.
    public static func installedLocalAPIPort(at path: URL = plistPath()) -> UInt16? {
        guard let data = try? Data(contentsOf: path),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let arguments = plist["ProgramArguments"] as? [String] else { return nil }
        return localAPIPort(ofJob: arguments)
    }

    /// The port a single-Mac job's arguments serve the local API on: its `--port`, else, for the `start --local` an
    /// older app wrote without one, the build's default (where it served with no `[local] port`). Nil for a job that
    /// serves no local API (neither `--local-endpoint` nor `--local`), and for a cluster's (`--cluster-member`,
    /// `--distributed`).
    static func localAPIPort(ofJob arguments: [String]) -> UInt16? {
        guard isSingleMacStartJob(arguments),
              arguments.contains("--local-endpoint") || arguments.contains("--local") else { return nil }
        guard let flag = arguments.lastIndex(of: "--port") else { return BuildEnvironment.current.defaultLocalPort }
        return flag + 1 < arguments.count ? UInt16(arguments[flag + 1]) : nil
    }

    /// Desktop local mode uses the same canonical launchd owner as network serving, on this Mac's local API port
    /// (`LocalAPIPort`), which the caller resolved. The caller must complete the normal drain and hold the lifecycle
    /// lock.
    public static func installLocalAndStart(models: [String], configPath: URL?, port: UInt16, bind: String,
                                            noAuth: Bool) throws {
        guard !isLoaded() else { throw LaunchAgentError.bootstrapFailed("Existing provider must be drained first") }
        let arguments = localProgramArguments(binaryPath: currentExecutablePath(), models: models,
                                              configPath: configPath, port: port, bind: bind, noAuth: noAuth)
        let contents = makeServicePlist(label: label, programArguments: arguments,
            logPath: logPath().path, environment: ProcessInfo.processInfo.environment)
        try FileManager.default.createDirectory(at: plistPath().deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: contents, format: .xml, options: 0)
            .write(to: plistPath(), options: .atomic)
        try loadService()
    }

    /// The local-only job's argv, without touching launchd or the filesystem: launchd's child (`--foreground`) serves
    /// only the local API on the port and address given, and never asks, probes or saves.
    static func localProgramArguments(binaryPath: String, models: [String], configPath: URL?, port: UInt16,
                                      bind: String, noAuth: Bool) -> [String] {
        var arguments = [binaryPath, "start", "--foreground", "--local", "--port", "\(port)", "--bind", bind]
        if noAuth { arguments.append("--no-auth") }
        for model in models { arguments += ["--model", model] }
        if let configPath { arguments += ["--config", configPath.standardizedFileURL.path] }
        return arguments
    }

    // MARK: - Stop

    /// Stop the provider: unload the launchd agent AND persistently disable it.
    ///
    /// `bootout` alone only deregisters the job from the current login session.
    /// The plist stays in ~/Library/LaunchAgents (it holds the model selection
    /// for `restart`), and launchd re-bootstraps everything in that directory at
    /// the next login/reboot — so with RunAtLoad=true the provider would come
    /// back even though the user explicitly stopped it. `launchctl disable`
    /// writes a per-user override that survives reboots; `loadService()`
    /// re-enables on the next `start`/`restart`.
    ///
    /// If the service is not loaded, the unload is a no-op but the disable
    /// still applies (covers a stop issued after a crash or partial install).
    public static func stop() throws {
        try disableAutomaticStartup()
        if isLoaded() {
            try unloadService()
        }
    }

    /// Fence login/reboot resurrection while the current process drains.
    public static func disableAutomaticStartup() throws {
        let result = LaunchctlControl.setEnabled(false, label: label)
        if !result.succeeded {
            throw LaunchAgentError.disableFailed(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    // MARK: - Restart

    /// Restart the provider in place, preserving the current model selection.
    ///
    /// This re-runs the EXISTING launchd plist (same coordinator URL and
    /// `--model` flags) — it never rewrites the plist or shows the model
    /// picker. Behaviour by state:
    ///   - loaded:    `launchctl kickstart -k` kills the running instance and
    ///                immediately relaunches it from the plist's ProgramArguments.
    ///   - installed: (plist on disk but not loaded) bootstrap + kickstart.
    ///   - neither:   throws — there is nothing to restart.
    public static func restart() throws {
        if isLoaded() {
            try kickstartInPlace(label: label)
            return
        }
        if isInstalled() {
            // Plist exists but the service isn't loaded — load + kickstart it.
            try loadService()
            return
        }
        throw LaunchAgentError.notInstalled
    }

    /// Called by the separate CLI only AFTER a successful drain (or explicit
    /// force). Reload the original plist so installed jobs pick up the longer
    /// termination allowance without changing model/config arguments.
    public static func restartAfterDrain() throws {
        let path = plistPath()
        guard FileManager.default.fileExists(atPath: path.path) else { throw LaunchAgentError.notInstalled }
        try refreshTerminationAllowance(at: path)
        if isLoaded() { try unloadService() }
        try loadService()
    }

    static func refreshTerminationAllowance(at path: URL) throws {
        let data = try Data(contentsOf: path)
        guard var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw LaunchAgentError.bootstrapFailed("invalid provider plist")
        }
        plist["ExitTimeOut"] = 3660
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: path, options: .atomic)
    }

    /// Restart in place ONLY if currently loaded (`reloadIfMissing: false`), so
    /// the watchdog recovers a crashed (loaded-but-dead) provider but never
    /// revives one the user stopped (`bootout` unloads it). Returns false if not
    /// loaded or if the service disappears before kickstart accepts the restart.
    @discardableResult
    public static func kickstartIfLoaded() throws -> Bool {
        guard isLoaded() else { return false }
        return try kickstartInPlace(label: label, reloadIfMissing: false)
    }

    /// `launchctl kickstart -k` — kill + relaunch the loaded service in place.
    /// `reloadIfMissing`: `restart()` wants it (bring up an unloaded-but-installed
    /// job); the watchdog passes false so it never loads a job the user stopped.
    /// Returns whether launchctl accepted the restart or allowed reload; this
    /// acknowledges the launch request, not the provider's subsequent health.
    @discardableResult
    private static func kickstartInPlace(label serviceLabel: String, reloadIfMissing: Bool = true) throws -> Bool {
        if reloadIfMissing {
            let enabled = LaunchctlControl.setEnabled(true, label: serviceLabel)
            guard enabled.succeeded else { throw LaunchAgentError.kickstartFailed(enabled.stderr) }
        }
        let result = try LaunchctlControl.runThrowing(
            ["kickstart", "-k", LaunchctlControl.target(label: serviceLabel)], captureStderr: true)
        if !result.succeeded {
            let stderr = result.stderr
            // Error 3 / exit 113 = "could not find service": the service
            // vanished between the isLoaded() check and here.
            if result.status == 113 || stderr.contains("3:")
                || stderr.lowercased().contains("could not find service")
            {
                // Fall back to a fresh load only when allowed; the watchdog opts
                // out so it can't resurrect an intentionally-stopped provider.
                guard reloadIfMissing else { return false }
                try loadService()
                return true
            }
            throw LaunchAgentError.kickstartFailed(stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return true
    }

    // MARK: - Uninstall

    /// Completely remove the service: unload + delete plist.
    public static func uninstall() throws {
        try stop()
        let path = plistPath()
        if FileManager.default.fileExists(atPath: path.path) {
            try FileManager.default.removeItem(at: path)
        }
    }

    // MARK: - Other CLI-owned agents

    /// Shared launchctl plumbing for the CLI's other user agents (the desktop
    /// control API), so they reuse this file's enable/bootstrap/kickstart/bootout
    /// handling instead of spawning ad-hoc `launchctl` processes.
    public static func isLoaded(agentLabel: String) -> Bool { isLoaded(label: agentLabel) }

    /// Enable, bootstrap (an already-loaded job is benign) and kickstart `plist`.
    public static func bootstrap(agentLabel: String, plist: URL) throws {
        try loadService(label: agentLabel, path: plist)
    }

    /// Unload the job; a job that is not loaded is not an error.
    public static func bootout(agentLabel: String) throws { try unloadService(label: agentLabel) }

    /// `launchctl kickstart -k`: kill and relaunch a loaded job from its loaded
    /// plist. For a job that is not loaded it may throw or return without effect
    /// (launchctl's wording varies), so callers check `isLoaded(agentLabel:)`.
    public static func kickstart(agentLabel: String) throws {
        try kickstartInPlace(label: agentLabel, reloadIfMissing: false)
    }

    // MARK: - Private

    /// The provider-service allowlists live in
    /// `LaunchAgentForwardingRegistry`; these aliases keep the documented names.
    static let inferencePassthroughEnvKeys = LaunchAgentForwardingRegistry.providerInferenceKeys
    static let passthroughEnvKeys = LaunchAgentForwardingRegistry.providerServiceKeys

    static let naxRowMapKey = "DARKBLOOM_GEMMA4_NAX_ROW_MAP"

    /// Every key `passthroughEnvironment` decides on, whatever its value. A
    /// serving process keeps one of these only at a value it would forward
    /// (`ServingProcessEnvironment`).
    static var passthroughGovernedKeys: Set<String> {
        Set(LaunchAgentForwardingRegistry.providerServiceEntries.map(\.key))
    }

    /// Build the daemon `EnvironmentVariables` map from a source environment,
    /// keeping allowlisted, non-empty keys unless a rule below preserves an
    /// explicit empty value. Pure (environment injected)
    /// so it is unit-testable without touching the real process environment.
    ///
    /// A value-conditional entry rides along: the operator drain
    /// refinement of the expert-slice route
    /// (`GemmaOptimizationEnvironment.daemonDrainPassthrough`). Serving
    /// defaults to `trust`; launchd does not inherit the installing shell, so
    /// without persisting exact `1` into the plist the background daemon
    /// would collapse a drain export back to `trust`. Config-backed `0` /
    /// `trust` remain excluded — `provider.toml` stays authoritative for
    /// whether the route runs, and `trust` is the default whenever it does.
    /// Keys `SDKFeatureDefaults` injected into this process are not the
    /// operator's: they are left out, so the installed service applies the
    /// running release's own defaults (`injected`). Nor is a Qwen4 n-gram
    /// residency `provider.toml` projected (`Qwen4NgramResidency.isInjected`):
    /// the service projects its own configuration. A build that does not allow
    /// Qwen4 SSD offload (`allowQwen4SSDOffload`; a release build, which pins
    /// memory residency for network serving) forwards neither residency key.
    static func passthroughEnvironment(
        from environment: [String: String],
        injected: Set<String> = SDKFeatureDefaults.injectedKeys,
        qwen4ResidencyProjected: Bool = Qwen4NgramResidency.projectedHere,
        allowQwen4SSDOffload: Bool = !ServiceLaunchCheck.enforcedInThisBuild
    ) -> [String: String] {
        LaunchAgentForwardingRegistry.providerEnvironment(
            from: environment, injected: injected,
            qwen4ResidencyProjected: qwen4ResidencyProjected,
            allowQwen4SSDOffload: allowQwen4SSDOffload)
    }

    private static func writePlist(
        binaryPath: String,
        coordinatorURL: String,
        models: [String],
        configPath: URL?,
        localEndpoint: LocalEndpointOptions = LocalEndpointOptions(),
        clusterMember: Bool = false
    ) throws {
        let plist = plistPath()
        let parentDir = plist.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parentDir,
            withIntermediateDirectories: true
        )

        let log = logPath().path
        // Owner-only before launchd first opens it (`ProviderLogFile`).
        ProviderLogFile.prepare(at: logPath())

        let programArguments = clusterMember
            ? clusterMemberProgramArguments(binaryPath: binaryPath, coordinatorURL: coordinatorURL, configPath: configPath)
            : serviceProgramArguments(
                binaryPath: binaryPath,
                coordinatorURL: coordinatorURL,
                models: models,
                configPath: configPath,
                localEndpoint: localEndpoint
            )

        let plistDict = makeServicePlist(
            label: label,
            programArguments: programArguments,
            logPath: log,
            environment: ProcessInfo.processInfo.environment
        )

        let data = try PropertyListSerialization.data(
            fromPropertyList: plistDict,
            format: .xml,
            options: 0
        )
        try data.write(to: plist, options: .atomic)
    }

    /// Build the child argv without touching launchd or the filesystem.
    /// A custom config is explicit so every relaunch reads the same TOML;
    /// the canonical default path stays implicit.
    static func serviceProgramArguments(
        binaryPath: String,
        coordinatorURL: String,
        models: [String],
        configPath: URL?,
        localEndpoint: LocalEndpointOptions = LocalEndpointOptions()
    ) -> [String] {
        var arguments = [
            binaryPath,
            "start",
            "--foreground",
            "--coordinator-url",
            coordinatorURL,
        ]
        if let configPath {
            arguments.append(contentsOf: ["--config", configPath.standardizedFileURL.path])
        }
        for model in models {
            arguments.append(contentsOf: ["--model", model])
        }
        if localEndpoint.enabled {
            arguments.append("--local-endpoint")
            arguments.append(contentsOf: ["--port", "\(localEndpoint.port)"])
            arguments.append(contentsOf: ["--bind", localEndpoint.bind])
            if localEndpoint.noAuth {
                arguments.append("--no-auth")
            }
        }
        return arguments
    }

    /// The cluster-member job (S18): launchd runs the supervisor, which runs
    /// the member. Same label, log, RunAtLoad and watchdog as a solo provider;
    /// no model selection or local endpoint (the saved setup decides).
    static func clusterMemberProgramArguments(binaryPath: String, coordinatorURL: String, configPath: URL?) -> [String] {
        var arguments = [binaryPath, "start", "--foreground", "--cluster-member", "--supervise",
                         "--coordinator-url", coordinatorURL]
        if let configPath {
            arguments.append(contentsOf: ["--config", configPath.standardizedFileURL.path])
        }
        return arguments
    }

    /// Build the launchd plist dictionary for the provider service. Pure (no I/O)
    /// so the auto-start and environment-passthrough behavior is unit-testable.
    ///
    /// `RunAtLoad = true`: launchd starts the provider as soon as the GUI session
    /// loads the agent — i.e. at login, which on an auto-login box is at boot. This
    /// is what lets a rebooted/power-cycled provider come back and re-attest via
    /// APNs with no human running `darkbloom start`. (APNs registration needs the
    /// GUI/Aqua session, which a gui-domain LaunchAgent already runs in.)
    ///
    /// `KeepAlive = false` is deliberate: unconditional KeepAlive would have launchd
    /// relaunch the process the instant the graceful self-updater stops it to swap
    /// the binary, racing the stage-then-swap. Crash-recovery is instead owned by
    /// the separate `WatchdogAgent`, which waits out a grace period before
    /// relaunching (so it never races the updater) and honours `darkbloom stop`.
    static func makeServicePlist(
        label: String,
        programArguments: [String],
        logPath: String,
        environment: [String: String]
    ) -> [String: Any] {
        var plistDict: [String: Any] = [
            "Label": label,
            "ProgramArguments": programArguments,
            "KeepAlive": false,
            "RunAtLoad": true,
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath,
            "ProcessType": "Interactive",
            "Nice": -5,
            "ExitTimeOut": 3660,
        ]

        // launchd does NOT inherit the installing shell's environment, so any
        // opt-out the operator set (e.g. DARKBLOOM_PREFIX_CACHE=0 to disable the
        // on-by-default encrypted SSD KV cache) would be silently ignored by the
        // daemon. Persist the allowlisted passthrough vars into the plist so the
        // operator actually has a per-machine off switch. The plist carries
        // operator settings only: a shipping profile is never written here.
        var environmentVariables = EngineRollbackForwarding.merge(
            into: passthroughEnvironment(from: environment), from: environment)
        // Keep both mixed-cap keys out of general passthrough. Only the single-Mac
        // provider may persist this exact operator entry, never a list or a global
        // fallback. Like foreground tuning it disqualifies reviewed profiles.
        let key = MixedPrefillPolicy.modelKey
        if let entry = environment[key], entry == "gemma-4-26b-qat-4bit=1024",
           environment[MixedPrefillPolicy.globalKey] == nil,
           !SDKFeatureDefaults.isInjected(key, in: environment),
           environment[SDKFeatureDefaults.injectedMarkerKey]?.split(separator: ",").contains(Substring(key)) != true,
           label == Self.label, programArguments.dropFirst().starts(with: ["start", "--foreground"]),
           isSingleMacStartJob(programArguments),
           !programArguments.dropFirst().contains(where: { $0.hasPrefix("--distributed=") || $0.hasPrefix("--cluster-member=") }) {
            environmentVariables[key] = entry
        }
        if !environmentVariables.isEmpty {
            plistDict["EnvironmentVariables"] = environmentVariables
        }

        return plistDict
    }

    private static func loadService(label serviceLabel: String = LaunchAgent.label, path: URL = LaunchAgent.plistPath()) throws {
        // Clear any persistent disable left by `stop()` (launchctl disable
        // survives reboots). Without this, bootstrap fails and RunAtLoad stays
        // suppressed. Best-effort: if it fails while the service is actually
        // disabled, the bootstrap below surfaces the error.
        LaunchctlControl.setEnabled(true, label: serviceLabel)

        // Bootstrap registers the service with launchd.
        let bootstrap = try LaunchctlControl.runThrowing(
            ["bootstrap", LaunchctlControl.guiDomain(), path.path], captureStderr: true)
        if !bootstrap.succeeded {
            let stderr = bootstrap.stderr
            // Operation-in-progress (37) is not confirmation of a loaded job.
            // Retain only launchctl's explicit already-loaded compatibility.
            if !stderr.contains("already loaded") {
                throw LaunchAgentError.bootstrapFailed(stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }

        // RunAtLoad=true already starts the service on bootstrap; this kickstart
        // is belt-and-suspenders (a no-op if it's already running). After a
        // successful bootstrap the service exists, so kickstart should return 0 —
        // surface a non-zero exit (or a spawn failure) rather than silently
        // reporting success when launchd never launched the process.
        let kickstart: LaunchctlControl.Output
        do {
            kickstart = try LaunchctlControl.runThrowing(
                ["kickstart", LaunchctlControl.target(label: serviceLabel)], captureStderr: true)
        } catch {
            throw LaunchAgentError.kickstartFailed("could not run launchctl kickstart: \(error.localizedDescription)")
        }
        if !kickstart.succeeded {
            throw LaunchAgentError.kickstartFailed(kickstart.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static func unloadService(label serviceLabel: String = LaunchAgent.label) throws {
        let result = try LaunchctlControl.runThrowing(
            ["bootout", LaunchctlControl.target(label: serviceLabel)], captureStderr: true)
        if !result.succeeded {
            let stderr = result.stderr
            // Error 3 = "could not find service" -- already unloaded, not an error.
            if !stderr.contains("3:") && !stderr.contains("could not find service") {
                throw LaunchAgentError.bootoutFailed(stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        try waitForServiceRemoval(label: serviceLabel)
    }

    /// A successful bootout asks launchd to remove the job; the label can remain
    /// registered while its previous process exits. Confirm absence before a
    /// caller writes a replacement plist or bootstraps it.
    ///
    /// This bounds polling, including time spent in returning print calls. The
    /// shared process runner has no subprocess timeout, so a hung launchctl can
    /// still outlast this polling budget.
    private static func waitForServiceRemoval(label serviceLabel: String) throws {
        let started = LaunchctlControl.uptime()
        let deadline = started + 10
        let missingService = "could not find service \"\(serviceLabel)\"".lowercased()
        for probe in 0...100 {
            let result = try LaunchctlControl.runThrowing(
                ["print", LaunchctlControl.target(label: serviceLabel)], captureStderr: true)
            if !result.succeeded {
                let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                // Missing-service print can exit 113, not just bootout's 3.
                // A quoted whole label prevents matching a different service.
                let confirmsAbsence = stderr.lowercased().split(whereSeparator: \.isNewline).contains { line in
                    let diagnostic = line.trimmingCharacters(in: .whitespaces)
                    return diagnostic == missingService || diagnostic.hasPrefix(missingService + " in domain")
                }
                guard confirmsAbsence else {
                    throw LaunchAgentError.bootoutFailed(
                        "could not confirm service removal (launchctl print exit \(result.status)): \(stderr)")
                }
                return
            }
            let now = LaunchctlControl.uptime()
            guard now < deadline, probe < 100 else { break }
            // Schedule against the monotonic origin, so command duration counts
            // against the budget and floating-point sleep sums do not drift.
            let nextProbe = min(deadline, started + Double(probe + 1) * 0.1)
            let delay = max(0, nextProbe - now)
            if delay > 0 { LaunchctlControl.sleep(forTimeInterval: delay) }
        }
        throw LaunchAgentError.bootoutFailed(
            "service removal was not confirmed within 10 seconds; no replacement was started")
    }

    /// Resolve the current executable path. Falls back to ~/.darkbloom/bin/darkbloom.
    /// Shared with `WatchdogAgent` via `LaunchctlControl`.
    private static func currentExecutablePath() -> String {
        LaunchctlControl.currentExecutablePath()
    }

}

// MARK: - Errors

public enum LaunchAgentError: Error, CustomStringConvertible, Sendable {
    case bootstrapFailed(String)
    case bootoutFailed(String)
    case kickstartFailed(String)
    case disableFailed(String)
    case notInstalled

    public var description: String {
        switch self {
        case .bootstrapFailed(let detail):
            return "launchctl bootstrap failed: \(detail)"
        case .bootoutFailed(let detail):
            return "launchctl bootout failed: \(detail)"
        case .kickstartFailed(let detail):
            return "launchctl kickstart failed: \(detail)"
        case .disableFailed(let detail):
            return "launchctl disable failed (the provider may auto-start again at next login): \(detail)"
        case .notInstalled:
            return "provider service is not installed; run `\(BuildEnvironment.current.cliName) start` first"
        }
    }
}
