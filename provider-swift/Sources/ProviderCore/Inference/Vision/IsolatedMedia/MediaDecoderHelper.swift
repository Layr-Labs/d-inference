// Copyright © 2026 Eigen Labs.
import DarkbloomMediaDecoderProtocol
import Darwin
import Foundation

/// One running `darkbloom-media-decoder`: the sandboxed process that decodes
/// HEIC, AVIF and H.264/HEVC/AV1 video with bundled software decoders, so the
/// provider never hands those to VideoToolbox's decoder service (T-063,
/// T-072). One helper serves one image or one video, and is killed with its
/// owner.
///
/// The helper reads requests on descriptor 3, one end of a socket pair; it has
/// no other descriptor but `/dev/null`, no environment, and no file, network,
/// process or service access once its sandbox is on.
final class MediaDecoderHelper: @unchecked Sendable {
    enum Failure: Error, Equatable {
        /// The helper executable is not where this build keeps it.
        case notInstalled
        /// The helper could not be started or verified.
        case launchFailed
        /// The helper exited, broke the protocol, or ran past its time or memory.
        case helperFailed
        /// The helper refused the media.
        case refused(MediaDecoderStatus)
    }

    let processIdentifier: pid_t
    private let channel: MediaDecoderChannel
    private let memoryBudget: UInt64
    private let lock = NSLock()
    private var exited = false
    /// Why the watchdog killed the helper, if it did, and the reaped wait status.
    private var killReason: String?
    private var waitStatus: Int32?

    /// A failed helper is logged with its reason and exit status only, never
    /// the media: a helper that cannot run (its sandbox check refused, say)
    /// fails every request, and its refusals reach the client as invalid media.
    private static let logger = ProviderLogger(
        subsystem: BuildEnvironment.current.serviceLogSubsystem, category: "media-decoder")

    /// Starts a helper. `memoryBudget` bounds its physical footprint; a helper
    /// over it is killed.
    static func start(memoryBudget: UInt64, launcher: MediaDecoderLauncher = .shared) throws -> MediaDecoderHelper {
        let (pid, descriptor) = try launcher.spawn()
        return MediaDecoderHelper(pid: pid, descriptor: descriptor, memoryBudget: memoryBudget)
    }

    private init(pid: pid_t, descriptor: Int32, memoryBudget: UInt64) {
        self.processIdentifier = pid
        self.channel = MediaDecoderChannel(descriptor: descriptor)
        self.memoryBudget = memoryBudget
    }

    deinit {
        terminate()
        close(channel.descriptor)
    }

    /// Sends one request and waits up to `timeout` for its reply, which may be
    /// at most `maxReplyBytes` long. Any failure leaves the helper killed.
    func exchange(_ request: MediaDecoderRequest, maxReplyBytes: Int, timeout: TimeInterval) throws
        -> MediaDecoderReply
    {
        let deadline = Date().addingTimeInterval(timeout)
        let watchdog = startWatchdog(until: deadline)
        defer { watchdog.cancel() }
        do {
            try setReceiveTimeout(timeout)
            try channel.send(MediaDecoderCoding.encode(request))
            let reply = try MediaDecoderCoding.decodeReply(channel.receive(maxLength: maxReplyBytes))
            if case .failure(let status) = reply {
                if status == .protocolViolation { terminate() }
                throw Failure.refused(status)
            }
            return reply
        } catch let failure as Failure {
            throw failure
        } catch {
            terminate()
            let (reason, status) = lock.withLock { (killReason ?? "it stopped answering", waitStatus) }
            Self.logger.warning(
                "media decoder helper failed: \(reason) (wait status \(status.map(String.init) ?? "unknown"))")
            throw Failure.helperFailed
        }
    }

    /// The helper's wait status once it has been reaped.
    var reapedWaitStatus: Int32? { lock.withLock { waitStatus } }

