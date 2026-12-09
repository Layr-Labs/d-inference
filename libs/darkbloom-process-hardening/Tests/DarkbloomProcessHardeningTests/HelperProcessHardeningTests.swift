import Darwin
import Testing
@testable import DarkbloomProcessHardening

struct HelperProcessHardeningTests {
    typealias Hardening = HelperProcessHardening

    @Test func collectsEnvironmentNamesBeforeUnsettingThem() throws {
        let dangerous = [
            "LD_PRELOAD", "NSZombieEnabled", "OBJC_DEBUG_POOL_ALLOCATION", "CFNETWORK_DIAGNOSTICS",
            "SSLKEYLOGFILE", "XBS_IS_CHROOTED", "MALLOC_PERMIT_INSANE_REQUESTS",
            "DYLD_INSERT_LIBRARIES", "METAL_DEVICE_WRAPPER_TYPE", "MTL_DEBUG_LAYER", "MallocStackLogging",
        ]
        let preserved = ["PATH", "LD_PRELOAD_SUFFIX", "METAL", "lowercase_Malloc", "HOME"]
        let allocated = (dangerous + preserved).map { strdup("\($0)=value=with=equals") }
        defer { allocated.forEach { free($0) } }
        var entries = allocated + [nil]

        try entries.withUnsafeMutableBufferPointer { entries in
            let base = try #require(entries.baseAddress)
            var removed: [String] = []
            var syscalls = Hardening.Syscalls()
            syscalls.environment = { base }
            syscalls.unsetEnvironment = { name in
                if let name { removed.append(String(cString: name)) }
                base.pointee = nil  // Invalidate the environment scan on the first mutation.
                return 0
            }
            let reported = try Hardening.scrubDangerousEnvironment(syscalls: syscalls)
            #expect(reported == dangerous)
            #expect(removed == dangerous)
        }
    }

    @Test func unsetsInvalidUTF8NamesByTheirOriginalBytes() throws {
        var entry: [CChar] = Array("DYLD_".utf8CString.dropLast()) + [-1, 61, 0]
        try entry.withUnsafeMutableBufferPointer { entry in
            var entries = [entry.baseAddress, nil]
            try entries.withUnsafeMutableBufferPointer { entries in
                let base = entries.baseAddress
                var syscalls = Hardening.Syscalls()
                syscalls.environment = { base }
                syscalls.unsetEnvironment = { name in
                    #expect(name?[5] == -1)
                    #expect(name?[6] == 0)
                    return 0
                }
                let reported = try Hardening.scrubDangerousEnvironment(syscalls: syscalls)
                #expect(reported == ["DYLD_\u{FFFD}"])
            }
        }
    }

