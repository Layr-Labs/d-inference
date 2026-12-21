import ArgumentParser
import DarkbloomProcessHardening
import ProviderCore
import Testing
@testable import darkbloom

@Test("status compresses local posture: a serving refusal fails, an older macOS warns")
func bootSecurityStatusLine() throws {
    let status = try Status.parse([])
    let refused = status.bootSecurityStatusLine(
        .init(macOSMajorVersion: 26, sip: .unavailable(reason: "csrutil missing"))
    )
    #expect(refused.contains("[FAIL]"))
    #expect(refused.contains("csrutil missing"))
    #expect(refused.contains("Secure Boot could not be read"))

    let custom = status.bootSecurityStatusLine(.init(
        macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0x20), secureBoot: .permissive))
    #expect(custom.contains("[FAIL]"))
    #expect(custom.contains("SIP not at the default configuration (0x20); off: DTrace Restrictions"))
    #expect(custom.contains("Secure Boot Permissive Security"))

    let older = status.bootSecurityStatusLine(.init(macOSMajorVersion: 25, sip: .enabled))
    #expect(older.contains("[WARN]"))

    let passing = status.bootSecurityStatusLine(.init(
        macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0), secureBoot: .full,
        authenticatedRoot: true))
    #expect(passing.contains("[PASS]"))
    #expect(passing.contains("SIP enabled (default configuration); Secure Boot Full Security"))
    #expect(!passing.contains("sandbox"))

    let sandboxed = status.bootSecurityStatusLine(.init(
        macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0), secureBoot: .unknown,
        processSandbox: .sandboxed))
    #expect(sandboxed.contains("[FAIL]"))
    #expect(sandboxed.contains("process sandbox (this command): running inside a sandbox"))

    // Only me: a refusal keeps only Darkbloom serving off, so it warns.
    let customPosture = BootSecuritySnapshot(
        macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0x20), secureBoot: .permissive)
    let sandboxedPosture = BootSecuritySnapshot(
        macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0), secureBoot: .unknown,
        processSandbox: .sandboxed)
    #expect(status.bootSecurityStatusLine(customPosture, servesDarkbloom: false).contains("[WARN]"))
    #expect(status.bootSecurityStatusLine(sandboxedPosture, servesDarkbloom: false).contains("[WARN]"))
}

@Test("status names authenticated root unless it is enabled: off fails (warns on Only me), unread is named")
func bootSecurityStatusLineAuthenticatedRoot() throws {
    let status = try Status.parse([])
    func posture(_ authenticatedRoot: Bool?) -> BootSecuritySnapshot {
        BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0),
                             secureBoot: .full, authenticatedRoot: authenticatedRoot)
    }
    let off = status.bootSecurityStatusLine(posture(false))
    #expect(off.contains("[FAIL]"))
    #expect(off.contains("; authenticated root disabled; Darkbloom serves only with it enabled"))
    #expect(status.bootSecurityStatusLine(posture(false), servesDarkbloom: false).contains("[WARN]"))
    let unread = status.bootSecurityStatusLine(posture(nil))
    #expect(unread.contains("[WARN]"), "unread warns, never passes")
    #expect(unread.contains("; authenticated root could not be read"))
    let on = status.bootSecurityStatusLine(posture(true))
    #expect(on.contains("[PASS]"))
    #expect(!on.contains("authenticated root"))
    #expect(Status.bootSecurityHoldLine(["authenticated_root"])?.contains("(Authenticated root)") == true)
}

