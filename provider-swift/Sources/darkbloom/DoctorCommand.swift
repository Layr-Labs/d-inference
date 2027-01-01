import Foundation
import ArgumentParser
import DarkbloomProcessHardening
import ProviderCore

struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run local provider diagnostics.",
        discussion: "Diagnostics are read-only except for subprocesses used by public "
            + "ProviderCore checks, and except --clear-backend-guard, which removes "
            + "the crash-loop KV-backend guard record."
    )

    @OptionGroup var configOptions: ConfigOptions

    @Flag(help: "Treat warning-level checks as failures.")
    var strict = false

    @Option(help: "Override coordinator HTTP/WS URL for network diagnostics.")
    var coordinator: String?

    @Flag(help: "Print local provider identifiers used for support/debugging.")
    var support = false

    @Flag(help: "Clear the crash-loop KV-backend guard so backend selection resolves normally on the next model load, then exit.")
    var clearBackendGuard = false

    @Flag(help: "Print the hardware load sampler's capabilities and one sample as JSON, then exit.")
    var hardware = false

    mutating func run() async throws {
        let allowSecretReads = StartupHardeningGate.allowsSecretReads()
        if clearBackendGuard {
            try Self.runClearBackendGuard()
            return
        }
        if hardware {
            print(try await Self.hardwareReport())
            return
        }
        await runUpdateBannerIfEnabled()

        let snapshot = try loadRuntimeSnapshot(configOptions: configOptions)
        let bootSecurity = BootSecuritySnapshot.live()
        let coordinatorURL = coordinator ?? snapshot.config.coordinator.url
        let daemonState = DaemonStateFile.read()
        let daemonRunning = doctorDaemonProcessMatches(daemonState: daemonState)
        let pair = ClusterPairSummary.local(allowSecretReads: allowSecretReads)
        // How this Mac serves you comes first; on a Mac set to Only me the Darkbloom network's checks don't apply.
        let localAPI = await DoctorLocalAPI.live(config: snapshot.config, daemonState: daemonState,
                                                 daemonRunning: daemonRunning, pair: pair, allowSecretReads: allowSecretReads)
        let networkChecks = localAPI.runsNetworkChecks(coordinatorOverride: coordinator)
        var checks = buildDoctorChecks(snapshot: snapshot, bootSecurity: bootSecurity, servesDarkbloom: networkChecks)
        // The running service's own hold (a sandbox is per process, so it can differ from this command's checks).
        let serviceHold = serviceBootSecurityHold(
            Status.liveBootSecurityHold(daemonState, now: Date().timeIntervalSince1970))
        if let hold = serviceHoldCheck(serviceHold, servesDarkbloom: networkChecks) { checks.append(hold) }
        if networkChecks {
            checks.append(contentsOf: await buildCoordinatorDoctorChecks(
                snapshot: snapshot,
                coordinatorOverride: coordinator,
                allowSecretReads: allowSecretReads
            ))
        } else {
            checks.append(DoctorLocalAPI.networkNotNeeded)
        }
        // A Mac paired for a cluster: the cluster's own checks too (none on a single Mac).
        if allowSecretReads {
            checks.append(contentsOf: await buildClusterDoctorChecks(configPath: configOptions.config))
        }

        // Operator-facing diagnosis: trust reason, SE key, model fit, runtime,
        // billing, version — the "why am I / aren't I earning?" answers.
        let diagnosis = await localAPI.lines(networkChecks: networkChecks) + DoctorRunner.buildOperatorDiagnosis(
            snapshot: snapshot,
            coordinatorURL: coordinatorURL,
            networkChecks: networkChecks
        )

        print("\(BuildEnvironment.current.cliName) doctor \(ProviderCore.version)")
        print("Config: \(describeConfigPath(snapshot))")
        print("Build: \(BuildEnvironment.current.rawValue)")
        print("Coordinator: \(coordinatorURL)")
        print("Model CDN: \(ModelDownloader.resolveCDNURL())")
        print(Self.daemonLine(running: daemonRunning, paired: pair.paired, unsure: pair.pairingUnreadable))
        if allowSecretReads, let line = await Self.clusterLine(config: configOptions.config) { print(line) }

        // §16.5: did this box serve the KV backend it was configured for,
        // and is the snapshot that answer comes from still being refreshed?
        // Appended to the detailed checks so a refused explicit paged
        // request exits non-zero like any other FAIL. The configured
        // selection goes in alongside the state because an explicit
        // selection with no loaded slot is invisible in the state file.
        checks.append(contentsOf: KVPostureDiagnosis.checks(
            state: daemonState,
            daemonRunning: daemonRunning,
            now: Date().timeIntervalSince1970,
            heartbeatIntervalSecs: snapshot.config.coordinator.heartbeatIntervalSecs,
            configured: KVBackendSelection(
                global: snapshot.config.backend.engineV2KVBackend,
                byModel: snapshot.config.backend.engineV2KVBackendByModel)))

        // Crash-loop KV-backend guard, whether or not the daemon is running
        // — the guard matters MOST on a box the daemon just crash-looped on.
        if let guardRecord = KVBackendGuardStore.read() {
            checks.append(KVBackendGuardDiagnostics.doctorCheck(
                record: guardRecord,
                now: Date().timeIntervalSince1970,
                runningVersion: ProviderCore.version))
        }
        // Here, not in `buildDoctorChecks`: a low limit must not fail `verify`.
        let glmWiredLimit = GLMWiredLimitAdvice.doctorCheck(
            hardware: snapshot.hardware,
            glmInUse: GLMWiredLimitAdvice.glmInUse(snapshot: snapshot, daemonState: daemonState),
            limits: .live())
        if let glmWiredLimit { checks.append(glmWiredLimit.check) }
        // Here too: a past crash report must not fail `verify`.
        checks.append(GuardCrashDiagnostics.liveDoctorCheck())
        if let folder = programFolderCheck(CompiledProgramsFolder.notice()) { checks.append(folder) }

        // The high-signal diagnosis first (sectioned, with fixes).
        let color = DoctorTerminalStyle.enabled()
        let rendered = DiagnosticReportRenderer.render(
            diagnosis, color: color, additionalLevels: checks.map(\.status))
        if !rendered.isEmpty { print(rendered) }

        // Then the detailed low-level checks.
        print("")
        print(DoctorTerminalStyle.heading("DETAILED CHECKS", color: color))
        for check in checks {
            print("  \(DoctorTerminalStyle.marker(check.status, color: color)) \(check.name): \(check.detail)")
        }

        if let guide = bootSecurityActionGuide(bootSecurity, serviceHold: serviceHold) {
            print("")
            print(bootSecurityActionHeading(bootSecurity, serviceHold: serviceHold, servesDarkbloom: networkChecks))
            print(guide)
        }
        if let guide = glmWiredLimit?.actionGuide {
            print("")
            print(GLMWiredLimitAdvice.actionHeading)
            print(guide)
        }
        if support {
            print("")
            print("Support")
            print("  coordinator: \(coordinatorHTTPBase(coordinatorURL))")
            if allowSecretReads {
                let token = AuthTokenStore.load()
                let elsewhere = token != nil && AuthTokenStore.load(forOrigin: coordinatorURL) == nil
                print("  auth token: \(token == nil ? "missing" : elsewhere ? "present, for another coordinator (not sent to this one)" : "present")")
            } else {
                print("  auth token: skipped (metadata-only diagnostics: startup hardening did not succeed)")
            }
            print("  pid file: \(ProcessLifecycle.defaultPIDFile().path)")
        }

        if checks.contains(where: { $0.status.isFailure(strict: strict) })
            || DiagnosticReportRenderer.hasFailure(diagnosis, strict: strict)
        {
            throw ExitCode.failure
        }
    }

    /// `doctor --clear-backend-guard`: the manual exit from the crash-loop
    /// KV-backend guard. The automatic exit is the next release (the record
    /// binds one binary version); this verb exists for the operator who has
    /// diagnosed the box — or set the kill switch / an explicit backend —
    /// and wants `.auto` resolving normally again without waiting for one.
    ///
    /// The clear also RESETS the persisted crash-loop chain
    /// (`watchdog-state.json`): the guard usually gets cleared within
    /// minutes of the trip, so the state still holds a threshold-level
    /// counter and a recent `lastRestartAt` — without the reset, ONE crash
    /// during the operator's `darkbloom restart` retry would continue the
    /// old chain past the threshold and re-trip the guard immediately,
    /// instead of after the `crashLoopTripThreshold` restarts this command
    /// promises. The restart TIMERS (`downSince`, `lastRestartAt`) are kept:
    /// they describe real outages, not chain length, and a zero counter
    /// alone guarantees the next crash computes count 1.
    ///
    /// Parameters are seams for tests; production callers use the defaults.
    static func runClearBackendGuard(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        watchdogStateURL: URL = WatchdogStateStore.path(),
        now: Double = Date().timeIntervalSince1970,
        output: (String) -> Void = { print($0) }
    ) throws {
        guard let record = KVBackendGuardStore.read(environment: environment, now: now) else {
            output("No crash-loop KV-backend guard is present; nothing to clear.")
            return
        }
        output(
            "Crash-loop KV-backend guard: tripped "
                + "\(KVBackendGuardDiagnostics.ageText(record: record, now: now)) ago on "
                + "v\(record.providerVersion) after \(record.crashCount) crash-loop restarts.")
        guard KVBackendGuardStore.clear(environment: environment) else {
            printError(
                "Could not remove \(KVBackendGuardStore.path(environment: environment).path) "
                    + "— check permissions.")
            throw ExitCode.failure
        }
        var watchdogState = WatchdogStateStore.read(from: watchdogStateURL)
        if watchdogState.consecutiveCrashLoopRestarts != 0
            || watchdogState.lastRestartVersion != nil
        {
            let previousCount = watchdogState.consecutiveCrashLoopRestarts
            watchdogState.consecutiveCrashLoopRestarts = 0
            watchdogState.lastRestartVersion = nil
            if WatchdogStateStore.write(watchdogState, to: watchdogStateURL) {
                output(
                    "Also reset the watchdog's crash-loop restart chain "
                        + "(was \(previousCount)) so the retry gets a fresh trial window.")
            } else {
                output(
                    "WARNING: could not reset the crash-loop restart chain at "
                        + "\(watchdogStateURL.path) — one crash during the retry may "
                        + "re-trip the guard immediately.")
            }
        }
        output(
            "Cleared. On the next model load, `auto` retries paged only for the "
                + "candidate Qwen allowlist; all other models stay contiguous. "
                + "Automatic paged failures still fall back to contiguous. "
                + "Explicit backend settings, capability/span-mask vetoes and "
                + "`DARKBLOOM_CBV2_PAGED_KV=0` still apply. "
                + "Candidate rollout is not yet validated; see "
                + "docs/design/qwen-first-paged-ssd-rollout.md. If the box re-enters a crash "
                + "loop, the guard re-trips after "
                + "\(WatchdogPolicy.crashLoopTripThreshold) crash-loop restarts.")
    }
}