    @Test func refusesStartupWhenUnsettingFails() throws {
        let entry = try #require(strdup("LD_PRELOAD=value"))
        defer { free(entry) }
        var entries = [Optional(entry), nil]
        entries.withUnsafeMutableBufferPointer { entries in
            let base = entries.baseAddress
            var syscalls = Hardening.Syscalls()
            syscalls.environment = { base }
            syscalls.unsetEnvironment = { _ in
                errno = EINVAL
                return -1
            }
            syscalls.setLimit = { _, _ in
                Issue.record("changed the core limit after environment scrubbing failed")
                return 0
            }
            #expect(throws: Hardening.Failure.syscall("unsetenv", EINVAL)) {
                try Hardening.apply(denyAttach: false, syscalls: syscalls) {
                    Issue.record("installed signals after environment scrubbing failed")
                }
            }
        }
    }

    @Test(arguments: [false, true])
    func appliesHardeningInOrder(denyAttach: Bool) throws {
        let entry = try #require(strdup("LD_PRELOAD=value"))
        defer { free(entry) }
        var entries = [Optional(entry), nil]
        try entries.withUnsafeMutableBufferPointer { entries in
            let base = entries.baseAddress
            var operations: [String] = []
            var syscalls = Hardening.Syscalls()
            syscalls.environment = { base }
            syscalls.unsetEnvironment = { _ in
                operations.append("unset")
                return 0
            }
            syscalls.setLimit = { resource, limit in
                #expect(resource == RLIMIT_CORE)
                #expect(limit?.pointee.rlim_cur == 0)
                #expect(limit?.pointee.rlim_max == 0)
                operations.append("set limit")
                return 0
            }
            syscalls.getLimit = { resource, limit in
                #expect(resource == RLIMIT_CORE)
                limit?.pointee = rlimit(rlim_cur: 0, rlim_max: 0)
                operations.append("read limit")
                return 0
            }
            syscalls.trace = { request, pid, address, data in
                #expect(request == 31)
                #expect(pid == 0 && address == nil && data == 0)
                operations.append("deny debugger")
                return 0
            }
            try Hardening.apply(denyAttach: denyAttach, syscalls: syscalls) {
                operations.append("install signals")
            }
            let expected = ["unset", "set limit", "read limit", "install signals"]
            #expect(operations == (denyAttach ? expected + ["deny debugger"] : expected))
        }
    }

    @Test func refusesStartupWhenSettingCoreLimitFails() {
        var syscalls = Hardening.Syscalls()
        syscalls.setLimit = { _, _ in
            errno = EPERM
            return -1
        }
        syscalls.getLimit = { _, _ in
            Issue.record("read the core limit after setting it failed")
            return 0
        }
        #expect(throws: Hardening.Failure.syscall("setrlimit(RLIMIT_CORE)", EPERM)) {
            try Hardening.disableCoreDumpsAndVerify(syscalls: syscalls)
        }
    }

    @Test func refusesStartupWhenReadingCoreLimitFails() {
        var syscalls = Hardening.Syscalls()
        syscalls.setLimit = { _, _ in 0 }
        syscalls.getLimit = { _, _ in
            errno = EINVAL
            return -1
        }
        #expect(throws: Hardening.Failure.syscall("getrlimit(RLIMIT_CORE)", EINVAL)) {
            try Hardening.disableCoreDumpsAndVerify(syscalls: syscalls)
        }
    }

    @Test(arguments: [false, true])
    func refusesStartupIfEitherCoreLimitRemainsNonzero(softLimit: Bool) {
        var syscalls = Hardening.Syscalls()
        syscalls.setLimit = { _, _ in 0 }
        syscalls.getLimit = { _, limit in
            limit?.pointee = rlimit(rlim_cur: softLimit ? 1 : 0, rlim_max: softLimit ? 0 : 1)
            return 0
        }
        #expect(throws: Hardening.Failure.coreDumpsEnabled) {
            try Hardening.disableCoreDumpsAndVerify(syscalls: syscalls)
        }
    }

    private static let fatalSignals = [SIGABRT, SIGILL, SIGQUIT, SIGSYS, SIGTRAP, SIGSEGV, SIGBUS, SIGFPE, SIGXCPU, SIGXFSZ]
    private static let stackSize = max(64 * 1024, Int(SIGSTKSZ))

    @Test func installsEveryFatalHandlerWithTheAlternateStackAndFullMask() throws {
        let memory = try #require(UnsafeMutableRawPointer(bitPattern: 0x10000))
        var syscalls = Hardening.Syscalls()
        var installed: [Int32] = []
        var registered = false
        syscalls.map = { address, size, protection, flags, fd, offset in
            #expect(address == nil && size == Self.stackSize)
            #expect(protection == PROT_READ | PROT_WRITE)
            #expect(flags == MAP_PRIVATE | MAP_ANON)
            #expect(fd == -1 && offset == 0)
            return memory
        }
        syscalls.setSignalStack = { stack, previous in
            #expect(stack?.pointee.ss_sp == memory)
            #expect(stack?.pointee.ss_size == Self.stackSize)
            #expect(stack?.pointee.ss_flags == 0 && previous == nil)
            registered = true
            return 0
        }
        syscalls.setSignalAction = { signal, action, previous in
            #expect(registered)
            #expect(action?.pointee.__sigaction_u.__sa_handler != nil && previous == nil)
            #expect(action?.pointee.sa_flags == SA_ONSTACK | SA_RESETHAND)
            var fullMask = sigset_t()
            sigfillset(&fullMask)
            #expect(action?.pointee.sa_mask == fullMask)
            installed.append(signal)
            return 0
        }
        try Hardening.registerFatalCrashSignalHandlers(syscalls: syscalls)
        #expect(installed == Self.fatalSignals)
    }

    @Test func refusesStartupWhenBuildingSignalMaskFails() {
        var syscalls = Hardening.Syscalls()
        syscalls.fillSignalMask = { _ in
            errno = EINVAL
            return -1
        }
        syscalls.map = { _, _, _, _, _, _ in
            Issue.record("mapped a stack after building the signal mask failed")
            return MAP_FAILED
        }
        #expect(throws: Hardening.Failure.syscall("sigfillset", EINVAL)) {
            try Hardening.registerFatalCrashSignalHandlers(syscalls: syscalls)
        }
    }

    @Test func refusesStartupWhenMappingSignalStackFails() {
        var syscalls = Hardening.Syscalls()
        syscalls.map = { _, _, _, _, _, _ in
            errno = ENOMEM
            return MAP_FAILED
        }
        syscalls.setSignalStack = { _, _ in
            Issue.record("registered an unmapped stack")
            return 0
        }
        #expect(throws: Hardening.Failure.syscall("mmap", ENOMEM)) {
            try Hardening.registerFatalCrashSignalHandlers(syscalls: syscalls)
        }
    }

    @Test func releasesUnregisteredStackAndRefusesStartupWhenSigaltstackFails() throws {
        let memory = try #require(UnsafeMutableRawPointer(bitPattern: 0x10000))
        var syscalls = Hardening.Syscalls()
        var unmapped = false
        syscalls.map = { _, _, _, _, _, _ in memory }
        syscalls.setSignalStack = { _, _ in
            errno = ENOMEM
            return -1
        }
        syscalls.unmap = { address, size in
            #expect(address == memory && size == Self.stackSize)
            unmapped = true
            return 0
        }
        syscalls.setSignalAction = { _, _, _ in
            Issue.record("installed a signal handler after sigaltstack failed")
            return 0
        }
        #expect(throws: Hardening.Failure.syscall("sigaltstack", ENOMEM)) {
            try Hardening.registerFatalCrashSignalHandlers(syscalls: syscalls)
        }
        #expect(unmapped)
    }

    @Test(arguments: fatalSignals)
    func refusesStartupWhenAnySigactionFails(failedSignal: Int32) throws {
        let memory = try #require(UnsafeMutableRawPointer(bitPattern: 0x10000))
        var syscalls = Hardening.Syscalls()
        var attempted: [Int32] = []
        syscalls.map = { _, _, _, _, _, _ in memory }
        syscalls.setSignalStack = { _, _ in 0 }
        syscalls.unmap = { _, _ in
            Issue.record("unmapped a registered signal stack")
            return 0
        }
        syscalls.setSignalAction = { signal, _, _ in
            attempted.append(signal)
            guard signal == failedSignal else { return 0 }
            errno = EINVAL
            return -1
        }
        #expect(throws: Hardening.Failure.syscall("sigaction(\(failedSignal))", EINVAL)) {
            try Hardening.registerFatalCrashSignalHandlers(syscalls: syscalls)
        }
        let failedIndex = try #require(Self.fatalSignals.firstIndex(of: failedSignal))
        #expect(attempted == Array(Self.fatalSignals[...failedIndex]))
    }

    @Test func refusesStartupWhenDenyingDebuggerAttachmentFails() {
        var syscalls = Hardening.Syscalls()
        syscalls.trace = { _, _, _, _ in
            errno = EPERM
            return -1
        }
        #expect(throws: Hardening.Failure.syscall("ptrace(PT_DENY_ATTACH)", EPERM)) {
            try Hardening.denyDebuggerAttachment(syscalls: syscalls)
        }
    }
}
