import ArgumentParser
import DarkbloomProcessHardening
import Foundation
import ProviderAppAttest
import ProviderCore

// Before anything else: no key, request or model may exist in this process
// before its start-up hardening (ProcessStartupHardening). If it cannot be
// applied, only diagnostics run (StartupHardeningGate).
let processStartupHardening = ProcessStartupHardening.applyAtLaunch()
ProcessStartupHardening.reportIfRequested()
// An inherited capture, injection or debug setting: start again once, with a
// scrubbed environment dyld reads, no exception ports and no core dumps
// (`PreDyldTrampoline`).
PreDyldTrampoline.reexecIfNeeded(inheritedExposingHandler: processStartupHardening.inherited?.exposesProcess == true)
// Then, before AppKit or any image: Core Image's and ImageIO's diagnostics are
// off for this process's lifetime, and none that cannot be held off is stored
// as a preference (`CoreImageDiagnostics`).
let coreImageDiagnosticsOff = CoreImageDiagnostics.disableAtLaunch()
StartupHardeningGate.enforce(Array(CommandLine.arguments.dropFirst()), outcome: processStartupHardening,
                             coreImageDiagnosticsOff: coreImageDiagnosticsOff,
                             storedCoreImageSettings: CoreImageDiagnostics.storedSettings())
// A serving start keeps only the variables serving uses, before the SDK
// defaults below or any MLX code reads one (`ServingProcessEnvironment`).
StartupHardeningGate.scrubServingEnvironmentAtLaunch(Darkbloom.commandLineArguments)
// A release build that ignores the SSD prefix-cache test settings refuses a start that sets them
// (`PrefixCacheTestEnvironmentGate`), rather than serving without them.
PrefixCacheTestEnvironmentGate.enforce(Array(CommandLine.arguments.dropFirst()))

// Before the SDK defaults below ask for the GPU: Metal looks at its folder for compiled programs then, once
// (`CoreImageProgramFolder`).
CompiledProgramsFolder.prepareAtLaunch(serving: ProviderAppKitHost.shouldHost(Darkbloom.commandLineArguments))

// Entry point. The long-running serve modes (`ProviderAppKitHost.shouldHost`:
// start --foreground / --local serving here) are hosted under an
// NSApplication(.accessory) run loop so the process can
// registerForRemoteNotifications() and answer APNs code-identity challenges
// (v0.6.0), as 0.10.28 does; no `darkbloom-apns-relay` helper is launched. The
// host starts only after the start-up hardening, pre-dyld re-exec and
// environment scrub above. Everything else runs through the normal
// ArgumentParser async dispatch. The @main AsyncParsableCommand main-task drain
// is mutually exclusive with the AppKit event loop, which is exactly why the
// serve path is dispatched here instead of via @main on Darkbloom.

let rawArgs = Array(CommandLine.arguments.dropFirst())

// First: the process-wide SDK switches this release turns on by default, so
// every command and early branch (serving, the native serving qualification,
// pair members, workers, benchmarks) sees them before any engine or parser
// reads them. An operator value (shell or LaunchAgent) wins, `0` = 0.10.12;
// injected keys are never written into a service plist (`SDKFeatureDefaults`).
// A start that serves Qwen4-35B-A3B on a profiled GPU also takes its
// shipping profile here (`SDKFeatureDefaults.launchShippingProfile`), so a
// relaunch, `restart` or update applies the running release's profile.
SDKFeatureDefaults.apply()
// Before any MLX code logs, in every command and early branch: a release build's MLX lines are fixed lines naming
// only the logger and call site (`ProviderLogRedaction`), as MLX's own handler logs its text public.
if ServiceLaunchCheck.enforcedInThisBuild { ProviderLogRedaction.installMLXLogHandler() }

// A worker never enters AppKit, CLI lifecycle, inference or update startup.
if rawArgs.first == AppAttestWorkerHost.argument {
    await AppAttestWorkerCommand.runIfRequested(rawArgs)
}
if rawArgs.first == NativeServeQualificationCommand.argument {
    NativeServeQualificationCommand.runHosted(rawArgs)
}
if AppAttestQualificationCommand.requestsAppKitHost(rawArgs) {
    AppAttestQualificationCommand.runHosted(rawArgs)
}
if rawArgs.first == AppAttestQualificationCommand.argument {
    await AppAttestQualificationCommand.runIfRequested(rawArgs)
}

// Before parsing (including help/version/errors) and before the AppKit serve
// branch, so no subcommand has to remember to print this notice. Keep stdout
// available for JSON, completion scripts and runtime-smoke markers, and for
// `--version`, which an updating cluster supervisor compares exactly
// (`ClusterCandidateRecovery.startCheckFailure`).
MacOSUpgradeNotice.emit()

// `darkbloom --opencode` / `--hermes` are short for `start --opencode` / `--hermes`. Expanded before the host check
// and the parse, they are hosted and parsed exactly as `start` is (`Darkbloom.expandingToolShortcuts`).
let commandArgs = Darkbloom.commandLineArguments

#if os(macOS)
if ProviderAppKitHost.shouldHost(commandArgs) {
    // Takes over the main thread with the AppKit run loop and never returns.
    ProviderAppKitHost.runHosted(commandArgs)
}
#endif

// Non-serve path: parse + dispatch as ArgumentParser's async main() would, done
// manually because @main is removed (it would fight AppKit for the main thread).
// A parse error keeps ArgumentParser's usage block (`Darkbloom.parseAsRootOrExit`); a refusal the command made once it
// ran is its own words (`Darkbloom.exit(afterRunWithError:)`).
var command = Darkbloom.parseAsRootOrExit(commandArgs)
do {
    if var asyncCommand = command as? any AsyncParsableCommand {
        try await runAsyncCommand(&asyncCommand)
    } else {
        try command.run()
    }
} catch {
    Darkbloom.exit(afterRunWithError: error)
}

// The helper boundary is load-bearing: at top-level scope a bare
// `asyncCommand.run()` binds to the synchronous ParsableCommand witness, whose
// AsyncParsableCommand default throws a help request — so every subcommand printed
// help instead of running (#286). Routing through `inout any AsyncParsableCommand`
// forces the async witness. Covered by CLIDispatchTests.
func runAsyncCommand(_ command: inout any AsyncParsableCommand) async throws {
    try await command.run()
}