// MARK: - Doctor

typealias CheckStatus = DiagnosticLevel

extension DiagnosticLevel {
    func isFailure(strict: Bool) -> Bool {
        self == .fail || (strict && self == .warn)
    }

    init(_ verdict: BootSecurityVerdict) {
        switch verdict {
        case .pass: self = .pass
        case .warn: self = .warn
        case .fail: self = .fail
        }
    }
}

struct DoctorCheck {
    let name: String
    let status: CheckStatus
    let detail: String
}

func bootSecurityActionGuide(_ bootSecurity: BootSecuritySnapshot,
                             serviceHold: [BootSecurityIssue.Kind] = []) -> String? {
    var fixes = bootSecurity.issues.map { "\($0.name): \($0.fix)" }
    // Only this command's own refusal makes the service's remedy redundant; an advisory of the same kind doesn't.
    let ownRefusals = Set(bootSecurity.servingRefusals.map(\.kind))
    fixes += serviceHold.filter { !ownRefusals.contains($0) }
        .map { "\($0.displayName) (the running service): \($0.fix)" }
    return fixes.isEmpty ? nil : fixes.joined(separator: "\n")
}

/// ACTION REQUIRED only where a refusal keeps Darkbloom serving off (this command's own, or the running service's hold)
/// on a Mac that serves Darkbloom; otherwise the guide is advisory.
func bootSecurityActionHeading(_ bootSecurity: BootSecuritySnapshot, serviceHold: [BootSecurityIssue.Kind],
                               servesDarkbloom: Bool) -> String {
    let refused = !bootSecurity.servingRefusals.isEmpty || !serviceHold.isEmpty
    return servesDarkbloom && refused ? "BOOT SECURITY — ACTION REQUIRED" : "BOOT SECURITY — ADVISORY"
}

