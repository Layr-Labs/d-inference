import DarkbloomProcessHardening
import Foundation

public enum BootSecurityVerdict: Sendable, Equatable {
    case pass
    case warn
    /// Darkbloom serving stays off until this is fixed.
    case fail
}

public struct BootSecurityIssue: Sendable, Equatable {
    /// What the issue is about, categorical (a running service reports the
    /// refusals it holds for, `DaemonState.bootSecurityHold`).
    public enum Kind: String, Sendable, Equatable {
        case sip
        case secureBoot = "secure_boot"
        case processSandbox = "process_sandbox"
        case processSandboxUnread = "process_sandbox_unread"
        case authenticatedRoot = "authenticated_root"
        /// The Secure Boot policy could not be read (release builds;
        /// `BootSecuritySnapshot.refusesUnread`).
        case secureBootUnread = "secure_boot_unread"
        /// Authenticated root could not be read (release builds;
        /// `BootSecuritySnapshot.refusesUnread`).
        case authenticatedRootUnread = "authenticated_root_unread"
        case macOS = "macos"
        /// The running app bundle failed `codesign --verify` (release builds;
        /// `SecurityPosture.servingRefusals`).
        case bundleSignature = "bundle_signature"
        case metalCapture = "metal_capture"
        case platformRestrictions = "platform_restrictions"
        case processIntegrity = "process_integrity"

        public var displayName: String {
            switch self {
            case .sip: return "System Integrity Protection (SIP)"
            case .secureBoot: return "Secure Boot"
            case .processSandbox: return "Process sandbox"
            case .processSandboxUnread: return "Process sandbox (unread)"
            case .authenticatedRoot: return "Authenticated root"
            case .secureBootUnread: return "Secure Boot (unread)"
            case .authenticatedRootUnread: return "Authenticated root (unread)"
            case .macOS: return "macOS"
            case .bundleSignature: return "App bundle signature"
            case .metalCapture: return "Metal capture"
            case .platformRestrictions: return "Apple platform restrictions"
            case .processIntegrity: return "Process integrity"
            }
        }

        /// The remedy when only the kind is known (a running service's hold).
        public var fix: String {
            let cli = BuildEnvironment.current.cliName
            switch self {
            case .sip: return "In recoveryOS, run `csrutil enable`, then restart."
            case .secureBoot: return "In recoveryOS, open Startup Security Utility, choose Full Security, then restart."
            case .processSandbox:
                return "Start Darkbloom from a standard installation and session (`\(cli) start`), not inside "
                    + "that sandbox. Only me (`\(cli) start --local`) serves your own requests meanwhile."
            case .authenticatedRoot: return "In recoveryOS, run `csrutil authenticated-root enable`, then restart."
            case .secureBootUnread: return Self.readAgainFix("Secure Boot", cli: cli)
            case .authenticatedRootUnread: return Self.readAgainFix("authenticated root", cli: cli)
            case .processSandboxUnread: return Self.readAgainFix("process sandbox", cli: cli)
            case .macOS: return "Update in System Settings > General > Software Update."
            case .bundleSignature:
                return "Reinstall Darkbloom with install.sh so the app matches its signature, then run `\(cli) start`."
            case .metalCapture:
                return "Quit GPU capture and debugging tools, then start Darkbloom normally with `\(cli) start`."
            case .platformRestrictions:
                return "Update macOS to 26.4 or later in System Settings > General > Software Update. If it is already "
                    + "current, reinstall Darkbloom from its official download: this copy isn't signed with them."
            case .processIntegrity:
                return "Start Darkbloom normally with `\(cli) start`: not under a debugger, Rosetta or another program "
                    + "that launches it. Then run `\(cli) doctor`."
            }
        }

        /// Whether the refusal is that Darkbloom couldn't verify the boot
        /// settings, rather than that one of them is off.
        public var isUnverified: Bool {
            switch self {
            case .processSandbox, .processSandboxUnread, .secureBootUnread, .authenticatedRootUnread: return true
            case .sip, .secureBoot, .authenticatedRoot, .macOS, .bundleSignature, .metalCapture, .platformRestrictions,
                 .processIntegrity: return false
            }
        }

