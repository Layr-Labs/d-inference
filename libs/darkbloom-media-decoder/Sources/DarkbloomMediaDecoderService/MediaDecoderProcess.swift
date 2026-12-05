// Copyright © 2026 Eigen Labs.
import CMediaDecoderSandbox
import DarkbloomMediaCodecs
import DarkbloomMediaDecoderProtocol
import Foundation

#if canImport(Darwin)
import Darwin
#endif

/// The helper process after its startup hardening: confines itself, then
/// serves the provider on the socket it inherited.
public enum MediaDecoderProcess {
    /// Exit codes; fixed so the provider can tell setup failures from decode ones.
    public enum ExitCode: Int32 {
        case served = 0
        case channelFailed = 1
        case noChannel = 64
        case sandboxRefused = 70
    }

    public static func run() -> Never {
        // A write to a socket the provider closed fails instead of killing the helper.
        signal(SIGPIPE, SIG_IGN)
        var info = stat()
        guard fstat(MediaDecoderChannel.helperDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else {
            exit(ExitCode.noChannel.rawValue)
        }
        // Library setup that reads system state (dav1d's CPU features) runs
        // before the sandbox takes that away.
        dmd_prepare()
        guard confine()?.isConfined == true else { exit(ExitCode.sandboxRefused.rawValue) }
        do {
            try MediaDecoderService().serve(MediaDecoderChannel(descriptor: MediaDecoderChannel.helperDescriptor))
            exit(ExitCode.served.rawValue)
        } catch {
            exit(ExitCode.channelFailed.rawValue)
        }
    }

    /// Enters the pure-computation sandbox and returns the policy it then
    /// reports; nil when the sandbox could not be entered. Irreversible: the
    /// process stays confined.
    public static func confine() -> SandboxStatus? {
        dmd_enter_pure_computation_sandbox() == 0 ? sandboxStatus() : nil
    }

    /// This process's sandbox policy, from `sandbox_check` queries alone.
    /// `sandbox_check` answers "denied" for a path that does not exist, even
    /// unsandboxed, so each path query names one every Mac has: a sealed
    /// system file that anyone may read, and the world-writable temporary
    /// directory.
    public static func sandboxStatus() -> SandboxStatus {
        func denied(_ operation: String, _ filter: Int32 = 0, _ name: String? = nil) -> Bool {
            dmd_sandbox_check_self(operation, filter, name) == 1
        }
        return SandboxStatus(
            sandboxed: dmd_sandbox_check_self(nil, 0, nil) == 1,
            fileReadDenied: denied("file-read-data", 1, "/System/Library/CoreServices/SystemVersion.plist"),
            fileWriteDenied: denied("file-write-create", 1, "/private/tmp"),
            networkDenied: denied("network-outbound"),
            // `process-exec*` is the operation's name; plain `process-exec` is unknown.
            processExecDenied: denied("process-exec*", 1, "/bin/sh"),
            decoderServiceDenied: denied("mach-lookup", 2, "com.apple.coremedia.videodecoder"))
    }
}
