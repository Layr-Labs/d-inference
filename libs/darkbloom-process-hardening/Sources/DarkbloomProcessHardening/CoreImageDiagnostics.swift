import Foundation

/// Core Image's and ImageIO's own settings, read from the process environment
/// and, for Core Image, from stored preferences: some write, print or capture
/// what a process decodes and renders, and some change what it renders.
/// `CI_PRINT_TREE` writes the images a context renders (inputs, intermediates
/// and outputs) to the user's temporary folder; `IIO_SAVEINPUTDATA` saves
/// every image ImageIO decodes to `/tmp`; `CI_NO_RENDER` renders nothing.
///
/// Core Image takes each `CI_` setting from the environment and, only when the
/// environment does not name it, from a stored `com.apple.coreimage` (or
/// global) preference: the user's, the host's or a configuration profile's,
/// when a context renders. ImageIO takes `IIO_SAVEINPUTDATA` from the
/// environment. In both, `0` turns a setting off.
///
/// Every Darkbloom executable that decodes or renders request images
/// (`darkbloom` and the cluster worker) calls `disableAtLaunch()` right after
/// `ProcessStartupHardening.applyAtLaunch()`, before any image exists:
///
/// - each of `pinnedKeys` is held at `0` in the environment, which a stored
///   preference cannot override;
/// - every other `CI_` or `IIO_` variable is removed;
/// - settings that cannot be pinned, because `0` is no off value for them (a
///   path or a directory, such as `CI_LOG_FILE` or `CI_FILTERS_DIR`, from which
///   Core Image loads filters), must not be stored as preferences: a process
///   serves only while none is (`storedSettings`), and checks again before
///   each request image (`requestImageViolations`).
public enum CoreImageDiagnostics {
    public static let printTreeKey = "CI_PRINT_TREE"
    public static let offValue = "0"
    public static let preferencesDomain = "com.apple.coreimage"
    public static let imageIOPreferencesDomain = "com.apple.ImageIO"
    private static let prefixes = ["CI_", "IIO_"]

    /// Held at `0` from launch. Core Image reads each of these from the
    /// environment before a stored preference (checked for every one that
    /// prints or changes a render on macOS 27, `IIO_SAVEINPUTDATA` included),
    /// and `0` is each one's off value.
    public static let pinnedKeys: [String] = [
        // Write or print what a context renders, its programs or its timings.
        "CI_PRINT_TREE", "CI_PRINT_PROGRAM", "CI_PRINT_TIME", "CI_LOG_TEXTURE_CACHE", "CI_TRACE_PEAK_SURFACE_CACHE",
        "CI_ENABLE_METAL_DEBUG",
        // Named for logging, tracing or capture; no output on this render path today.
        "CI_ENABLE_METAL_CAPTURE", "CI_HARVEST_BIN_ARCHIVE", "CI_HARVEST_SPECIALIZED_MTL_FUNCTIONS", "CI_KDEBUG",
        "CI_VERBOSE_SIGNPOSTS", "CI_GRAPHVIZ_INTERNAL", "CI_NAME_SURFACES", "CI_LOG_IMAGE_PROVIDER",
        "CI_LOG_SURFACE_CACHE", "CI_LOG_METAL_FUNCTION_HASH", "CI_LOG_BIN_ARCHIVE_MISS", "CI_LOG_CRUFT_OVERRIDE",
        "CI_LOG_DUALRED", "CI_LOG_ESPRESSO_VERBOSE", "CI_CMPHOTO_DEBUG_LOG", "CI_AUTOPERSPECTIVE_DEBUG",
        "CI_DEBUG_AUTOCROP",
        // Change what a context renders: nothing at all, or without color management.
        "CI_NO_RENDER", "CI_NO_CM",
        // Saves every image ImageIO decodes.
        "IIO_SAVEINPUTDATA",
    ]