        /// A service holds until it restarts, so the remedy for an unread
        /// setting is to read it again, then restart.
        private static func readAgainFix(_ setting: String, cli: String) -> String {
            "Run `\(cli) doctor`; once it reads \(setting), run `\(cli) restart`. "
                + "If it still can't be read, restart the Mac."
        }
    }

    public let kind: Kind
    public let detail: String
    public let fix: String

    public var name: String { kind.displayName }

    public init(kind: Kind, detail: String, fix: String) {
        self.kind = kind
        self.detail = detail
        self.fix = fix
    }
}

/// SIP is at Apple's default configuration. The kernel's value decides; only
/// when it cannot be read does `csrutil status` decide, and then only a plain
/// "enabled." counts.
public func sipAtDefaultConfiguration(_ configuration: SIPConfiguration?, status: SIPStatus) -> Bool {
    configuration?.isDefault ?? status.isFullyEnabled
}

/// Local boot-security posture. Darkbloom serving needs SIP at Apple's default
/// configuration (`sipAtDefault`), a Secure Boot policy that is not Reduced or
/// Permissive, authenticated root not turned off, and a process outside any
/// sandbox Darkbloom didn't set up (`servingRefusals`). A release build also
/// needs readable Secure Boot, authenticated root and sandbox checks (`refusesUnread`).
/// Older macOS versions are advisory. Only me treats every issue as advisory.
public struct BootSecuritySnapshot: Sendable, Equatable {
    public static let recommendedMacOSMajorVersion = 26

    public let macOSMajorVersion: Int
    public let sip: SIPStatus
    /// The kernel's value; nil when it could not be read.
    public let sipConfiguration: SIPConfiguration?
    public let secureBoot: SecureBootPolicy
    /// Why `secureBoot` is unknown, when its reading said; nil otherwise.
    public let secureBootReadFailure: SecureBootReadFailure?
    /// How many reads were attempted for `secureBoot`; 0 for a snapshot
    /// built without a reading.
    public let secureBootReadAttempts: Int
    public let processSandbox: ProcessSandbox
    /// Authenticated root, the signed system volume check
    /// (`authenticatedRoot(kernel:command:)`): nil when it could not be read,
    /// or for a snapshot built without a reading.
    public let authenticatedRoot: Bool?
    /// Whether unread Secure Boot, authenticated root or a sandbox check keeps
    /// Darkbloom serving off, like a setting that is off: true in release
    /// builds (`ServiceLaunchCheck.enforcedInThisBuild`), false in debug
    /// builds, where it only warns.
    public let refusesUnread: Bool
    /// The serving process's own protection from other processes
    /// (`ServingHardening`); nil when not read.
    public let hardening: ServingHardening?
    /// Whether `hardening` decides serving: release builds. Otherwise its
    /// issues are advisory, and an unread `hardening` reports nothing.
    public let hardeningEnforced: Bool

    /// Each authenticated-root command (`csrutil authenticated-root status`,
    /// `diskutil info /`) gets this long; a hung tool is killed and the command's
    /// reading is unread.
    public static let commandTimeout: TimeInterval = 5
    /// `csrutil status` decides SIP only when the kernel value can't be read, and
    /// then a timeout refuses (SIP fails closed), so it gets a longer budget; it
    /// answers in about 10 ms on a default Mac. (`system_profiler` keeps its own
    /// bounds, `SecureBootPolicy.liveRunner`.)
    public static let sipCommandTimeout: TimeInterval = 30
    /// The authenticated-root readings' default runner.
    public static let liveRunner = SecurityCommandRunner.bounded(timeout: commandTimeout)

