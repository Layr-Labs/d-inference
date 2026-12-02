import Foundation
import Testing

@testable import ProviderCore
@testable import darkbloom

/// Starts that this build can't serve as asked are refused before anything runs or stops: a release build started
/// with the SSD prefix-cache test settings, a `--no-auth` local API on a non-loopback address, and a `restart` or
/// `update` whose saved job would be refused. Nothing here runs launchctl, drains a provider or binds a port.
@Suite("Refused starts: test settings, --no-auth binds, and restart / update before the drain", .serialized)
struct NoAuthAndTestEnvironmentStartTests {
    static let plain = "[provider]\nname = \"refused-starts\"\n"
    static let binary = "/Applications/Darkbloom.app/Contents/MacOS/darkbloom"

    // MARK: - SSD prefix-cache test settings in a release build

    @Test("a release build refuses a start that sets any SSD prefix-cache test setting, naming each one")
    func releaseBuildRefusesTestSettings() throws {
        for key in PrefixCacheTestEnvironment.keys.sorted() {
            let refusal = try #require(PrefixCacheTestEnvironmentGate.refusal(
                ["start"], environment: [key: "1"], honored: false), "\(key)")
            #expect(refusal.contains(key))
            #expect(refusal.contains("DARKBLOOM_ALLOW_PREFIX_CACHE_TEST_ENV"))
        }
        let all = Dictionary(uniqueKeysWithValues: PrefixCacheTestEnvironment.keys.map { ($0, "1") })
        let refusal = try #require(PrefixCacheTestEnvironmentGate.refusal(["local"], environment: all, honored: false))
        #expect(refusal.contains(PrefixCacheTestEnvironment.keys.sorted().joined(separator: ", ")))
        #expect(PrefixCacheTestEnvironmentGate.refusal(
            ["benchmark"], environment: [PrefixCacheTestEnvironment.testRootKey: ""], honored: false) != nil,
                "set to anything, even empty, is set")
    }

    @Test("the diagnostics, stop, uninstall, a bare invocation, a build that honors them, and an environment without them all run; start, restart and update are refused")
    func gateAdmitsWhatItShould() {
        let set = [PrefixCacheTestEnvironment.testRootKey: "/tmp/x", PrefixCacheTestEnvironment.allowEphemeralKey: "1"]
        for command in StartupHardeningGate.diagnostics.union(PrefixCacheTestEnvironmentGate.managing).sorted() {
            #expect(PrefixCacheTestEnvironmentGate.refusal([command], environment: set, honored: false) == nil,
                    "\(command)")
        }
        #expect(PrefixCacheTestEnvironmentGate.managing == ["stop", "uninstall"])
        for serving in ["start", "local", "restart", "update", "benchmark", "cluster"] {
            #expect(PrefixCacheTestEnvironmentGate.refusal([serving], environment: set, honored: false) != nil,
                    "\(serving)")
        }
        #expect(PrefixCacheTestEnvironmentGate.refusal([], environment: set, honored: false) == nil)
        #expect(PrefixCacheTestEnvironmentGate.refusal(["start"], environment: set, honored: true) == nil)
        #expect(PrefixCacheTestEnvironmentGate.refusal(
            ["start"], environment: ["DARKBLOOM_PREFIX_CACHE": "0", "DARKBLOOM_PREFIX_CACHE_DISK_GB": "32"],
            honored: false) == nil, "the ordinary cache settings are not test settings")
    }

    @Test("the gate and the SSD cache factory name the same test settings")
    func gateAndFactoryAgree() {
        #expect(SSDPrefixCacheFactory.testOnlyEnvironmentKeys == PrefixCacheTestEnvironment.keys)
        #if DEBUG
        #expect(PrefixCacheTestEnvironment.honoredInThisBuild)
        #endif
    }

    // MARK: - `start --no-auth` on a non-loopback address

    static func serving(_ mode: LocalSettings.Mode, bind: String, noAuth: Bool) -> StartServing {
        StartServing(mode: mode, source: .saved, meFirst: false, meFirstIdleMinutes: 2, route: nil,
                     accountKeySaved: nil, port: 8003, bind: bind, noAuth: noAuth)
    }

    @Test("start refuses a fresh Both or Only me with --no-auth on 0.0.0.0; the installed Both service is exempt")
    func startRefusesNoAuthOnNonLoopback() throws {
        #expect(throws: LocalBindPolicy.NoAuthBindRefusal(bind: "0.0.0.0")) {
            try Start.refuseNoAuthBind(Self.serving(.both, bind: "0.0.0.0", noAuth: true), foreground: false)
        }
        #expect(throws: LocalBindPolicy.NoAuthBindRefusal(bind: "0.0.0.0")) {
            try Start.refuseNoAuthBind(Self.serving(.local, bind: "0.0.0.0", noAuth: true), foreground: false)
        }
        #expect(throws: LocalBindPolicy.NoAuthBindRefusal(bind: "0.0.0.0")) {
            try Start.refuseNoAuthBind(Self.serving(.local, bind: "0.0.0.0", noAuth: true), foreground: true)
        }
        // The installed Both service (launchd's `--foreground --local-endpoint`) keeps coordinator serving.
        try Start.refuseNoAuthBind(Self.serving(.both, bind: "0.0.0.0", noAuth: true), foreground: true)
        // Loopback, an authenticated LAN bind, and the network alone are never refused.
        try Start.refuseNoAuthBind(Self.serving(.both, bind: "127.0.0.1", noAuth: true), foreground: false)
        try Start.refuseNoAuthBind(Self.serving(.local, bind: "100.64.0.5", noAuth: false), foreground: false)
        try Start.refuseNoAuthBind(Self.serving(.network, bind: "0.0.0.0", noAuth: true), foreground: false)
    }

    @Test("an installed Only me --no-auth job on a non-loopback address serves on 127.0.0.1; a start by hand is refused")
    func installedOnlyMeServesOnLoopback() throws {
        let installed = Self.serving(.local, bind: "0.0.0.0", noAuth: true)
        let (served, note) = Start.onlyMeServiceOnLoopback(installed, startedByAService: { true })
        #expect(served.bind == "127.0.0.1" && served.mode == .local && served.noAuth && served.port == 8003)
        #expect(try #require(note).contains("0.0.0.0"))
        try Start.refuseNoAuthBind(served, foreground: true)
        // Not launchd's job: unchanged, so `refuseNoAuthBind` refuses it.
        let byHand = Start.onlyMeServiceOnLoopback(installed, startedByAService: { false })
        #expect(byHand.serving == installed && byHand.note == nil)
        // Both, a loopback bind and a keyed bind are left as they are.
        for serving in [Self.serving(.both, bind: "0.0.0.0", noAuth: true),
                        Self.serving(.local, bind: "127.0.0.1", noAuth: true),
                        Self.serving(.local, bind: "100.64.0.5", noAuth: false)] {
            let left = Start.onlyMeServiceOnLoopback(serving, startedByAService: { true })
            #expect(left.serving == serving && left.note == nil, "\(serving.mode) \(serving.bind)")
        }
    }

    // MARK: - restart and update: refused before the drain

    @Test("restart and update refuse a new --no-auth non-loopback bind before draining or stopping the job")
    func restartAndUpdateRefuseBeforeTheDrain() async throws {
        let onlyMe = [Self.binary, "start", "--foreground", "--local", "--port", "8003", "--bind", "127.0.0.1",
                      "--no-auth", "--model", "fixture/model"]
        let config = try TempConfig(Self.plain + "\n[local]\nmode = \"local\"\nport = 8003\nbind = \"100.64.0.5\"\n")
        defer { config.remove() }
        let job = try JobPlist(onlyMe)
        defer { job.remove() }
        let installed = job.bytes
        var drained = 0
        await #expect(throws: LocalBindPolicy.NoAuthBindRefusal(bind: "100.64.0.5")) {
            _ = try await SavedChoiceService.checkedBeforeDrain(configPath: config.path.path, plist: job.path) {
                drained += 1
            }
        }
        #expect(drained == 0, "the provider is neither drained nor stopped")
        #expect(job.bytes == installed, "nothing rewritten")
        #expect(throws: LocalBindPolicy.NoAuthBindRefusal(bind: "100.64.0.5")) {
            try SavedChoiceService.preflight(configPath: config.path.path, plist: job.path)
        }
    }

    @Test("restart and update drain a job they can restart, an installed --no-auth Only me or Both job included")
    func restartAndUpdateDrainWhatTheyCanRestart() async throws {
        let loopbackOnlyMe = [Self.binary, "start", "--foreground", "--local", "--port", "8003", "--bind",
                              "127.0.0.1", "--no-auth", "--model", "fixture/model"]
        let installedOnlyMe = [Self.binary, "start", "--foreground", "--local", "--port", "8003", "--bind",
                               "100.64.0.5", "--no-auth", "--model", "fixture/model"]
        let legacyBoth = [Self.binary, "start", "--foreground", "--coordinator-url",
                          "wss://coordinator.invalid/ws/provider", "--model", "fixture/model", "--local-endpoint",
                          "--port", "8003", "--bind", "100.64.0.5", "--no-auth"]
        for (mode, arguments) in [("local", loopbackOnlyMe), ("local", installedOnlyMe), ("both", legacyBoth)] {
            let config = try TempConfig(Self.plain + "\n[coordinator]\nurl = \"wss://coordinator.invalid/ws/provider\"\n"
                + "\n[local]\nmode = \"\(mode)\"\nport = 8003\n")
            defer { config.remove() }
            let job = try JobPlist(arguments)
            defer { job.remove() }
            var drained = 0
            let value = try await SavedChoiceService.checkedBeforeDrain(configPath: config.path.path,
                                                                        plist: job.path) { drained += 1; return mode }
            #expect(value == mode && drained == 1, "\(mode)")
        }
        // Without an installed job there is nothing to refuse.
        let config = try TempConfig(Self.plain + "\n[local]\nmode = \"local\"\nport = 8003\n")
        defer { config.remove() }
        let missing = config.directory.appendingPathComponent("absent.plist")
        try SavedChoiceService.preflight(configPath: config.path.path, plist: missing)
    }
}