    /// Kills the helper (idempotent) and reaps it. The wait status is SIGKILL,
    /// or the helper's own exit if it had already stopped.
    func terminate() {
        lock.lock()
        defer { lock.unlock() }
        guard !exited else { return }
        exited = true
        waitStatus = MediaDecoderLauncher.killAndReap(processIdentifier)
    }

    private func setReceiveTimeout(_ timeout: TimeInterval) throws {
        var value = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - timeout.rounded(.down)) * 1_000_000))
        guard setsockopt(channel.descriptor, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
            == 0
        else { throw Failure.helperFailed }
    }

    /// Polls the helper's physical footprint every 20 ms while a request runs
    /// and kills it past the budget or the deadline; the pending read then fails.
    private func startWatchdog(until deadline: Date) -> DispatchSourceTimer {
        let pid = processIdentifier
        let budget = memoryBudget
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            let late = Date() > deadline
            guard late || (MediaDecoderHelper.footprint(of: pid) ?? 0) > budget else { return }
            // Cancelling also releases this handler and its hold on the timer.
            timer.cancel()
            guard let self else { return }
            lock.withLock { killReason = late ? "past its reply deadline" : "over its memory budget" }
            terminate()
        }
        timer.resume()
        return timer
    }

    static func footprint(of pid: pid_t) -> UInt64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? info.ri_phys_footprint : nil
    }
}

/// Finds, verifies and spawns the helper executable.
///
/// - The release ships it as `Darkbloom.app/Contents/Helpers/darkbloom-media-decoder`,
///   signed with the provider's Developer ID certificate under the identifier
///   `io.darkbloom.darkbloom-media-decoder` and launch-constrained to this
///   provider as its parent. A signed provider checks the file against that
///   requirement once, and every spawned child (suspended, before it runs)
///   against the verified image.
/// - A development build finds it beside `darkbloom`, and tests beside their
///   test bundle.
final class MediaDecoderLauncher: @unchecked Sendable {
    static let executableName = "darkbloom-media-decoder"
    static let shared = MediaDecoderLauncher()

    private let explicitExecutable: URL?
    private let lock = NSLock()
    private var verified: (executable: URL, check: (@Sendable (pid_t) throws -> Void)?)?

    /// `executable`: a specific helper (tests); nil finds the installed one.
    init(executable: URL? = nil) {
        self.explicitExecutable = executable
    }

    /// The helper's process and the provider's end of its socket.
    func spawn() throws -> (pid_t, Int32) {
        let (executable, check) = try verifiedExecutable()
        do {
            return try Self.spawn(executable, check: check)
        } catch MediaDecoderHelper.Failure.launchFailed where check != nil {
            // The file may have been replaced by an update since it was verified.
            lock.withLock { verified = nil }
            let (executable, check) = try verifiedExecutable()
            return try Self.spawn(executable, check: check)
        }
    }

    private func verifiedExecutable() throws -> (URL, (@Sendable (pid_t) throws -> Void)?) {
        try lock.withLock {
            if let verified { return (verified.executable, verified.check) }
            guard let executable = explicitExecutable ?? Self.installedExecutable() else {
                throw MediaDecoderHelper.Failure.notInstalled
            }
            let check: (@Sendable (pid_t) throws -> Void)?
            do {
                check = try DistributedInstalledHelperSignature.current.metadataVerifier(
                    .mediaDecoder, file: executable,
                    deadline: DispatchTime.now().uptimeNanoseconds + 30_000_000_000)
            } catch {
                throw MediaDecoderHelper.Failure.launchFailed
            }
            verified = (executable, check)
            return (executable, check)
        }
    }

