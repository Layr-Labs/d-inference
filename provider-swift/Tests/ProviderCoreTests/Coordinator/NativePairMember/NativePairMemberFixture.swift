import CryptoKit
import Darwin
import Foundation
import Network
import Testing
import DarkbloomClusterProcess
import DarkbloomClusterProtocol
import DarkbloomClusterRemote
import DarkbloomClusterSecurity
@testable import ProviderCore

// Fixtures for the member control tests that run a REAL owner process and
// native child (the `cluster-member-fixture-child` helper, CPU only) over the
// real owner pipe and key prelude. The coordinator is the plain-WebSocket
// mock, so these prove control flow and process ownership, never TLS,
// hardware trust, a mesh or a model.

private final class MemberFixtureBundleAnchor {}

/// A software P-256 signer that can block inside one chosen `sign` call.
final class MemberFixtureSigner: AttestationSigner, @unchecked Sendable {
    let key = P256.Signing.PrivateKey()
    private let lock = NSLock(), release = DispatchSemaphore(value: 0)
    private let entered = DispatchGroup()
    private var pauseAt: Int?, calls = 0
    init() { entered.enter() }
    func pause(onCall number: Int) { lock.withLock { pauseAt = number } }
    /// The `sign` calls so far, including one that is paused.
    var callCount: Int { lock.withLock { calls } }
    var isPaused: Bool { entered.wait(timeout: .now()) == .success }
    func resume() { release.signal() }
    var publicKeyBase64: String { Data(key.publicKey.x963Representation.dropFirst()).base64EncodedString() }
    func sign(_ data: Data) throws -> Data {
        let pause = lock.withLock { calls += 1; return pauseAt == calls }
        if pause { entered.leave(); release.wait() }
        return try key.signature(for: data).derRepresentation
    }
    /// What the coordinator checks on every member frame: a strict-DER P-256
    /// signature over the frame's signing bytes, and no deadline fields.
    func verify(_ message: NativePairMessage) throws {
        let signature = try #require(message.signature.flatMap { Data(base64Encoded: $0) })
        #expect(key.publicKey.isValidSignature(try .init(derRepresentation: signature), for: try message.signingBytes()))
        #expect(message.prepareBeforeUnixNano == nil && message.expiresAtUnixNano == nil)
    }
}

final class NativePairMemberFixture: @unchecked Sendable {
    let root: URL
    let policy: Data
    let starts: [ClusterNativeAuthorizationStart]
    let installations: [NativePairMemberInstallation]
    /// The session's wall-clock windows, fixed on first read, as a coordinator
    /// stamps them when it reserves the pair, just before its prepare.
    var prepareUnix: Int64 { sessionWindows.prepare }
    var expiresUnix: Int64 { sessionWindows.expires }
    private let preparationNanoseconds, lifetimeNanoseconds: Int64
    private let windowsLock = NSLock()
    private var fixedWindows: (prepare: Int64, expires: Int64)?
    private var sessionWindows: (prepare: Int64, expires: Int64) {
        windowsLock.withLock {
            if let fixedWindows { return fixedWindows }
            let now = Int64(Date().timeIntervalSince1970 * 1_000_000_000)
            let windows = (prepare: now + preparationNanoseconds, expires: now + lifetimeNanoseconds)
            fixedWindows = windows
            return windows
        }
    }
    /// Builds the starts' common part for a membership epoch.
    private let makeCommon: (UUID) throws -> ClusterNativeAuthorizationCommon
    var directories: [URL] { (0..<2).map { root.appendingPathComponent("rank-\($0)") } }

    /// The helper built beside this test bundle.
    static func helper() throws -> Data {
        let bundle = Bundle(for: MemberFixtureBundleAnchor.self).bundleURL
        let products = bundle.pathExtension == "xctest" ? bundle.deletingLastPathComponent() : bundle
        let bytes = try Data(contentsOf: products.appendingPathComponent("cluster-member-fixture-child"))
        try #require(bytes.count > 0 && bytes.count < 64 * 1024 * 1024)
        return bytes
    }

