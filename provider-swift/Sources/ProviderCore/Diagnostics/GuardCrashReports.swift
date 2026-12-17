import Foundation

/// Recent `EXC_GUARD` crash reports of this install's executables, counted for
/// `darkbloom doctor` and `darkbloom status`.
///
/// Under Apple's platform restrictions (Mach IPC policy V2), the kernel ends a
/// process that misuses Mach ports or messages with `EXC_GUARD`, and the
/// misuse can sit in MLX, Metal, JACCL or another dependency rather than in our
/// own code. macOS writes an `.ips` report; this scan only counts them, so an
/// operator and support can see that such crashes happen and in which
/// executable.
///
/// What is read, by construction:
/// - Only files whose name is macOS's report name for one of `executables`
///   (`<executable>-YYYY-MM-DD-HHMMSS.ips`, or the same behind
///   `ExcUserFault_` for a report written without ending the process). Other
///   apps' reports are never opened.
/// - At most `maxBytesRead` from the start of the file.
/// - The header line (its `name` / `app_name`), and the body's top-level
///   `exception` object, which macOS writes before `threads`. The scanner walks
///   the body only up to that object and decodes only its `type` and `codes`.
///   Thread state, registers, memory regions, images, the exception message
///   and every other field are never decoded or kept.
///
/// The guard type comes from the first code: bits 63:61
/// (`EXC_GUARD_DECODE_GUARD_TYPE`, XNU `osfmk/kern/exc_guard.h`). The flavor and
/// target bits (a port name, a descriptor) are not kept.
public enum GuardCrashReports {

    /// `GUARD_TYPE_*` in XNU `osfmk/kern/exc_guard.h`.
    public enum GuardType: UInt64, Sendable {
        case noGuard = 0
        case machPort = 1
        case fileDescriptor = 2
        case user = 3
        case vnode = 4
        case virtualMemory = 5
        case rejectedSyscall = 6
    }

    public struct Report: Equatable, Sendable {
        public var executable: String
        /// nil when the codes were missing, not a hex number, or of a guard
        /// type this enum does not know.
        public var guardType: GuardType?
        /// false for an `ExcUserFault_` report: macOS recorded the exception
        /// without ending the process.
        public var fatal: Bool

        public init(executable: String, guardType: GuardType?, fatal: Bool) {
            self.executable = executable
            self.guardType = guardType
            self.fatal = fatal
        }
    }

    /// Counts for one executable.
    public struct Tally: Equatable, Sendable {
        public var executable: String
        public var crashes = 0
        /// Of `crashes`, those with a Mach-port guard (`GUARD_TYPE_MACH_PORT`).
        public var machPortCrashes = 0
        /// Reports written without ending the process.
        public var nonFatal = 0

        public init(executable: String, crashes: Int = 0, machPortCrashes: Int = 0, nonFatal: Int = 0) {
            self.executable = executable
            self.crashes = crashes
            self.machPortCrashes = machPortCrashes
            self.nonFatal = nonFatal
        }
    }

    public struct Scan: Equatable, Sendable {
        public var reports: [Report]
        /// Directories that exist but could not be listed, so their reports were
        /// not counted. `/Library/Logs/DiagnosticReports` is readable only by
        /// root, `_analyticsusers` and administrators, and a provider whose
        /// inherited exception handlers start-up hardening cleared has its crash
        /// reports written there, so a non-administrator account counts none.
        public var unreadableDirectories: [String]
        /// Reports named for an install executable that could not be opened, so
        /// whether they are `EXC_GUARD` is unknown.
        public var unreadableReports: Int

        public init(reports: [Report] = [], unreadableDirectories: [String] = [], unreadableReports: Int = 0) {
            self.reports = reports
            self.unreadableDirectories = unreadableDirectories
            self.unreadableReports = unreadableReports
        }

        /// Every place a report could be was read: a zero count means none.
        public var isComplete: Bool { unreadableDirectories.isEmpty && unreadableReports == 0 }

