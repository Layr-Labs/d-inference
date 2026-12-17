import Darwin
import Foundation

/// Network serving relies on libxpc checking that launchd itself answered every
/// Mach and XPC service lookup this process makes. On each lookup reply libxpc
/// reads the kernel's audit trailer: the sender must be pid 1 running as root,
/// and the reply must carry launchd's record of this process's own pid and pid
/// version. So a bootstrap port that another program serves fails every lookup
/// instead of answering it, and the program cannot relay lookups to launchd for
/// this process. (libxpc on macOS 27.0; undocumented, read from its code.)
///
/// libxpc skips that check in libsystem_kernel's build-chroot mode, selected
/// once at process start and recorded in its exported `_os_xbs_chrooted`:
/// lookups are then plain messages whose replies nobody authenticates. The mode
/// exists for Apple's build environment and Darkbloom never selects it; only
/// this process can change the flag after it starts. A release build refuses to
/// serve the network in that mode (`Start.requireServiceLaunch`).
///
/// Nothing here asks a Mach or XPC service: the verdict comes from this
/// process's own memory, its environment and whether one file exists.
public enum BootstrapLookupCheck {
    public enum Verdict: Equatable, Sendable {
        case serve
        /// libxpc does not check who answers this process's service lookups.
        case refuseUncheckedLookups
    }

    /// What libsystem_kernel reads at process start to select the mode: this
    /// variable set to exactly "1" in the starting environment, or this file.
    public static let environmentKey = "XBS_IS_CHROOTED"
    public static let markerPath = "/AppleInternal/XBS/.isChrooted"

    /// `uncheckedFlag` is libsystem_kernel's own record, nil where it exports
    /// none; then the inputs it reads at start decide.
    public static func verdict(uncheckedFlag: Bool?, environmentValue: String?, markerExists: Bool) -> Verdict {
        let unchecked = uncheckedFlag ?? (environmentValue == "1" || markerExists)
        return unchecked ? .refuseUncheckedLookups : .serve
    }

    /// This process's verdict.
    public static func live(environment: [String: String] = ProcessInfo.processInfo.environment) -> Verdict {
        verdict(uncheckedFlag: uncheckedFlag(), environmentValue: environment[environmentKey],
                markerExists: FileManager.default.fileExists(atPath: markerPath))
    }

    /// libsystem_kernel's `_os_xbs_chrooted` (a C `bool`), read from this
    /// process's own memory.
    static func uncheckedFlag() -> Bool? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */, "_os_xbs_chrooted")
        else { return nil }
        return symbol.load(as: UInt8.self) != 0
    }
}