@Test("status fails an unread Secure Boot policy or authenticated root in a release build, and names a service held for one")
func bootSecurityStatusLineUnread() throws {
    let status = try Status.parse([])
    func posture(_ secureBoot: SecureBootPolicy, _ authenticatedRoot: Bool?, refusesUnread: Bool) -> BootSecuritySnapshot {
        BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0),
                             secureBoot: secureBoot, authenticatedRoot: authenticatedRoot, refusesUnread: refusesUnread)
    }
    let secureBoot = status.bootSecurityStatusLine(posture(.unknown, true, refusesUnread: true))
    #expect(secureBoot.contains("[FAIL]"))
    #expect(secureBoot.contains("Secure Boot could not be read (`system_profiler SPiBridgeDataType`); Darkbloom serves only when it can be read"))
    let root = status.bootSecurityStatusLine(posture(.full, nil, refusesUnread: true))
    #expect(root.contains("[FAIL]"))
    #expect(root.contains("; authenticated root could not be read"))
    #expect(status.bootSecurityStatusLine(posture(.full, nil, refusesUnread: true), servesDarkbloom: false).contains("[WARN]"))
    #expect(status.bootSecurityStatusLine(posture(.full, nil, refusesUnread: false)).contains("[WARN]"))
    #expect(Status.bootSecurityHoldLine(["secure_boot_unread", "authenticated_root_unread"])?
        .contains("(Secure Boot (unread), Authenticated root (unread))") == true)
}

@Test("status names what the serving-hardening check found: advisory in a local build, a refusal in a release build")
func bootSecurityStatusLineHardening() throws {
    let status = try Status.parse([])
    let integrity = ProcessIntegrity.Reading(developerMode: true, traced: false, translated: false,
                                             codeSigningStatus: 0x2201_1311, slide: 0x40_0000, externalModifications: 0)
    func posture(_ policy: UInt32?, enforced: Bool) -> BootSecuritySnapshot {
        BootSecuritySnapshot(macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0),
                             secureBoot: .full, authenticatedRoot: true,
                             hardening: ServingHardening(ipcPolicy: policy, inheritedExposingHandler: false,
                                                         integrity: integrity),
                             hardeningEnforced: enforced)
    }
    let local = status.bootSecurityStatusLine(posture(0x103, enforced: false))
    #expect(local.contains("[WARN]"))
    #expect(local.contains("; Apple platform restrictions: off (policy 0x103)"))
    let release = status.bootSecurityStatusLine(posture(0x103, enforced: true))
    #expect(release.contains("[FAIL]"))
    let hardened = status.bootSecurityStatusLine(posture(0x303, enforced: true))
    #expect(hardened.contains("[PASS]"))
    #expect(!hardened.contains("platform restrictions"))
}

@Test("status names the boot-security refusals a running service holds for, as its own checks found them")
func bootSecurityHoldLine() {
    #expect(Status.bootSecurityHoldLine(nil) == nil)
    #expect(Status.bootSecurityHoldLine([]) == nil)
    // Only the exact process that wrote the state, while it is fresh (a sandbox is per process: never this command's).
    let identity = ProcessIdentity(pid: 42, startTimeMicros: 7)
    var state = DaemonState(pid: 42, processIdentity: identity, version: "test", writtenAt: 1000, startedAt: 900)
    state.bootSecurityHold = ["process_sandbox"]
    #expect(Status.liveBootSecurityHold(state, now: 1010, matches: { _ in true }) == ["process_sandbox"])
    #expect(Status.liveBootSecurityHold(state, now: 1010, matches: { _ in false }) == nil, "a reused or ended PID")
    #expect(Status.liveBootSecurityHold(state, now: 5000, matches: { _ in true }) == nil, "stale")
    #expect(Status.liveBootSecurityHold(nil, now: 1010, matches: { _ in true }) == nil)

    let line = Status.bootSecurityHoldLine(["process_sandbox", "sip"])
    #expect(line?.contains("the service holds for boot security (Process sandbox, System Integrity Protection (SIP))") == true)
    #expect(line?.contains("doctor") == true)
}