        /// One tally per executable with any report, in `executables` order.
        public func tallies(executables: [String]) -> [Tally] {
            executables.compactMap { executable in
                let mine = reports.filter { $0.executable == executable }
                guard !mine.isEmpty else { return nil }
                let fatal = mine.filter(\.fatal)
                return Tally(
                    executable: executable,
                    crashes: fatal.count,
                    machPortCrashes: fatal.filter { $0.guardType == .machPort }.count,
                    nonFatal: mine.count - fatal.count)
            }
        }
    }

    public static let window: TimeInterval = 7 * 24 * 3600
    /// The header and the top-level `exception` object are in the first few
    /// kilobytes of a report; nothing past this is read.
    static let maxBytesRead = 64 * 1024
    static let nonFatalPrefix = "ExcUserFault_"

    /// The executables this install ships: the CLI (the provider), the enclave
    /// CLI, the fan helper and the two cluster helpers.
    public static func executables(_ build: BuildEnvironment = .current) -> [String] {
        [build.cliName, build.enclaveName, "darkbloom-fan-helper",
         ClusterBundledHelpers.workerName, "darkbloom-cluster-plan"]
    }

    /// The user's and the system's DiagnosticReports and their `Retired`
    /// folders; in a debug build, `DARKBLOOM_DIAGNOSTIC_REPORTS_DIR` alone
    /// (`LocationOverride`), so tests don't count this Mac's own reports.
    public static func reportDirectories(override: String? = LocationOverride.diagnosticReports.value()) -> [URL] {
        guard let override else { return OOMDetector.defaultDiagnosticReportsDirs() }
        return [URL(fileURLWithPath: override, isDirectory: true)]
    }