/// The kinds a running service holds for, from its state (unknown values are dropped).
func serviceBootSecurityHold(_ kinds: [String]?) -> [BootSecurityIssue.Kind] {
    (kinds ?? []).compactMap(BootSecurityIssue.Kind.init(rawValue:))
}

/// A row for the running service's own hold: it fails on a Mac that serves Darkbloom, and warns on an Only me Mac.
func serviceHoldCheck(_ kinds: [BootSecurityIssue.Kind], servesDarkbloom: Bool) -> DoctorCheck? {
    guard !kinds.isEmpty else { return nil }
    return DoctorCheck(
        name: "service boot security",
        status: servesDarkbloom ? .fail : .warn,
        detail: "the running service holds Darkbloom serving off: \(kinds.map(\.displayName).joined(separator: ", "))")
}

/// A warning where macOS can't store this app's compiled GPU programs; no row otherwise.
func programFolderCheck(_ notice: String?) -> DoctorCheck? {
    notice.map { DoctorCheck(name: "compiled programs", status: .warn, detail: $0) }
}

/// The service's log (`~/.darkbloom/provider.log`) is owner-only (`ProviderLogFile`): a warning otherwise, which the
/// service's next start fixes.
func providerLogCheck(_ permissions: mode_t?) -> DoctorCheck {
    guard let permissions else { return DoctorCheck(name: "provider log", status: .pass, detail: "not written yet") }
    let mode = String(permissions, radix: 8)
    guard ProviderLogFile.isOwnerOnly(permissions) else {
        return DoctorCheck(name: "provider log", status: .warn,
                           detail: "readable by other users (mode \(mode)); the service makes it owner-only when it next starts")
    }
    return DoctorCheck(name: "provider log", status: .pass, detail: "owner-only (mode \(mode))")
}