    /// Every other setting Core Image and ImageIO name on macOS 27. None may be
    /// stored as a preference while a process serves; neither may any other
    /// `CI_` or `IIO_` name stored in their own preference domains.
    public static let unpinnedKeys: [String] = [
        "CI_ADD_PROCESS_NAME_TO_BIN_ARCHIVE", "CI_ALLOW_UBER_SHADER_COMPILATION", "CI_ALWAYS_INLINE",
        "CI_ARCHIVE_USAGE_MODE", "CI_ASSEMBLE_INPUT_TILES", "CI_ASYNC_KERNEL_COMPILE", "CI_AUTOTEST_ROI",
        "CI_BIN_ARCHIVE_SERIALIZATION_DELAY", "CI_BIN_ARCHIVE_SERIALIZATION_METHOD", "CI_CACHE_PROGRAM_GRAPH",
        "CI_CACHE_TILE_SIZE", "CI_CCPORTRAIT_PATH", "CI_CGI", "CI_CGN",
        "CI_CMPHOTO_ENFORCE_CACHE_INTERMEDIATE_OPTION", "CI_CONTEXT_MEMORY_MB_LIMIT", "CI_CONVERSION",
        "CI_DISABLE_CRUFT_COMPATABILITY", "CI_DISABLE_LOADING_ARCHIVES", "CI_DISABLE_LOADING_ARCHIVES_BY_NAME",
        "CI_DISABLE_MERGING", "CI_DISABLE_MERGING_POST_GENERAL", "CI_DISABLE_MERGING_PRE_GENERAL",
        "CI_DISABLE_PORTRAIT_METAL", "CI_DISABLE_REDEYE_SEARCH", "CI_DISABLE_SEGMENTATION_FUSION",
        "CI_DISABLE_WORKAROUND", "CI_DONT_ZERO_FILL_VEC3", "CI_EDIT_RED_EYE_VERSION",
        "CI_ENABLE_ANE_MEMORY_PROVIDER_SHARING", "CI_ENABLE_CRUFT_OVERRIDE", "CI_ENABLE_FILTER_INTERPOSING",
        "CI_ENABLE_FUNCTION_STITCHING", "CI_ENABLE_HALF_KERNELS", "CI_ENABLE_KERNEL_CACHE",
        "CI_ENABLE_LEGACY_TILING", "CI_ENABLE_METAL_BLIT", "CI_ENABLE_METAL_CONVERT", "CI_ENABLE_METAL_DAG",
        "CI_ENABLE_METAL_FUNCTION_ATTRIBUTES", "CI_ENABLE_METAL_GPU", "CI_ENABLE_METAL_IMAGEBLOCKS",
        "CI_ENABLE_METAL_LABEL", "CI_ENABLE_MPS", "CI_ENABLE_NEW_PORTRAIT", "CI_ENABLE_SUBDIVIDE_ROI",
        "CI_ENABLE_UBER_SHADER", "CI_ENABLE_WRITE_420", "CI_EXTENDED_PCS", "CI_FILTERS_DIR",
        "CI_FLIP_IMAGE_PROCESSOR", "CI_FORCE_GPU_PRIORITY", "CI_FORCE_INSERT_NOOPS", "CI_GRAPH_ALLOW_REORDER",
        "CI_GRAPH_FORCE_CROP", "CI_HARVESTING_SPECIFIC_LIBRARY_LIST", "CI_HARVEST_BIN_ARCHIVE_ABSOLUTE_PATH",
        "CI_HARVEST_BIN_ARCHIVE_FOLDER_NAME", "CI_HARVEST_BIN_ARCHIVE_PROGRAM_TYPE", "CI_HARVEST_PROCESS_NAME_LIST",
        "CI_INPUT_CACHE_SIZE", "CI_INPUT_SRGB_TEXTURES", "CI_INTERMEDIATE_CACHE_SIZE",
        "CI_INTERMEDIATE_SRGB_TEXTURES", "CI_IOSURFACE_INTERMEDIATES", "CI_IOSURFACE_WRAPPING", "CI_LIMIT_RENDER",
        "CI_LIMIT_SAMPLERS", "CI_LOG_FILE", "CI_LOSSLESS_COMPRESSED_INTERMEDIATES",
        "CI_LOSSY_COMPRESSED_INTERMEDIATES", "CI_MAX_CL_COMPLEXITY", "CI_MAX_CPU_RENDER_SIZE",
        "CI_MAX_PROGRAM_DEPTH", "CI_MAX_PROGRAM_INPUT_TEXTURES", "CI_MAX_TEXTURE_SIZE", "CI_METAL_SDOF",
        "CI_NATIVE_FOCAL_PLANE", "CI_ONE_COMMAND_BUFFER_PER_PROGRAM", "CI_OUTPUT_SRGB_TEXTURES",
        "CI_PREVENT_HARVEST_DUPLICATE_ENTRIES", "CI_RECYCLE_METAL_TEXTURES", "CI_RECYCLE_OPENGL_TEXTURES",
        "CI_RENDER_MB_LIMIT", "CI_SAVE_IMAGES", "CI_SDOF_LUT", "CI_SHOULD_INLINE",
        "CI_SKIP_PREWARMING_SDOF_RENDERING", "CI_SMART_COLOR_USE_CUBE", "CI_SMART_TONE_USE_CUBE",
        "CI_SUBDIVIDE_QUADS", "CI_SURFACE_CACHE_CAPACITY", "CI_TRASH_SURFACES_ON_SETVOLATILE",
        "CI_USE_AIR_UBER_SHADER", "CI_USE_CMPHOTO_FOR_IMAGE_READ", "CI_USE_INFLIGHT_INTERMEDIATES",
        "CI_USE_MTL_DAG_FOR_CIKL_SRC", "CI_WORKING_FORMAT", "IIO_DEBUG_METADATA", "IIO_DISABLE_MULTIPLE_RESOLUTIONS",
        "IIO_HAS_ASTCTWIDDLER", "IIO_IOS", "IIO_SKIP_APNG_COMPOSING", "IIO_SKIP_GIF_COMPOSING",
        "IIO_SKIP_WEBP_COMPOSING",
    ]

