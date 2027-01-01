/// The serving process's environment: what it keeps, and whether it can vouch
/// for it (`SecurityPosture.envScrubbed`, reported as `env_scrubbed`).

import DarkbloomClusterProcess
import DarkbloomProcessHardening
import Foundation
import os

private let envLogger = Logger(subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "security")

/// A serving process keeps only the variables it has a use for; every other
/// one (library loading, allocator, Objective-C and framework diagnostics:
/// Core Image's, ImageIO's, Metal's and MLX's own) is removed as it starts,
/// before the SDK, Core Image, MLX or an engine reads the environment
/// (`scrubAtLaunch`), so neither it nor a child it starts reads one:
///
/// - the variables launchd and a login session provide (`sessionKeys`);
/// - the provider's own settings, `DARKBLOOM_*`. A key that
///   `LaunchAgent.passthroughEnvironment` decides on is kept only at a value
///   it would carry into the service plist (a Qwen4 kill switch only at a
///   restoring value, the App Attest worker opt-in only at `1`, and so on),
///   so a foreground start supports what the installed service does. A
///   setting that writes request content (`requestDataKeys`) is kept only by
///   a build that does not enforce the serving gate, for diagnosis, and
///   `env_scrubbed` is false while one is set. A build that enforces it keeps
///   no operator Qwen4 n-gram residency (`allowsQwen4SSDOffload`);
/// - the MLX settings the provider documents or forwards to its cluster
///   workers (`honouredMLXKeys`);
/// - the values this process set itself: the Gemma projection, the SDK
///   defaults and Qwen4 residency it injected or enforced, with their markers;
/// - the Core Image and ImageIO settings held at `0`, only at `0`
///   (`CoreImageDiagnostics.pinnedKeys`).
public enum ServingProcessEnvironment {
    /// What launchd gives a LaunchAgent job and a terminal or SSH session
    /// gives a foreground start, which the provider (its terminal output
    /// included) and the system tools it runs read.
    static let sessionKeys: Set<String> = [
        "HOME", "USER", "LOGNAME", "SHELL", "PATH", "TMPDIR", "PWD", "SHLVL", "_",
        "LANG", "__CF_USER_TEXT_ENCODING", "XPC_SERVICE_NAME", "XPC_FLAGS", "SSH_AUTH_SOCK",
        "SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY",
        "TERM", "COLORTERM", "NO_COLOR", "CLICOLOR", "CI", "TERM_PROGRAM", "TERM_PROGRAM_VERSION",
        "TERM_SESSION_ID", "COMMAND_MODE", "SECURITYSESSIONID",
    ]

    /// The locale family (`LC_ALL`, `LC_CTYPE`, ...), alongside `LANG`.
    static let sessionPrefixes = ["LC_"]

    /// The settings that write request content (logits, token IDs, error text)
    /// to a file or the log. A build that enforces the serving gate removes
    /// them from a serving environment (`removesRequestDataSettings`), whether
    /// or not it reads them; every build reports `env_scrubbed` false while one
    /// is set (`requestDataSettings`):
    /// - `DARKBLOOM_QWEN4_DUMP_DIR` and `DARKBLOOM_QWEN4_DUMP_STAGES`: the SDK's
    ///   per-call logits and stage tensors (`Qwen4ExpDecodeProfile`), compiled
    ///   out of a release build;
    /// - `DARKBLOOM_QWEN4_MTP_ROUND_LOG`: the SDK's drafted token IDs on stderr,
    ///   refused by a release build;
    /// - `DARKBLOOM_DEBUG_LOCAL_ERRORS`: the local API's error text on stderr,
    ///   compiled out of a release build;
    /// - `DARKBLOOM_CLUSTER_BATCH_LOGIT_DIRECTORY` and
    ///   `DARKBLOOM_CLUSTER_MIMO_STEP_EVIDENCE`: a cluster worker's logits and
    ///   top token IDs, which it honours only when started with
    ///   `--qualification-switches yes`. The provider never reads them, and a
    ///   worker it starts gets the environment the owner builds
    ///   (`DistributedInstalledPlan.nativeEnvironment`), which never holds one.
    static let requestDataKeys: Set<String> = [
        "DARKBLOOM_QWEN4_DUMP_DIR", "DARKBLOOM_QWEN4_DUMP_STAGES", "DARKBLOOM_QWEN4_MTP_ROUND_LOG",
        DeveloperSwitch.debugLocalErrors.environmentKey, "DARKBLOOM_CLUSTER_BATCH_LOGIT_DIRECTORY",
        "DARKBLOOM_CLUSTER_MIMO_STEP_EVIDENCE",
    ]

