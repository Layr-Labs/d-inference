import Foundation
import ProviderCore

/// The owner's choices for `darkbloom sandbox setup` that reach the installer.
struct SandboxSetupOptions: Equatable, Sendable {
    var server = Sandbox.defaultServer
    var noBrowser = false
    var waitReady = false
    var linuxSlots: Int?
    var macOSSlots: Int?
    /// `--disk`: absolute paths, in the owner's order.
    var disks: [String] = []
}

/// The arguments of the add-on's installer: the verified app's own
/// `darkbloom-sandbox install --manifest <manifest> --server <server>`
/// (`SandboxBootstrap`). Every release setup installs
/// (`SandboxBootstrap.minimumVersion`) takes each option here.
enum SandboxInstaller {
    static let jsonProgressOption = "--json-progress"
    /// Checks this Mac and prints the add-on's slot plan, installing nothing.
    static let planOption = "--plan"
    /// A work disk (external drive), repeated per disk.
    static let diskOption = "--disk"

    /// `install`, the release's verified manifest and the service: what
    /// every run of the app's installer starts with.
    static func bootstrapArguments(_ release: SandboxBootstrap.Prepared) -> [String] {
        ["install", "--manifest", release.manifest.path, "--server", release.server]
    }

    /// The install's options. Setup has asked already, and the installer's
    /// stdin is closed.
    static func arguments(_ options: SandboxSetupOptions) -> [String] {
        var arguments = [jsonProgressOption, "--yes"]
        if options.noBrowser { arguments.append("--no-browser") }
        if options.waitReady { arguments.append("--wait-ready") }
        return arguments + sizingArguments(options)
    }

    /// The options that ask for the add-on's plan for the owner's slot
    /// counts and disks. No `--yes`: the plan installs nothing.
    static func planArguments(_ options: SandboxSetupOptions) -> [String] {
        [planOption, jsonProgressOption] + sizingArguments(options)
    }

    private static func sizingArguments(_ options: SandboxSetupOptions) -> [String] {
        var arguments: [String] = []
        if let linux = options.linuxSlots { arguments += ["--linux-slots", String(linux)] }
        if let macOS = options.macOSSlots { arguments += ["--macos-slots", String(macOS)] }
        return arguments + options.disks.flatMap { [diskOption, $0] }
    }
}