    /// A Core Image or ImageIO setting's name.
    public static func isSettingName(_ name: String) -> Bool {
        prefixes.contains(where: name.hasPrefix)
    }

    /// The Core Image and ImageIO variables in `environment` that no pinned
    /// key names, which a serving process never keeps.
    private static func unpinnedVariables(in environment: [String: String]) -> [String] {
        environment.keys.filter { isSettingName($0) && !pinnedKeys.contains($0) }
    }

    /// Where Core Image takes its value from.
    public enum Source: String, Sendable {
        case environment
        case preferences
    }

    /// The value Core Image uses for a setting, and where it comes from; both
    /// nil when neither the environment nor the preferences set it.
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
    /// does not name `key`) the stored preference, read by `preference`.
    public static func setting(_ key: String = printTreeKey, environment: [String: String],
                               preference: (String) -> String? = storedPreference) -> Setting {
        if let value = environment[key] { return Setting(value: value, source: .environment) }
        if let value = preference(key) { return Setting(value: value, source: .preferences) }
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

    /// The settings stored as preferences that a serving process refuses:
    /// every name in `unpinnedKeys`, and any other `CI_` or `IIO_` name stored
    /// in Core Image's or ImageIO's domain (`storedNames`), that `isStored`
    /// finds. A pinned key's preference is left out: the environment's `0`
    /// takes precedence over it.
    public static func storedSettings(isStored: (String) -> Bool = isStoredPreference,
                                      storedNames: () -> [String] = storedPreferenceNames) -> [String] {
        Set(unpinnedKeys + storedNames().filter(isSettingName))
            .subtracting(pinnedKeys)
            .filter(isStored)
            .sorted()
    }

    /// Whether Core Image's or ImageIO's lookup finds a value for `key`: the
    /// user's, the host's, a configuration profile's or a global one.
    public static func isStoredPreference(_ key: String) -> Bool {
        domains.contains { CFPreferencesCopyAppValue(key as CFString, $0 as CFString) != nil }
    }

    /// The names stored in Core Image's and ImageIO's own preference files
    /// (this user's and every user's, any host and this host), read afresh.
    public static func storedPreferenceNames() -> [String] {
        let scopes = [(kCFPreferencesCurrentUser, kCFPreferencesAnyHost),
                      (kCFPreferencesCurrentUser, kCFPreferencesCurrentHost),
                      (kCFPreferencesAnyUser, kCFPreferencesAnyHost)]
        return domains.flatMap { domain -> [String] in
            CFPreferencesAppSynchronize(domain as CFString)
            return scopes.flatMap { user, host in
                (CFPreferencesCopyKeyList(domain as CFString, user, host) as? [String]) ?? []
            }
        }
    }

    private static let domains = [preferencesDomain, imageIOPreferencesDomain]

    /// The names that make a process unfit to decode or render a request
    /// image: a pinned key not at `0` in `environment`, another Core Image or
    /// ImageIO variable in it, or a stored setting (`stored`).
    public static func violations(in environment: [String: String], stored: [String]) -> [String] {
        let lost = pinnedKeys.filter { environment[$0] != offValue }
        return Set(lost + unpinnedVariables(in: environment) + stored).sorted()
    }

    /// Holds every pinned key at `0` and removes every other `CI_` or `IIO_`
    /// variable from this process's environment, once, and records whether
    /// that held: every change succeeded and reads back. Later calls return
    /// the first result.
    @discardableResult
    public static func disableAtLaunch() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let recorded { return recorded }
        var held = true
        for name in unpinnedVariables(in: ProcessInfo.processInfo.environment) {
            held = unsetenv(name) == 0 && held
        }
        for key in pinnedKeys {
            held = setenv(key, offValue, 1) == 0 && held
        }
        held = held && violations(in: ProcessInfo.processInfo.environment, stored: []).isEmpty
        recorded = held
        return held
    }