    /// Tests stand in for a build that enforces the serving gate (`true`) or
    /// one that does not (`false`).
    @TaskLocal static var removesRequestDataSettingsForTesting: Bool?

    /// Whether this build removes `requestDataKeys` from a serving environment:
    /// one that enforces the serving gate does.
    static var removesRequestDataSettings: Bool {
        removesRequestDataSettingsForTesting ?? ServiceLaunchCheck.enforcedInThisBuild
    }

    /// The settings in `environment` that write request content, sorted.
    static func requestDataSettings(in environment: [String: String]) -> [String] {
        requestDataKeys.filter { environment[$0] != nil }.sorted()
    }

    /// Tests stand in for a build that allows Qwen4 SSD offload (`true`, a
    /// debug build) or one that does not (`false`, a release build).
    @TaskLocal static var allowsQwen4SSDOffloadForTesting: Bool?

    /// Whether this build keeps an operator's Qwen4 n-gram residency
    /// (`Qwen4NgramResidency.residencyEnvironmentKey`, `environmentKey`). A
    /// build that enforces the serving gate does not: network serving pins
    /// memory (`Qwen4NgramResidency.enforceMemoryResidencyForNetworkServing`)
    /// and the LaunchAgent forwards neither key, so only the values this
    /// process set itself stay.
    static var allowsQwen4SSDOffload: Bool {
        allowsQwen4SSDOffloadForTesting ?? !ServiceLaunchCheck.enforcedInThisBuild
    }

    /// MLX settings the configuration reference documents for a foreground
    /// start, and those the serving process forwards to its cluster workers
    /// (`DistributedInstalledPlan`, `ClusterWorkerEnvironmentGuards`). None
    /// writes anything; MLX's other variables are removed.
    static let honouredMLXKeys: Set<String> = Set([
        "MLX_QUANTIZED_CONSTANT_CACHE", "MLX_GPTOSS_MXFP4_DECODE_FAST_TAIL", "MLX_GPTOSS_MXFP4_PREFILL_TILE",
        "MLX_COMPILED_DECODE", "MLX_ENABLE_TF32",
        DistributedInstalledPlan.fastSynchronizationSwitch, DistributedInstalledPlan.eagerFenceCommitSwitch,
    ] + ClusterWorkerEnvironmentGuards.defaults.map(\.name) + ClusterWorkerEnvironmentGuards.pinnedOnly)

    /// Values the provider sets in its own environment at start, outside
    /// `SDKFeatureDefaults` and `Qwen4NgramResidency` (which mark theirs): the
    /// Gemma projection from `provider.toml` (`GemmaOptimizationEnvironment`),
    /// which overwrites any operator value.
    static let providerSetKeys: Set<String> = [
        GemmaOptimizationEnvironment.prefillLayer18Key,
        GemmaOptimizationEnvironment.weightedUnsortKey,
        GemmaOptimizationEnvironment.safeR1Key,
    ]

    /// The names in `environment` this process does not keep, sorted.
    /// `injected` and `qwen4ResidencyProjected` say what this process set
    /// itself, `allowQwen4SSDOffload` whether this build forwards a Qwen4
    /// residency (as `LaunchAgent.passthroughEnvironment` takes them), and
    /// `removesRequestData` whether it removes `requestDataKeys`.
    static func disallowedKeys(
        in environment: [String: String],
        injected: Set<String> = SDKFeatureDefaults.injectedKeys,
        qwen4ResidencyProjected: Bool = Qwen4NgramResidency.projectedHere,
        allowQwen4SSDOffload: Bool = allowsQwen4SSDOffload,
        removesRequestData: Bool = removesRequestDataSettings
    ) -> [String] {
        let governed = LaunchAgent.passthroughGovernedKeys
        let forwarded = LaunchAgent.passthroughEnvironment(
            from: environment, injected: injected, qwen4ResidencyProjected: qwen4ResidencyProjected,
            allowQwen4SSDOffload: allowQwen4SSDOffload)
        let qwen4ResidencyInjected = Qwen4NgramResidency.isInjected(in: environment, projectedHere: qwen4ResidencyProjected)
        func providerSet(_ key: String, _ value: String) -> Bool {
            providerSetKeys.contains(key)
                || key == SDKFeatureDefaults.injectedMarkerKey
                || SDKFeatureDefaults.isInjected(key, in: environment, injected: injected)
                || (qwen4ResidencyInjected && qwen4ResidencySet(key, value))
        }
        func kept(_ key: String, _ value: String) -> Bool {
            // First, so no rule below (a forwarded or provider-set value) keeps one.
            if requestDataKeys.contains(key) { return !removesRequestData }
            if CoreImageDiagnostics.pinnedKeys.contains(key) { return value == CoreImageDiagnostics.offValue }
            if sessionKeys.contains(key) || sessionPrefixes.contains(where: key.hasPrefix) { return true }
            if providerSet(key, value) { return true }
            if !allowQwen4SSDOffload && (key == Qwen4NgramResidency.residencyEnvironmentKey
                || key == Qwen4NgramResidency.environmentKey) { return false }
            // At the value the process holds: the forwarder may canonicalize it (the
            // memory policy), but this process reads the same raw value.
            if governed.contains(key) { return forwarded[key] != nil }
            if key.hasPrefix("DARKBLOOM_") { return true }
            return honouredMLXKeys.contains(key)
        }
        return environment.filter { !kept($0.key, $0.value) }.keys.sorted()
    }

