import DarkbloomProcessHardening
import Darwin

let forbidden = [
    "METAL_CAPTURE_ENABLED", "MTL_DEBUG_LAYER", "DYLD_LIBRARY_PATH", "MallocStackLogging", "MALLOC_DEBUG",
    "CFNETWORK_DIAGNOSTICS", "SSLKEYLOGFILE", "XBS_IS_CHROOTED",
]

func require(_ condition: Bool, _ message: StaticString) {
    guard condition else {
        _ = write(STDERR_FILENO, message.utf8Start, message.utf8CodeUnitCount)
        _exit(2)
    }
}

func installExceptionHandlers() {
    var port = mach_port_t(MACH_PORT_NULL)
    require(mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &port) == KERN_SUCCESS,
            "could not allocate exception port\n")
    require(mach_port_insert_right(mach_task_self_, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS,
            "could not create exception port send right\n")
    let thread = mach_thread_self()
    defer { mach_port_deallocate(mach_task_self_, thread) }
    let mask = exception_mask_t(EXC_MASK_BAD_ACCESS)
    let behavior = exception_behavior_t(EXCEPTION_DEFAULT)
    let flavor = thread_state_flavor_t(THREAD_STATE_NONE)
    require(task_set_exception_ports(mach_task_self_, mask, port, behavior, flavor) == KERN_SUCCESS,
            "could not set task exception port\n")
    require(thread_set_exception_ports(thread, mask, port, behavior, flavor) == KERN_SUCCESS,
            "could not set thread exception port\n")
    require(InheritedExceptionPorts.current()?.exposesProcess == true, "exception ports were not exposing\n")
}

