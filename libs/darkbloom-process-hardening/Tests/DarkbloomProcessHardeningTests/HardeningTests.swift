import DarkbloomProcessHardening
import Darwin
import Foundation
import XCTest

final class HardeningTests: XCTestCase {
    func testForbiddenNamesAndPrefixesAreCaseSensitive() {
        let forbidden = [
            "METAL_CAPTURE_ENABLED", "MTL_DEBUG_LAYER", "DYLD_LIBRARY_PATH", "MallocStackLogging", "MALLOC_DEBUG",
            "CFNETWORK_DIAGNOSTICS", "SSLKEYLOGFILE", "XBS_IS_CHROOTED", "LD_PRELOAD", "NSZombieEnabled",
            "OBJC_DEBUG_POOL_ALLOCATION", "GT_HOST_URL_MTL", "GPUTOOLS_CAPTURE_ENABLED", "MLX_METAL_DEBUG",
            "Malloc\u{301}",
        ]
        let allowed = ["PATH", "XPC_SERVICE_NAME", "metal_capture", "SSLKEYLOGFILE_BACKUP", "MLX_METAL", "mallocless"]
        XCTAssertFalse(PreDyldTrampoline.isForbiddenEnvironmentVariable("SSL\u{212A}EYLOGFILE"))
        let environment = Dictionary(uniqueKeysWithValues: (forbidden + allowed).map { ($0, "value") })
        XCTAssertEqual(PreDyldTrampoline.forbiddenEnvironmentVariables(in: environment), forbidden.sorted())
        let sanitized = PreDyldTrampoline.sanitizedEnvironment(environment, sentinelKey: "probe", sentinelValue: "set")
        XCTAssertEqual(sanitized, Dictionary(uniqueKeysWithValues: allowed.map { ($0, "value") } + [("probe", "set")]))
    }

    func testSanitizationKeepsExposureTaint() {
        let key = PreDyldTrampoline.exposingHandlerKey
        XCTAssertNil(PreDyldTrampoline.sanitizedEnvironment([:])[key])
        XCTAssertEqual(PreDyldTrampoline.sanitizedEnvironment([:], taintExposingHandler: true)[key], "1")
        XCTAssertEqual(PreDyldTrampoline.sanitizedEnvironment([key: "1"], taintExposingHandler: false)[key], "1")
        let distinctName = "DAR\u{212A}BLOOM_PRE_DYLD_EXPOSING_HANDLER"
        XCTAssertEqual(PreDyldTrampoline.sanitizedEnvironment([distinctName: "allowed"])[distinctName], "allowed")
    }

    func testRealReexecClearsEnvironmentCoreLimitsAndMachPorts() throws {
        let result = try probe(["reexec"])
        XCTAssertEqual(result.reason, .exit)
        XCTAssertEqual(result.status, 0, result.stderr)
    }

    func testLoopGuardRefusesASecondExec() throws {
        let result = try probe(["loop-guard"])
        XCTAssertEqual(result.reason, .exit)
        XCTAssertEqual(result.status, EXIT_FAILURE)
        XCTAssertEqual(result.stderr, "darkbloom: forbidden environment remains after startup re-exec\n")
    }

    func testPOSIXScrubReturnsOnlySortedNames() throws {
        let result = try probe(["scrub"])
        XCTAssertEqual(result.reason, .exit)
        XCTAssertEqual(result.status, 0, result.stderr)
    }