    public init(
        macOSMajorVersion: Int,
        sip: SIPStatus,
        sipConfiguration: SIPConfiguration? = nil,
        secureBoot: SecureBootPolicy = .unknown,
        secureBootReadFailure: SecureBootReadFailure? = nil,
        secureBootReadAttempts: Int = 0,
        processSandbox: ProcessSandbox = .notSandboxed,
        authenticatedRoot: Bool? = nil,
        refusesUnread: Bool = ServiceLaunchCheck.enforcedInThisBuild,
        hardening: ServingHardening? = nil,
        hardeningEnforced: Bool = ServiceLaunchCheck.enforcedInThisBuild
    ) {
        self.macOSMajorVersion = macOSMajorVersion
        self.sip = sip
        self.sipConfiguration = sipConfiguration
        self.secureBoot = secureBoot
        self.secureBootReadFailure = secureBoot == .unknown ? secureBootReadFailure : nil
        self.secureBootReadAttempts = secureBootReadAttempts
        self.processSandbox = processSandbox
        self.authenticatedRoot = authenticatedRoot
        self.refusesUnread = refusesUnread
        self.hardening = hardening
        self.hardeningEnforced = hardeningEnforced
    }

    /// This Mac's reading. `runner` stands in for every boot-settings command
    /// (`csrutil`, `diskutil`, `system_profiler`) and `kernelSIP` for the kernel's
    /// SIP value, for tests and the collector fixture; production passes neither,
    /// so each command keeps its own budget. `secureBoot` is a Secure Boot reading
    /// the caller already took (the service's, which reads again after a failure);
    /// without it this reads once.
    public static func live(
        runner: SecurityCommandRunner? = nil,
        macOSMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
        kernelSIP: () -> SIPConfiguration? = { SIPConfigurationReader.current() },
        secureBoot: SecureBootReading? = nil,
        hardening: ServingHardening = .live()
    ) -> BootSecuritySnapshot {
        let sip = SIPStatusChecker(runner: runner ?? .bounded(timeout: sipCommandTimeout)).status()
        let sipConfiguration = kernelSIP()
        let secureBoot = secureBoot ?? SecureBootPolicy.read(runner: runner ?? SecureBootPolicy.liveRunner())
        return BootSecuritySnapshot(
            macOSMajorVersion: macOSMajorVersion,
            sip: sip,
            sipConfiguration: sipConfiguration,
            secureBoot: secureBoot.policy,
            secureBootReadFailure: secureBoot.failure,
            secureBootReadAttempts: secureBoot.attempts,
            processSandbox: ProcessSandbox.current(),
            authenticatedRoot: authenticatedRoot(kernel: sipConfiguration,
                                                 command: authenticatedRootPolicy(runner: runner ?? liveRunner)),
            hardening: hardening
        )
    }

    /// Authenticated root from the kernel's SIP value, read in this process
    /// (`csrutil authenticated-root disable` sets `CSR_ALLOW_UNAUTHENTICATED_ROOT`),
    /// with the commands' reading (`authenticatedRootPolicy`) as a cross-check
    /// that can only turn it off. Without the kernel's value the commands'
    /// reading decides; nil when neither could be read.
    static func authenticatedRoot(kernel: SIPConfiguration?, command: Bool?) -> Bool? {
        guard let kernel else { return command }
        return !kernel.relaxesAuthenticatedRoot && command != false
    }

    /// This snapshot with a later Secure Boot reading in place of its own; the
    /// attempts add up.
    public func rereadingSecureBoot(_ reading: SecureBootReading) -> BootSecuritySnapshot {
        BootSecuritySnapshot(
            macOSMajorVersion: macOSMajorVersion,
            sip: sip,
            sipConfiguration: sipConfiguration,
            secureBoot: reading.policy,
            secureBootReadFailure: reading.failure,
            secureBootReadAttempts: secureBootReadAttempts + reading.attempts,
            processSandbox: processSandbox,
            authenticatedRoot: authenticatedRoot,
            refusesUnread: refusesUnread,
            hardening: hardening,
            hardeningEnforced: hardeningEnforced
        )
    }

    public var sipAtDefault: Bool {
        sipAtDefaultConfiguration(sipConfiguration, status: sip)
    }

    public var macOSVerdict: BootSecurityVerdict {
        macOSMajorVersion >= Self.recommendedMacOSMajorVersion ? .pass : .warn
    }