@Test("status withholds load-memory verdict from stale or legacy daemon snapshots")
func statusLoadReadinessUsesFreshDaemonSnapshot() {
    let model = ModelInfo(id: "qwen", sizeBytes: 1, estimatedMemoryGb: 18.2)
    let state = DaemonState(
        pid: 123, version: "0.9.10", writtenAt: 100, startedAt: 50,
        capacity: .init(totalMemoryGb: 48, gpuMemoryActiveGb: 0,
                        loadUsableGb: 14.3, loadHeadroomGb: 6.5))
    let current = Status.liveLoadReadiness(
        state: state, models: [model], now: 101, heartbeatIntervalSecs: 5)
    #expect(abs((current["qwen"]?.shortfallGb ?? 0) - 10.4) < 0.0001)
    #expect(Status.liveLoadReadiness(
        state: state, models: [model], now: 120,
        heartbeatIntervalSecs: 5).isEmpty)
    var legacy = state
    legacy.capacity?.loadUsableGb = nil
    #expect(Status.liveLoadReadiness(
        state: legacy, models: [model], now: 101,
        heartbeatIntervalSecs: 5).isEmpty)
}

/// The daemon line has been wrong in both directions: once calling a
/// 30-second-old snapshot healthy while the slot-posture block fourteen
/// lines below called the same file STALE, and once calling an 11-second
/// delay a wedge. Both bars are pinned here, from both sides.
@Suite("status daemon health line")
struct StatusDaemonHealthLineTests {
    private let now: Double = 10_000

    /// Uptime is a flat 10m wherever the age allows it, so the pinned lines
    /// carry one moving part; a snapshot cannot predate the process that
    /// wrote it, so a longer age drags `startedAt` back with it.
    private func state(age: Double, slots: [DaemonState.SlotPosture]? = nil) -> DaemonState {
        DaemonState(
            pid: 4711, version: "0.8.0", writtenAt: now - age,
            startedAt: now - max(600, age + 1), slots: slots)
    }

    private func line(age: Double, heartbeatIntervalSecs: UInt64 = 5) throws -> String {
        try Status.parse([]).daemonHealthLine(
            state: state(age: age), now: now,
            heartbeatIntervalSecs: heartbeatIntervalSecs)
    }

    @Test("a fresh snapshot reports uptime and nothing else")
    func freshSnapshot() throws {
        #expect(try line(age: 3) == "Daemon: running (pid 4711, up 10m)")
        // 10 s is the bar itself, and `statusLines` is fresh at exactly the
        // bar; crossing here and not there is the contradiction, inverted.
        #expect(try line(age: 10) == "Daemon: running (pid 4711, up 10m)")
    }

    @Test("a stale snapshot discounts the fields below without accusing the daemon")
    func staleButNotWedged() throws {
        #expect(
            try line(age: 30) == "Daemon: running (pid 4711, up 10m) but last update 30s ago "
                + "(expected every ~2s) — snapshot stale, the fields below may be out of date")
        // The finding: a healthy daemon delayed 11–89 s is not a wedge, and
        // neither is one sitting exactly on the 90 s bar.
        for age: Double in [11, 89, 90] {
            let delayed = try line(age: age)
            #expect(!delayed.contains("wedged"), "\(Int(age))s: \(delayed)")
            #expect(delayed.contains("snapshot stale"), "\(Int(age))s: \(delayed)")
        }
    }

    @Test("only eight missed writes, floored at 90 s, accuse the daemon")
    func wedged() throws {
        #expect(
            try line(age: 91) == "Daemon: running (pid 4711) but last update 91s ago "
                + "(expected within 90s) — possibly wedged")
        #expect(try line(age: 400).contains("possibly wedged"))
    }

    @Test("both bars follow the configured cadence, not a fixed 10 s and 90 s")
    func barsFollowConfiguredHeartbeat() throws {
        // heartbeat 200 s ⇒ the daemon legitimately rewrites every 100 s, so
        // 150 s is not even one missed write.
        #expect(try line(age: 150, heartbeatIntervalSecs: 200)
            == "Daemon: running (pid 4711, up 10m)")
        let stale = try line(age: 500, heartbeatIntervalSecs: 200)
        #expect(stale.contains("expected every ~100s"))
        #expect(!stale.contains("wedged"))
        #expect(try line(age: 801, heartbeatIntervalSecs: 200)
            .contains("(expected within 800s) — possibly wedged"))
    }

    @Test("the daemon line and the slot-posture block never disagree about staleness")
    func agreesWithSlotPosture() throws {
        let slots: [DaemonState.SlotPosture] = [
            .init(model: "m", kvBackend: "paged", kvBackendRequested: "paged")
        ]
        let status = try Status.parse([])
        for age: Double in [3, 10, 11, 30, 90, 91, 400] {
            let snapshot = state(age: age, slots: slots)
            let daemon = status.daemonHealthLine(
                state: snapshot, now: now, heartbeatIntervalSecs: 5)
            let posture = KVBackendPosture.statusLines(
                state: snapshot, now: now, heartbeatIntervalSecs: 5)[0]
            let doubted = daemon.contains("snapshot stale") || daemon.contains("wedged")
            #expect(
                doubted == posture.contains("STALE"),
                "age \(Int(age))s: \"\(daemon)\" vs \"\(posture)\"")
        }
    }
}