    /// The values a Qwen4 residency projection sets: the switch and its
    /// marker, and the named residency only at `memory`, which network serving
    /// enforces (`Qwen4NgramResidency.enforceMemoryResidencyForNetworkServing`).
    private static func qwen4ResidencySet(_ key: String, _ value: String) -> Bool {
        key == Qwen4NgramResidency.environmentKey || key == Qwen4NgramResidency.injectedMarkerKey
            || (key == Qwen4NgramResidency.residencyEnvironmentKey && value == Qwen4NgramResidency.memory.rawValue)
    }

    /// Whether the process can report `env_scrubbed`: Core Image's and
    /// ImageIO's settings were turned off at launch (`overrideHeld`) and still
    /// are, none that cannot be pinned is stored as a preference
    /// (`storedSettings`, `CoreImageDiagnostics.violations`), and no disallowed
    /// variable or setting that writes request content remains.
    static func isScrubbed(
        environment: [String: String],
        overrideHeld: Bool,
        storedSettings: [String],
        injected: Set<String>,
        qwen4ResidencyProjected: Bool
    ) -> Bool {
        overrideHeld
            && CoreImageDiagnostics.violations(in: environment, stored: storedSettings).isEmpty
            && disallowedKeys(in: environment, injected: injected,
                              qwen4ResidencyProjected: qwen4ResidencyProjected).isEmpty
            && requestDataSettings(in: environment).isEmpty
    }

    /// The process environment as `scrubAtLaunch` and `scrub` read and change
    /// it; a test passes a dictionary-backed one, never the live process's.
    struct Variables {
        var read: () -> [String: String]
        var unset: (String) -> Void
        var set: (String, String) -> Void

        static var live: Variables {
            Variables(read: { ProcessInfo.processInfo.environment },
                      unset: { _ = unsetenv($0) },
                      set: { _ = setenv($0, $1, 1) })
        }
    }

    /// Removes every disallowed variable as a serving start begins (`main`,
    /// right after `CoreImageDiagnostics.disableAtLaunch()`), before the SDK
    /// defaults, Core Image, MLX or an engine reads the environment: MLX keeps
    /// some settings from their first read for the process's lifetime (the GPU
    /// architecture among them), so a later removal comes too late. `scrub()`
    /// reports `env_scrubbed` only for a process that ran this. Runs once.
    public static func scrubAtLaunch() {
        lock.lock()
        defer { lock.unlock() }
        guard launchRecord == nil else { return }
        ignoredRecord = ignoredSettings(in: ProcessInfo.processInfo.environment)
        launchRecord = scrubAtLaunch(.live, injected: SDKFeatureDefaults.injectedKeys,
                                     qwen4ResidencyProjected: Qwen4NgramResidency.projectedHere)
    }

    /// The settings of `environment` a serving start leaves out because the
    /// service does not take the value, by name: the release's own value applies.
    static func ignoredSettings(
        in environment: [String: String], injected: Set<String> = SDKFeatureDefaults.injectedKeys,
        qwen4ResidencyProjected: Bool = Qwen4NgramResidency.projectedHere
    ) -> [String] {
        let governed = LaunchAgent.passthroughGovernedKeys
        return disallowedKeys(in: environment, injected: injected, qwen4ResidencyProjected: qwen4ResidencyProjected)
            .filter { governed.contains($0) && environment[$0]?.isEmpty == false }
    }

    /// The line naming them with the values the service takes, never the value it was given; nil when there are none.
    static func ignoredLine(_ keys: [String]) -> String? {
        guard !keys.isEmpty else { return nil }
        return "Ignored, because this version does not take the value set: "
            + keys.map { "\($0) (takes \(LaunchAgentForwardingRegistry.allowedValues($0)))" }.joined(separator: ", ")
    }