let probeMode = CommandLine.arguments.dropFirst().first ?? ""
switch probeMode {
case ProcessStartupHardening.reportArgument:
    // Mirrors darkbloom/main.swift startup order: reportIfRequested runs before
    // PreDyldTrampoline.reexecIfNeeded so startup self-reporting reflects the
    // initial launch even when a test runner sets DYLD_* variables.
    let outcome = ProcessStartupHardening.applyAtLaunch()
    ProcessStartupHardening.reportIfRequested()
    PreDyldTrampoline.reexecIfNeeded(inheritedExposingHandler: outcome.inherited?.exposesProcess == true)
case "main-order-reexec":
    let outcome = ProcessStartupHardening.applyAtLaunch()
    ProcessStartupHardening.reportIfRequested()
    PreDyldTrampoline.reexecIfNeeded(inheritedExposingHandler: outcome.inherited?.exposesProcess == true)
    require(getenv("DYLD_FRAMEWORK_PATH") == nil && getenv("METAL_CAPTURE_ENABLED") == nil,
            "forbidden environment survived main-order re-exec\n")
    require(getenv(PreDyldTrampoline.sentinelKey) == nil, "loop guard was not cleared\n")
    require(outcome.isClean, "startup hardening was not clean after re-exec\n")
case "reexec":
    // Set the variables after dyld starts this probe so platform restrictions
    // on inherited DYLD_* do not weaken the test.
    let started = "DARKBLOOM_TEST_PROBE_INITIALIZED"
    let distinctName = "DAR\u{212A}BLOOM_PRE_DYLD_EXPOSING_HANDLER"
    let rawName = "DARKBLOOM_TEST_PROBE_RAW_VALUE"
    let rawValue: [CChar] = [-1, 61, -2, 0]
    if getenv(started) == nil {
        setenv(started, String(getpid()), 1)
        setenv("XPC_SERVICE_NAME", "isolated.probe", 1)
        setenv(distinctName, "allowed", 1)
        let rawSet = rawValue.withUnsafeBufferPointer { setenv(rawName, $0.baseAddress!, 1) }
        require(rawSet == 0, "could not set non-UTF-8 environment entry\n")
        var limit = rlimit()
        require(getrlimit(RLIMIT_CORE, &limit) == 0, "could not read initial core limits\n")
        if limit.rlim_max > 0 {
            limit.rlim_cur = min(limit.rlim_max, 4096)
            require(setrlimit(RLIMIT_CORE, &limit) == 0, "could not set a nonzero initial core limit\n")
        }
        for name in forbidden { setenv(name, "discard-me", 1) }
        installExceptionHandlers()
        let outcome = ProcessStartupHardening.applyAtLaunch()
        require(outcome.isClean && outcome.inherited?.exposesProcess == true, "startup exposure was not recorded\n")
        // The trampoline must clear even live handlers added after the startup check.
        installExceptionHandlers()
        PreDyldTrampoline.reexecIfNeeded(inheritedExposingHandler: outcome.inherited?.exposesProcess == true)
        require(false, "trampoline returned without re-exec\n")
    }
    require(getenv(started).map { String(cString: $0) } == String(getpid()), "PID changed across re-exec\n")
    require(getenv(PreDyldTrampoline.sentinelKey).map { String(cString: $0) } == "1", "missing re-exec guard\n")
    require(getenv("XPC_SERVICE_NAME").map { String(cString: $0) } == "isolated.probe", "missing launchd identity\n")
    require(getenv(distinctName).map { String(cString: $0) } == "allowed", "lost a byte-distinct environment name\n")
    let rawPreserved = rawValue.withUnsafeBufferPointer { expected in
        getenv(rawName).map { strcmp($0, expected.baseAddress!) == 0 } ?? false
    }
    require(rawPreserved, "non-UTF-8 environment value changed\n")
    require(forbidden.allSatisfy { getenv($0) == nil }, "forbidden environment survived re-exec\n")
    require(InheritedExceptionPorts.current()?.isEmpty == true, "exception ports survived re-exec\n")
    var limit = rlimit()
    require(getrlimit(RLIMIT_CORE, &limit) == 0 && limit.rlim_cur == 0 && limit.rlim_max == 0,
            "core limits were not cleared\n")
    let outcome = ProcessStartupHardening.applyAtLaunch()
    require(outcome.isClean && outcome.inherited?.exposesProcess == true, "re-exec lost exposure taint\n")
    require(getenv(PreDyldTrampoline.exposingHandlerKey) == nil, "startup did not consume taint\n")
    PreDyldTrampoline.reexecIfNeeded()
    require(getenv(PreDyldTrampoline.sentinelKey) == nil, "clean startup did not consume loop guard\n")
case "loop-guard":
    setenv("METAL_CAPTURE_ENABLED", "discard-me", 1)
    setenv(PreDyldTrampoline.sentinelKey, "", 1)
    PreDyldTrampoline.reexecIfNeeded()
    require(false, "loop guard allowed a forbidden environment\n")
case "scrub":
    setenv("XPC_SERVICE_NAME", "isolated.probe", 1)
    for name in forbidden { setenv(name, "discard-me", 1) }
    require(PreDyldTrampoline.scrubCurrentEnvironmentPOSIX() == forbidden.sorted(), "scrubbed names differ\n")
    require(forbidden.allSatisfy { getenv($0) == nil }, "scrub left forbidden variables\n")
    require(getenv("XPC_SERVICE_NAME").map { String(cString: $0) } == "isolated.probe", "scrub lost launchd identity\n")
case "signal":
    let outcome = CrashSignalSuppression.install()
    require(outcome.signalsInstalled && outcome.altStackInstalled, "could not install crash suppression\n")
    var first = stack_t()
    var second = stack_t()
    require(sigaltstack(nil, &first) == 0 && first.ss_size >= 65_536, "missing alternate signal stack\n")
    require(CrashSignalSuppression.installAlternateSignalStack(), "second alternate stack install failed\n")
    require(sigaltstack(nil, &second) == 0 && first.ss_sp == second.ss_sp, "alternate stack was replaced\n")
    raise(Int32(CommandLine.arguments[2])!)
    require(false, "fatal signal handler returned\n")
default:
    require(false, "unknown probe operation\n")
}