    public var sipVerdict: BootSecurityVerdict {
        sipAtDefault ? .pass : .fail
    }

    public var secureBootVerdict: BootSecurityVerdict {
        switch secureBoot {
        case .full: return .pass
        case .unknown: return unreadVerdict
        case .reduced, .permissive: return .fail
        }
    }

    private var unreadVerdict: BootSecurityVerdict { refusesUnread ? .fail : .warn }

    /// Said after an unread setting's summary when it keeps serving off.
    private var unreadRefusal: String { refusesUnread ? "; Darkbloom serves only when it can be read" : "" }

    public var processSandboxVerdict: BootSecurityVerdict {
        switch processSandbox {
        case .notSandboxed: return .pass
        case .unknown: return unreadVerdict
        case .sandboxed: return .fail
        }
    }

    public var authenticatedRootVerdict: BootSecurityVerdict {
        switch authenticatedRoot {
        case true?: return .pass
        case false?: return .fail
        case nil: return unreadVerdict
        }
    }

    public var authenticatedRootSummary: String {
        switch authenticatedRoot {
        case true?: return "enabled"
        case false?: return "disabled; Darkbloom serves only with it enabled"
        case nil:
            return "could not be read (the kernel's SIP value, `csrutil authenticated-root status`)\(unreadRefusal)"
        }
    }

    public var macOSSummary: String {
        let target = "macOS \(Self.recommendedMacOSMajorVersion) (Tahoe)"
        return macOSVerdict == .pass
            ? "macOS \(macOSMajorVersion) meets the recommended \(target) posture"
            : "macOS \(macOSMajorVersion) is below the recommended \(target) posture"
    }

    /// Names every protection SIP has off: from the kernel's value when it was
    /// read, otherwise from `csrutil status`.
    public var sipSummary: String {
        guard let sipConfiguration else { return sip.summary }
        guard !sipConfiguration.isDefault else { return "enabled (default configuration)" }
        return "not at the default configuration (\(sipConfiguration.hexString)); off: "
            + sipConfiguration.relaxedProtections.joined(separator: ", ")
    }

    public var secureBootSummary: String {
        switch secureBoot {
        case .full: return "Full Security"
        case .reduced, .permissive: return "\(secureBoot.summary); Darkbloom serves only in Full Security"
        case .unknown:
            guard let failure = secureBootReadFailure else {
                return "could not be read (`system_profiler SPiBridgeDataType`)\(unreadRefusal)"
            }
            let tries = secureBootReadAttempts > 1 ? ", \(secureBootReadAttempts) tries" : ""
            return "could not be read (`system_profiler SPiBridgeDataType`: \(failure.summary)\(tries))\(unreadRefusal)"
        }
    }

    public var processSandboxSummary: String {
        switch processSandbox {
        case .notSandboxed: return "not sandboxed"
        case .sandboxed: return "running inside a sandbox Darkbloom didn't set up, where it can't verify boot security"
        case .unknown: return "could not be checked (`sandbox_check`)\(unreadRefusal)"
        }
    }

    /// Why Darkbloom must not serve from this Mac; empty when it may. With
    /// `refusesUnread`, unread Secure Boot, authenticated root and sandbox checks also refuse serving.
    public var servingRefusals: [BootSecurityIssue] {
        var result: [BootSecurityIssue] = []
        if !sipAtDefault {
            result.append(BootSecurityIssue(
                kind: .sip,
                detail: sipSummary,
                fix: sipFix
            ))
        }
        if secureBoot.isDowngraded {
            result.append(BootSecurityIssue(kind: .secureBoot, detail: secureBootSummary, fix: BootSecurityIssue.Kind.secureBoot.fix))
        } else if secureBoot == .unknown, refusesUnread {
            result.append(BootSecurityIssue(kind: .secureBootUnread, detail: secureBootSummary,
                                            fix: BootSecurityIssue.Kind.secureBootUnread.fix))
        }
        if authenticatedRoot == false {
            result.append(BootSecurityIssue(kind: .authenticatedRoot, detail: authenticatedRootSummary,
                                            fix: BootSecurityIssue.Kind.authenticatedRoot.fix))
        } else if authenticatedRoot == nil, refusesUnread {
            result.append(BootSecurityIssue(kind: .authenticatedRootUnread, detail: authenticatedRootSummary,
                                            fix: BootSecurityIssue.Kind.authenticatedRootUnread.fix))
        }
        if processSandbox == .sandboxed {
            result.append(BootSecurityIssue(kind: .processSandbox, detail: processSandboxSummary,
                                            fix: BootSecurityIssue.Kind.processSandbox.fix))
        } else if processSandbox == .unknown, refusesUnread {
            result.append(BootSecurityIssue(kind: .processSandboxUnread, detail: processSandboxSummary,
                                            fix: BootSecurityIssue.Kind.processSandboxUnread.fix))
        }
        if hardeningEnforced {
            result += hardeningIssues
        }
        return result
    }

