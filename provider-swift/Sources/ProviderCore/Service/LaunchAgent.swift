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
import ProviderHardwareTelemetry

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

    /// Env vars passed through from the installing shell into the launchd plist's
    /// `EnvironmentVariables`. Kept to a small allowlist so the daemon's
    /// environment stays predictable; only non-empty values are forwarded.
    /// `DARKBLOOM_CBV2_PAGED_KV`: same rationale for
    /// the paged KV backend's fleet kill switch (default-ON for GPT-OSS
    /// slots — see `EngineV2KVBackendPolicy`).
    /// `DARKBLOOM_MTP_MAX_RECTANGULAR_TOKENS`: the tighten-only automatic
    /// rectangular cap override is the operator's lever to REDUCE speculative
    /// verification work short of disabling MTP entirely; it must survive
    /// install/restart like the kill switches.
    /// `DARKBLOOM_CONSTRAINT_SPANS`: opt-in drafting through free Qwen
    /// reasoning/text spans; the SDK snapshots it when constructing an engine.
    /// `DARKBLOOM_CBV2_MTP_GRAMMAR`: grammar-aware MTP verification of
    /// constrained rows (SDK-read, per engine); `0` keeps them target-only.
    /// `DARKBLOOM_KV_BACKEND_GUARD`: the crash-loop guard's record-path
    /// override (`KVBackendGuardStore.pathEnvKey`). The guard has one writer
    /// (the launchd watchdog — same key in `WatchdogAgent.passthroughEnvKeys`)
    /// and several readers (the launchd daemon's engine factory, a
    /// shell-invoked `status`/`doctor --clear-backend-guard`); a shell-set
    /// override that did not reach the launchd jobs would split them across
    /// two files — the watchdog tripping one path while the daemon and the
    /// operator's clear verb read another.
    /// `DARKBLOOM_MLX_CACHE_LIMIT_GB` / `DARKBLOOM_MLX_MEMORY_RESERVE_GB`:
    /// the `MLXMemoryGuard` operator knobs (buffer-pool cap and whole-machine
    /// memory ceiling reserve). The daemon is where they matter — a shell
    /// export that did not reach launchd would silently no-op in the normal
    /// `darkbloom start` deployment, leaving the advertised recovery lever
    /// (e.g. raising the cache cap after the 8 GiB default) foreground-only.
    /// `DARKBLOOM_R2_CDN_URL`: the model CDN override. The daemon downloads and
    /// prefetches models, so the override must reach the launchd job. Like the
    /// guard's path, only a debug build reads it (`LocationOverride`).
    /// `DARKBLOOM_CBV2_MAX_PARTIAL_PREFILLS`: the production cap defaults to
    /// one; exact `0` is the immediate rollback to unlimited interleave.
    /// `DARKBLOOM_CBV2_PREFILL_CHUNK` / `DARKBLOOM_CBV2_STEP_TOKENS`: `512` and
    /// `2048` roll Gemma 4 back to the SDK prompt geometry; `2048` and `4096`
    /// opt another family into the wide one.
    /// `DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE`: `2048` restores the narrower
    /// Qwen4-35B-A3B grid. A step budget alone cannot lower its stripe.
    /// `DARKBLOOM_PREFILL_DEADLINE_MODE`: the operator's `off` / `enforce`
    /// admission-mode control. All must persist in the provider job because
    /// launchd restarts (including watchdog recovery) reuse this plist.
    /// `DARKBLOOM_TTFT_ADMISSION_FIXES`: the deadline-admission estimator
    /// corrections are on by default; their rollback must reach the job too.
    /// `DARKBLOOM_TTFT_REFUSAL_PROBE`: the refusal streak's idle probe is on by
    /// default; its own `0` rollback must reach the job too.
    /// `DARKBLOOM_TTFT_RATE_FLOOR`: the contended fallback's floor is on by
    /// default; its `0` rollback (0.10.24's admission, no file) must reach the job.
    /// `DARKBLOOM_TTFT_NATIVE_PREFILL_EVIDENCE`: GLM's and MiMo's long-prompt
    /// prefill estimate is on by default; its `0` rollback must reach the job.
    /// `DARKBLOOM_TTFT_IDLE_CACHE_SWEEP`, `DARKBLOOM_TTFT_SEGMENT_RETENTION`
    /// and `DARKBLOOM_TTFT_SEGMENT_HOST_ZEROS`: the idle-gated cache sweep and
    /// retained, host-zeroed paged KV segments are on by default; each
    /// rollback must reach the provider job too.
    /// `DARKBLOOM_TTFT_MEDIA_PREP_STREAM`: Qwen 3.5-family media preparation
    /// runs on its own GPU stream by default; its rollback must reach the job.
    /// `DARKBLOOM_GEMMA_MEDIA_PREP_STREAM`: off by default; an on word moves
    /// Gemma 4 media preparation to its own GPU stream too.
    /// `DARKBLOOM_MIMO_PERSISTENT_WIRED_RESIDENCY`: native MiMo standing
    /// residency is on by default; exact `0` / `false` / `no` / `off` is the
    /// rollback, which must reach the launchd provider job to take effect.
    /// `DARKBLOOM_GLM_PERSISTENT_WIRED_RESIDENCY`: the same default-on standing
    /// residency for a published GLM engine, with the same rollback values.
    /// `DARKBLOOM_QWEN4_WIRED_RESIDENCY`: off by default; an on word gives a
    /// Qwen4-35B-A3B slot the same standing residency, and must reach the job.
    /// `DARKBLOOM_QWEN4_WIRED_HEARTBEAT_MS`: that residency's idle heartbeat,
    /// 1000 ms by default; `0` is its rollback.
    /// `DARKBLOOM_MIMO_COMPLETE_PREFIX`: model-scoped SSD prefix caching is
    /// on by default for the supported MiMo identities; preserve its opt-out
    /// in the provider job independently of the global cache kill switch.
    /// `DARKBLOOM_PREFIX_CACHE_SSD_INCREMENTAL_CHECKPOINTS`: eligible complete
    /// checkpoints are written as deltas by default; the rollback to complete
    /// files must reach the job.
    /// `DARKBLOOM_PREFIX_CACHE_PARALLEL_STAGE`: checkpoint restores read
    /// and authenticate chunks ahead of the copy by default; the rollback to
    /// the sequential stage must reach the job.
    /// `DARKBLOOM_PREFIX_CACHE_SSD_DUPLICATE_IDENTITY_CACHE`: off by default;
    /// an affirmative value lets a repeated un-staged durable duplicate reuse a
    /// previous validation's metadata-only identity proof, and the opt-in must
    /// reach the job to apply to an installed provider.
    /// `DARKBLOOM_PREFIX_CACHE_SSD_TERMINAL_BEFORE_PUBLICATION`: a donor's
    /// terminal follows its complete-checkpoint write by default; the opt-in
    /// to answer first must reach the job to apply to an installed provider.
    /// `DARKBLOOM_PREFIX_CACHE_FOLLOW_UP_WRITES`: on by default since 0.10.20
    /// (`0`, `false`, `no` or `off` turns it off); on, a fleet-novel prompt that
    /// declares tools or continues a conversation still writes its complete
    /// checkpoints (`FollowUpCheckpointAdmission`).
    /// `DARKBLOOM_TTFT_GDN_BLOCKED`: the SDK keeps a four-row Qwen GDN prompt
    /// kernel wherever its parity probe finds it bit-exact, which says nothing
    /// about speed; the stock-kernel rollback must reach the job. Spelled out
    /// because its reader (`GatedDeltaPrefill.mode`) is internal to `MLXLMCommon`.
    /// `MiMoV26DecodeDefaults.environmentKeys`: the MiMo short-forward decode
    /// kernels (fused norms, distinct-expert MXFP4, FP32 router GEMV) are on by
    /// default in the SDK; their per-kernel rollbacks use the same values.
    /// `DARKBLOOM_MIMO_RECTANGULAR_VERIFY` and
    /// `MiMoV26DecodeDefaults.verifyEnvironmentKeys`: exact rectangular MTP
    /// verification is the MiMo default; each rollback must reach the job.
    /// `DARKBLOOM_TTFT_PROMPT_CACHE` and its `_MB` / `_VERIFY` knobs: scoped
    /// prompt-token reuse is on by default; `0` / `false` / `off` / `no` is
    /// the rollback.
    /// `DARKBLOOM_STRICT_TOOL_GRAMMAR` / `DARKBLOOM_STRICT_TOOL_GRAMMAR_ALL_TOOLS`:
    /// `strict` Qwen 3.5-family calls follow their schemas in the sampler, by
    /// default on the MoE builds and Qwen 3.8 (`on` adds the 9B, an off word
    /// restores unconstrained calls, a list picks the builds); `on` for the
    /// second extends it to calls of tools that are not `strict`.
    /// `DARKBLOOM_TTFT_TEMPLATE_LOOPS=0` renders cached prompts with the
    /// template as served. `DARKBLOOM_TTFT_COLD_LOAD_RELEASE=0` restores the
    /// fully serial FIFO.
    /// `DARKBLOOM_GEMMA_JSON_ANSWERS`: Gemma 4 JSON `response_format` answers
    /// are grammar-constrained by default; `off` restores prompt-only answers.
    /// `DARKBLOOM_JSON_ANSWERS_MEDIA`: JSON `response_format` answers to requests
    /// with images or video take the same grammar on the media path (Gemma 4
    /// and the Qwen-family JSON-answer models), by default; `0` keeps them
    /// prompt-only.
    /// `DARKBLOOM_GEMMA_PROMPT_CONTRACT_V2`: the provider advertises Gemma 4
    /// prompt contract 2 and renders it when a coordinator request asks, by
    /// default; `off` stops advertising it and renders version 1 everywhere.
    /// `DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE`: Qwen JSON answers constrain client
    /// schemas outside the subset by default; `off` restores their decline.
    /// `DARKBLOOM_QWEN_JSON_SCHEMA_REWRITE_VALIDATE_WIDENED`: widened Qwen
    /// answers are checked against the caller's schema when `1`, off by default.
    /// `DARKBLOOM_QWEN_JSON_WHITESPACE_CAP` / `DARKBLOOM_QWEN_JSON_TOOL_FREE_CHOICES`:
    /// Qwen JSON answers cap whitespace outside strings and end a closed value
    /// with its terminator, and a request with a tool-free `tool_choice` is
    /// constrained, by default; each `0` rollback must reach the job.
    /// `DARKBLOOM_QWEN_JSON_ANSWER_RESERVE`: a Qwen JSON answer's thought ends
    /// with 64 to 256 tokens left for the answer by default; its `0` rollback
    /// must reach the job. `DARKBLOOM_BONSAI9B_JSON_ANSWERS`: the Bonsai 2 9B's
    /// JSON answers are grammar-constrained by default; its `0` rollback must
    /// reach the job. `DARKBLOOM_QWEN4_JSON_ANSWERS`: Qwen4-35B-A3B's JSON
    /// answers are grammar-constrained by default (`1` adds Flash-Next); its `0`
    /// rollback must reach the job. `DARKBLOOM_LOCAL_NONCOMPLIANCE_CODE`: the
    /// local API's refusal of a broken answer or a second call carries code
    /// `tool_noncompliance` by default; its `0` rollback must reach the job.
    /// `DARKBLOOM_TOOLSCHEMA_REF_RESOLVE_MODELS`: the local API's tool-schema
    /// `$ref` resolution per model; `off` keeps the repair's string typing.
    /// `DARKBLOOM_TTFT_SHAPE_WARMUP`: the load-time shape warmup is on by
    /// default; its `0` rollback must reach the job too.
    /// `DARKBLOOM_CALIBRATION_FAST_RETRY`: an interrupted first calibration
    /// bootstrap retries at the next idle gap by default; its `0` rollback
    /// must reach the job.
    /// `DARKBLOOM_GLM_RECTANGULAR_VERIFY`: rectangular adaptive MTP verification
    /// is the GLM default; its serial-target rollback must reach the job.
    /// `DARKBLOOM_GLM_JSON_ANSWERS`: GLM JSON `response_format` answers are
    /// grammar-constrained by default; its `0` rollback must reach the job.
    /// `DARKBLOOM_GLM_JSON_SCHEMA_MISS=release`: a GLM JSON answer whose value
    /// misses its schema at a natural stop is exposed instead of refused.
    /// `DARKBLOOM_LENGTH_FINISH_AT_LIMIT` / `DARKBLOOM_STRICT_CALLS_AS_GENERATED`:
    /// an answer cut at the token limit ends as `length`, and a streamed
    /// `strict` call that fails its check after the start leaves as generated,
    /// by default; `0`, `off` or `false` restores each refusal.
    /// `DARKBLOOM_REFUSE_FAILED_STREAMED_CALLS`: a streamed call whose frame
    /// fails after it started is refused by default; an off word restores
    /// closing it with the arguments it sent.
    /// `DARKBLOOM_LENGTH_FINISH_WITH_CALLS`: a response the token limit ended
    /// after whole calls finishes `length` by default for an Inkling 2 `auto`
    /// request with declared tools; an on or off word sets it for all.
    /// `DARKBLOOM_GEMMA_LENGTH_FINISH_WITH_CALLS`: an on word adds Gemma 4
    /// `auto` requests with declared tools to that default; off by default.
    /// `DARKBLOOM_QWEN_CALL_END_GUARD`: Qwen 3.5–3.8 admit no end of turn while
    /// a call frame is open, by default; an off word samples as before.
    /// `DARKBLOOM_MEDIA_ON_EVERY_ROLE`: media in a system, assistant or tool
    /// message is rendered where the chat template renders it, by default; an
    /// off word keeps only user-message media again.
    /// `DARKBLOOM_GLM_REFERENCE_TOOL_HISTORY`: GLM-5.3-Flash serves history
    /// tool-call arguments and tool schemas in shapes vLLM and the OpenAI API
    /// accept, by default; an off word restores refusing inexact numbers,
    /// repeated keys and tool-call markers in arguments.
    /// `DARKBLOOM_GLM_DECODE_STEPS_BETWEEN_CHUNKS`,
    /// `DARKBLOOM_NEMOTRON_SUPER_DECODE_STEPS_BETWEEN_CHUNKS`,
    /// `DARKBLOOM_GEMMA4_DECODE_STEPS_BETWEEN_CHUNKS` and
    /// `DARKBLOOM_QWEN4_DECODE_STEPS_BETWEEN_CHUNKS`: GLM, the Super owner,
    /// Gemma 4 and Qwen4-35B-A3B run decode-only steps between prompt chunks by
    /// default; `0` is each rollback.
    /// `DARKBLOOM_GPTOSS_DECODE_STEPS_BETWEEN_CHUNKS`: opt-in (`1`...`64`) for
    /// GPT-OSS; unset or `0` keeps a chunk in every step.
    /// `DARKBLOOM_TTFT_TRACE` (diagnostic) and `DARKBLOOM_LOCAL_HEAD_HOLD_WAKE`:
    /// off by default; an on word logs each streamed local request's first-token
    /// path, and releases a held local response head at its first token.
    /// `DARKBLOOM_LIFECYCLE_WRITE_ON_CHANGE`: off by default; an on word has Only
    /// me's lifecycle loop write its state files only on change or every 2 s.
    /// `DARKBLOOM_NEMOTRON_SUPER_FIRST_CONTENT_REFUSAL`: Super refuses at once a
    /// coordinator request its measured pace cannot answer before the forwarded
    /// first-content deadline, by default; an off word starts every request.
    /// `DARKBLOOM_NEMOTRON_SUPER_CONCURRENT_VIDEO`: a Super video request takes
    /// one of the owner's two media rows by default; an off word keeps a video
    /// exclusive with other media again.
    /// `DARKBLOOM_TTFT_STREAM_TOOL_CALLS` / `DARKBLOOM_TTFT_THINK_CONTENT_SEED`:
    /// incremental `auto` tool calls and the plain-tail Qwen content seed are
    /// on by default; exact `0` is each rollback.
    /// `DARKBLOOM_TTFT_STREAM_FORCED_TOOL_CALLS`: forced Gemma 4, Qwen 3.5–3.8,
    /// GPT-OSS, MiMo V2.6, Nemotron 3.5 and Bonsai 2 calls stream to a client
    /// that streams by default; an off word withholds them all again, and
    /// `DARKBLOOM_TTFT_STREAM_FORCED_QWEN_TOOL_CALLS` or
    /// `DARKBLOOM_TTFT_STREAM_FORCED_GPTOSS_TOOL_CALLS` one family's.
    /// `DARKBLOOM_TTFT_STREAM_NATIVE_TOOL_CALLS`: MiMo V2.6, Nemotron 3.5 and Bonsai 2
    /// calls (`auto` and forced) stream to a client that streams by default;
    /// an off word withholds them again.
    /// `DARKBLOOM_TTFT_STREAM_GLM_TOOL_CALLS`: GLM-5.3-Flash calls (`auto` and
    /// forced) stream to a client that streams by default; an off word
    /// withholds them until the end of generation again.
    /// `DARKBLOOM_MAX_IMAGES_PER_REQUEST`: one image cap for every model instead
    /// of the per-model defaults (Qwen 64, Gemma 24, others 16); `16` restores
    /// the earlier cap.
    /// `DARKBLOOM_GEMMA4_NAX_ROW_MAP`: eligible Gemma expert prefill uses the
    /// row-mapped NAX route by default; exact `0` restores its original graph.
    /// `DARKBLOOM_GEMMA4_MTP_COMMAND_BUFFERS` and `DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD`
    /// (SDK-read, once per process): Gemma 4's MTP rounds commit by operation
    /// count and its feed-forward (QAT-lattice experts included) runs as a
    /// compiled trace, by default; `0` restores each one's previous path.
    /// `DARKBLOOM_GEMMA4_MTP_RECT_VERIFY` takes precedence over the three
    /// diagnostics below. Each defaults off; the SDK accepts exact `1`.
    /// `DARKBLOOM_GEMMA4_CB_OPS` (SDK-read, once per process): operations per
    /// command buffer for Gemma 4's decode steps and short MTP rounds (100 by
    /// default; `0` keeps MLX's defaults).
    /// `DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD_SORTED` (SDK-read, once per
    /// process): that trace also covers decode and verification steps of 8 to
    /// 16 rows; `0` keeps those rows eager. Outputs are the same.
    /// `DARKBLOOM_GEMMA4_CBV2_BATCH_DECODE_SCOPE`,
    /// `DARKBLOOM_GEMMA4_MTP_ROW_WIDTHS`, `DARKBLOOM_GEMMA4_PARALLEL_ARGMAX`,
    /// `DARKBLOOM_GEMMA4_IDLE_WAKE` (`_LONG_BACKOFF`, `_COALESCE`) and
    /// `DARKBLOOM_CBV2_STEP_HOTPATH` (SDK-read, once per process, all default
    /// off): T3-CB's Gemma 4 CBv2 decode scaling opt-ins and the shared CBv2
    /// step metadata cache; an on value enables each, unset keeps the parent.
    /// `DARKBLOOM_CERTIFIED_TOKENS` (default on; an off word restores the
    /// parent decoding for every model): the seam-wide certified-token rollback.
    /// `DARKBLOOM_GEMMA4_NAX_GROUP32`: T3-KER's opt-in for the Gemma 4
    /// row-mapped NAX group32 tile; unset or `0` keeps the parent kernel.
    /// `DARKBLOOM_GEMMA4_FUSED_NORMS` (SDK-read, once per process): exact `1`
    /// opts Gemma 4's decode-shaped forwards into the checked M5 kernels (norm
    /// chains, paged attention prologue, expert routing, GeGLU, expert sum);
    /// unset or anything else keeps the reference path. Outputs keep their
    /// bits. `DARKBLOOM_GEMMA4_FUSED_ATTENTION_PROLOGUE`,
    /// `DARKBLOOM_GEMMA4_FUSED_ROUTING`, `DARKBLOOM_EXACT_GEGLU` and
    /// `DARKBLOOM_GEMMA4_FUSED_EXPERT_SUM` (SDK-read): exact `0` keeps that one
    /// component unfused while the opt-in is on.
    /// `DARKBLOOM_QWEN_MTP_MAX_BATCH` (SDK-read, at model load): Qwen 3.5-family
    /// decode rows that may speculate together, 1 to 8 (unset = 1, today's
    /// path). `DARKBLOOM_QWEN_MTP_ROW_WIDTHS`, `DARKBLOOM_QWEN_MTP_COHORT_DRAFTS`
    /// and `DARKBLOOM_QWEN_MTP_VERIFY_SORT_MIN`: its rollbacks.
    /// `DARKBLOOM_QWEN_MTP_BATCHED_ATTENTION` (SDK-read, once per process):
    /// opt-in for the Qwen 3.5-family paged rectangular verify to read each
    /// row's window with one multi-query pass; unset or `0`, `false`, `no` or
    /// `off` keeps the per-column decode dispatches. The paired SDK opt-in is
    /// staged separately and stays default-off until Qwen 3.5 hardware parity
    /// qualification completes.
    /// `DARKBLOOM_QWEN35_DECODE_COMMAND_BUFFERS` (SDK-read, once per process):
    /// the Qwen 3.5 family's plain decode steps commit by operation count by
    /// default; `0`, `off`, `false` or `no` restores MLX's command buffers.
    /// Outputs are the same.
    /// `DARKBLOOM_LOOP_GUARD` / `DARKBLOOM_LOOP_EXIT_THINKING`: the loop guard
    /// and its exit from a repeating Gemma 4 thought are on by default; `0`
    /// turns each off, a list of `model_type`s replaces its default list.
    /// `DARKBLOOM_GPTOSS_FINAL_EXIT`: GPT-OSS's exit for a request without tools
    /// (into the final channel) is on by default; `0`, `off` or `false` keeps it
    /// to tool requests.
    /// `DARKBLOOM_QWEN35_9B_PRESENCE_PENALTY`: Qwen3.5-9B keeps the card's
    /// presence penalty by default; its `0` rollback must reach the job.
    /// `DARKBLOOM_GLM_TOOL_TEXT_FALLBACK`: unparsed `auto` GLM tool output is
    /// text by default; exact `0` restores the 500.
    /// `DARKBLOOM_INKLING_UNDECLARED_CALL_TEXT`: an Inkling 2 call frame in the
    /// answer to an `auto` request that declares no tools is text by default;
    /// exact `0` restores its refusal.
    /// `DARKBLOOM_INKLING_MTP_MAX_DRAFT`: Inkling 2's most drafts per MTP round
    /// (1 to 7, default 7); tokens are unaffected.
    /// `DARKBLOOM_INKLING_MTP_COUPLED`: Inkling 2's coupled drafting (off by
    /// default; `1` turns it on, `0` off); tokens are unaffected.
    /// `DARKBLOOM_GEMMA4_MTP_COUPLED`: Gemma 4's coupled drafting (off by
    /// default; `1` turns it on, `0` off); tokens are unaffected.
    /// `DARKBLOOM_QWEN36_MTP_STOP_STRINGS`, `DARKBLOOM_QWEN36_MTP_CONSTRAINT_SPANS`,
    /// `DARKBLOOM_QWEN36_MTP_GRAMMAR`: Qwen 3.6 (`qwen3.6-35b-a3b-vl-mtp-mxfp8`)
    /// per-build MTP opt-in gates (default off pending M5 GPU qualification;
    /// global `DARKBLOOM_MTP_STOP_STRING_ROWS=0`, `DARKBLOOM_CONSTRAINT_SPANS=0`,
    /// `DARKBLOOM_CBV2_MTP_GRAMMAR=0` kill switches still win).
    /// `DARKBLOOM_QWEN36_DEMANDED_SHORT_CHECKPOINT`,
    /// `DARKBLOOM_QWEN36_DEMANDED_LATEST_CHECKPOINT`: `Qwen35MoEModel` opt-in
    /// gates for demanded short and end-of-prompt SSD checkpoints
    /// (`EngineV2Factory`, default off pending M5 GPU qualification).
    /// `DARKBLOOM_GEMMA_LAYER_SUBMIT`: early layer submission for the Gemma 4
    /// 26B QAT engine, default on M5 Ultra, opt-in on M5 Max and Pro; an on word sets that engine's stride to 1, `0` is the kill
    /// switch. Tokens are unaffected.
    /// `DARKBLOOM_GRAMMAR_ONLY_TOOL_PARSING` (SDK-read, `GrammarOnlyToolParsing`):
    /// the GLM, Gemma and MiMo parsers return calls that break only their
    /// schema; `0`, `off`, `false` or `no` restores their refusals.
    /// `DARKBLOOM_INKLING_FORCED_TOOLS`: Inkling 2 frames forced tool calls in
    /// the sampler by default; an off word restores prompt-forced calls alone.
    /// `DARKBLOOM_INKLING_AUTO_TOOL_GRAMMAR`: off by default; an on word holds
    /// Inkling 2 `auto` calls to a declared name and its schema in the sampler
    /// (`InklingAutoToolGrammar`).
    /// `DARKBLOOM_INKLING_REPEAT_CALL_GUARD`: on by default; an off word lets
    /// an Inkling 2 call identical to the one before it through again
    /// (`InklingRepeatCallGuard`).
    /// `DARKBLOOM_INKLING_THINKING_OFF_ANSWER_PREFILL`: an Inkling 2 request
    /// that turns thinking off with no tools in its prompt answers at once by
    /// default; an off word turns that off on this Mac, whatever the
    /// coordinator's `answer_prefill` hint says.
    /// `DARKBLOOM_INKLING_THINKING_OFF_TOOLS_ANSWER_PREFILL`: the same for a
    /// request with `auto` tools in its prompt, on by default; an off word
    /// turns only that case off.
    /// `DARKBLOOM_INKLING_THINKING_OFF_FORCED_CALL_PREFILL`: on by default since
    /// 0.10.20 (an off word turns it off); on, a thinking-off Inkling 2 request
    /// with a forced call calls at once (its prompt ends with an empty thought).
    /// `DARKBLOOM_INKLING_DECLINED_REASONING_ANSWER_PREFILL`: on by default since
    /// 0.10.20 (an off word turns it off); on, an Inkling 2 request that declined its reasoning
    /// (`reasoning.exclude` true or `include_reasoning` false) is served as
    /// thinking off, so it answers at once.
    /// `DARKBLOOM_INKLING_THOUGHT_BUDGET`: off unless set; a positive number of
    /// tokens is the most an Inkling 2 row may think before the provider ends
    /// the thought and the model answers (`InklingThoughtBudget`).
    /// `DARKBLOOM_INKLING_MAX_TOKENS_CAP`: off unless set; a positive number
    /// of tokens is the most an Inkling 2 row's engine request asks for, so a
    /// longer row ends there as `length` (`InklingMaxTokensCap`).
    /// `DARKBLOOM_INKLING_TOOL_HEARTBEAT_HOLD`: an Inkling 2 request with tools
    /// holds its withheld-reasoning heartbeat until its first call or answer
    /// byte by default (`InklingToolHeartbeatHold`); an off word sends it at once.
    /// `DARKBLOOM_INKLING_AUTO_CALL_CHECK`: an Inkling 2 `auto` call is checked
    /// against the request's declaration until the response starts by default
    /// (`InklingAutoCallCheck`); an off word returns it as generated.
    /// `DARKBLOOM_INKLING_TOOL_REASONING_HOLD`: off by default; an on word makes
    /// an Inkling 2 `auto` request with tools hold its visible thought until its
    /// first call or answer byte (`InklingToolReasoningHold`).
    /// `DARKBLOOM_INKLING_AUTO_CALL_RETRY`: off by default; an on word serves an
    /// Inkling 2 `auto` request whose call was refused before anything left once
    /// more on the same Mac, its call framed (`InklingAutoCallRetry`).
    /// `DARKBLOOM_GEMMA_AUTO_CALL_RETRY`: on by default (`0` turns it off); it serves a
    /// Gemma 4 `auto` request whose call was refused before anything left once
    /// more on the same Mac, its call held to its schema by Gemma's tool
    /// grammar (`GemmaAutoCallRetry`).
    /// `DARKBLOOM_GEMMA_AUTO_CALL_CHECK`: a Gemma 4 `auto` call is checked the
    /// same way, and leaves whole, by default (`GemmaAutoCallCheck`); an off
    /// word streams it and returns it as generated.
    /// `DARKBLOOM_GEMMA_AUTO_TOOL_GRAMMAR`: off by default; an on word holds a
    /// Gemma 4 `auto` call to its declarations in the sampler once it opens,
    /// thoughts and answers free (`GemmaAutoToolGrammar`).
    /// `DARKBLOOM_TOOL_CONSTRAINT_MASKS`: off by default; an on word lets the
    /// forced and no-tool call grammars cache their masks and keep chained
    /// decode (`ToolConstraintMasks`).
    /// `DARKBLOOM_TOOL_ARGUMENT_NULLS`: the call parser reads a schema's JSON
    /// `null` as null (`ToolArgumentNulls`); unset, on for Qwen 3.6 and Qwen 3.5
    /// 35B only; a set value decides for every model.
    /// `DARKBLOOM_TOOL_ARGUMENT_FORMATS`: off by default; an on word makes the
    /// tool-call check assert a string argument's `format` (date-time, date,
    /// time, email, uuid, ipv4, uri) as OpenRouter's validator does.
    /// `DARKBLOOM_GEMMA_TOOL_ARGUMENT_CHECKS`: a Gemma 4 request's tool-call
    /// checks assert `format` and a non-literal `pattern` by default, whatever
    /// the two global switches say (`GemmaToolArgumentChecks`); an off word
    /// keeps Gemma 4 on the global switches.
    /// `DARKBLOOM_TOOL_SCHEMA_TYPELESS_NULL`: off unless exactly `1`; then a
    /// typeless `enum` / `const` holding null compiles for a forced tool
    /// choice as the type its values share (`TypelessNullToolSchemas`).
    /// `DARKBLOOM_TOOL_SCHEMA_PASSTHROUGH`: guarded structural comparison by
    /// default; exact `1` selects guarded intrinsic tracking. `0` disables.
    /// `DARKBLOOM_GEMMA_TOOL_REASONING_HOLD`: a Gemma 4 `auto` request with tools
    /// holds its thought until the first byte past it by default
    /// (`InklingToolReasoningHold.Mode.gemmaThoughtText`); an off word streams
    /// it at once.
    /// `DARKBLOOM_GPTOSS_FORCED_TOOLS`: GPT-OSS forced tool calls are on by
    /// default; an off word (`off`, `false`, `0`, `none`, `no`, `disabled`)
    /// refuses them and stops advertising them.
    /// `DARKBLOOM_GPTOSS_TOOL_CALL_RECOVERY`: a whole declared GPT-OSS call
    /// written as the answer or inside the analysis is returned as a call by
    /// default (`GPTOSSToolCallRecovery`); `0`, `off`, `false` or `no` returns
    /// it as generated.
    /// `DARKBLOOM_HARMONY_AUTO_TOOL_GRAMMAR`: GPT-OSS `auto` calls follow a
    /// declared name and that function's schema in the sampler by default; an
    /// off word restores calls as generated.
    /// `DARKBLOOM_HARMONY_AUTO_TOOL_WIDEN`: that grammar also holds a schema
    /// outside the subset as written (nullable `anyOf`, a root `$schema`,
    /// value limits) to its structure by default; an off word keeps those
    /// arguments as generated.
    /// `DARKBLOOM_HARMONY_JSON_ANSWERS`: GPT-OSS answers to a JSON
    /// `response_format` hold the final message to the format in the sampler
    /// by default; an off word restores prompt-only answers.
    /// `DARKBLOOM_GLM_MEDIA_GEOMETRY_RESERVATION`: GLM's media memory
    /// reservation is priced from each image's and video's geometry by
    /// default; `0`, `false`, `no` or `off` restores the processor's ceilings.
    /// `DARKBLOOM_GLM_LONG_VIDEO_FIT`: GLM shrinks the frames of a clip past
    /// its prepared-pixel cap by default; `0`, `false`, `no` or `off`
    /// restores the refusal.
    /// `DARKBLOOM_GLM_LONG_VIDEO_SAMPLING`: a GLM Mac samples a clip past its
    /// decoded-frame cap down to the frames the cap holds by default; `0`,
    /// `false`, `no` or `off` restores the refusal.
    /// `DARKBLOOM_QWEN_VIDEO_MAX_FRAMES` / `_MAX_TOKENS`: the Qwen builds'
    /// video frame cap and visual-token budget (`8` / `1024` is the earlier size).
    /// `DARKBLOOM_QWEN4_VIDEO_BUDGET`: Qwen4-35B-A3B's clips take those caps by
    /// default; `0` keeps the checkpoint's own sampling (up to 768 frames).
    /// `DARKBLOOM_QWEN4_NATIVE_ENCODER`: Qwen4-35B-A3B prompts come from the
    /// SDK's native encoder by default; `0` restores the compat template.
    /// `DARKBLOOM_QWEN4_ENCODER_TOKEN_CACHE`: that encoder reuses a scope's
    /// earlier long segments' token IDs by default; `0` tokenizes every segment.
    /// `DARKBLOOM_QWEN4_IMAGE_GEOMETRY_RESERVATION`: a native Qwen4 image's KV
    /// reservation is its own visual tokens by default; `0` restores the flat 1,024.
    /// `DARKBLOOM_QWEN4_IMAGE_TOKENS`: an opt-in per-image visual-token cap for
    /// Qwen4-35B-A3B still images (`MediaIngest.qwen4ImageMaxTokens`); unset or
    /// `0` keeps each image at the checkpoint's own size (the default).
    /// `DARKBLOOM_QWEN4_DECODE_TEXT_POSITIONS`: Qwen4-35B-A3B requests that
    /// carry positions pass them to their decode steps in the text form (SDK
    /// `EngineLoopV2.qwen4DecodeTextPositions`, read once per process); on
    /// by provider default. Forward operator `0` to restore broadcast positions.
    /// The SDK's native Qwen4 kill switches (`Qwen4KillSwitches.all`) are
    /// forwarded by `passthroughEnvironment` only at a restoring value.
    /// `DARKBLOOM_LOCAL_MEMORY_WAIT_SECONDS`: a bound on how long the owner's
    /// local request waits for memory running requests hold (`OwnerMemoryWait`;
    /// none by default); `0` refuses it at once.
    /// `DARKBLOOM_LOCAL_FIRST_TOKEN_WAIT`: the owner's local request on a pair
    /// waits for its first token with no first-token allowance by default;
    /// `0`, `false`, `no` or `off` restores the pair's allowance.
    /// `DARKBLOOM_GLM_SHARED_GRANT_WAIT`: a GLM request that fits GLM alone waits
    /// for its share beside other loaded models by default; `0`, `false`, `no` or
    /// `off` refuses it at once, as 0.10.17 did.
    /// `DARKBLOOM_DECODE_RATE_IDLE_MAX_AGE_SECONDS`: an idle slot stops publishing
    /// a decode rate older than this (1,800 s by default); `0`, `false`, `no` or
    /// `off` publishes the last rate however old, as 0.10.17 did.
    /// The wave-4 SDK switches (mlx-swift-lm PRs #612-#618) are forwarded at
    /// the operator's exact value; the provider injects no default for them.
    /// `DARKBLOOM_QWEN35_A3B_ROW_OWNED_ROUTER`: opt-in outside the SDK's
    /// decode/full benchmark profiles; `0` restores the stock finalizer.
    /// `DARKBLOOM_QWEN4_MOE_NAX_GATEUP_BM128` (SDK-read, once per process): an
    /// on word opts Qwen4 NAX gate/up prompt windows of at least 1,024 tokens
    /// into 128-row tiles; unset or an off word keeps the 64-row schedule.
    /// `DARKBLOOM_QWEN3VL_FUSED_SDPA_72` (SDK-read, once per process): an on
    /// word dispatches Qwen3VL vision head dim 72 to fused SDPA; unset or an
    /// off word keeps the zero-pad-to-80 path.
    /// `DARKBLOOM_GLM5NEXT_ABSORBED_VALUE_BF16` (SDK-read, once per process):
    /// an on word runs the GLM5Next absorbed value GEMM in the projection input
    /// dtype when the dtypes match; unset or an off word keeps FP32.
    /// `DARKBLOOM_DEEPSEEK_V4_SPARSE_GATHER_1D` (SDK-read, once per process):
    /// an on word runs the flattened 1-D sparse pooled gather; unset or an off
    /// word keeps the parent tiled `takeAlong`.
    /// `DARKBLOOM_DEEPSEEK_INDEXER_NAX` (SDK-read, once per process): an on word
    /// runs the M5 tensor-unit prefill indexer score kernel; unset or an off
    /// word keeps the FP32 reference scores.
    /// `DARKBLOOM_RESIDUAL_RMS_NORM_M4` (SDK-read, once per process): exact `1`
    /// adds GPU family 16 to the measured residual RMSNorm families; unset or
    /// any other value leaves M4 on the unfused ops.
    /// `DARKBLOOM_GEMMA4_MTP_BATCHED_ATTENTION` (SDK-read, once per process): an
    /// on word runs Gemma4 paged full-attention MTP verify in one multi-query
    /// pass; unset or an off word keeps the per-column dispatches.
    /// `DARKBLOOM_NEMOTRON35_MTP_BATCHED_ATTENTION` and
    /// `DARKBLOOM_PAGED_MTP_MULTI_QUERY` (SDK-read, once per process): the
    /// shared paged MTP batched-columns and multi-query paths default on for
    /// every drafter that opts in; exact `0` restores the per-column rows.
    static let inferencePassthroughEnvKeys = [
        Qwen35TemplateFix.forcedThinkingEnvironmentKey,
        HarmonyFinalHeaderFilter.commentaryEnvironmentKey,
        QwenStrayThinkClose.environmentKey,
        // Qwen4's tool declarations from a coordinator-sorted body render in
        // their restored member order; `0` renders them sorted (`ToolOrderRestore`).
        ToolOrderRestore.environmentKey,
        // The heartbeat's token budget prices the target auxiliary buffers the
        // engine's admission charges; `0` prices the bridge's own rate
        // (`TruthfulAuxBudget`).
        TruthfulAuxBudget.environmentKey,
        // A could-never-fit capacity refusal reaches the coordinator as
        // `request_exceeds_node`; `0` keeps `request_exceeds_node_budget`
        // (`ExceedsNodeReason`).
        ExceedsNodeReason.environmentKey,
        WireV2.providerEnvironmentKey,
        // Qwen4-35B-A3B is advertised only where it can load now; `0` lists it
        // as before (`Qwen4TruthfulListing`).
        Qwen4TruthfulListing.environmentKey,
        EngineV2Factory.maxPartialPrefillsKey,
        EngineV2Factory.prefillChunkKey,
        EngineV2Factory.stepTokenBudgetKey,
        EngineV2Factory.qwen4A3BStripeKey,
        EngineV2Factory.qwen38PrefillChunkKey,
        PrefillDeadlineMode.environmentKey,
        DeadlineAdmissionFixes.environmentKey,
        DeadlineRefusalProbe.environmentKey,
        // F27 (a): `0` admits a busy Mac's requests unprojected until its
        // first isolated prefill rate (`ContendedPrefillAdmission`).
        ContendedPrefillAdmission.environmentKey,
        // The contended fallback's floor; `0` restores 0.10.24's
        // unfloored contended rate and reads or writes no file (`DeadlineRateFloor`).
        DeadlineRateFloor.environmentKey,
        NativePrefillEvidence.environmentKey,
        GlobalKVCacheBudget.idleCacheSweepEnvironmentKey,
        CoResidencyMemoryPolicy.environmentKey,
        CoResidencyMemoryPolicy.mmapWeightsEnvironmentKey,
        EngineV2Factory.segmentRetentionEnvironmentKey,
        EngineV2Factory.segmentHostZerosEnvironmentKey,
        // Qwen4 paged KV bounded-quantum tail (SDK opt-in, default off; only
        // exact `1` enables it). Forwarded at the operator's value so an
        // installed service and foreground runs parse the same switch; any
        // other value keeps the parent power-of-two layout.
        "DARKBLOOM_QWEN4_PAGED_SEGMENT_TAIL",
        EngineV2VisionPrefill.mediaPrepStreamEnvironmentKey,
        EngineV2VisionPrefill.gemmaMediaPrepStreamEnvironmentKey,
        SystemMemory.availabilityEnvironmentKey,
        MiMoV26WiredResidency.environmentFlag,
        GLM5NextWiredResidency.environmentFlag,
        Qwen4WiredResidency.environmentKey,
        Qwen4WiredResidency.heartbeatEnvironmentKey,
        IdleResidencyHeartbeat.environmentKey,
        // Default-on CBv2 idle wake, warm-hit finishing lane & prefill-completion
        // checkpoint publish rollback switches (`mlx-swift-lm`).
        "DARKBLOOM_CBV2_IDLE_WAKE",
        "DARKBLOOM_CBV2_IDLE_WAKE_LONG_BACKOFF",
        "DARKBLOOM_CBV2_IDLE_WAKE_COALESCE",
        "DARKBLOOM_CBV2_WARM_FINISHING_CLAIM",
        "DARKBLOOM_CBV2_FINISHING_LANE_MAX_TOKENS",
        "DARKBLOOM_CBV2_PREFILL_COMPLETION_PUBLISH",
        PrefixCachePolicy.mimoCompletePrefixEnvironmentFlag,
        SSDPrefixCachePolicy.incrementalCheckpointsFlag,
        SSDPrefixCachePolicy.parallelStageFlag,
        SSDPrefixCachePolicy.duplicateIdentityCacheFlag,
        SSDPrefixCachePolicy.terminalBeforePublicationFlag,
        ProviderLoop.coalesceTerminalCapacityKey,
        ProviderLoop.coalesceAdmitCapacityKey,
        SSDPrefixCachePolicy.pinnedRecoveryScanFlag,
        FollowUpCheckpointAdmission.environmentKey,
        SSDPrefixCachePolicy.ttlModeEnvironmentFlag,
        RequestCachePolicy.localServingEnvironmentKey,
        PromptTokenCarryPolicy.environmentKey,
        // Incremental byte-level streaming detokenizer; off keeps the parent.
        IncrementalDetokenizerPolicy.environmentKey,
        "DARKBLOOM_TTFT_GDN_BLOCKED",
        EngineV2SlotFactory.mimoRectangularVerifyEnvironmentKey,
        GemmaJSONAnswerPolicy.environmentKey,
        MediaJSONAnswers.environmentKey,
        GemmaPromptContract.environmentKey,
        PromptTokenCachePolicy.environmentKey,
        PromptTokenCachePolicy.capacityEnvironmentKey,
        PromptTokenCachePolicy.verifyEnvironmentKey,
        PromptTokenCachePolicy.ttlEnvironmentKey,
        // The re-registration timing's rollback (`UnauthorizedConnectionRecovery`).
        UnauthorizedConnectionRecovery.environmentKey,
        QwenStrictToolGrammar.environmentKey,
        QwenStrictToolGrammar.allToolsEnvironmentKey,
        QwenStrictToolGrammar.nullableChoiceEnvironmentKey,
        QwenStrictToolGrammar.nemotronEnvironmentKey,
        NemotronSuperToolGrammar.environmentKey,
        ChatTemplateLoopRewrites.environmentKey,
        ChatTemplateLoopRewrites.unscopedKey,
        ToolConstraintFactory.cacheEnvironmentKey,
        Inkling2PromptContract.laterSystemEnvironmentKey,
        ToolSchemaRefPolicy.environmentKey,
        // SDK-read (`StreamingGemma4ReasoningParser.reopenedThoughtsEnabled`, once per
        // process): reopened Gemma thoughts go to reasoning; `0` keeps 0.10.12's parsing.
        "DARKBLOOM_GEMMA_REOPENED_THOUGHTS",
        WorkFIFOPolicy.coldLoadReleaseEnvironmentKey,
        ModelCalibrationPolicy.shapeWarmupEnvironmentKey,
        // An interrupted first bootstrap retries at the next 0.5 s idle gap;
        // `0` restores the 30 s backoff (`ModelCalibrationPolicy.fastRetry`).
        ModelCalibrationPolicy.fastRetryEnvironmentKey,
        TokenLimitCutPolicy.environmentKey,
        TokenLimitCutPolicy.cutFramesEnvironmentKey,
        StrictToolCallPolicy.environmentKey,
        FailedStreamedCallPolicy.environmentKey,
        LengthFinishWithCallsPolicy.environmentKey,
        LengthFinishWithCallsPolicy.gemmaEnvironmentKey,
        QwenCallEndGuard.environmentKey,
        GLM5NextProtectedModel.rectangularVerifyEnvironmentKey,
        JSONAnswerPolicy.glmEnvironmentKey,
        GLM5NextSchemaMiss.environmentKey,
        EngineV2Factory.glm5NextDecodeStepsKey,
        NemotronSuperLocalPrefill.decodeStepsKey,
        EngineV2Factory.gemma4DecodeStepsKey,
        EngineV2Factory.qwen4DecodeStepsKey,
        EngineV2Factory.gptossDecodeStepsKey,
        LocalTTFTTrace.environmentKey,
        LocalHeadHoldWake.environmentKey,
        LifecycleStateWriteGate.environmentKey,
        ProviderTelemetryBatch.environmentKey,
        ProviderSchedulingFairness.switchKey,
        ProviderSchedulingFairness.shortPromptTokensKey,
        ProviderSchedulingFairness.longPromptTokensKey,
        ProviderSchedulingFairness.maxLongPrefillsKey,
        NemotronSuperLocalBridgeBuilder.concurrentImagesKey,
        NemotronSuperLocalBridgeBuilder.concurrentVideoKey,
        NemotronSuperLocalBridgeBuilder.firstContentRefusalKey,
        MediaIngest.maxImagesEnvironmentKey,
        MediaIngest.everyRoleEnvironmentKey,
        GLM5NextPromptPolicy.referenceToolHistoryEnvironmentKey,
        ToolStreamPreparation.streamToolCallsEnvironmentKey,
        ToolStreamPreparation.streamForcedToolCallsEnvironmentKey,
        ToolStreamPreparation.streamForcedQwenToolCallsEnvironmentKey,
        ToolStreamPreparation.streamForcedGPTOSSToolCallsEnvironmentKey,
        InklingForcedToolCalls.environmentKey,
        InklingAutoToolGrammar.environmentKey,
        InklingRepeatCallGuard.environmentKey,
        GPTOSSToolCallRecovery.environmentKey,
        ToolStreamPreparation.streamNativeToolCallsEnvironmentKey,
        ToolStreamPreparation.streamGLMToolCallsEnvironmentKey,
        JSONAnswerPolicy.familiesEnvironmentKey,
        QwenJSONSchemaRewrite.environmentKey,
        QwenJSONSchemaRewrite.validateWidenedEnvironmentKey,
        JSONAnswerPolicy.qwenWhitespaceCapEnvironmentKey,
        JSONAnswerPolicy.qwenToolFreeChoicesEnvironmentKey,
        JSONAnswerPolicy.qwenAnswerReserveEnvironmentKey,
        JSONAnswerPolicy.bonsai9BEnvironmentKey,
        JSONAnswerPolicy.qwen4EnvironmentKey,
        LocalNoncomplianceRefusal.environmentKey,
        ReasoningPromptProbe.plainTailContentSeedEnvironmentKey,
        "DARKBLOOM_GEMMA4_NAX_ROW_MAP",
        "DARKBLOOM_GEMMA4_MTP_COMMAND_BUFFERS",
        "DARKBLOOM_GEMMA4_IDLE_WAKE",
        "DARKBLOOM_GEMMA4_PARALLEL_ARGMAX",
        "DARKBLOOM_GEMMA4_RECT_ATTENTION",
        "DARKBLOOM_GEMMA4_CB_OPS",
        "DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD",
        "DARKBLOOM_GEMMA4_COMPILED_FEEDFORWARD_SORTED",
        "DARKBLOOM_GEMMA4_CBV2_BATCH_DECODE_SCOPE",
        "DARKBLOOM_GEMMA4_MTP_ROW_WIDTHS",
        "DARKBLOOM_GEMMA4_PARALLEL_ARGMAX",
        "DARKBLOOM_GEMMA4_IDLE_WAKE",
        "DARKBLOOM_GEMMA4_IDLE_WAKE_LONG_BACKOFF",
        "DARKBLOOM_GEMMA4_IDLE_WAKE_COALESCE",
        "DARKBLOOM_CBV2_STEP_HOTPATH",
        // Seam-wide certified-token rollback, plus T3-KER's row-mapped NAX
        // group32 opt-in.
        "DARKBLOOM_CERTIFIED_TOKENS",
        "DARKBLOOM_GEMMA4_NAX_GROUP32",
        "DARKBLOOM_GEMMA4_FUSED_NORMS",
        "DARKBLOOM_GEMMA4_FUSED_ATTENTION_PROLOGUE",
        "DARKBLOOM_GEMMA4_FUSED_ROUTING",
        "DARKBLOOM_EXACT_GEGLU",
        "DARKBLOOM_GEMMA4_FUSED_EXPERT_SUM",
        // SDK-read (`Qwen35InlineMTPAssistant`, at model load): Qwen 3.5-family decode
        // rows that may speculate together (unset = one row, today's path) and the
        // cohort rollbacks.
        "DARKBLOOM_QWEN_MTP_MAX_BATCH",
        "DARKBLOOM_QWEN_MTP_ROW_WIDTHS",
        "DARKBLOOM_QWEN_MTP_COHORT_DRAFTS",
        "DARKBLOOM_QWEN_MTP_VERIFY_SORT_MIN",
        MTPAutomaticVerificationPolicy.gemmaLoneRowEnvironmentKey,
        MTPAutomaticVerificationPolicy.gemmaTwoDraftsEnvironmentKey,
        MTPAutomaticVerificationPolicy.gemmaM5UltraLoneRowEnvironmentKey,
        MTPAutomaticVerificationPolicy.gemmaMaxDraftPromptTokensEnvironmentKey,
        GemmaLayerSubmission.environmentKey,
        EngineV2KVQuantizationPolicy.gemmaNativeRowsBeforeAssistantEnvironmentKey,
        "DARKBLOOM_QWEN35_DECODE_COMMAND_BUFFERS",
        // SDK-read (`CBv2MTPConfig.envPenaltySpeculation`, once per process): rows
        // with a presence/frequency penalty speculate with exact acceptance;
        // `0`, `false`, `no` or `off` keeps them target-only (0.10.15).
        MTPPenaltyRows.environmentKey,
        // SDK-read (`CBv2MTPConfig.envRepetitionPenaltySpeculation`, once per process):
        // rows with a repetition penalty speculate with exact acceptance on the builds
        // that opt in; `0`, `false`, `no` or `off` keeps them target-only.
        MTPRepetitionPenaltyRows.environmentKey,
        // SDK-read (`CBv2MTPConfig.envStopStringSpeculation`, once per process): rows
        // with `stop` strings speculate on the builds that opt in; `0`, `false`, `no`
        // or `off` keeps them target-only.
        MTPStopStringRows.environmentKey,
        Inkling2MTPProfilePolicy.maxDraftKey,
        Inkling2MTPProfilePolicy.coupledKey,
        Gemma4MTPCoupledPolicy.coupledKey,
        // Qwen 3.6 per-build MTP opt-ins (`SDKFeatureDefaults`, default off).
        SDKFeatureDefaults.qwen36StopStringMTPKey,
        SDKFeatureDefaults.qwen36ConstraintSpansKey,
        SDKFeatureDefaults.qwen36GrammarMTPKey,
        // Qwen 3.6 / Qwen35MoEModel demanded checkpoint opt-ins (`EngineV2Factory`, default off).
        EngineV2Factory.qwen35MoEDemandedShortCheckpointKey,
        EngineV2Factory.qwen35MoEDemandedLatestCheckpointKey,
        // SDK-read (`CBv2MTPConfig.envLogprobSpeculation`, once per process): rows
        // that request logprobs speculate on the builds that opt in; `0`, `false`,
        // `no` or `off` keeps them target-only.
        MTPLogprobRows.environmentKey,
        // SDK-read (`CBv2MTPConfig.envLogitBiasSpeculation`, once per process): rows
        // with a `logit_bias` speculate on the builds that opt in; `0`, `false`,
        // `no` or `off` keeps them target-only.
        MTPLogitBiasRows.environmentKey,
        // SDK-read (`CBv2MTPConfig.envBatchDepth` in `CBv2MTPRoundDriver`): `0`
        // restores the minimum of the rows' own MTP depths for a batch.
        "DARKBLOOM_CBV2_MTP_BATCH_DEPTH",
        // SDK-read (`Inkling2Model.mtpCommandBufferOperations`, once per process):
        // operations per Inkling 2 MTP-round command buffer (400); `0` keeps MLX's
        // defaults, as 0.10.19 did.
        "DARKBLOOM_INKLING2_MTP_CB_OPS",
        // SDK-read (`CBv2PrefixCheckpointStride.current`, once per process): which
        // prefill chunk boundaries take a prefix checkpoint: `all` (the default),
        // `last` or a whole number n.
        "DARKBLOOM_PREFIX_CHECKPOINT_STRIDE",
        SSDPrefixCachePolicy.elevatedStageFlag,
        "DARKBLOOM_PAIR_CACHE_ADVERTISEMENT",
        // SDK-read (`CBv2TerminalGeneratedCheckpoint.enabled`, once per process)
        // and provider-read (store build and evidence sequencer): opt-in terminal
        // generated-token complete checkpoints and their ready-receipt proof
        // chain; `1`, `true`, `yes` or `on` (trimmed, any case) enable.
        "DARKBLOOM_PREFIX_CHECKPOINT_GENERATED",
        // SDK-read (`LogitsPipelineV2.topKFirstEnabled`, once per process): a
        // sampled row whose top-k is at most 1,024 sorts only its top-k
        // candidates; on by default (`SDKFeatureDefaults`), `0` turns it off.
        "DARKBLOOM_CBV2_TOPK_FIRST",
        // SDK-read (`Qwen4ExpPLEResidency.useMmap(forModelType:)`, at each native
        // Qwen4 load): `1` reads n-gram rows from SSD, `0` keeps them resident,
        // for every Qwen4 model; unset keeps each type's default
        // (`Qwen4NgramResidency`). A value `provider.toml` projected is not forwarded.
        Qwen4NgramResidency.environmentKey,
        // SDK-read (`Qwen4ExpPLEResidency.resolvedMode(forModelType:)`): `memory`
        // or `ssd` for every Qwen4 model, winning over the switch above.
        Qwen4NgramResidency.residencyEnvironmentKey,
        // SDK-read (`CBv2SchedulerConfig.envFinishingPromptsPassPartialCap`, once
        // per process): a waiting text prompt that finishes in one step is
        // admitted beside a partial prefill; on by default, `0` turns it off.
        "DARKBLOOM_CBV2_FINISHING_PROMPT_LANE",
        // SDK-read (`CBv2SchedulerConfig.envFinishingPromptsClaimUnderFixedGrid`,
        // once per process): under a fixed prefill chunk grid (Qwen4-35B-A3B),
        // a waiting text prompt whose remainder fits one grid cell takes the
        // next step's cell instead of waiting for a long prompt's whole
        // prefill; off unless `1`, `true`, `yes` or `on`.
        "DARKBLOOM_CBV2_FINISHING_PROMPT_LANE_ON_GRID",
        // SDK-read (`CBv2LayerSubmission.configuredStride`, once per process):
        // every CBv2 engine without its own stride submits its decode steps'
        // graphs every N attention layers; unset or `0` is off.
        "DARKBLOOM_CBV2_LAYER_SUBMIT",
        // SDK-read (`CBv2LayerSubmission.configuredIncludesPrefill`, once per
        // process): `1`, `true`, `yes` or `on` also submits steps that carry
        // prompt work early; unset or anything else keeps it to decode.
        "DARKBLOOM_CBV2_LAYER_SUBMIT_PREFILL",
        // SDK-read (`Inkling2DSparkDrafter.rowBlocksFromEnvironment`, once per
        // process): `1` runs each row's DSpark block over its own context in a
        // multi-row round; off unless set.
        "DARKBLOOM_INKLING2_DSPARK_ROW_BLOCKS",
        // SDK-read (`EngineLoopV2.nativeSegmentReleaseEnvironmentKey`): idle seconds
        // before an issued GLM pool returns its free segments; `0` is the rollback.
        "DARKBLOOM_NATIVE_SEGMENT_RELEASE",
        NativeReasoningBudget.environmentKey,
        // SDK-read (`GemmaFunctionParser.schemaCoercionEnabled`): quoted Gemma
        // numbers typed by the tool's schema at frame close; `0` keeps strings.
        "DARKBLOOM_GEMMA_SCHEMA_COERCION",
        // SDK-read (`GemmaFunctionParser.compatSchemaReading`), opt-in `1`: the
        // compatibility reader reads unquoted Gemma values by their schema, as
        // the strict parser does: a typed field gets its value (off, the text).
        "DARKBLOOM_GEMMA_COMPAT_SCHEMA_READING",
        // SDK-read (`GemmaFunctionParser.quotedLiterals`), opt-in `1`: a quoted
        // `true` / `false` / `null` becomes its literal only where the declared
        // type (one, or a list without string) includes boolean / null.
        "DARKBLOOM_GEMMA_QUOTED_LITERALS",
        // Opt-in `1` (`GemmaFormatResample`): one same-Mac fresh draw for a
        // Gemma 4 call refused for `format` or `pattern` alone.
        "DARKBLOOM_GEMMA_FORMAT_RESAMPLE",
        // Opt-in `1` (`GemmaChosenToolRetry`): one same-Mac retry of a refused
        // Gemma 4 call, held to the schema of the function it chose.
        "DARKBLOOM_GEMMA_CHOSEN_TOOL_RETRY",
        // Opt-in `1` (`GemmaRetryBesideLoopExit`): a Gemma 4 same-Mac retry is
        // admitted beside the loop exit, while that exit has not fired.
        "DARKBLOOM_GEMMA_RETRY_BESIDE_LOOP_EXIT",
        // Opt-in `1` (`GemmaGrammarText`): Gemma 4 call grammars may write tab,
        // line breaks and `<` in free strings, never a structural marker.
        "DARKBLOOM_GEMMA_GRAMMAR_TEXT",
        // SDK-read (`ToolArgumentOrder.enabledInProcess`, once per process):
        // Qwen XML tool calls keep their arguments in generation order; `0`
        // returns them key-sorted.
        "DARKBLOOM_TOOL_ARGUMENT_ORDER",
        // SDK-read (`ToolParserFixes.enabledInProcess`, once per process):
        // `0` restores the earlier tool-call parser behaviour.
        "DARKBLOOM_TOOL_PARSER_FIXES",
        // SDK-read (`QwenXMLValueClose`, once per process), and by the
        // provider's Qwen call grammar and call end guard when they are built:
        // a Qwen XML value's `</parameter>` closes it only before whitespace and
        // `<parameter=` or `</function>`; `0` closes it at the first one.
        "DARKBLOOM_QWEN_VALUE_CLOSE",
        // A forced call outside the compiled schema subset is served on the
        // families without a schema grammar; `0` refuses it (`ForcedToolWiden`).
        ForcedToolWiden.environmentKey,
        // Every `auto` and forced call frame held to its declaration on the
        // named types (`ToolArgumentGrammar`); unset holds Qwen4-35B-A3B's
        // only, and `0` restores it off there too.
        ToolArgumentGrammar.environmentKey,
        // A held Qwen4-35B-A3B call frame caps each run of whitespace the
        // parser skips at 64 bytes; `1` every family, `0` unbounded runs
        // everywhere (`QwenToolWhitespaceCap`).
        QwenToolWhitespaceCap.environmentKey,
        // A held Qwen4-35B-A3B text value pending its close simulates only the
        // pieces that can be refused there; `1` every family, `0` the full
        // simulation everywhere (same mask, slower; `QwenValueCloseFastMask`).
        QwenValueCloseFastMask.environmentKey,
        // F31's grammar half (a held frame's and the Qwen 3.5 call end guard's
        // value close) for Qwen4-35B-A3B unset; `1` every family, `0` off
        // everywhere (`QwenValueCloseGrammar`).
        QwenValueCloseGrammar.environmentKey,
        // Empty messages, an out-of-range temperature and an invalid
        // json_schema are refused with 400; `0` serves them (`RequestValidation`).
        RequestValidation.environmentKey,
        // Declined reasoning is withheld on every covered family; `0` keeps
        // it to Flint, GLM-5.3 and Inkling 2 (`ProviderPromptContractPipeline`).
        ProviderPromptContractPipeline.declinedReasoningEnvironmentKey,
        // A Qwen4-35B-A3B logprobs request with no thinking control renders
        // the no-thinking prompt; `0` keeps thinking on by default
        // (`Qwen4LogprobsThinkingDefault`).
        Qwen4LogprobsThinkingDefault.environmentKey,
        // The provider's splitters and filters find, hold and cut markers by
        // scalar; `0` restores every Character search (`ProviderScalarMarkers`).
        ProviderScalarMarkers.environmentKey,
        GenerationLoopGuardPolicy.environmentKey,
        GenerationLoopExitThinkingPolicy.environmentKey,
        GenerationLoopExitThinkingPolicy.finalExitEnvironmentKey,
        EngineV2SamplingDefaults.qwen35NineBPenaltyEnvironmentKey,
        GLM5ToolSuffix.environmentKey,
        Inkling2OutputChannels.undeclaredCallTextEnvironmentKey,
        Inkling2AnswerPrefill.environmentKey,
        Inkling2AnswerPrefill.toolsEnvironmentKey,
        Inkling2AnswerPrefill.forcedCallEnvironmentKey,
        Inkling2AnswerPrefill.declinedReasoningEnvironmentKey,
        InklingThoughtBudget.environmentKey,
        InklingMaxTokensCap.environmentKey,
        InklingToolHeartbeatHold.environmentKey,
        InklingAutoCallCheck.environmentKey,
        // Opt in to checking even after visible output and using captured
        // declarations when the Inkling auto grammar or retry is enabled.
        InklingAutoCallCheck.everyCallKey,
        InklingToolReasoningHold.environmentKey,
        InklingToolReasoningHold.gemmaEnvironmentKey,
        InklingToolReasoningHold.qwen4EnvironmentKey,
        InklingAutoCallRetry.environmentKey,
        GemmaAutoCallRetry.environmentKey,
        GemmaAutoCallCheck.environmentKey,
        GemmaToolArgumentChecks.environmentKey,
        GemmaAutoCallCheck.frameAtLimitKey,
        ToolArgumentNulls.environmentKey,
        ToolConstraintValidation.formatsEnvironmentKey,
        TypelessNullToolSchemas.environmentKey,
        ToolSchemaNormalization.passthroughEnvironmentKey,
        // The broad schema check's verdicts are pass/fail/undecided and only a
        // decisive fail refuses; `0` restores the two-valued verdicts
        // (`ToolConstraintValidation.schemaTriState`, TESTAUDIT D7-S1).
        ToolConstraintValidation.triStateEnvironmentKey,
        // Opt-in (`1`): a non-literal `pattern` is decided by a JavaScript
        // `u`-mode subset; unset decides only literal patterns (`JSPatternRegex`,
        // TESTAUDIT D7-L1).
        JSPatternRegex.environmentKey,
        // Opt-in (`1`): a Gemma 4 `auto` call is held to its declarations in the
        // sampler once it opens (`GemmaAutoToolGrammar`); off by default.
        GemmaAutoToolGrammar.environmentKey,
        // Opt-in (`1`): forced and no-tool call grammars cache their masks and
        // keep chained decode (`ToolConstraintMasks`); off by default.
        ToolConstraintMasks.environmentKey,
        // Flint's JSON strings admit `\uXXXX` exactly as JSONDecoder reads it;
        // `0` admits any four hex digits (`FlintJSONSurrogatePairs`, D7-S2).
        FlintJSONSurrogatePairs.environmentKey,
        // A token's logprob `bytes` are its own vocabulary bytes; `0` restores
        // the decoded text's bytes (`LogprobRawBytes`, TESTAUDIT LP-1).
        LogprobRawBytes.environmentKey,
        // With it on, a SentencePiece `<0xNN>` piece's `bytes` are its byte;
        // `0` keeps the text's bytes for such pieces (Gemma's byte fallback).
        LogprobRawBytes.byteFallbackEnvironmentKey,
        // A non-finite logprob is written as -9999.0; `0` passes it unchanged
        // (`LogprobFiniteClamp`).
        LogprobFiniteClamp.environmentKey,
        // A returned `<think>` thought's tokens leave `logprobs.content`; `0`
        // returns them as before (`ReturnedThoughtLogprobs`).
        ReturnedThoughtLogprobs.environmentKey,
        // A negative integer `seed` is its bit pattern; `0` refuses it with a
        // 400 (`SeedAnyInteger`, TESTAUDIT PM-1).
        SeedAnyInteger.environmentKey,
        // `max_completion_tokens` is the output limit, the smaller with
        // `max_tokens`; `0` restores each path's earlier reading
        // (`MaxCompletionTokens`, TESTAUDIT PM-2).
        MaxCompletionTokens.environmentKey,
        // A prompt that fills one Mac's window reaches the coordinator as a
        // pair's (`capacity` / `request_exceeds_context`); `0` restores
        // `invalid_request` / `client_error` (`ContextRefusalAsPair`, PE-1).
        ContextRefusalAsPair.environmentKey,
        // Qwen4's reasoning_tokens counts the thought's generated token ids;
        // `0` re-tokenizes the reasoning text (`ReasoningTokensFromIDs`, UD-1).
        ReasoningTokensFromIDs.environmentKey,
        // Nemotron Super's client stops skip its reasoning and tool-call
        // frames; `0` matches them everywhere (`SuperStopScope`).
        SuperStopScope.environmentKey,
        // Diffusion Gemma's client stops skip its thought and tool-call frames
        // (needs the SDK's scoped native block decoder); `0` matches them
        // everywhere (`NativeBlockStopScope`).
        NativeBlockStopScope.environmentKey,
        // SDK-read (`StreamFailureClass`, once per process): a streamed failure
        // reports the collected response's class (`tool_noncompliance` for
        // output that breaks the request's contract); `0` restores
        // `server_error` frames. The local API's framed errors only.
        "DARKBLOOM_STREAM_FAILURE_CLASS",
        // SDK-read (`CollectedLogprobs`, once per process): a collected chat
        // completion keeps the logprob entries its stream would; `0` keeps
        // every captured entry.
        "DARKBLOOM_COLLECTED_LOGPROBS_AS_STREAMED",
        // SDK-read (`ResponsesIncompleteItem`, once per process): a Responses
        // item cut by `length` or `content_filter` ends `incomplete`; `0`
        // keeps it `completed`. The local API only.
        "DARKBLOOM_RESPONSES_INCOMPLETE_ITEM",
        GrammarOnlyToolParsing.environmentKey,
        GPTOSSForcedToolCalls.environmentKey,
        GPTOSSAutoToolGrammar.environmentKey,
        GPTOSSAutoToolGrammar.widenEnvironmentKey,
        GPTOSSJSONAnswers.environmentKey,
        GLM5NextVisionBudget.geometryEnvironmentKey,
        GLM5NextVisionBudget.longVideoFitEnvironmentKey,
        GLM5NextVisionBudget.longVideoSamplingEnvironmentKey,
        MediaIngest.qwenVideoFramesEnvironmentKey,
        MediaIngest.qwenVideoTokensEnvironmentKey,
        MediaIngest.qwen4MoEVideoBudgetEnvironmentKey,
        Qwen4NativeChatEncoding.environmentKey,
        // Gemma 4's native non-Jinja chat encoder is opt-in; unset or off keeps
        // the template route (`Gemma4NativeChatEncoding`).
        PromptContractIdentity.gemma4NativeEncoderEnvironmentKey,
        Gemma4NativeChatEncoding.verifyEnvironmentKey,
        Gemma4NativeChatEncoding.fastRenderEnvironmentKey,
        Qwen4SegmentTokenCache.environmentKey,
        Qwen4ImageReservation.environmentKey,
        MediaIngest.qwen4ImageMaxTokensKey,
        "DARKBLOOM_QWEN4_DECODE_TEXT_POSITIONS",
        OwnerMemoryWait.environmentName,
        OwnerMemoryWait.firstTokenWaitEnvironmentName,
        OwnerMemoryWait.sharedGrantWaitEnvironmentName,
        DecodeRateIdleAge.environmentKey,
        // The sub-floor rule's off switch (`EngineV2Bridge.subFloorRefusalKey`).
        EngineV2Bridge.subFloorRefusalKey,
        // Track 2 compact binary chunk framing opt-in (default off).
        CompactChunkFraming.providerEnvironmentKey,
        ProviderWireFastPath.environmentKey,
        ProviderNetworkingTuning.environmentKey,
        ModelHotSwapSwitch.environmentKey,
        // Track 4 prefix-cache provider switches (forwarded at their exact
        // value so the provider parser owns semantics): heartbeat advertisement
        // coalescing, media pre-media block keys, root-shared write-budget
        // bucket, serialized-byte budget admission, full ReadyV2 anchor
        // publication and the SSD hit stage-time floor.
        PrefixCacheAdvertisementCoalescer.environmentFlag,
        EngineV2MediaPrefixCacheKeys.environmentKey,
        SSDPrefixCachePolicy.sharedWriteBudgetFlag,
        SSDPrefixCachePolicy.exactBudgetAdmissionFlag,
        SSDPrefixCachePolicy.readyFullAnchorsFlag,
        SSDPrefixCachePolicy.ssdHitStageFloorFlag,
        SSDPrefixCachePolicy.fastCheckpointCodecFlag,
        // Track 4 MLX SDK prefix-cache switches read by the linked SDK in this
        // process. Exact values survive into the installed service; the SDK
        // parsers own their affirmative-value semantics.
        "DARKBLOOM_PREFIX_MEDIA_BLOCK_KEYS",
        "DARKBLOOM_PREFIX_REQUIRE_TENANT_SALT",
        "DARKBLOOM_PREFIX_SHARED_MEDIA_PREFIX",
        "DARKBLOOM_PREFIX_RECURRENT_PROMPT_END",
        // Provider /metrics hardware load, power, thermal and fan gauges
        // (`HardwareTelemetrySwitch`).
        HardwareTelemetrySwitch.environmentKey,
    ] + exactInferenceOverrides + MiMoV26DecodeDefaults.environmentKeys + MiMoV26DecodeDefaults.verifyEnvironmentKeys

    // Preserve even an explicit empty value: SDK parsing and serving profile
    // selection must see the same environment as a foreground launch.
    private static let exactInferenceOverrides: [String] = [
        // Even an empty master vetoes the individual diagnostics.
        "DARKBLOOM_GEMMA4_MTP_RECT_VERIFY",
        "DARKBLOOM_QWEN_MTP_BATCHED_ATTENTION",
        // Qwen4-35B-A3B's near-prompt-end demanded checkpoint cut under its
        // fixed prefill grid (`EngineV2Factory.qwen4NearEndCheckpointKey`);
        // off unless `1`, `true`, `yes` or `on`, until cold-vs-warm parity is
        // qualified.
        EngineV2Factory.qwen4NearEndCheckpointKey,
        // Wave-4 SDK switches (mlx-swift-lm PRs #612-#618): the operator's exact
        // value, no provider default. Default-on keys take their off words;
        // default-off opt-ins take their on words.
        "DARKBLOOM_QWEN35_A3B_ROW_OWNED_ROUTER",
        "DARKBLOOM_QWEN4_MOE_NAX_GATEUP_BM128",
        "DARKBLOOM_QWEN3VL_FUSED_SDPA_72",
        "DARKBLOOM_GLM5NEXT_ABSORBED_VALUE_BF16",
        "DARKBLOOM_DEEPSEEK_V4_SPARSE_GATHER_1D",
        "DARKBLOOM_DEEPSEEK_INDEXER_NAX",
        "DARKBLOOM_RESIDUAL_RMS_NORM_M4",
        "DARKBLOOM_GEMMA4_MTP_BATCHED_ATTENTION",
        "DARKBLOOM_NEMOTRON35_MTP_BATCHED_ATTENTION",
        "DARKBLOOM_PAGED_MTP_MULTI_QUERY",
        // Exact `1` opt-ins; their independent SDK master switches still win.
        "DARKBLOOM_CBV2_PAGED_ROWS_SDPA_PARTITION",
        "DARKBLOOM_QWEN4_QSA_DECODE_QK_DC32",
        "DARKBLOOM_QWEN4_QSA_INDEXER_NAX_SKIP_MASKED",
    ]

    static let passthroughEnvKeys = [
        "DARKBLOOM_DRAIN_TIMEOUT_SECONDS",
        "DARKBLOOM_PREFIX_CACHE",
        "DARKBLOOM_PREFIX_CACHE_MEMORY",
        MemoryOnlyPrefixCachePolicy.modeEnvironmentKey,
        MemoryOnlyPrefixCachePolicy.maximumMegabytesEnvironmentKey,
        "DARKBLOOM_PREFIX_CACHE_DISK_GB",
        "DARKBLOOM_PREFIX_CACHE_SSD_MAX_WRITE_GB_PER_DAY",
        "DARKBLOOM_MLX_RESOURCE_DEBUG", "DARKBLOOM_CBV2_PAGED_KV",
        "DARKBLOOM_CBV2_KV_QUANTIZATION",
        "DARKBLOOM_CBV2_CHECKPOINT_QUANTIZATION",
        "DARKBLOOM_CBV2_MTP", "DARKBLOOM_MTP_MAX_RECTANGULAR_TOKENS",
        "DARKBLOOM_CONSTRAINT_SPANS", "DARKBLOOM_CBV2_MTP_GRAMMAR",
        "DARKBLOOM_KV_BACKEND_GUARD",
        "DARKBLOOM_MLX_CACHE_LIMIT_GB", "DARKBLOOM_MLX_MEMORY_RESERVE_GB",
        "DARKBLOOM_R2_CDN_URL",
        ClusterLocalPairUpdate.environmentKey,
        ClusterMemoryRefusalReplan.environmentKey,
        ClusterJournalAutoRecover.environmentKey,
        ClusterUpdateReplanGuard.environmentKey,
        ServingVolumeCheck.environmentKey,
        // Provider pressure/drain signalling + predictive shedding opt-in / rollback.
        ProviderPressureSignals.environmentKey,
        ProviderPressureSignals.alternateEnvironmentKey,
        // W2-56 OOM detection/containment switch.
        OOMContainment.environmentKey,
        // Provider admission/backpressure/cancellation control switch.
        ProviderAdmissionControlPolicy.environmentKey,
        // Provider stream error taxonomy/retry/cancel architecture.
        ProviderStreamErrorArchitecture.environmentKey,
    ] + inferencePassthroughEnvKeys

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
    /// the service projects its own configuration.
    static func passthroughEnvironment(
        from environment: [String: String],
        injected: Set<String> = SDKFeatureDefaults.injectedKeys,
        qwen4ResidencyProjected: Bool = Qwen4NgramResidency.projectedHere
    ) -> [String: String] {
        var out = GemmaOptimizationEnvironment.daemonDrainPassthrough(
            from: environment)
        for key in passthroughEnvKeys where !SDKFeatureDefaults.isInjected(key, in: environment, injected: injected) {
            if let value = environment[key], !value.isEmpty || exactInferenceOverrides.contains(key) {
                out[key] = value
            }
        }
        let heartbeat = CapacityHeartbeatThrottle.environmentKey
        if let ms = CapacityHeartbeatThrottle.overrideMillis(environment[heartbeat]) { out[heartbeat] = String(ms) }
        let stats = PrefixCachePolicy.statsIntervalEnvironmentFlag
        if let raw = environment[stats], let seconds = Int(raw), (0...86400).contains(seconds) {
            out[stats] = String(seconds)
        }
        // Preserve an explicit width even at or below the plain chunk: the
        // factory disarms that stripe, whereas omission selects the default.
        let stripeKey = EngineV2Factory.qwen4A3BStripeKey
        if let raw = out[stripeKey], !EngineV2Factory.reviewedPrefillStripes.contains(raw) {
            out[stripeKey] = nil
        }
        if Qwen4NgramResidency.isInjected(in: environment, projectedHere: qwen4ResidencyProjected) {
            out[Qwen4NgramResidency.environmentKey] = nil
        }
        // Reviewed restores and bounded storage overrides only. Do not persist
        // a release default injected by this process or a parent.
        let qwen4Kills = Qwen4KillSwitches.passthrough(from: environment).filter { key, _ in
            !SDKFeatureDefaults.isInjected(key, in: environment, injected: injected)
        }
        out.merge(qwen4Kills) { _, killSwitch in killSwitch }
        // Qwen4's network policy switches only tighten (`Qwen4NetworkPolicy`): each is forwarded only at a
        // value its own parser accepts, never a rejected one.
        out.merge(Qwen4NetworkPolicy.passthrough(from: environment)) { _, policy in policy }
        // Explicit empty disables this SDK route; dropping it would restore
        // the unset default. Preserve every supplied value without parsing it.
        let rowMapKey = "DARKBLOOM_GEMMA4_NAX_ROW_MAP"
        if let value = environment[rowMapKey] {
            out[rowMapKey] = value
        }
        // Explicit empty selects the guarded structural path; preserve every
        // supplied value so the installed service matches it.
        let schemaPassthroughKey = ToolSchemaNormalization.passthroughEnvironmentKey
        if let value = environment[schemaPassthroughKey] {
            out[schemaPassthroughKey] = value
        }
        // Persist only the worker opt-in, never native diagnostic/fault flags.
        let workerKey = AppAttestWorkerSelection.qualificationEnvironment
        if environment[workerKey] == "1" {
            out[workerKey] = "1"
        }
        // An explicitly empty/invalid memory policy fails toward free-only in
        // foreground mode too. Persist its canonical value instead of dropping
        // an empty value and silently restoring reclaim credit in the daemon.
        if let value = environment[SystemMemory.availabilityEnvironmentKey] {
            out[SystemMemory.availabilityEnvironmentKey] =
                SystemMemory.AvailabilityPolicy.resolve(value).rawValue
        }
        return out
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
        // operator actually has a per-machine off switch.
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