/// `servesDarkbloom` false (Only me): a boot-security refusal is a warning,
/// since it keeps only Darkbloom serving off.
func buildDoctorChecks(
    snapshot: RuntimeSnapshot,
    bootSecurity: BootSecuritySnapshot = .live(),
    contention: LocalContentionSnapshot = .live(),
    startupHardening: ProcessStartupHardening.Outcome? = ProcessStartupHardening.outcome,
    coreImageDiagnosticsOff: Bool? = CoreImageDiagnostics.disabledAtLaunch,
    fanHelperVersion: () -> String? = Fan.runningHelperVersion,
    servesDarkbloom: Bool = true,
    providerLogPermissions: mode_t? = ProviderLogFile.permissions(at: LaunchAgent.logPath())
) -> [DoctorCheck] {
    var checks: [DoctorCheck] = []
    func servingStatus(_ verdict: BootSecurityVerdict) -> CheckStatus {
        verdict == .fail && !servesDarkbloom ? .warn : CheckStatus(verdict)
    }

    if let hardware = snapshot.hardware {
        checks.append(.init(
            name: "hardware",
            status: .pass,
            detail: "\(hardware.chipName), \(hardware.memoryGb) GB RAM, \(hardware.gpuCores) GPU cores"
        ))
    } else {
        checks.append(.init(
            name: "hardware",
            status: .fail,
            detail: snapshot.hardwareError?.localizedDescription ?? "hardware detection failed"
        ))
    }

    let metal = GPUEnforcement.probeMetal()
    if metal.isAvailable {
        let working = metal.recommendedMaxWorkingSetSizeBytes / (1024 * 1024 * 1024)
        let device = metal.deviceName ?? "unknown"
        checks.append(.init(
            name: "metal gpu",
            status: .pass,
            detail: "\(device), \(working) GB working set"
        ))
    } else {
        checks.append(.init(
            name: "metal gpu",
            status: .fail,
            detail: "Metal device not found; provider refuses to run on CPU"
        ))
    }

    checks.append(.init(
        name: "config",
        status: snapshot.configFileExists ? .pass : .warn,
        detail: snapshot.configFileExists ? "loaded" : "missing, defaults are in memory only"
    ))

    // Diagnose the saved location or unchanged legacy cache, never ambient HF variables.
    checks.append(hfCacheCheck(
        configuredDirectory: snapshot.configuredModelCacheDirectory))

    checks.append(.init(
        name: "local mlx models",
        status: snapshot.models.isEmpty ? .warn : .pass,
        detail: "\(snapshot.models.count) discovered"
    ))

    checks.append(.init(
        name: "macos",
        status: CheckStatus(bootSecurity.macOSVerdict),
        detail: bootSecurity.macOSSummary
    ))

    checks.append(.init(
        name: "sip",
        status: servingStatus(bootSecurity.sipVerdict),
        detail: bootSecurity.sipSummary
    ))

    checks.append(.init(
        name: "secure boot",
        status: servingStatus(bootSecurity.secureBootVerdict),
        detail: bootSecurity.secureBootSummary
    ))

    // Per process: this command's own; a running service reports its own hold (`Status.bootSecurityHoldLine`).
    checks.append(.init(
        name: "process sandbox",
        status: servingStatus(bootSecurity.processSandboxVerdict),
        detail: "this command: \(bootSecurity.processSandboxSummary)"
    ))

    let rdmaDisabled = checkRDMADisabled()
    checks.append(.init(
        name: "rdma",
        status: rdmaDisabled ? .pass : .warn,
        detail: rdmaDisabled ? "disabled" : "disabled status could not be confirmed"
    ))

    checks.append(.init(
        name: "authenticated root",
        status: servingStatus(bootSecurity.authenticatedRootVerdict),
        detail: bootSecurity.authenticatedRootSummary
    ))

    let hardenedRuntime = checkHardenedRuntimeEnabled()
    checks.append(.init(
        name: "hardened runtime",
        status: hardenedRuntime ? .pass : .warn,
        detail: hardenedRuntime ? "enabled" : "not confirmed for this executable"
    ))

    let debuggerAttached = checkDebuggerAttached()
    checks.append(.init(
        name: "debugger",
        status: debuggerAttached ? .fail : .pass,
        detail: debuggerAttached ? "attached" : "not attached"
    ))
    checks.append(StartupHardeningGate.doctorCheck(startupHardening))
    checks.append(StartupHardeningGate.coreImageDiagnosticsCheck(coreImageDiagnosticsOff))
    checks.append(providerLogCheck(providerLogPermissions))

    if let binaryHash = selfBinaryHash() {
        checks.append(.init(
            name: "binary hash",
            status: .pass,
            detail: binaryHash
        ))
    } else {
        checks.append(.init(
            name: "binary hash",
            status: .warn,
            detail: "could not compute"
        ))
    }

    // Local coexistence: Ollama / other inference on unified memory (operator feedback).
    checks.append(competingInferenceCheck(contention))
    if let installed = fanHelperVersion(),
       let notice = Fan.outdatedHelperNotice(installedVersion: installed) {
        checks.append(.init(name: "fan helper", status: .warn, detail: notice))
    }

    return checks
}

