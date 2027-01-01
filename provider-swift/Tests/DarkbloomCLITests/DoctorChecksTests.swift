import DarkbloomFanProtocol
import DarkbloomProcessHardening
import Foundation
import ProviderCore
import Testing
@testable import darkbloom

@Suite("doctor checks (pure)")
struct DoctorChecksTests {
    private let hardware = HardwareInfo(
        machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
        memoryGb: 128, memoryAvailableGb: 124,
        cpuCores: CpuCores(total: 16, performance: 12, efficiency: 4),
        gpuCores: 40, memoryBandwidthGbs: 546
    )

    private func checks(
        hardware: HardwareInfo? = nil,
        configFileExists: Bool = true,
        models: [ModelInfo] = [],
        bootSecurity: BootSecuritySnapshot = .init(macOSMajorVersion: 26, sip: .enabled),
        contention: LocalContentionSnapshot = .empty,
        startupHardening: ProcessStartupHardening.Outcome? = StartupHardeningGateTests.clean,
        coreImageDiagnosticsOff: Bool? = true,
        fanHelperVersion: String? = nil,
        servesDarkbloom: Bool = true,
        providerLogPermissions: mode_t? = 0o600
    ) -> [DoctorCheck] {
        buildDoctorChecks(
            snapshot: RuntimeSnapshot(
                configPath: URL(fileURLWithPath: "/tmp/darkbloom-doctor-test.json"),
                configFileExists: configFileExists,
                config: ProviderConfig(
                    provider: ProviderSettings(name: "doctor-unit-test", memoryReserveGB: 1),
                    backend: BackendSettings(idleTimeoutMins: 0, maxModelSlots: 1),
                    coordinator: CoordinatorSettings(heartbeatIntervalSecs: 60)
                ),
                hardware: hardware,
                hardwareError: nil,
                models: models
            ),
            bootSecurity: bootSecurity,
            contention: contention,
            startupHardening: startupHardening,
            coreImageDiagnosticsOff: coreImageDiagnosticsOff,
            fanHelperVersion: { fanHelperVersion },
            servesDarkbloom: servesDarkbloom,
            providerLogPermissions: providerLogPermissions
        )
    }

    @Test("doctor warns about a provider log other users can read")
    func providerLogPermissions() {
        #expect(check(checks(), "provider log")?.detail == "owner-only (mode 600)")
        #expect(check(checks(providerLogPermissions: nil), "provider log")?.status == .pass)
        let readable = check(checks(providerLogPermissions: 0o644), "provider log")
        #expect(readable?.status == .warn)
        #expect(readable?.detail.contains("mode 644") == true)
    }

    @Test("doctor warns, without failing, where macOS can't store compiled programs; no row otherwise")
    func compiledProgramsRow() throws {
        #expect(programFolderCheck(nil) == nil)
        let row = try #require(programFolderCheck("Starts take longer."))
        #expect(row.name == "compiled programs" && row.detail == "Starts take longer.")
        #expect(row.status == .warn && !row.status.isFailure(strict: false))
    }

    @Test("doctor warns about an installed fan helper older than this build")
    func outdatedFanHelper() {
        #expect(check(checks(), "fan helper") == nil)
        #expect(check(checks(fanHelperVersion: FanIPC.helperVersion), "fan helper") == nil)
        let outdated = check(checks(fanHelperVersion: "1"), "fan helper")
        #expect(outdated?.status == .warn)
        #expect(outdated?.detail.contains("sudo \(BuildEnvironment.current.cliName) fan enable") == true)
    }

    private func check(_ checks: [DoctorCheck], _ name: String) -> DoctorCheck? {
        checks.first { $0.name == name }
    }

    @Test("doctor fails when this process kept a debugging handle it was started with")
    func startupHardening() {
        #expect(check(checks(), "startup hardening")?.status == .pass)
        for outcome in [nil, StartupHardeningGateTests.handlerLeft, StartupHardeningGateTests.removalRefused] {
            let line = check(checks(startupHardening: outcome), "startup hardening")
            #expect(line?.status == .fail)
            #expect(line?.detail.contains("will not serve") == true)
        }
    }