    static func installedExecutable() -> URL? {
        var candidates: [URL] = []
        if let main = Bundle.main.executableURL?.resolvingSymlinksInPath().standardizedFileURL {
            let directory = main.deletingLastPathComponent()
            if let app = ClusterBundledHelpers.enclosingApp(ofMainExecutableDirectory: directory) {
                candidates.append(app.appendingPathComponent("Contents/Helpers/\(executableName)"))
            } else {
                candidates.append(directory.appendingPathComponent(executableName))
            }
        }
        #if DEBUG
        // Tests: the products directory that holds this code's test bundle.
        let bundle = Bundle(for: MediaDecoderLauncher.self).bundleURL
        let products = bundle.pathExtension == "xctest" ? bundle.deletingLastPathComponent() : bundle
        candidates.append(products.appendingPathComponent(executableName))
        #endif
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Each end's send and receive buffer: half the default `kern.ipc.maxsockbuf`.
    static let socketBufferBytes: Int32 = 4 << 20

    /// Spawns `executable` suspended with only the socket at descriptor 3,
    /// runs `check` on it, then lets it run.
    static func spawn(_ executable: URL, check: (@Sendable (pid_t) throws -> Void)?) throws -> (pid_t, Int32) {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw MediaDecoderHelper.Failure.launchFailed }
        let (provider, helper) = (pair[0], pair[1])
        var noSignal: Int32 = 1
        setsockopt(provider, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        // A 1080p frame is 8 MiB; the default 8 KiB buffers would pass it in
        // about a thousand handoffs between the two processes.
        var bufferBytes = socketBufferBytes
        for end in [provider, helper] {
            setsockopt(end, SOL_SOCKET, SO_SNDBUF, &bufferBytes, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(end, SOL_SOCKET, SO_RCVBUF, &bufferBytes, socklen_t(MemoryLayout<Int32>.size))
        }
        // Neither end may reach a process another thread spawns meanwhile; the
        // spawn's dup2 gives the helper its descriptor 3 without the flag.
        _ = fcntl(provider, F_SETFD, FD_CLOEXEC)
        _ = fcntl(helper, F_SETFD, FD_CLOEXEC)
        defer { close(helper) }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        var ok = posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) == 0
            && posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0) == 0
            && posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) == 0
            && posix_spawn_file_actions_adddup2(&actions, helper, MediaDecoderChannel.helperDescriptor) == 0
        var defaults = sigset_t()
        var mask = sigset_t()
        sigfillset(&defaults)
        sigemptyset(&mask)
        ok = ok && posix_spawnattr_setsigdefault(&attributes, &defaults) == 0
            && posix_spawnattr_setsigmask(&attributes, &mask) == 0
            && posix_spawnattr_setflags(
                &attributes,
                Int16(POSIX_SPAWN_START_SUSPENDED | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF
                    | POSIX_SPAWN_SETSIGMASK)) == 0
        guard ok else {
            close(provider)
            throw MediaDecoderHelper.Failure.launchFailed
        }
        var pid: pid_t = 0
        let path = executable.path
        // No arguments beyond its name and an empty environment: nothing the
        // provider's own environment holds reaches the helper.
        let spawned = path.withCString { cPath -> Int32 in
            var argv: [UnsafeMutablePointer<CChar>?] = [strdup(executableName), nil]
            var environment: [UnsafeMutablePointer<CChar>?] = [nil]
            defer { free(argv[0]) }
            return posix_spawn(&pid, cPath, &actions, &attributes, &argv, &environment)
        }
        guard spawned == 0 else {
            close(provider)
            throw MediaDecoderHelper.Failure.launchFailed
        }
        do {
            try check?(pid)
        } catch {
            _ = killAndReap(pid)
            close(provider)
            throw MediaDecoderHelper.Failure.launchFailed
        }
        Darwin.kill(pid, SIGCONT)
        return (pid, provider)
    }

    /// Kills a spawned helper and reaps it; its wait status.
    static func killAndReap(_ pid: pid_t) -> Int32 {
        var status: Int32 = 0
        // A helper that already stopped keeps its own status, not this SIGKILL.
        if waitpid(pid, &status, WNOHANG) == pid { return status }
        Darwin.kill(pid, SIGKILL)
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        return status
    }
}

extension DistributedInstalledHelper {
    /// `scripts/sign-media-decoder.sh` signs the helper under this identifier.
    static let mediaDecoder = Self(identifier: "io.darkbloom.darkbloom-media-decoder")
}