@Suite("status lifecycle drain line")
struct StatusLifecycleDrainLineTests {
    /// Lifecycle drains from `stop`, `restart` and `start` always record their request.
    private func line(_ outcome: ProviderDrainStatus.Outcome, remaining: Int = 0) -> String? {
        Status.lifecycleDrainLine(ProviderDrainStatus(requestID: "drain-1", outcome: outcome, remaining: remaining))
    }

    @Test("a serving provider, or one with no drain record, adds no line")
    func servingAddsNothing() {
        #expect(Status.lifecycleDrainLine(nil) == nil)
        #expect(line(.serving) == nil)
    }

    @Test("a drain in progress names the unfinished requests and that no new earnings accrue")
    func draining() {
        #expect(line(.draining, remaining: 2)
            == "Not serving: draining, 2 unfinished request(s) — finishing accepted work only; "
            + "new requests are refused and no new earnings accrue until it finishes")
    }

    @Test("a drain that did not finish says how to drain again or interrupt it")
    func unfinished() {
        let expected = "Not serving: the last drain did not finish (1 unfinished request(s)); new requests are "
            + "refused. Run `darkbloom stop` or `darkbloom restart` to drain again, "
            + "or add `--force` to interrupt unfinished work"
        #expect(line(.timedOut, remaining: 1) == expected)
        #expect(line(.busy, remaining: 1) == expected)
    }

    @Test("a drain stuck with no unfinished requests names the native model engine")
    func stuckEngine() {
        let expected = "Not serving: the last drain did not finish with no unfinished requests remaining — "
            + "the provider could not retire its sealed or still-retiring model engine; new requests are refused. "
            + "Run `darkbloom stop` or `darkbloom restart` to drain again, or add `--force` to interrupt it"
        #expect(line(.timedOut, remaining: 0) == expected)
        #expect(line(.busy, remaining: 0) == expected)
    }

    @Test("a drained provider that was never relaunched says how to serve again or finish stopping")
    func drainedWithoutRelaunch() {
        let expected = "Not serving: drained; new requests are refused until the provider is replaced. "
            + "Run `darkbloom restart` or `darkbloom start` to serve again, or `darkbloom stop` to finish stopping"
        #expect(line(.drained) == expected)
        #expect(line(.forced) == expected)
    }

    @Test("a scheduled provider idling outside its window adds no line")
    func scheduledIdleAddsNothing() {
        // `Start.waitOutsideSchedule` idles as drained with no request; status
        // already prints `Availability: inactive`, and the window reopens serving.
        #expect(Status.lifecycleDrainLine(ProviderDrainStatus(outcome: .drained)) == nil)
    }
}

@Test("main status renders automatic, forced-on, and forced-off MTP postures")
func mainStatusBetaPostures() {
    func config(_ mode: MTPMode) -> ProviderConfig {
        ProviderConfig(
            provider: ProviderSettings(name: "test-provider"),
            backend: BackendSettings(mtpMode: mode))
    }

    #expect(betaFeaturesStatus(config(.auto)).contains("mtp=auto (model-aware)"))
    #expect(betaFeaturesStatus(config(.on)).contains("mtp=on"))
    #expect(betaFeaturesStatus(config(.off)).contains("mtp=off"))
}
