import DarkbloomProcessHardening
import Foundation
import Testing
@testable import ProviderCore

/// A release signs the cluster worker with a parent launch constraint, so the kernel starts it only from the
/// provider's own executable (`scripts/sign-cluster-helpers.sh`). A signed provider launches a worker only if both
/// its file and the image the kernel validated for the suspended child carry that constraint. Ad hoc copies of
/// `/bin/echo` stand in for the worker: one constrained to a parent every signed process satisfies, one with no
/// constraint, and one constrained to the release provider, which this test process is not.
@Suite("Cluster worker launch constraints", .serialized)
struct DistributedInstalledLaunchConstraintTests {
    /// A fixed reading: the whole embedded signature of an ad hoc executable signed on macOS 27 with
    /// `--launch-constraint-parent` (`{"signing-identifier": "io.test.parent"}`). Its slots: the code directory at
    /// 0x2c, the requirements at 0x21a, the parent constraint (slot 9) at 0x226 and the signature slot at 0x286.
    static let fixedSignature: [UInt8] = hex(
        "fade0cc00000028e00000004000000000000002c000000020000021a00000009000002260001000000000286fade0c02000001ee00020500" +
        "000100020000018e000000600000000900000003000081902002000e00000000000000000000000000000000000000000000000000000000" +
        "0000000000000000000040000000000000000001001b000000000000696f2e746573742e6368696c6400b449fc035bc7cdb84dda6b47d098" +
        "f77d611872f2810038a79e70599755671f1c0000000000000000000000000000000000000000000000000000000000000000000000000000" +
        "0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
        "0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000" +
        "000000000000000000000000000000000000000000000000000000000000000000000000000000000000987920904eab650e75788c054aa0" +
        "b0524e6a80bfc71aa32df8d237a61743f9860000000000000000000000000000000000000000000000000000000000000000e8232b023373" +
        "183f63c8e496e2ae3a071cc8d0f0deb08a3fe9dcf6e4cb739b1a76a108ed18234d197657624d8d57c7270fec562a46b51b2339814fe63ff8" +
        "39b5b3bc662d934872ef84451de29d51113a0efbceefe14f92bfbd50d7d73b60f35ffade0c010000000c00000000fade8181000000607056" +
        "020101b05130090c046363617402010030090c04636f6d70020101302e0c0472657173b02630240c127369676e696e672d6964656e746966" +
        "6965720c0e696f2e746573742e706172656e7430090c0476657273020101fade0b0100000008")

    struct Bench {
        let root: URL
        let any: URL, plain: URL, provider: URL

        init() throws {
            guard let real = realpath(NSTemporaryDirectory(), nil) else { throw POSIXError(.ENOENT) }
            defer { free(real) }
            root = URL(fileURLWithPath: String(cString: real)).appendingPathComponent("launch-constraint-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            any = try Self.echo(root, "any-parent", constraint: ["validation-category": ["$gte": 1]])
            plain = try Self.echo(root, "plain", constraint: nil)
            provider = try Self.echo(root, "provider-parent",
                                     constraint: ["team-identifier": "SLDQ2GJ6TL", "signing-identifier": "io.darkbloom.provider"])
        }

        static func echo(_ root: URL, _ name: String, constraint: [String: Any]?) throws -> URL {
            let file = root.appendingPathComponent(name)
            // `/bin/echo` is universal; a shipped executable, and so `LaunchConstraints.file(at:)`, is thin.
            #if arch(arm64)
            let slice = "arm64e"
            #else
            let slice = "x86_64"
            #endif
            try run("/usr/bin/lipo", ["/bin/echo", "-thin", slice, "-output", file.path])
            var arguments = ["--force", "--sign", "-", "--identifier", "test.\(name)"]
            if let constraint {
                let plist = root.appendingPathComponent("\(name).plist")
                try PropertyListSerialization.data(fromPropertyList: constraint, format: .xml, options: 0).write(to: plist)
                arguments += ["--launch-constraint-parent", plist.path]
            }
            try run("/usr/bin/codesign", arguments + [file.path])
            return file
        }

        static func run(_ tool: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw POSIXError(.ENOEXEC) }
        }

        /// Runs `file`, checking the suspended child first: its image must be the file's and carry `constraints`.
        func run(_ file: URL, constraints: LaunchConstraints) throws -> Data {
            let deadline = DispatchTime.now().uptimeNanoseconds + 20_000_000_000
            let images = try DistributedInstalledFiles.digest(file, maximumBytes: 64 << 20, executable: true,
                                                             deadline: deadline).identity.codeDirectoryHashes
            return try DistributedCapabilityProbe.run(executable: file, arguments: ["ran"], deadline: deadline,
                maximumOutputBytes: 64, verifyLaunched: { pid in
                    try DistributedInstalledLaunchImage.require(pid: pid, expected: images, constraints: constraints)
                })
        }
    }