func buildCoordinatorDoctorChecks(
    snapshot: RuntimeSnapshot,
    coordinatorOverride: String?,
    allowSecretReads: Bool = true
) async -> [DoctorCheck] {
    let base = coordinatorHTTPBase(coordinatorOverride ?? snapshot.config.coordinator.url)
    var checks: [DoctorCheck] = []
    let now = Date().timeIntervalSince1970
    let state = DaemonStateFile.read()
    let authorization = state?.displayedProviderAuthorization(
        coordinatorURL: coordinatorOverride ?? snapshot.config.coordinator.url, now: now)
    let appAttestAuthorized = authorization?.hasCurrentAppAttestAuthorization(now: now) == true
    // Display only; nil whenever `authorization` is a current decision.
    let lastReported = state?.lastReportedProviderAuthorization(
        coordinatorURL: coordinatorOverride ?? snapshot.config.coordinator.url, now: now)

    if allowSecretReads {
        checks.append(accountLinkCheck(coordinatorURL: coordinatorOverride ?? snapshot.config.coordinator.url))
    } else {
        checks.append(.init(name: "account link", status: .warn,
                            detail: "skipped (metadata-only diagnostics: startup hardening did not succeed)"))
    }

    if let profile = retiredMDMProfileCheck(checkMDMEnrollment()) { checks.append(profile) }

    let healthError: Error?
    do {
        _ = try await doctorFetch(urlString: "\(base)/health", timeout: 5)
        healthError = nil
    } catch {
        healthError = error
    }
    checks.append(.init(
        name: "coordinator health",
        status: healthError == nil ? .pass : .fail,
        detail: healthError.map { "\(base): \($0.localizedDescription)" } ?? base
    ))
    // The health fetch is this run's own handshake with the coordinator.
    if let certificate = coordinatorCertificateCheck(base: base, outcome: CoordinatorServerPin.outcomes.latest) {
        checks.append(certificate)
    }
    if healthError != nil { return checks }

    if let authorization {
        checks.append(.init(name: "serving authorization",
                            status: appAttestAuthorized ? .pass : .warn,
                            detail: ProviderAuthorizationReadiness.summary(authorization, now: now)))
        return checks
    }
    // An older none/legacy decision is history, not a grant: legacy is
    // informational, a denial (none) warns. Either way the public attestation
    // identity and proof checks below still run.
    if let lastReported, let receivedAt = state?.trust?.receivedAt {
        checks.append(.init(name: "last reported authorization",
                            status: lastReported.path == "legacy" ? .info : .warn,
                            detail: ProviderAuthorizationReadiness.lastReportedSummary(
                                lastReported, receivedAt: receivedAt, now: now)))
    }

    let localSEPublicKey: String
    switch resolveDoctorAttestationIdentity(daemonState: DaemonStateFile.read()) {
    case .available(let publicKey):
        localSEPublicKey = publicKey
    case .unavailable(let reason):
        checks.append(.init(
            name: "coordinator trust",
            status: .warn,
            detail: reason.detail
        ))
        return checks
    }

    do {
        let data = try await doctorFetch(urlString: "\(base)/v1/providers/attestation", timeout: 8)
        guard let provider = try selectProviderAttestation(
            from: data,
            matchingSEPublicKey: localSEPublicKey
        ) else {
            checks.append(.init(
                name: "coordinator trust",
                status: .warn,
                detail: "no live provider record for the running daemon's "
                    + "attestation identity yet"
            ))
            return checks
        }

        // Reached only without a current authorization decision: a trust level
        // below hardware is not a grant, and App Attest is the way to serve.
        let status: CheckStatus = provider.trustLevel == "hardware" ? .pass : .warn
        let pending = provider.trustLevel == "hardware" ? "" : "; serving needs App Attest authorization"
        checks.append(.init(
            name: "coordinator trust",
            status: status,
            detail: "\(provider.providerID) \(provider.status), trust=\(provider.trustLevel)\(pending)"
        ))
    } catch {
        checks.append(.init(
            name: "coordinator trust",
            status: .warn,
            detail: "could not read attestation endpoint: \(error.localizedDescription)"
        ))
    }

    return checks
}

