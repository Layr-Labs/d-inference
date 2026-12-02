import Foundation
import ProviderCore

/// A release build ignores the SSD prefix-cache test settings in its process environment
/// (`PrefixCacheTestEnvironment`), so a run started with any of them would serve without the SSD cache it asked for
/// and say nothing. `main` refuses such a start before anything else runs. The read-only diagnostics
/// (`StartupHardeningGate.diagnostics`), `stop` and `uninstall` (`managing`, so a stray setting never keeps the
/// provider from being stopped or removed), and a bare invocation still run; everything else, `update` and `restart`
/// included (they end in a serving restart), is refused.
enum PrefixCacheTestEnvironmentGate {
    /// Commands that only stop or remove the provider.
    static let managing: Set<String> = ["stop", "uninstall"]

    /// The refusal for `arguments` (without the executable path), or nil when this start may run.
    static func refusal(_ arguments: [String],
                        environment: [String: String] = ProcessInfo.processInfo.environment,
                        honored: Bool = PrefixCacheTestEnvironment.honoredInThisBuild) -> String? {
        guard !honored else { return nil }
        let set = PrefixCacheTestEnvironment.keys(setIn: environment)
        guard !set.isEmpty, let command = arguments.first,
              !StartupHardeningGate.diagnostics.contains(command), !managing.contains(command) else { return nil }
        let one = set.count == 1
        return "\(BuildEnvironment.current.cliName): \(set.joined(separator: ", ")) \(one ? "is" : "are") set, but "
            + "this release build ignores the SSD prefix-cache test settings, so it would run without them. Unset "
            + "\(one ? "it" : "them"), or use a debug build or one built with "
            + "-Xswiftc -DDARKBLOOM_ALLOW_PREFIX_CACHE_TEST_ENV."
    }

    /// Exits with the refusal unless this start may run; returns otherwise.
    static func enforce(_ arguments: [String]) {
        guard let refusal = refusal(arguments) else { return }
        FileHandle.standardError.write(Data((refusal + "\n").utf8))
        exit(EXIT_FAILURE)
    }
}
