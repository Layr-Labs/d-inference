import Darwin

/// The Mach IPC policy the kernel gave this task when it started
/// (`TASK_IPC_SPACE_POLICY_INFO`). A signature that carries
/// `com.apple.security.hardened-process`,
/// `com.apple.security.hardened-process.enhanced-security-version-string` and
/// `com.apple.security.hardened-process.platform-restrictions-string` "2" puts
/// the task under the enhanced policy (Apple's platform restrictions). An
/// ad-hoc signed test copy got version 1 on macOS 27, with these keys and with
/// the older integer `platform-restrictions` key alike (CI, 2026-12-02).
/// From version 1, while SIP is on, the kernel refuses any exception handler for
/// the task that would be sent its task control port, including one a launcher
/// gives it at spawn (`exception_is_identity_protected`, `osfmk/kern/ipc_tt.c`).
/// Version 2 adds stricter reply-port and message-descriptor rules. The policy is
/// fixed when the task starts and cannot change after.
public enum MachIPCPolicy {
    /// `TASK_IPC_SPACE_POLICY_INFO` (`osfmk/mach/task_info.h`).
    static let flavor = task_flavor_t(33)
    /// `ipc_space_policy_t` bits (`osfmk/ipc/ipc_types.h`).
    static let enhanced: UInt32 = 0x0002
    static let enhancedVersion1: UInt32 = 0x0200
    static let enhancedVersion2: UInt32 = 0x0400
    /// Simulated, translated (Rosetta) or opted out: the kernel relaxes the policy.
    static let relaxed: UInt32 = 0x0020 | 0x0040 | 0x0080

    /// The policy bits, or nil when the kernel does not report them (before macOS 26).
    public static func current() -> UInt32? {
        var policy: UInt32 = 0
        var count = mach_msg_type_number_t(1)
        let result = withUnsafeMutablePointer(to: &policy) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, flavor, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, policy != 0 else { return nil }
        return policy
    }

    /// The enhanced policy's version (0 for none or version 0, which only the
    /// hardened runtime gives and which has no task-port rule), or 0 when relaxed.
    public static func enhancedVersion(_ policy: UInt32?) -> Int {
        guard let policy, policy & enhanced != 0, policy & relaxed == 0 else { return 0 }
        if policy & enhancedVersion2 != 0 { return 2 }
        if policy & enhancedVersion1 != 0 { return 1 }
        return 0
    }

    /// True when `policy` is the enhanced policy at version 1 or later, not
    /// relaxed: the kernel refuses exception handlers that would be sent the
    /// task port.
    public static func isPlatformRestricted(_ policy: UInt32?) -> Bool {
        enhancedVersion(policy) >= 1
    }
}