/// The doctor row for this run's own TLS handshake with the coordinator
/// (`CoordinatorServerPin`): nil for a plain-HTTP local coordinator, or when
/// no handshake with `base`'s host was checked.
func coordinatorCertificateCheck(base: String, outcome: CoordinatorServerPin.Outcome?,
                                 enforced: Bool = CoordinatorServerPin.enforcedInThisBuild,
                                 environment: BuildEnvironment = .current) -> DoctorCheck? {
    guard let url = URL(string: base), url.scheme?.lowercased() == "https" else { return nil }
    let host = CoordinatorServerPin.normalizedHost(url)
    let pinned = CoordinatorServerPin.pin(for: environment).host
    let name = "coordinator certificate"
    // A debug build pointed at another coordinator is a developer setup, not
    // a fault: information there, a failure only where the pin is enforced.
    guard host == pinned else {
        return .init(name: name, status: enforced ? .fail : .info,
                     detail: "\(host) is not this build's coordinator (\(pinned)); "
                         + (enforced ? "the provider refuses to serve through it" : "a release build refuses to serve through it"))
    }
    guard let outcome, outcome.host == host else { return nil }
    guard let reason = outcome.reason else {
        return .init(name: name, status: .pass,
                     detail: "chains to a pinned certificate authority" + (enforced ? "" : " (checked, not enforced in this build)"))
    }
    guard !outcome.accepted else {
        return .init(name: name, status: .warn, detail: "differs from this build's pin (\(reason)); a release build refuses it")
    }
    let advice = ServingReadiness.certificateRefusalAdvice(reason, environment: environment)
    return .init(name: name, status: .fail, detail: "refused (\(reason)): \(advice.fix ?? "")")
}