    /// The recorded result of `disableAtLaunch()`; nil when it has not run.
    public static var disabledAtLaunch: Bool? {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    /// Why a process whose `disableAtLaunch()` did not hold refuses to serve.
    public static let refusal = "Core Image and ImageIO diagnostics could not be turned off; this process will not serve"

    /// Why a process refuses to serve while `names` are stored as preferences.
    public static func storedRefusal(_ names: [String]) -> String {
        "Core Image or ImageIO settings are stored as preferences (\(names.joined(separator: ", "))); "
            + "this process will not serve until they are removed (`defaults delete \(preferencesDomain) <name>`, "
            + "or the global domain or configuration profile that sets them)"
    }

    /// Before a request image is decoded or rendered: the settings that are
    /// on, empty when it may be. A pinned setting is on when Core Image's
    /// order (`setting`) finds a value other than `0`; in a process that
    /// pinned them at launch, the environment's `0` answers without a
    /// preference read. A setting that cannot be pinned (`unpinnedKeys`) is
    /// on while the environment sets it, and any stored setting (`stored`) is
    /// on. Other `CI_*` and `IIO_*` names are not Core Image's or ImageIO's
    /// (a CI runner's own `CI_RESOURCE_SAMPLES`, say): the launch removes them
    /// with the rest, and they decide nothing here. Read afresh each time, so
    /// a preference stored after launch refuses the next image. A caller logs
    /// the names and refuses the image without naming them.
    public static func requestImageViolations(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        preference: (String) -> String? = storedPreference,
        stored: () -> [String] = { storedSettings() }
    ) -> [String] {
        let on = pinnedKeys.filter { key in
            setting(key, environment: environment, preference: preference).value.map { $0 != offValue } ?? false
        }
        return Set(on + unpinnedKeys.filter { environment[$0] != nil } + stored()).sorted()
    }

    /// A cluster member's refusal of a request image for
    /// `requestImageViolations`, which names no setting.
    public static let requestImageRefusal = "image decoding is turned off on this provider"

    /// For an executable with no diagnostics to offer: prints
    /// `<executable>: <refusal>` to standard error and exits 1 unless
    /// `disableAtLaunch()` ran and held and no setting is stored.
    public static func exitUnlessDisabled(as executable: String) {
        let reason: String
        if disabledAtLaunch != true {
            reason = refusal
        } else {
            let names = storedSettings()
            guard !names.isEmpty else { return }
            reason = storedRefusal(names)
        }
        FileHandle.standardError.write(Data("\(executable): \(reason)\n".utf8))
        exit(EXIT_FAILURE)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var recorded: Bool?
}
