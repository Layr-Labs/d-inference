import Darwin
import MachO

/// Replaces the startup image before provider code runs with an environment
/// that is safe for dyld and the runtime to read on the next exec.
public enum PreDyldTrampoline {
    public static let sentinelKey = "DARKBLOOM_PRE_DYLD_TRAMPOLINE"
    public static let sentinelValue = "1"
    public static let exposingHandlerKey = "DARKBLOOM_PRE_DYLD_EXPOSING_HANDLER"

    private static let forbiddenPrefixes = ["METAL_", "MTL_", "DYLD_", "Malloc", "MALLOC_"]
    private static let forbiddenNames = [
        "CFNETWORK_DIAGNOSTICS", "SSLKEYLOGFILE", "XBS_IS_CHROOTED", "LD_PRELOAD", "NSZombieEnabled",
        "OBJC_DEBUG_POOL_ALLOCATION", "GT_HOST_URL_MTL", "GPUTOOLS_CAPTURE_ENABLED", "MLX_METAL_DEBUG",
    ]

    public static func isForbiddenEnvironmentVariable(_ name: String) -> Bool {
        isForbiddenName(name.utf8)
    }

    // POSIX compares environment names byte for byte, without Unicode normalization.
    private static func isForbiddenName<Bytes: Collection>(_ name: Bytes) -> Bool where Bytes.Element == UInt8 {
        forbiddenNames.contains { name.elementsEqual($0.utf8) }
            || forbiddenPrefixes.contains { name.starts(with: $0.utf8) }
    }

    public static func forbiddenEnvironmentVariables(in environment: [String: String]) -> [String] {
        environment.keys.filter(isForbiddenEnvironmentVariable).sorted()
    }

    public static func sanitizedEnvironment(
        _ environment: [String: String],
        sentinelKey: String = Self.sentinelKey,
        sentinelValue: String = Self.sentinelValue,
        taintExposingHandler: Bool = false
    ) -> [String: String] {
        var clean = environment.filter { !isForbiddenEnvironmentVariable($0.key) }
        clean[sentinelKey] = sentinelValue
        let exposingHandlerName = exposingHandlerKey.utf8
        if taintExposingHandler || clean.keys.contains(where: { $0.utf8.elementsEqual(exposingHandlerName) }) {
            clean[exposingHandlerKey] = Self.sentinelValue
        }
        return clean
    }

    /// Snapshot names before editing environ, whose entries unsetenv can move.
    public static func scrubCurrentEnvironmentPOSIX() -> [String] {
        var names: Set<[CChar]> = []
        for (entry, name) in environmentEntries() where isForbiddenName(name) {
            var bytes = Array(UnsafeBufferPointer(start: entry, count: name.count))
            bytes.append(0)
            names.insert(bytes)
        }
        for bytes in names {
            bytes.withUnsafeBufferPointer { _ = unsetenv($0.baseAddress!) }
        }
        return names.map { $0.withUnsafeBytes { String(decoding: $0.dropLast(), as: UTF8.self) } }.sorted()
    }

    public static func reexecIfNeeded(inheritedExposingHandler: Bool = false) {
        let entries = environmentEntries()
        guard entries.contains(where: { isForbiddenName($0.name) }) else {
            if getenv(sentinelKey) != nil { unsetenv(sentinelKey) }
            return
        }
        guard getenv(sentinelKey) == nil else {
            stop("darkbloom: forbidden environment remains after startup re-exec\n")
        }
        guard InheritedExceptionPorts.removeAll(), InheritedExceptionPorts.current()?.isEmpty == true else {
            stop("darkbloom: could not clear exception handlers before startup re-exec\n")
        }
        var zero = rlimit(rlim_cur: 0, rlim_max: 0)
        guard setrlimit(RLIMIT_CORE, &zero) == 0 else {
            stop("darkbloom: could not disable core dumps before startup re-exec\n")
        }

        // Preserve raw bytes, including non-UTF-8 values, and keep launchd's
        // XPC_SERVICE_NAME with the other allowed entries.
        var cleanEnvp: [UnsafeMutablePointer<CChar>?] = []
        let exposingHandlerName = exposingHandlerKey.utf8
        for (entry, name) in entries where !isForbiddenName(name) && !name.elementsEqual(exposingHandlerName) {
            cleanEnvp.append(copyEntry(entry))
        }
        cleanEnvp.append(copyEntry("\(sentinelKey)=\(sentinelValue)"))
        if inheritedExposingHandler || getenv(exposingHandlerKey) != nil {
            cleanEnvp.append(copyEntry("\(exposingHandlerKey)=\(sentinelValue)"))
        }
        cleanEnvp.append(nil)

        var size = UInt32(PATH_MAX)
        var path = [CChar](repeating: 0, count: Int(size))
        if _NSGetExecutablePath(&path, &size) != 0 {
            path = [CChar](repeating: 0, count: Int(size))
            guard _NSGetExecutablePath(&path, &size) == 0 else {
                stop("darkbloom: could not resolve executable for startup re-exec\n")
            }
        }
        path.withUnsafeBufferPointer { rawPath in
            let resolved = realpath(rawPath.baseAddress!, nil)
            cleanEnvp.withUnsafeMutableBufferPointer { envp in
                _ = execve(resolved.map { UnsafePointer($0) } ?? rawPath.baseAddress!,
                           CommandLine.unsafeArgv, envp.baseAddress!)
            }
        }
        stop("darkbloom: startup re-exec failed\n")
    }

    private static func environmentEntries() -> [(entry: UnsafePointer<CChar>, name: UnsafeRawBufferPointer)] {
        var entries: [(UnsafePointer<CChar>, UnsafeRawBufferPointer)] = []
        var cursor = environ
        let equals = Int32(UInt8(ascii: "="))
        while let entry = cursor.pointee {
            let length = strchr(entry, equals).map { entry.distance(to: $0) } ?? strlen(entry)
            entries.append((UnsafePointer(entry), UnsafeRawBufferPointer(start: entry, count: length)))
            cursor += 1
        }
        return entries
    }

    private static func copyEntry(_ entry: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar> {
        guard let copy = strdup(entry) else {
            stop("darkbloom: could not allocate environment for startup re-exec\n")
        }
        return copy
    }

    private static func copyEntry(_ entry: String) -> UnsafeMutablePointer<CChar> {
        entry.withCString { copyEntry($0) }
    }

    private static func stop(_ message: StaticString) -> Never {
        _ = Darwin.write(STDERR_FILENO, message.utf8Start, message.utf8CodeUnitCount)
        Darwin._exit(EXIT_FAILURE)
    }
}
