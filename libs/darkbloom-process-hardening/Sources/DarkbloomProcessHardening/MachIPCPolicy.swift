import Darwin

/// The Mach IPC policy the kernel gave this task when it started
/// (`TASK_IPC_SPACE_POLICY_INFO`). A signature that carries
/// `com.apple.security.hardened-process`,
/// `com.apple.security.hardened-process.enhanced-security-version-string` and
/// `com.apple.security.hardened-process.platform-restrictions-string` "2" puts
/// the task under the enhanced policy, version 2 (Apple's platform
/// restrictions). The older integer `platform-restrictions` key alone gets
/// version 1 on macOS 27.
/// While SIP is on, that policy refuses any exception handler for the task that
/// would be sent its task control port, including one a launcher gives it at
/// spawn, and makes misuse of Mach messages fatal. The policy is fixed when the
/// task starts and cannot change after.
public enum MachIPCPolicy {
    /// `TASK_IPC_SPACE_POLICY_INFO` (`osfmk/mach/task_info.h`).
    static let flavor = task_flavor_t(33)
    /// `ipc_space_policy_t` bits (`osfmk/ipc/ipc_types.h`).
    static let enhanced: UInt32 = 0x0002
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

    /// True when `policy` is the enhanced policy at version 2 or later, not relaxed.
    public static func isPlatformRestricted(_ policy: UInt32?) -> Bool {
        guard let policy else { return false }
        let required = enhanced | enhancedVersion2
        return policy & required == required && policy & relaxed == 0
    }
}