    static func hex(_ text: String) -> [UInt8] {
        stride(from: 0, to: text.count, by: 2).map {
            UInt8(text[text.index(text.startIndex, offsetBy: $0)..<text.index(text.startIndex, offsetBy: $0 + 2)], radix: 16)!
        }
    }

    @Test func aSignatureNamesItsConstraintSlots() {
        #expect(LaunchConstraints.inSignature(Self.fixedSignature) == .parent)
        #expect(LaunchConstraints.inSignature(Self.fixedSignature)?.names == ["parent"])
        // A constraint slot whose blob is something else, or does not fit the signature, is unreadable.
        var wrongMagic = Self.fixedSignature
        wrongMagic.replaceSubrange(0x226..<0x22a, with: Self.hex("fade0c01"))
        #expect(LaunchConstraints.inSignature(wrongMagic) == nil)
        var oversized = Self.fixedSignature
        oversized.replaceSubrange(0x22a..<0x22e, with: Self.hex("00001000"))
        #expect(LaunchConstraints.inSignature(oversized) == nil)
        // Without that slot (renumbered to an unknown one) the signature carries none.
        var renumbered = Self.fixedSignature
        renumbered.replaceSubrange(0x1c..<0x20, with: Self.hex("00000020"))
        #expect(LaunchConstraints.inSignature(renumbered) == [])
        #expect(LaunchConstraints.inSignature(Array(Self.fixedSignature.prefix(16))) == nil)
        #expect(LaunchConstraints.inSignature([]) == nil)
        #expect(LaunchConstraints([.process, .parent, .responsible, .library]).names == ["self", "parent", "responsible", "library"])
    }

    @Test func theFileAndTheRunningImageReportTheParentConstraint() throws {
        let bench = try Bench(); defer { try? FileManager.default.removeItem(at: bench.root) }
        #expect(LaunchConstraints.file(at: bench.any.path) == .parent)
        #expect(LaunchConstraints.file(at: bench.plain.path) == [])
        #expect(LaunchConstraints.file(at: bench.root.appendingPathComponent("any-parent.plist").path) == nil)
        // This process: the test runner carries none, and the kernel's copy of its signature is readable.
        #expect(LaunchConstraints.current == [])
        #expect(LaunchConstraints.running(pid: -1) == nil)
    }

    @Test func aWorkerIsLaunchedOnlyWhenItsRunningImageCarriesTheConstraint() throws {
        let bench = try Bench(); defer { try? FileManager.default.removeItem(at: bench.root) }
        #expect(try bench.run(bench.any, constraints: .parent) == Data("ran\n".utf8))
        #expect(try bench.run(bench.plain, constraints: []) == Data("ran\n".utf8))
        #expect(throws: (any Error).self) { try bench.run(bench.plain, constraints: .parent) }
    }

    @Test func theKernelRefusesAParentTheConstraintDoesNotName() throws {
        let bench = try Bench(); defer { try? FileManager.default.removeItem(at: bench.root) }
        let child = Process()
        child.executableURL = bench.provider
        child.arguments = ["ran"]
        child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
        do {
            try child.run()
            child.waitUntilExit()
        } catch {
            return // Some releases fail the spawn itself instead of killing the child.
        }
        let refused = child.terminationReason == .uncaughtSignal && child.terminationStatus == SIGKILL
        // A Mac at its default System Integrity Protection enforces launch constraints. A virtual machine with SIP
        // disabled (some CI images) does not, and the child runs; the release lane's `sign-cluster-helpers.sh
        // --verify` judges the final worker against a control for the same reason.
        if try Self.integrityProtectionEnabled() {
            #expect(refused)
        } else {
            #expect(refused || (child.terminationReason == .exit && child.terminationStatus == 0))
        }
    }

    static func integrityProtectionEnabled() throws -> Bool {
        let status = Process(), output = Pipe()
        status.executableURL = URL(fileURLWithPath: "/usr/bin/csrutil")
        status.arguments = ["status"]
        status.standardOutput = output; status.standardError = FileHandle.nullDevice
        try status.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        status.waitUntilExit()
        return text.contains("System Integrity Protection status: enabled.")
    }

    @Test func onlyTheWorkerTakesALaunchConstraint() {
        #expect(DistributedInstalledHelper.worker.launchConstraints == .parent)
        #expect(DistributedInstalledHelper.owner.launchConstraints == [])
        #expect(DistributedInstalledHelper.planner.launchConstraints == [])
    }
}