    func testReportBeforeTrampolinePreservesInheritedHandlersUnderForbiddenEnv() throws {
        var port = mach_port_t(MACH_PORT_NULL)
        XCTAssertEqual(mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &port), KERN_SUCCESS)
        XCTAssertEqual(mach_port_insert_right(mach_task_self_, port, port,
                                              mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)), KERN_SUCCESS)
        defer {
            mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, -1)
            mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_RECEIVE, -1)
        }
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("HardeningProbe")
        let every = InheritedExceptionPorts.everyException
        for (behavior, expectExposing) in [
            (exception_behavior_t(EXCEPTION_DEFAULT), true),
            (exception_behavior_t(bitPattern: 0x8000_0004), false),
        ] {
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            XCTAssertEqual(posix_spawnattr_setexceptionports_np(&attributes, every, port, behavior,
                                                                thread_state_flavor_t(THREAD_STATE_NONE)), 0)
            var pipeFDs: [Int32] = [0, 0]
            XCTAssertEqual(Darwin.pipe(&pipeFDs), 0)
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_adddup2(&actions, pipeFDs[1], STDOUT_FILENO)
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_addclose(&actions, pipeFDs[0])
            posix_spawn_file_actions_addclose(&actions, pipeFDs[1])
            let argvStrings = [binary.path, ProcessStartupHardening.reportArgument]
            var argv = argvStrings.map { strdup($0) } + [nil]
            defer { argv.forEach { free($0) } }
            let envStrings = ["DYLD_FRAMEWORK_PATH=/tmp/swift-test-frameworks", "METAL_CAPTURE_ENABLED=1"]
            var envp = envStrings.map { strdup($0) } + [nil]
            defer { envp.forEach { free($0) } }
            var pid: pid_t = 0
            XCTAssertEqual(posix_spawn(&pid, binary.path, &actions, &attributes, &argv, &envp), 0)
            close(pipeFDs[1])
            let output = FileHandle(fileDescriptor: pipeFDs[0], closeOnDealloc: true).readDataToEndOfFile()
            var status: Int32 = 0
            XCTAssertEqual(waitpid(pid, &status, 0), pid)
            XCTAssertEqual(status, 0)
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with: output) as? [String: Any])
            let inheritedTask = try XCTUnwrap(record["inherited_task"] as? Int)
            XCTAssertEqual(inheritedTask & Int(every), Int(every), "\(record)")
            XCTAssertEqual(record["remaining_task"] as? Int, 0, "\(record)")
            XCTAssertEqual(record["clean"] as? Bool, true, "\(record)")
            let exposingTask = try XCTUnwrap(record["inherited_exposing_task"] as? Int)
            XCTAssertEqual(exposingTask != 0, expectExposing, "\(record)")
        }

        // Mirrors abortAfterStartupReachesNoHandler: HOLD=1 with a forbidden DYLD_* var
        // prints the true initial inherited handler, pauses without re-execing, and dies
        // on SIGABRT with zero exception messages delivered.
        do {
            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            XCTAssertEqual(posix_spawnattr_setexceptionports_np(&attributes, every, port,
                                                                exception_behavior_t(bitPattern: 0x8000_0004),
                                                                thread_state_flavor_t(THREAD_STATE_NONE)), 0)
            var pipeFDs: [Int32] = [0, 0]
            XCTAssertEqual(Darwin.pipe(&pipeFDs), 0)
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_adddup2(&actions, pipeFDs[1], STDOUT_FILENO)
            posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_addclose(&actions, pipeFDs[0])
            posix_spawn_file_actions_addclose(&actions, pipeFDs[1])
            let argvStrings = [binary.path, "main-order-reexec"]
            var argv = argvStrings.map { strdup($0) } + [nil]
            defer { argv.forEach { free($0) } }
            let envStrings = [
                "DYLD_FRAMEWORK_PATH=/tmp/swift-test-frameworks",
                "\(ProcessStartupHardening.holdEnvironmentKey)=1",
            ]
            var envp = envStrings.map { strdup($0) } + [nil]
            defer { envp.forEach { free($0) } }
            var pid: pid_t = 0
            XCTAssertEqual(posix_spawn(&pid, binary.path, &actions, &attributes, &argv, &envp), 0)
            close(pipeFDs[1])
            let reader = FileHandle(fileDescriptor: pipeFDs[0], closeOnDealloc: true)
            var lineBytes = Data()
            while let byte = reader.readData(ofLength: 1).first, byte != UInt8(ascii: "\n") {
                lineBytes.append(byte)
            }
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with: lineBytes) as? [String: Any])
            let inheritedTask = try XCTUnwrap(record["inherited_task"] as? Int)
            XCTAssertEqual(inheritedTask & Int(every), Int(every), "\(record)")
            XCTAssertEqual(record["clean"] as? Bool, true, "\(record)")
            XCTAssertEqual(kill(pid, SIGABRT), 0)
            var status: Int32 = 0
            XCTAssertEqual(waitpid(pid, &status, 0), pid)
            XCTAssertEqual(status & 0x7f, SIGABRT)
            let msgSize = 4096
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: msgSize, alignment: 8)
            defer { buffer.deallocate() }
            let header = buffer.bindMemory(to: mach_msg_header_t.self, capacity: 1)
            let received = mach_msg(header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, mach_msg_size_t(msgSize),
                                    port, 100, mach_port_t(MACH_PORT_NULL))
            XCTAssertEqual(received, MACH_RCV_TIMED_OUT)
        }

        // Normal non-reporting execution with forbidden vars still re-execs cleanly.
        let normal = try probe(["main-order-reexec"],
                               environment: ["DYLD_FRAMEWORK_PATH": "/tmp/swift-test-frameworks",
                                             "METAL_CAPTURE_ENABLED": "1"])
        XCTAssertEqual(normal.reason, .exit)
        XCTAssertEqual(normal.status, 0, normal.stderr)
    }

    func testEachFatalSignalExitsWithoutReraising() throws {
        let signals: [(Int32, String)] = [
            (SIGABRT, "SIGABRT"), (SIGILL, "SIGILL"), (SIGQUIT, "SIGQUIT"), (SIGSYS, "SIGSYS"), (SIGTRAP, "SIGTRAP"),
            (SIGSEGV, "SIGSEGV"), (SIGBUS, "SIGBUS"), (SIGFPE, "SIGFPE"), (SIGXCPU, "SIGXCPU"), (SIGXFSZ, "SIGXFSZ"),
        ]
        XCTAssertEqual(CrashSignalSuppression.fatalCrashSignals, signals.map(\.0))
        for (signal, name) in signals {
            let result = try probe(["signal", String(signal)])
            XCTAssertEqual(result.reason, .exit, name)
            XCTAssertEqual(result.status, 128 + signal, result.stderr)
            XCTAssertEqual(result.stderr, "darkbloom: fatal \(name)\n")
        }
    }

    private func probe(_ arguments: [String],
                       environment: [String: String] = [:]) throws -> (reason: Process.TerminationReason, status: Int32, stderr: String) {
        let process = Process()
        process.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("HardeningProbe")
        process.arguments = arguments
        process.environment = environment
        let stderr = Pipe()
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        return (process.terminationReason, process.terminationStatus,
                String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
    }
}
