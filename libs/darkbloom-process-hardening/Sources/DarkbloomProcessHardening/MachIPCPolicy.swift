import Darwin

/// The Mach IPC policy the kernel gave this task when it started
/// (`TASK_IPC_SPACE_POLICY_INFO`). A signature that carries
/// `com.apple.security.hardened-process`,
/// `com.apple.security.hardened-process.enhanced-security-version-string` and
/// `com.apple.security.hardened-process.platform-restrictions-string` "2" makes
/// the kernel set the task's platform-restrictions version to 2, which it reports
/// as the enhanced policy at level V2 (0x300 in the version field; with the
/// default and enhanced bits, 0x303). The hardened runtime alone gives V0 (0x103).
/// The level is an enumerated field (`IPC_SPACE_POLICY_ENHANCED_V0` = 0x100 …
/// `V3` = 0x400, mask 0x700, `osfmk/ipc/ipc_types.h`), not one bit per level;
/// the kernel compares it as a number (`ipc_should_apply_policy`,
/// `osfmk/ipc/ipc_policy.c`). Observed on macOS 27.0 with ad hoc copies: the
/// string keys and the deprecated integer key both gave 0x303, and level "3"
/// gave 0x403.
///
/// From V1, while SIP is on (`CSR_ALLOW_UNRESTRICTED_FS` not allowed), the
/// kernel refuses any exception handler for the task that would be sent its task
/// control port, including one a launcher gives it at spawn
/// (`exception_is_identity_protected`, `osfmk/kern/ipc_tt.c`). It does not apply
/// to a simulated, translated (Rosetta) or opted-out task. Kernels before macOS
/// 26.4 do not read the string keys, and kernels before macOS 26 report no
/// policy at all. The policy is fixed when the task starts and cannot change after.
public enum MachIPCPolicy {
    /// `TASK_IPC_SPACE_POLICY_INFO` (`osfmk/mach/task_info.h`).
    static let flavor = task_flavor_t(33)
    /// `ipc_space_policy_t` (`osfmk/ipc/ipc_types.h`).
    static let enhanced: UInt32 = 0x0002
    static let platform: UInt32 = 0x0004
    /// Simulated, translated (Rosetta) or opted out: the kernel relaxes the policy.
    static let relaxed: UInt32 = 0x0020 | 0x0040 | 0x0080
    /// The enhanced level: V0 = 0x100, V1 = 0x200, V2 = 0x300, V3 = 0x400.
    static let versionMask: UInt32 = 0x0700
    static let versionShift: UInt32 = 8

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

    /// The enhanced policy's level (0 for V0, which only the hardened runtime
    /// gives and which has no task-port rule; 1, 2, 3 for V1, V2, V3), whether
    /// or not the kernel relaxes it; nil when the policy is not enhanced or not
    /// reported.
    public static func enhancedVersion(_ policy: UInt32?) -> Int? {
        guard let policy, policy & enhanced != 0 else { return nil }
        let field = (policy & versionMask) >> versionShift
        guard field != 0 else { return nil }
        return Int(field) - 1
    }

    /// True when the kernel relaxes this policy (simulated, translated or opted out).
    public static func isRelaxed(_ policy: UInt32?) -> Bool {
        guard let policy else { return false }
        return policy & relaxed != 0
    }

    /// True when `policy` is the enhanced policy at V1 or later (or a platform
    /// binary's), not relaxed: the kernel refuses exception handlers that would
    /// be sent the task port, while SIP is on.
    public static func isPlatformRestricted(_ policy: UInt32?) -> Bool {
        guard let policy, !isRelaxed(policy), policy & enhanced != 0 else { return false }
        if policy & platform != 0 { return true }
        return (enhancedVersion(policy) ?? 0) >= 1
    }
}
