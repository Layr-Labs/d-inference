import Darwin
import MachO

/// What the kernel reports about this process that decides whether another
/// process could already read or steer it: whether it is traced or translated,
/// its code-signing status, its address-space layout, and whether another
/// process has obtained its task port with `task_for_pid`, created a thread in
/// it, or set one of its threads' state (`TASK_EXTMOD_INFO`). Every fact comes
/// from a system call about this process; nothing asks a Mach service.
///
/// A process that serves other people's prompts refuses when `problems` is not
/// empty. The external-modification count cannot see a process that reads
/// memory through a port it already holds, nor ports handed out with an
/// exception; it is a tripwire, not proof of absence.
public enum ProcessIntegrity {
    public enum Problem: String, Sendable, Equatable, CaseIterable {
        /// Traced by a debugger (`P_TRACED`), or unreadable.
        case traced
        /// Running under Rosetta, which drops the platform-restrictions policy.
        case translated
        /// The kernel does not hold this process to a valid hardened-runtime
        /// signature: not `CS_VALID` with `CS_RUNTIME`, or unreadable.
        case notHardened = "not_hardened"
        /// `CS_GET_TASK_ALLOW` or `CS_DEBUGGED`: debuggable, or once debugged.
        case debuggable
        /// The main executable was not slid (ASLR off), as a launcher can ask.
        case noASLR = "no_aslr"
        /// Another process got this task's port with `task_for_pid`, created a
        /// thread in it or set a thread's state; or the count is unreadable.
        case externallyModified = "externally_modified"

        /// One clause for a sentence: "this process is <phrase>".
        public var phrase: String {
            switch self {
            case .traced: "traced by a debugger (or the kernel did not say)"
            case .translated: "running under Rosetta translation (or the kernel did not say)"
            case .notHardened: "not held to a valid hardened-runtime signature"
            case .debuggable: "debuggable, or has been debugged"
            case .noASLR: "loaded without address-space randomisation"
            case .externallyModified:
                "modified by another process (task port taken, thread created or thread state set), "
                    + "or the kernel did not say"
            }
        }
    }

    public struct Reading: Equatable, Sendable {
        /// AMFI's Developer Mode (`security.mac.amfi.developer_mode_status`); nil
        /// when unreadable. Reported only.
        public var developerMode: Bool?
        public var traced: Bool?
        public var translated: Bool?
        /// `csops(CS_OPS_STATUS)`.
        public var codeSigningStatus: UInt32?
        /// The main executable's slide.
        public var slide: Int?
        /// `task_for_pid_count + thread_creation_count + thread_set_state_count`
        /// of `TASK_EXTMOD_INFO`: what other processes did to this one.
        public var externalModifications: Int64?

        public init(developerMode: Bool? = nil, traced: Bool? = nil, translated: Bool? = nil,
                    codeSigningStatus: UInt32? = nil, slide: Int? = nil, externalModifications: Int64? = nil) {
            self.developerMode = developerMode
            self.traced = traced
            self.translated = translated
            self.codeSigningStatus = codeSigningStatus
            self.slide = slide
            self.externalModifications = externalModifications
        }

        static let valid: UInt32 = 0x0000_0001 // CS_VALID
        static let getTaskAllow: UInt32 = 0x0000_0004 // CS_GET_TASK_ALLOW
        static let runtime: UInt32 = 0x0001_0000 // CS_RUNTIME
        static let debugged: UInt32 = 0x1000_0000 // CS_DEBUGGED

        /// Everything wrong for a process that serves other people's prompts;
        /// an unreadable fact counts as wrong.
        public var problems: [Problem] {
            var result: [Problem] = []
            if traced != false { result.append(.traced) }
            if translated != false { result.append(.translated) }
            if let status = codeSigningStatus {
                if status & Self.valid == 0 || status & Self.runtime == 0 { result.append(.notHardened) }
                if status & (Self.getTaskAllow | Self.debugged) != 0 { result.append(.debuggable) }
            } else {
                result.append(.notHardened)
            }
            if slide == nil || slide == 0 { result.append(.noASLR) }
            if externalModifications != 0 { result.append(.externallyModified) }
            return result
        }
    }

    /// This process now.
    public static func current() -> Reading {
        Reading(developerMode: sysctlFlag("security.mac.amfi.developer_mode_status"),
                traced: traced(),
                translated: sysctlFlag("sysctl.proc_translated"),
                codeSigningStatus: codeSigningStatus(),
                slide: _dyld_get_image_vmaddr_slide(0),
                externalModifications: externalModifications())
    }

    /// `TASK_EXTMOD_INFO` for this task: how many times other processes took
    /// its task port with `task_for_pid`, created a thread in it, or set a
    /// thread's state. The kernel counts only other processes. nil when
    /// unreadable.
    public static func externalModifications() -> Int64? {
        var info = task_extmod_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_extmod_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_EXTMOD_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let statistics = info.extmod_statistics
        return statistics.task_for_pid_count + statistics.thread_creation_count + statistics.thread_set_state_count
    }

    private static func sysctlFlag(_ name: String) -> Bool? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return value != 0
    }

    /// Whether a debugger traces this process (`P_TRACED`); nil when unreadable.
    public static func traced() -> Bool? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_proc.p_flag & P_TRACED != 0
    }

    private typealias CodeSigningOperation = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer?, Int) -> Int32

    private static var csops: CodeSigningOperation? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */, "csops")
            .map { unsafeBitCast($0, to: CodeSigningOperation.self) }
    }

    private static func codeSigningStatus() -> UInt32? {
        guard let csops else { return nil }
        var status: UInt32 = 0
        guard csops(getpid(), 0 /* CS_OPS_STATUS */, &status, MemoryLayout<UInt32>.size) == 0 else { return nil }
        return status
    }

    /// The team identifier of the code signature the kernel holds this
    /// process to (`csops(CS_OPS_TEAMID)`); nil for an ad hoc or linker
    /// signature, or when unreadable.
    public static func teamIdentifier() -> String? {
        guard let csops else { return nil }
        // An 8-byte blob header, then the NUL-terminated identifier.
        var buffer = [UInt8](repeating: 0, count: 1032)
        guard csops(getpid(), 14 /* CS_OPS_TEAMID */, &buffer, buffer.count) == 0,
              let end = buffer[8...].firstIndex(of: 0), end > 8 else { return nil }
        return String(decoding: buffer[8 ..< end], as: UTF8.self)
    }
}
