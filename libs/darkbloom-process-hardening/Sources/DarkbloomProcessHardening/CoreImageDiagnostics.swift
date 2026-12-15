import Foundation

/// Core Image's tree-printing diagnostic, `CI_PRINT_TREE`, can write the images
/// a context renders (inputs, intermediates and outputs) as files in the
/// user's temporary folder. Core Image reads it from the process environment
/// and, when the environment does not set it, from the user's
/// `com.apple.coreimage` preferences, lazily, when a context first renders.
///
/// Every Darkbloom executable that renders request images (`darkbloom` and the
/// cluster worker) sets it to `0` in its own environment right after
/// `ProcessStartupHardening.applyAtLaunch()`, before any image exists, and
/// holds request images only if that held: a value in the environment takes
/// precedence over a stored preference, and only `0` turns every output off.
public enum CoreImageDiagnostics {
    public static let printTreeKey = "CI_PRINT_TREE"
    public static let offValue = "0"
    public static let preferencesDomain = "com.apple.coreimage"

    /// Where Core Image takes its value from.
    public enum Source: String, Sendable {
        case environment
        case preferences
    }

    /// The value Core Image uses for `CI_PRINT_TREE`, and where it comes from;
    /// both nil when neither the environment nor the preferences set it.
    public struct Setting: Equatable, Sendable {
        public let value: String?
        public let source: Source?

        public init(value: String?, source: Source?) {
            self.value = value
            self.source = source
        }

        /// Off only at exactly `0`, the value these executables set. Unset is
        /// not off: it means the override did not hold.
        public var isOff: Bool { value == CoreImageDiagnostics.offValue }
    }

    /// Core Image's order: the environment, then (only when the environment
    /// does not name the key) the stored preference, read by `preference`.
    public static func setting(environment: [String: String],
                               preference: (String) -> String? = storedPreference) -> Setting {
        if let value = environment[printTreeKey] { return Setting(value: value, source: .environment) }
        if let value = preference(printTreeKey) { return Setting(value: value, source: .preferences) }
        return Setting(value: nil, source: nil)
    }

    /// This user's stored `com.apple.coreimage` value for `key` as text: a
    /// number or boolean as its digits, nil when none is stored.
    public static func storedPreference(_ key: String) -> String? {
        guard let value = CFPreferencesCopyAppValue(key as CFString, preferencesDomain as CFString) else { return nil }
        switch value {
        case let text as String: return text
        case let number as NSNumber: return number.stringValue
        default: return String(describing: value)
        }
    }

    /// Sets `CI_PRINT_TREE=0` in this process's environment once and records
    /// whether the call succeeded and the value reads back; later calls return
    /// the first result.
    @discardableResult
    public static func disableAtLaunch() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let recorded { return recorded }
        let disabled = setenv(printTreeKey, offValue, 1) == 0
            && getenv(printTreeKey).map { String(cString: $0) } == offValue
        recorded = disabled
        return disabled
    }

    /// The recorded result of `disableAtLaunch()`; nil when it has not run.
    public static var disabledAtLaunch: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    /// Why a process whose `disableAtLaunch()` did not hold refuses to serve.
    public static let refusal = "Core Image diagnostics could not be turned off; this process will not serve"

    /// For an executable with no diagnostics to offer: prints
    /// `<executable>: <refusal>` to standard error and exits 1 unless
    /// `disableAtLaunch()` ran and held.
    public static func exitUnlessDisabled(as executable: String) {
        guard disabledAtLaunch != true else { return }
        FileHandle.standardError.write(Data("\(executable): \(refusal)\n".utf8))
        exit(EXIT_FAILURE)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: Bool?
}