private func doctorFetch(urlString: String, timeout: TimeInterval) async throws -> Data {
    guard let url = URL(string: urlString) else {
        throw URLError(.badURL)
    }
    var request = URLRequest(url: url)
    request.timeoutInterval = timeout
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    let (data, response) = try await CoordinatorURLSession.shared.data(for: request)
    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
        throw URLError(.badServerResponse)
    }
    return data
}


/// The detailed `doctor` row for the retired Darkbloom profile: shown only
/// while this install's profile is installed, and never a failure.
func retiredMDMProfileCheck(_ state: MDMEnrollmentState) -> DoctorCheck? {
    guard state.isDarkbloom else { return nil }
    return .init(name: "darkbloom mdm profile", status: .info,
                 detail: "installed but no longer used; to remove it, \(RetiredMDMProfile.removalStep)")
}

/// Whether this Mac's saved login links it to `coordinatorURL`: the token goes only to the coordinator that issued it
/// (`AuthTokenStore.load(forOrigin:)`), so one issued by another coordinator is a warning with the step that fixes it.
func accountLinkCheck(coordinatorURL: String) -> DoctorCheck {
    let cli = BuildEnvironment.current.cliName
    guard AuthTokenStore.load() != nil else {
        return .init(name: "account link", status: .warn, detail: "not logged in; run \(cli) login")
    }
    guard AuthTokenStore.load(forOrigin: coordinatorURL) != nil else {
        return .init(name: "account link", status: .warn,
                     detail: "the saved login is for another coordinator, so it isn't sent to this one; run \(cli) logout, "
                         + "then \(cli) login")
    }
    return .init(name: "account link", status: .pass, detail: "auth token present")
}