    /// Reports in `dirs` modified at or after `since`, deduplicated by file name
    /// across dirs. A missing directory is skipped; one that exists but can't be
    /// listed, and a report that can't be opened, are recorded as not counted.
    public static func scan(
        dirs: [URL] = reportDirectories(),
        executables: [String] = executables(),
        since: Date,
        fileManager: FileManager = .default
    ) -> Scan {
        var scan = Scan()
        var seen = Set<String>()
        var unopened = Set<String>()
        for dir in dirs {
            let entries: [URL]
            do {
                entries = try fileManager.contentsOfDirectory(
                    at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles])
            } catch {
                if fileManager.fileExists(atPath: dir.path) { scan.unreadableDirectories.append(dir.path) }
                continue
            }
            for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = url.lastPathComponent
                guard !seen.contains(name), let candidate = candidate(fileName: name, executables: executables)
                else { continue }
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let mtime, mtime < since { continue }
                guard let prefix = readPrefix(url) else {
                    unopened.insert(name)
                    continue
                }
                seen.insert(name)
                if let report = parse(prefix, executable: candidate.executable, fatal: candidate.fatal) {
                    scan.reports.append(report)
                }
            }
        }
        // A report moved between folders counts as read if any copy was.
        scan.unreadableReports = unopened.subtracting(seen).count
        return scan
    }

    /// The executable a report file belongs to, by macOS's report name alone.
    static func candidate(fileName: String, executables: [String]) -> (executable: String, fatal: Bool)? {
        let fatal = !fileName.hasPrefix(nonFatalPrefix)
        let rest = fatal ? fileName : String(fileName.dropFirst(nonFatalPrefix.count))
        guard let executable = executables.first(where: {
            FatalCrashReport.closed(rest, pattern: FatalCrashReport.reportNamePattern(processName: $0)) != nil
        }) else { return nil }
        return (executable, fatal)
    }

    /// The report when `prefix` is the start of an `EXC_GUARD` report of
    /// `executable`; nil for any other report or one that does not parse.
    static func parse(_ prefix: Data, executable: String, fatal: Bool) -> Report? {
        let bytes = [UInt8](prefix)
        guard let newline = bytes.firstIndex(of: UInt8(ascii: "\n")),
              let header = try? JSONDecoder().decode(Header.self, from: Data(bytes[..<newline])),
              header.name == executable || header.appName == executable,
              let object = topLevelObject(named: "exception", in: bytes[(newline + 1)...]),
              let exception = try? JSONDecoder().decode(Exception.self, from: Data(object)),
              exception.type?.hasPrefix("EXC_GUARD") == true
        else { return nil }
        return Report(executable: executable, guardType: guardType(codes: exception.codes), fatal: fatal)
    }

    /// Bits 63:61 of the first code in a report's `"0x…, 0x…"` codes string.
    static func guardType(codes: String?) -> GuardType? {
        guard let first = codes?.split(separator: ",").first?.trimmingCharacters(in: .whitespaces),
              first.hasPrefix("0x"), let code = UInt64(first.dropFirst(2), radix: 16)
        else { return nil }
        return GuardType(rawValue: (code >> 61) & 0x7)
    }

    private struct Header: Decodable {
        var name: String?
        var appName: String?
        enum CodingKeys: String, CodingKey {
            case name
            case appName = "app_name"
        }
    }

    /// Only these two members of the report's `exception` object are decoded.
    private struct Exception: Decodable {
        var type: String?
        var codes: String?
    }

    private static func readPrefix(_ url: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: maxBytesRead)
    }

    /// The bytes of the object value of top-level member `key` in the JSON
    /// object `body`, found without decoding anything else: the walk tracks
    /// only nesting depth and string boundaries, and stops at the end of that
    /// value. nil when the member is absent, not an object, or cut off.
    static func topLevelObject(named key: String, in body: ArraySlice<UInt8>) -> ArraySlice<UInt8>? {
        let wanted = Array(key.utf8)
        let quote = UInt8(ascii: "\""), backslash = UInt8(ascii: "\\"), colon = UInt8(ascii: ":")
        let open = UInt8(ascii: "{"), close = UInt8(ascii: "}")
        let openArray = UInt8(ascii: "["), closeArray = UInt8(ascii: "]")

        /// The first index at or after `start` that is not JSON whitespace.
        func skippingSpace(from start: Int) -> Int {
            var index = start
            while index < body.endIndex {
                switch body[index] {
                case 0x20, 0x09, 0x0A, 0x0D: index += 1
                default: return index
                }
            }
            return index
        }

        /// The index after the string that starts at `start` (a quote), or nil if cut off.
        func endOfString(from start: Int) -> Int? {
            var index = start + 1
            while index < body.endIndex {
                switch body[index] {
                case backslash: index += 2
                case quote: return index + 1
                default: index += 1
                }
            }
            return nil
        }

        /// The object that starts at `start` (an opening brace), through its
        /// closing brace, or nil if cut off.
        func object(from start: Int) -> ArraySlice<UInt8>? {
            var index = start
            var depth = 0
            while index < body.endIndex {
                switch body[index] {
                case quote:
                    guard let end = endOfString(from: index) else { return nil }
                    index = end
                    continue
                case open, openArray:
                    depth += 1
                case close, closeArray:
                    depth -= 1
                    if depth == 0 { return body[start...index] }
                default:
                    break
                }
                index += 1
            }
            return nil
        }

        var index = body.startIndex
        var depth = 0
        while index < body.endIndex {
            switch body[index] {
            case quote:
                guard let end = endOfString(from: index) else { return nil }
                if depth == 1 {
                    // A member name: compare it, then look at its value.
                    let next = skippingSpace(from: end)
                    if next < body.endIndex, body[next] == colon,
                       body[(index + 1)..<(end - 1)].elementsEqual(wanted) {
                        let value = skippingSpace(from: next + 1)
                        guard value < body.endIndex, body[value] == open else { return nil }
                        return object(from: value)
                    }
                }
                index = end
            case open, openArray:
                depth += 1
                index += 1
            case close, closeArray:
                depth -= 1
                guard depth > 0 else { return nil } // the body ended without the member
                index += 1
            default:
                index += 1
            }
        }
        return nil
    }
}