    @Test("doctor fails when this process could not turn Core Image diagnostics off")
    func coreImageDiagnostics() {
        #expect(check(checks(), "Core Image diagnostics")?.status == .pass)
        for off in [false, nil] as [Bool?] {
            let line = check(checks(coreImageDiagnosticsOff: off), "Core Image diagnostics")
            #expect(line?.status == .fail)
            #expect(line?.detail.contains("will not serve") == true)
        }
        let unset = StartupHardeningGate.coreImageDiagnosticsCheck(true, storedPreference: nil, storedSettings: [])
        #expect(unset.status == .pass)
        #expect(unset.detail == "off in Darkbloom's processes (CI_PRINT_TREE=0)")
        #expect(StartupHardeningGate.coreImageDiagnosticsCheck(true, storedPreference: "0", storedSettings: []).detail
            == unset.detail)
        let stored = StartupHardeningGate.coreImageDiagnosticsCheck(true, storedPreference: "7 png dump-outputs",
                                                                    storedSettings: [])
        #expect(stored.status == .pass, "the override takes precedence over the stored preference")
        #expect(stored.detail.contains("com.apple.coreimage CI_PRINT_TREE preference is set"))
        let unpinnable = StartupHardeningGate.coreImageDiagnosticsCheck(true, storedPreference: nil,
                                                                        storedSettings: ["CI_FILTERS_DIR"])
        #expect(unpinnable.status == .fail, "a stored setting that cannot be held off")
        #expect(unpinnable.detail.contains("CI_FILTERS_DIR"))
        #expect(unpinnable.detail.contains("will not serve"))
    }

    @Test("check backbone includes local posture, Secure Boot included")
    func stableBackbone() {
        #expect(checks(hardware: hardware).map(\.name) == [
            "hardware", "metal gpu", "config", "huggingface cache", "local mlx models",
            "macos", "sip", "secure boot", "process sandbox", "rdma", "authenticated root", "hardened runtime",
            "debugger",
            "startup hardening", "Core Image diagnostics", "provider log", "binary hash", "competing inference",
        ])
    }

    @Test("snapshot checks retain their existing status mapping")
    func snapshotChecks() {
        let present = checks(hardware: hardware)
        #expect(check(present, "hardware")?.detail == "Apple M4 Max, 128 GB RAM, 40 GPU cores")
        #expect(check(present, "config")?.status == .pass)
        #expect(check(present, "local mlx models")?.status == .warn)

        let missing = checks(configFileExists: false)
        #expect(check(missing, "hardware")?.status == .fail)
        #expect(check(missing, "config")?.status == .warn)
    }

    @Test("macOS warns, SIP not at its default fails; both share the compact action guide")
    func bootSecurityWarnings() {
        let posture = BootSecuritySnapshot(macOSMajorVersion: 25, sip: .disabled)
        let result = checks(hardware: hardware, bootSecurity: posture)
        #expect(check(result, "macos")?.status == .warn)
        #expect(check(result, "sip")?.status == .fail)

        let guide = bootSecurityActionGuide(posture)
        #expect(guide?.contains("Software Update") == true)
        #expect(guide?.contains("csrutil enable") == true)
        #expect(bootSecurityActionGuide(.init(macOSMajorVersion: 26, sip: .enabled)) == nil)
    }

    @Test("sip names the protections a custom configuration turns off; secure boot reads the policy")
    func exactBootSecurity() {
        let custom = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled,
                                          sipConfiguration: SIPConfiguration(rawValue: 0x24), secureBoot: .permissive)
        let refused = checks(hardware: hardware, bootSecurity: custom)
        #expect(check(refused, "sip")?.status == .fail)
        #expect(check(refused, "sip")?.detail
                == "not at the default configuration (0x24); off: Debugging Restrictions, DTrace Restrictions")
        #expect(check(refused, "secure boot")?.status == .fail)
        #expect(check(refused, "secure boot")?.detail.contains("Permissive Security") == true)

        let healthy = checks(hardware: hardware, bootSecurity: .init(
            macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0), secureBoot: .full))
        #expect(check(healthy, "sip")?.status == .pass)
        #expect(check(healthy, "sip")?.detail == "enabled (default configuration)")
        #expect(check(healthy, "secure boot")?.status == .pass)
        #expect(check(healthy, "secure boot")?.detail == "Full Security")

        let unread = checks(hardware: hardware, bootSecurity: .init(macOSMajorVersion: 27, sip: .enabled))
        #expect(check(unread, "secure boot")?.status == .warn)

        // Only me: the refusal keeps only Darkbloom serving off, so it warns.
        let onlyMe = checks(hardware: hardware, bootSecurity: custom, servesDarkbloom: false)
        #expect(check(onlyMe, "sip")?.status == .warn)
        #expect(check(onlyMe, "secure boot")?.status == .warn)
        #expect(check(onlyMe, "sip")?.detail == check(refused, "sip")?.detail)
    }

    @Test("process sandbox fails inside a sandbox the provider didn't set up; Only me warns")
    func processSandbox() {
        let sandboxed = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled,
                                             sipConfiguration: SIPConfiguration(rawValue: 0), processSandbox: .sandboxed)
        let refused = checks(hardware: hardware, bootSecurity: sandboxed)
        #expect(check(refused, "process sandbox")?.status == .fail)
        // Per process: the row says it is this command's.
        #expect(check(refused, "process sandbox")?.detail.hasPrefix("this command: running inside a sandbox") == true)
        #expect(check(checks(hardware: hardware, bootSecurity: sandboxed, servesDarkbloom: false),
                      "process sandbox")?.status == .warn)
        #expect(check(checks(hardware: hardware), "process sandbox")?.status == .pass)
        #expect(bootSecurityActionGuide(sandboxed)?.contains("Process sandbox: ") == true)
    }

    @Test("the running service's own hold: a row that fails, or warns on Only me, and its remedy in the guide")
    func serviceHold() {
        #expect(serviceBootSecurityHold(["process_sandbox", "not-a-kind"]) == [.processSandbox])
        #expect(serviceHoldCheck([], servesDarkbloom: true) == nil)
        let row = serviceHoldCheck([.processSandbox], servesDarkbloom: true)
        #expect(row?.status == .fail)
        #expect(row?.detail == "the running service holds Darkbloom serving off: Process sandbox")
        #expect(serviceHoldCheck([.processSandbox], servesDarkbloom: false)?.status == .warn)

        // A clean command and a held service: the guide gives the service's remedy.
        let clean = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled,
                                         sipConfiguration: SIPConfiguration(rawValue: 0), secureBoot: .full)
        let guide = bootSecurityActionGuide(clean, serviceHold: [.processSandbox])
        #expect(guide?.contains("Process sandbox (the running service): Start Darkbloom from a standard installation") == true)
        #expect(bootSecurityActionGuide(clean) == nil)
        // The same kind in this command's own checks is not repeated.
        let sandboxed = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled,
                                             sipConfiguration: SIPConfiguration(rawValue: 0), processSandbox: .sandboxed)
        #expect(bootSecurityActionGuide(sandboxed, serviceHold: [.processSandbox])?.contains("running service") == false)
        // An unanswered check here is only advisory: the held service's remedy still shows.
        let unchecked = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled,
                                             sipConfiguration: SIPConfiguration(rawValue: 0), processSandbox: .unknown)
        let both = bootSecurityActionGuide(unchecked, serviceHold: [.processSandbox])
        #expect(both?.contains("Process sandbox: Run") == true)
        #expect(both?.contains("Process sandbox (the running service): Start Darkbloom from a standard installation") == true)
    }

    @Test("a service held for its app bundle signature fails the row and gives the reinstall remedy")
    func serviceHoldForBundleSignature() {
        #expect(serviceBootSecurityHold(["bundle_signature"]) == [.bundleSignature])
        #expect(serviceHoldCheck([.bundleSignature], servesDarkbloom: true)?.detail
                == "the running service holds Darkbloom serving off: App bundle signature")
        let clean = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled,
                                         sipConfiguration: SIPConfiguration(rawValue: 0), secureBoot: .full)
        #expect(bootSecurityActionGuide(clean, serviceHold: [.bundleSignature])?
            .contains("App bundle signature (the running service): Reinstall Darkbloom with install.sh") == true)
        #expect(bootSecurityActionHeading(clean, serviceHold: [.bundleSignature], servesDarkbloom: true)
                == "BOOT SECURITY — ACTION REQUIRED")
    }

    @Test("ACTION REQUIRED only for a refusal on a Mac that serves Darkbloom; otherwise advisory")
    func actionHeading() {
        let unchecked = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled,
                                             sipConfiguration: SIPConfiguration(rawValue: 0), processSandbox: .unknown)
        #expect(bootSecurityActionGuide(unchecked) != nil)
        #expect(bootSecurityActionHeading(unchecked, serviceHold: [], servesDarkbloom: true) == "BOOT SECURITY — ADVISORY")
        let refused = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .disabled)
        #expect(bootSecurityActionHeading(refused, serviceHold: [], servesDarkbloom: true)
                == "BOOT SECURITY — ACTION REQUIRED")
        #expect(bootSecurityActionHeading(refused, serviceHold: [], servesDarkbloom: false) == "BOOT SECURITY — ADVISORY")
        #expect(bootSecurityActionHeading(unchecked, serviceHold: [.sip], servesDarkbloom: true)
                == "BOOT SECURITY — ACTION REQUIRED")
    }

    @Test("authenticated root comes from the posture: off fails (warns on Only me), unread warns, on passes")
    func authenticatedRootRow() {
        func posture(_ authenticatedRoot: Bool?) -> BootSecuritySnapshot {
            BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0),
                                 secureBoot: .full, authenticatedRoot: authenticatedRoot)
        }
        #expect(check(checks(hardware: hardware, bootSecurity: posture(false)), "authenticated root")?.status == .fail)
        #expect(check(checks(hardware: hardware, bootSecurity: posture(false), servesDarkbloom: false),
                      "authenticated root")?.status == .warn)
        #expect(check(checks(hardware: hardware, bootSecurity: posture(nil)), "authenticated root")?.status == .warn)
        #expect(check(checks(hardware: hardware, bootSecurity: posture(true)), "authenticated root")?.status == .pass)
        #expect(bootSecurityActionGuide(posture(false))?.contains("csrutil authenticated-root enable") == true)
    }

    @Test("a release build fails the secure boot and authenticated root rows when unread (warns on Only me); a debug build warns")
    func unreadRows() {
        func posture(refusesUnread: Bool) -> BootSecuritySnapshot {
            BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0),
                                 secureBoot: .unknown, secureBootReadFailure: .exitStatus, secureBootReadAttempts: 3,
                                 authenticatedRoot: nil, refusesUnread: refusesUnread)
        }
        let release = checks(hardware: hardware, bootSecurity: posture(refusesUnread: true))
        #expect(check(release, "secure boot")?.status == .fail)
        #expect(check(release, "secure boot")?.detail
                == "could not be read (`system_profiler SPiBridgeDataType`: it exited with an error, 3 tries); "
                + "Darkbloom serves only when it can be read")
        #expect(check(release, "authenticated root")?.status == .fail)
        let onlyMe = checks(hardware: hardware, bootSecurity: posture(refusesUnread: true), servesDarkbloom: false)
        #expect(check(onlyMe, "secure boot")?.status == .warn)
        #expect(check(onlyMe, "authenticated root")?.status == .warn)
        let debug = checks(hardware: hardware, bootSecurity: posture(refusesUnread: false))
        #expect(check(debug, "secure boot")?.status == .warn)
        #expect(check(debug, "authenticated root")?.status == .warn)

        let guide = bootSecurityActionGuide(posture(refusesUnread: true))
        #expect(guide?.contains("Secure Boot (unread): Run `\(BuildEnvironment.current.cliName) doctor`; once it reads Secure Boot") == true)
        #expect(guide?.contains("Authenticated root (unread): Run") == true)
        #expect(bootSecurityActionHeading(posture(refusesUnread: true), serviceHold: [], servesDarkbloom: true)
                == "BOOT SECURITY — ACTION REQUIRED")
        #expect(bootSecurityActionGuide(posture(refusesUnread: false)) == nil)
    }

    @Test("a service held for an unread setting is named, with the read-again remedy rather than recoveryOS")
    func unreadServiceHold() {
        let kinds = serviceBootSecurityHold(["secure_boot_unread", "authenticated_root_unread"])
        #expect(kinds == [.secureBootUnread, .authenticatedRootUnread])
        #expect(serviceHoldCheck(kinds, servesDarkbloom: true)?.detail
                == "the running service holds Darkbloom serving off: Secure Boot (unread), Authenticated root (unread)")
        let clean = BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0),
                                         secureBoot: .full, authenticatedRoot: true, refusesUnread: true)
        let guide = bootSecurityActionGuide(clean, serviceHold: kinds)
        #expect(guide?.contains("Secure Boot (unread) (the running service): Run") == true)
        #expect(guide?.contains("restart`. If it still can't be read, restart the Mac.") == true)
        #expect(guide?.contains("Startup Security Utility") == false)
    }

    @Test("the retired profile row shows only this install's profile, and never fails")
    func retiredProfileRow() throws {
        let ours = try #require(retiredMDMProfileCheck(.enrolledDarkbloom(serverURL: "https://api.darkbloom.dev/mdm/connect")))
        #expect(ours.name == "darkbloom mdm profile")
        #expect(ours.status == .info)
        #expect(!ours.status.isFailure(strict: true))
        #expect(ours.detail.contains("no longer used"))
        #expect(ours.detail.contains("unenroll` and choose 2"))
        let states: [MDMEnrollmentState] = [
            .notEnrolled, .checkFailed, .enrolledOtherMDM(serverURL: "https://corp.example/mdm/connect"),
        ]
        for state in states {
            #expect(retiredMDMProfileCheck(state) == nil, "\(state)")
        }
    }

    @Test("hfCacheCheck warns when the cache path is a regular file")
    func hfCacheCheckRejectsFile() throws {
        let base = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("doctor-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let file = base.appendingPathComponent("hub")
        try "not a directory".write(to: file, atomically: true, encoding: .utf8)

        let check = hfCacheCheck(
            homeDirectory: base, configuredDirectory: file.path
        )
        // A plain fileExists() check called this PASS while the scanner found
        // nothing.
        #expect(check.status == .warn)
    }

    @Test("hfCacheCheck warns when a missing cache path is configured")
    func hfCacheCheckMissingPath() throws {
        let base = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("doctor-missing-\(UUID().uuidString)", isDirectory: true)

        let check = hfCacheCheck(
            homeDirectory: base, configuredDirectory: base.appendingPathComponent("hub").path
        )
        #expect(check.status == .warn)
    }

    /// Selecting an empty cache must warn when the old cache still holds models.
    @Test("hfCacheCheck warns when the redirected cache is empty but home is not")
    func hfCacheCheckEmptyRedirect() throws {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("doctor-empty-\(UUID().uuidString)", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let redirected = root.appendingPathComponent("elsewhere", isDirectory: true)
        let fm = FileManager.default
        let defaultModel = home.appendingPathComponent(".cache/huggingface/hub/models--acme--Tiny/snapshots/local")
        try makeCachedModel(at: defaultModel)
        try fm.createDirectory(at: redirected.appendingPathComponent("hub", isDirectory: true),
                               withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let check = hfCacheCheck(
            homeDirectory: home, configuredDirectory: redirected.appendingPathComponent("hub").path
        )
        #expect(check.status == .warn)

        // An empty download directory does not make the cache healthy.
        let modelDir = redirected.appendingPathComponent("hub/models--acme--Other")
        try fm.createDirectory(at: modelDir, withIntermediateDirectories: true)
        #expect(hfCacheCheck(homeDirectory: home,
                            configuredDirectory: redirected.appendingPathComponent("hub").path).status == .warn)
        try makeCachedModel(at: modelDir.appendingPathComponent("snapshots/local"))
        let ok = hfCacheCheck(
            homeDirectory: home, configuredDirectory: redirected.appendingPathComponent("hub").path
        )
        #expect(ok.status == .pass)
    }

    @Test("hfCacheCheck passes on the legacy default cache")
    func hfCacheCheckDefault() throws {
        let home = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("doctor-default-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent(".cache/huggingface/hub", isDirectory: true),
            withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let check = hfCacheCheck(homeDirectory: home)
        #expect(check.status == .pass)
    }

    private func makeCachedModel(at snapshot: URL) throws {
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try Data("{\"model_type\":\"qwen2\"}".utf8).write(to: snapshot.appendingPathComponent("config.json"))
        try Data([1, 2, 3, 4]).write(to: snapshot.appendingPathComponent("model.safetensors"))
    }

    @Test("CheckStatus markers and boot verdict mapping are stable")
    func statusMarkers() {
        #expect(CheckStatus.pass.marker == "[PASS]")
        #expect(CheckStatus.warn.marker == "[WARN]")
        #expect(CheckStatus.fail.marker == "[FAIL]")
        #expect(CheckStatus(.pass) == .pass)
        #expect(CheckStatus(.warn) == .warn)
    }

    @Test("competing inference warns on ollama port or known process hints")
    func competingInferenceDiagnosis() {
        let clear = checks(hardware: hardware, contention: .empty)
        #expect(check(clear, "competing inference")?.status == .pass)

        let ollama = checks(
            hardware: hardware,
            contention: .init(ollamaPortListening: true, competingProcessHints: ["ollama"])
        )
        #expect(check(ollama, "competing inference")?.status == .warn)
        #expect(check(ollama, "competing inference")?.detail.contains("11434") == true)

        let llama = checks(
            hardware: hardware,
            contention: .init(ollamaPortListening: false, competingProcessHints: ["llama-server"])
        )
        #expect(check(llama, "competing inference")?.status == .warn)
        #expect(check(llama, "competing inference")?.detail.contains("llama-server") == true)
    }

    /// The doctor row for this run's own coordinator handshake.
    @Test func coordinatorCertificateRow() throws {
        let base = "https://api.darkbloom.dev"
        func outcome(accepted: Bool, reason: String?) -> CoordinatorServerPin.Outcome {
            .init(host: "api.darkbloom.dev", accepted: accepted, reason: reason, enforced: true, at: 0)
        }
        let matching = try #require(coordinatorCertificateCheck(
            base: base, outcome: outcome(accepted: true, reason: nil), enforced: true, environment: .prod))
        #expect(matching.status == .pass && matching.detail == "chains to a pinned certificate authority")
        let refused = try #require(coordinatorCertificateCheck(
            base: base, outcome: outcome(accepted: false, reason: "unpinned_authority"), enforced: true, environment: .prod))
        #expect(refused.status == .fail && refused.detail.hasPrefix("refused (unpinned_authority): "))
        let advisory = try #require(coordinatorCertificateCheck(
            base: base, outcome: outcome(accepted: true, reason: "unpinned_authority"), enforced: false, environment: .prod))
        #expect(advisory.status == .warn && advisory.detail.contains("a release build refuses it"))
        let otherHost = try #require(coordinatorCertificateCheck(
            base: "https://relay.example", outcome: nil, enforced: true, environment: .prod))
        #expect(otherHost.status == .fail && otherHost.detail.hasPrefix("relay.example is not this build's coordinator"))
        let otherHostAdvisory = try #require(coordinatorCertificateCheck(
            base: "https://relay.example", outcome: nil, enforced: false, environment: .prod))
        #expect(otherHostAdvisory.status == .info && otherHostAdvisory.detail.hasSuffix("a release build refuses to serve through it"))
        // No TLS, or no handshake with this host in this run: no row.
        #expect(coordinatorCertificateCheck(base: "http://127.0.0.1:8080", outcome: nil, environment: .prod) == nil)
        #expect(coordinatorCertificateCheck(base: base, outcome: nil, environment: .prod) == nil)
    }
}