    /// `ignoredLine` for this process, once `scrubAtLaunch()` ran.
    public static var ignoredAtLaunchLine: String? {
        lock.lock()
        defer { lock.unlock() }
        return ignoredLine(ignoredRecord)
    }

    /// Whether, after the removal, nothing disallowed is left.
    static func scrubAtLaunch(_ variables: Variables, injected: Set<String>, qwen4ResidencyProjected: Bool) -> Bool {
        removeDisallowed(variables, injected: injected, qwen4ResidencyProjected: qwen4ResidencyProjected)
        // As the installed service's plist carries it (`LaunchAgentForwardingRegistry.zeroStandsFor`).
        for (key, value) in variables.read() where value == "0" {
            if let back = LaunchAgentForwardingRegistry.zeroStandsFor[key] { variables.set(key, back) }
        }
        return disallowedKeys(in: variables.read(), injected: injected,
                              qwen4ResidencyProjected: qwen4ResidencyProjected).isEmpty
    }

    /// Removes every disallowed variable, logging their names.
    private static func removeDisallowed(_ variables: Variables, injected: Set<String>, qwen4ResidencyProjected: Bool) {
        let removed = disallowedKeys(in: variables.read(), injected: injected,
                                     qwen4ResidencyProjected: qwen4ResidencyProjected)
        if !removed.isEmpty {
            envLogger.notice(
                "Removing \(removed.count) environment variables serving does not use: \(removed.joined(separator: ", "), privacy: .public)")
        }
        removed.forEach(variables.unset)
    }

    /// Whether `scrubAtLaunch()` ran and left nothing disallowed; nil when it
    /// has not run.
    public static var scrubbedAtLaunch: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return launchRecord
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var launchRecord: Bool?
    nonisolated(unsafe) private static var ignoredRecord: [String] = []

    /// Checks the environment again when the serving process collects its
    /// posture: removes any disallowed variable set since launch (only this
    /// process's own code can set one), restores a Core Image or ImageIO
    /// setting that lost its `0`, and returns `isScrubbed` for what is left:
    /// false unless the environment was scrubbed at launch and every setting
    /// stayed at `0`. Names are logged; values never are.
    public static func scrub() -> Bool {
        scrub(.live, scrubbedAtLaunch: scrubbedAtLaunch, overrideApplied: CoreImageDiagnostics.disabledAtLaunch,
              storedSettings: CoreImageDiagnostics.storedSettings(),
              injected: SDKFeatureDefaults.injectedKeys, qwen4ResidencyProjected: Qwen4NgramResidency.projectedHere)
    }

    static func scrub(
        _ variables: Variables,
        scrubbedAtLaunch: Bool?,
        overrideApplied: Bool?,
        storedSettings: [String],
        injected: Set<String>,
        qwen4ResidencyProjected: Bool
    ) -> Bool {
        let before = variables.read()
        let lost = CoreImageDiagnostics.pinnedKeys.filter { before[$0] != CoreImageDiagnostics.offValue }
        removeDisallowed(variables, injected: injected, qwen4ResidencyProjected: qwen4ResidencyProjected)
        if overrideApplied != true || !lost.isEmpty {
            envLogger.error("Core Image and ImageIO settings were not held at 0 since launch; env_scrubbed is false")
            lost.forEach { variables.set($0, CoreImageDiagnostics.offValue) }
        }
        if scrubbedAtLaunch != true {
            envLogger.error("The serving environment was not scrubbed at launch; env_scrubbed is false")
        }
        if !storedSettings.isEmpty {
            envLogger.error(
                "Core Image or ImageIO settings are stored as preferences: \(storedSettings.joined(separator: ", "), privacy: .public); env_scrubbed is false")
        }
        let after = variables.read()
        if !disallowedKeys(in: after, injected: injected, qwen4ResidencyProjected: qwen4ResidencyProjected).isEmpty {
            envLogger.error("The serving environment still holds a variable it does not use; env_scrubbed is false")
        }
        let requestData = requestDataSettings(in: after)
        if !requestData.isEmpty {
            envLogger.error(
                "The serving environment holds settings that write request content: \(requestData.joined(separator: ", "), privacy: .public); env_scrubbed is false")
        }
        return scrubbedAtLaunch == true && lost.isEmpty
            && isScrubbed(environment: after, overrideHeld: overrideApplied == true,
                          storedSettings: storedSettings, injected: injected,
                          qwen4ResidencyProjected: qwen4ResidencyProjected)
    }
}