    /// The installed-file checks refuse symlinked path components, and the
    /// default temporary directory is reached through `/var`.
    static func privateRoot() throws -> URL {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        try #require(realpath(NSTemporaryDirectory(), &buffer) != nil)
        let end = buffer.firstIndex(of: 0) ?? buffer.count
        let parent = String(decoding: buffer[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        let root = URL(fileURLWithPath: parent, isDirectory: true)
            .appendingPathComponent("native-member-" + UUID().uuidString.lowercased())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }

    init(lifetimeSeconds: Int64 = 12, preparationSeconds: Int64 = 5, behavior: String = "key-only",
         ownerServesCommittedStart: Bool = true) throws {
        let helperBytes = try Self.helper()
        root = try Self.privateRoot()
        let now = Int64(Date().timeIntervalSince1970 * 1_000_000_000)
        preparationNanoseconds = preparationSeconds * 1_000_000_000
        lifetimeNanoseconds = lifetimeSeconds * 1_000_000_000
        let native = Data(SHA256.hash(data: helperBytes))
        var hashes = (0..<8).map { memberDigest("member-fixture-hash-\($0)") }
        hashes[2] = native
        hashes[3] = memberDigest("cpu-metallib-placeholder")
        hashes[4] = memberDigest("cpu-resource-placeholder")
        var p = Data("darkbloom/coordinator-native-runtime-approval/v1\0".utf8)
        func integer<T: FixedWidthInteger & UnsignedInteger>(_ value: T) {
            for shift in stride(from: T.bitWidth - 8, through: 0, by: -8) { p.append(UInt8(truncatingIfNeeded: value >> shift)) }
        }
        func string(_ text: String) { let bytes = Data(text.utf8); integer(UInt32(bytes.count)); p.append(bytes) }
        string("explicit-cpu-fixture-only"); string("fixture-model"); integer(UInt64(11))
        hashes.forEach { p.append($0) }; p.append(contentsOf: [1, 1, 2])
        integer(UInt32(4136)); integer(UInt32(4096)); integer(UInt64(64)); integer(UInt64(262144))
        integer(UInt64(now + 3_600_000_000_000)); integer(UInt32(1)); string("Apple M4")
        policy = p
        let approval = p, digests = hashes
        let makeCommon: (UUID) throws -> ClusterNativeAuthorizationCommon = { epoch in
            try ClusterNativeAuthorizationCommon(epoch: epoch, membershipGeneration: 7, nativePolicyGeneration: 11,
                membershipTranscriptSHA256: memberDigest("fixture-membership-only"),
                approvedNativeBindingSHA256: Data(SHA256.hash(data: approval)), planSHA256: digests[0], artifactSHA256: digests[1],
                nativeRuntimeSHA256: digests[2], capabilitySHA256: digests[5], resourcePolicySHA256: digests[6], profileSHA256: digests[7],
                schedule: .oneChunkLookahead, maximumTransportFrameBytes: 4136,
                limits: .init(maximumPlaintextBytes: 4096, maximumRecordsPerDirection: 64, maximumCumulativePlaintextBytesPerDirection: 262144))
        }
        self.makeCommon = makeCommon
        let common = try makeCommon(UUID())
        starts = try NativePairMemberFixture.pairStarts(common)
        // These must equal what the helper's MemberFixtureConfiguration builds.
        let configurationSHA256 = memberHex(memberDigest("fixture-config"))
        let identity = ClusterWorkerIdentity(membershipEpoch: common.epoch, modelID: "fixture-model",
            artifactSHA256: memberHex(hashes[1]), configurationSHA256: configurationSHA256,
            peers: (0..<2).map { ClusterWorkerPeer(id: "fixture-rank-\($0)", buildSHA256: memberHex(native)) })
        let profile = ClusterWorkerProfile(id: "native-key-cpu-fixture", vocabularySize: 256,
            maximumPromptTokens: 8, maximumOutputTokens: 2, maximumChunkTokens: 4, maximumContextTokens: 16)
        var installed: [NativePairMemberInstallation] = []
        for rank in 0..<2 {
            let directory = root.appendingPathComponent("rank-\(rank)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let owner = directory.appendingPathComponent("owner-fixture")
            try helperBytes.write(to: owner, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: owner.path)
            let worker = directory.appendingPathComponent("native-fixture")
            try helperBytes.write(to: worker, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: worker.path)
            let metallib = directory.appendingPathComponent("fixture.metallib"), resource = directory.appendingPathComponent("fixture.resource")
            try Data("cpu-metallib-placeholder".utf8).write(to: metallib, options: .withoutOverwriting)
            try Data("cpu-resource-placeholder".utf8).write(to: resource, options: .withoutOverwriting)
            let gate = directory.appendingPathComponent(".darkbloom/cluster-device")
            try FileManager.default.createDirectory(at: gate, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let configuration: [String: String] = ["startBase64": starts[rank].canonicalBytes.base64EncodedString(),
                "clusterID": "native-member-cpu-fixture", "configurationSHA256": configurationSHA256,
                "modelID": "fixture-model", "leaseDirectory": gate.path, "behavior": behavior]
            try JSONSerialization.data(withJSONObject: configuration, options: [.sortedKeys])
                .write(to: directory.appendingPathComponent("fixture.json"), options: .withoutOverwriting)
            installed.append(try NativePairMemberInstallation(expectedCoordinatorPolicy: p, rank: rank,
                clusterID: "native-member-cpu-fixture", identity: identity, profile: profile,
                installedOwner: owner, ownerSHA256: memberHex(native), nativeExecutable: worker, metallib: metallib,
                resourceLibrary: resource, chip: "Apple M4", leaseDirectory: gate,
                ownerServesCommittedStart: ownerServesCommittedStart))
        }
        installations = installed
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    /// The next pair session's starts: the same approval under a new epoch.
    func nextStarts() throws -> [ClusterNativeAuthorizationStart] {
        try Self.pairStarts(makeCommon(UUID()))
    }

    /// Both ranks' starts of one pair session.
    private static func pairStarts(_ common: ClusterNativeAuthorizationCommon) throws -> [ClusterNativeAuthorizationStart] {
        try (0..<2).map { rank in try .init(common: common, rank: rank,
            ownerIncarnation: UUID(), leaseID: UUID(), launchID: UUID()) }
    }

    /// A coordinator-to-member frame exactly as the coordinator builds it,
    /// for `start` (default: this fixture's start of `rank`).
    func message(_ type: String, rank: Int, nonce: String, sequence: UInt64, payload: Data? = nil,
                 start: ClusterNativeAuthorizationStart? = nil) throws -> NativePairMessage {
        let start = start ?? starts[rank]
        var preparation = Data([68, 66, 78, 80, 82, 1])
        let n = UInt32(policy.count)
        for shift in stride(from: 24, through: 0, by: -8) { preparation.append(UInt8(truncatingIfNeeded: n >> shift)) }
        preparation.append(policy); preparation.append(start.canonicalBytes)
        let body = payload ?? (type == "native_pair_prepare" ? preparation : start.canonicalBytes)
        return try .init(type: type, memberNonce: nonce,
            epoch: withUnsafeBytes(of: start.common.epoch.uuid) { memberHex(Data($0)) },
            generation: 7, sequence: sequence, payload: body,
            prepareBeforeUnixNano: prepareUnix, expiresAtUnixNano: expiresUnix)
    }

    var nativeStarted: [Bool] {
        directories.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent("native-started").path) }
    }

    /// The native child that started is gone, the owner's lease journal is
    /// empty and the device gate can be taken again.
    func requireRetired(_ rank: Int, confirmed: Bool) throws {
        let directory = directories[rank]
        let raw = try String(contentsOf: directory.appendingPathComponent("native-started"), encoding: .utf8)
        let pid = try #require(Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(pid, 0) == -1 && errno == ESRCH)
        let journal = directory.appendingPathComponent(".darkbloom/cluster-device/native-device.lease")
        #expect(try Data(contentsOf: journal).isEmpty)
        let gate = try ClusterDeviceExclusion(directoryURL: journal.deletingLastPathComponent())
        withExtendedLifetime(gate) {}
        let report = directory.appendingPathComponent("native-public.json")
        if confirmed {
            let object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
            #expect(Set(object.keys) == Set(["rank", "pid", "ownerPID", "transcriptSHA256", "confirmed", "recordTransportConstructed", "modelReadyPublished"]))
            #expect(object["confirmed"] as? Bool == true && object["recordTransportConstructed"] as? Bool == true)
            #expect(object["modelReadyPublished"] as? Bool == false && object["pid"] as? Int == Int(pid))
        } else { #expect(!FileManager.default.fileExists(atPath: report.path)) }
    }
}

func memberFixtureHardware() -> HardwareInfo {
    .init(machineModel: "fixture", chipName: "Apple M4", chipFamily: .m4, chipTier: .pro,
        memoryGb: 24, memoryAvailableGb: 20, cpuCores: .init(total: 12, performance: 8, efficiency: 4), gpuCores: 16, memoryBandwidthGbs: 200)
}
func memberFixtureClient(url: String, membership: ClusterMembership? = nil) -> CoordinatorClient {
    .init(config: .init(url: url, hardware: memberFixtureHardware(),
        models: [.init(id: "fixture-model", modelType: "qwen3", sizeBytes: 1, estimatedMemoryGb: 1)],
        backendName: "mlx-swift", heartbeatInterval: 60, executionRole: .clusterMember, clusterMembership: membership),
        stats: .init(), state: .init(), liveAPNsToken: { nil })
}

/// One member: its control, signer, client and the mock coordinator it reaches.
final class MemberFixturePeer: @unchecked Sendable {
    let mock = MockCoordinator()
    let control: NativePairMemberControl
    let signer: MemberFixtureSigner
    var client: CoordinatorClient!
    var nonce = ""
    var context: NativePairMemberConnection!
    convenience init(installation: NativePairMemberInstallation) {
        let signer = MemberFixtureSigner()
        self.init(control: .init(installation: installation, signer: signer), signer: signer)
    }
    /// A member whose control already exists (a member loop's, or one that
    /// outlived an earlier connection); `signer` is the control's.
    init(control: NativePairMemberControl, signer: MemberFixtureSigner) {
        self.control = control; self.signer = signer
    }
    /// With `installProductionGate` the control is installed the way the serve
    /// loop installs it and nothing bypasses the TLS requirement.
    func connect(installProductionGate: Bool = false) async throws {
        let url = try await mock.start()
        client = memberFixtureClient(url: url.mockProviderWebSocketURL(),
            membership: installProductionGate ? try control.installation.membership : nil)
        if installProductionGate { try await client.installNativePairMember(control) }
        _ = await client.start()
        let registration = try #require(try await mock.awaitFirstRegister(timeout: .seconds(3)))
        nonce = try #require(registration.memberRegistrationNonce)
        try await mock.pushClusterMemberAcceptance(nonce: nonce)
        let end = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < end {
            let registered = await client.sessionRegistered, failed = await client.memberRoleFailure
            if registered || failed { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        if !installProductionGate { context = try await client.attachFixtureControl(control) }
    }
    /// Waits for the member to send `type`. A timeout names what the member
    /// did instead: a `quarantined` control that sent no release never
    /// observed its owner process exit, whatever the owner itself did.
    func wait(_ type: String) async throws -> NativePairMessage {
        let snapshot = try await mock.waitForSnapshot(timeout: .seconds(8)) { $0.nativePairs.contains { $0.type == type } }
        let message = try #require(snapshot?.nativePairs.first { $0.type == type },
            "no \(type) within 8 s; member control is \(control.status), frames sent: \(mock.snapshot().nativePairs.map(\.type)); \(helperProcesses)")
        try signer.verify(message); return message
    }
    /// For a timed-out wait: what each rank's helper processes were doing.
    /// The fixture root holds `rank-N/owner-fixture`, the native executable.
    private var helperProcesses: String {
        memberFixtureProcessReport(root: control.installation.artifacts[0].deletingLastPathComponent().deletingLastPathComponent())
    }
    /// Opt-in cleanup for a test that owns a running session. A joined run
    /// does not prove release; the test must check the real receipt separately.
    func closeAfterJoiningSession(timeout: TimeInterval = 20) async {
        let joined = await control.endSessionBeforeClose(timeout: timeout)
        #expect(joined, "member session did not finish within \(timeout) s before close; control is \(control.status), frames sent: \(mock.snapshot().nativePairs.map(\.type))")
        await close()
    }
    func close() async { if let client { await client.shutdown() }; await mock.shutdown() }
}

/// A one-way flag set from a callback queue and read from a test.
final class MemberFixtureFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

func memberFixtureWaitUntil(_ condition: () -> Bool) async throws {
    let end = ContinuousClock.now.advanced(by: .seconds(8))
    while !condition() && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
    #expect(condition())
}

/// For a failure message only: for each rank directory under `root`, whether
/// its native child wrote `native-started` and when, and each process that
/// runs that rank's helper (the owner and its child, by executable path, plus
/// the marker's pid) as the kernel reports it. It only reads.
func memberFixtureProcessReport(root: URL) -> String {
    let now = Date().timeIntervalSince1970
    let ago = { (unixSeconds: Double) in String(format: "%.1f s ago", now - unixSeconds) }
    let executables = ClusterMachineDeviceLock.runningIdentifiers().compactMap { pid in
        ClusterProcessTable.executablePath(of: pid).map { (pid: pid, path: $0) }
    }
    return (0..<2).map { rank -> String in
        let directory = root.appendingPathComponent("rank-\(rank)")
        let marker = directory.appendingPathComponent("native-started")
        let written = (try? FileManager.default.attributesOfItem(atPath: marker.path))?[.modificationDate] as? Date
        let markerText = written.map { "native-started written \(ago($0.timeIntervalSince1970))" } ?? "no native-started"
        let helper = directory.appendingPathComponent("owner-fixture").path
        let pids = executables.filter { $0.path == helper }.map { $0.pid }
        var processes = pids.sorted().map { memberFixtureProcessState($0, ago: ago) }
        if let raw = try? String(contentsOf: marker, encoding: .utf8),
           let child = Int32(raw.trimmingCharacters(in: .whitespacesAndNewlines)), !pids.contains(child) {
            processes.append("marker " + memberFixtureProcessState(child, ago: ago))
        }
        return "rank \(rank): \(markerText), helper processes: \(processes.isEmpty ? "none" : processes.joined(separator: "; "))"
    }.joined(separator: " | ")
}

/// One process: its BSD state (`SIDL`…`SZOMB`; a running or sleeping process
/// reports `SRUN`), its threads' run states (`TH_STATE_*`; "uninterruptible"
/// is `ps`'s `U`) and when it started.
private func memberFixtureProcessState(_ pid: Int32, ago: (Double) -> String) -> String {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    // A nonzero argument also finds a zombie (an exited child not yet reaped).
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 1, &info, size) == size else { return "pid \(pid) not found" }
    let processStates: [UInt32: String] = [1: "SIDL", 2: "SRUN", 3: "SSLEEP", 4: "SSTOP", 5: "SZOMB"]
    let threadStates: [Int32: String] = [1: "running", 2: "stopped", 3: "waiting", 4: "uninterruptible", 5: "halted"]
    var handles = [UInt64](repeating: 0, count: 256)
    let listed = handles.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTTHREADS, 0, $0.baseAddress, Int32($0.count)) }
    var threads: [String: Int] = [:]
    for handle in handles.prefix(Int(max(listed, 0)) / MemoryLayout<UInt64>.size) {
        var thread = proc_threadinfo()
        let threadSize = Int32(MemoryLayout<proc_threadinfo>.size)
        var state = "unreadable"
        if proc_pidinfo(pid, PROC_PIDTHREADINFO, handle, &thread, threadSize) == threadSize {
            state = threadStates[thread.pth_run_state] ?? "state \(thread.pth_run_state)"
        }
        threads[state, default: 0] += 1
    }
    let process = processStates[info.pbi_status] ?? "status \(info.pbi_status)"
    let threadText = threads.isEmpty ? "unreadable" : threads.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ")
    let started = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
    return "pid \(pid) (parent \(info.pbi_ppid)) \(process), threads: \(threadText), started \(ago(started))"
}