    /// `servingRefusals` that a service launchd starts from this executable
    /// meets too: every one but this process's own integrity, which depends on
    /// how this process was started. The service checks its own before it
    /// serves (`ProviderLoop.holdWithoutDarkbloomServing`).
    public var serviceInstallRefusals: [BootSecurityIssue] {
        servingRefusals.filter { $0.kind != .processIntegrity }
    }

    /// What `hardening` says is wrong; an unread one, all of it.
    private var hardeningIssues: [BootSecurityIssue] {
        (hardening ?? ServingHardening(ipcPolicy: nil, inheritedExposingHandler: nil,
                                       integrity: ProcessIntegrity.Reading())).issues
    }

    /// Serving refusals first, then the advisory ones: an unanswered sandbox
    /// check, the macOS version and, where `hardeningEnforced` is false, what a
    /// read `hardening` found.
    public var issues: [BootSecurityIssue] {
        var result = servingRefusals
        if processSandbox == .unknown, !refusesUnread {
            result.append(BootSecurityIssue(
                kind: .processSandbox,
                detail: processSandboxSummary,
                fix: "Run `\(BuildEnvironment.current.cliName) doctor` again; if it still can't be checked, update macOS."
            ))
        }
        if macOSVerdict == .warn {
            result.append(BootSecurityIssue(kind: .macOS, detail: macOSSummary, fix: BootSecurityIssue.Kind.macOS.fix))
        }
        if !hardeningEnforced, let hardening {
            result += hardening.issues
        }
        return result
    }

    private var sipFix: String {
        guard let sipConfiguration else {
            switch sip {
            case .unavailable, .unrecognized:
                return "Run `csrutil status`; if it still cannot report SIP, "
                    + "run `\(BuildEnvironment.current.cliName) doctor`."
            case .enabled, .enabledWithCustomConfiguration, .disabled:
                return Self.recoveryOSFix("`csrutil enable`")
            }
        }
        return Self.recoveryOSFix(sipConfiguration.relaxesAuthenticatedRoot
            ? "`csrutil enable` and `csrutil authenticated-root enable`" : "`csrutil enable`")
    }

    private static func recoveryOSFix(_ commands: String) -> String {
        "In recoveryOS, run \(commands), then restart."
    }
}

extension SIPStatus {
    public var summary: String {
        switch self {
        case .enabled:
            return "enabled (full protection)"
        case .disabled:
            return "disabled"
        case .enabledWithCustomConfiguration(let disabledProtections):
            let disabled = disabledProtections.isEmpty
                ? "" : "; off: \(disabledProtections.joined(separator: ", "))"
            return "custom configuration, not the default\(disabled)"
        case .unavailable(let reason):
            return "could not determine (\(reason))"
        case .unrecognized:
            return "could not interpret csrutil output"
        }
    }

    public var telemetryValue: String {
        switch self {
        case .enabled: return "enabled"
        case .disabled: return "disabled"
        case .enabledWithCustomConfiguration: return "custom_configuration"
        case .unavailable: return "unavailable"
        case .unrecognized: return "unrecognized"
        }
    }
}
