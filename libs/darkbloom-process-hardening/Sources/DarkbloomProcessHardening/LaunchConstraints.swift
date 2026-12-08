import Darwin
import Foundation

/// Which launch constraints a code signature carries: the self, parent and
/// responsible-process constraints and the library constraint, each a blob in
/// its own slot of the signature (`CSSLOT_LAUNCH_CONSTRAINT_SELF` ...
/// `CSSLOT_LIBRARY_CONSTRAINT`, magic `CSMAGIC_EMBEDDED_LAUNCH_CONSTRAINT`;
/// xnu osfmk/kern/cs_blobs.h). The kernel asks AMFI to evaluate the launch
/// constraints of every image it executes, before the image runs
/// (`mac_proc_check_launch_constraints`, xnu security/mac_process.c, called
/// from `exec_mach_imgact`, bsd/kern/kern_exec.c); an unsatisfied one ends the
/// exec. The code directory hashes each slot, so a signature's cdhash fixes its
/// constraints.
///
/// This reads which slots are present, not what they require: the release lane
/// checks their content (`scripts/provider-signing-validation.py
/// launch-constraints`), and only that lane signs with the Developer ID.
public struct LaunchConstraints: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// Slot 8: what the executable itself must satisfy.
    public static let process = LaunchConstraints(rawValue: 1 << 0)
    /// Slot 9: what the process that starts it (its original parent) must satisfy.
    public static let parent = LaunchConstraints(rawValue: 1 << 1)
    /// Slot 10: what its responsible process must satisfy.
    public static let responsible = LaunchConstraints(rawValue: 1 << 2)
    /// Slot 11: what every library it loads must satisfy.
    public static let library = LaunchConstraints(rawValue: 1 << 3)

    /// The names the startup record and the release lane use, in slot order.
    public var names: [String] {
        Self.slots.compactMap { contains($0.constraint) ? $0.name : nil }
    }

    private static let slots: [(slot: UInt32, constraint: LaunchConstraints, name: String)] = [
        (8, .process, "self"), (9, .parent, "parent"), (10, .responsible, "responsible"), (11, .library, "library"),
    ]
    private static let superBlobMagic: UInt32 = 0xfade_0cc0
    private static let constraintMagic: UInt32 = 0xfade_8181

    /// The constraints in an embedded signature (`CS_SuperBlob`, big-endian), or
    /// nil when it is not one. A constraint slot whose blob is not a constraint
    /// blob, or does not fit the signature, makes the signature unreadable.
    public static func inSignature(_ bytes: [UInt8]) -> LaunchConstraints? {
        func word(_ offset: Int) -> UInt32? {
            guard offset >= 0, offset <= bytes.count - 4 else { return nil }
            return bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }
        guard word(0) == superBlobMagic, let length = word(4), let count = word(8),
              Int(length) <= bytes.count, 12 + Int(count) * 8 <= Int(length) else { return nil }
        var found: LaunchConstraints = []
        for index in 0..<Int(count) {
            guard let slot = word(12 + index * 8), let offset = word(16 + index * 8).map(Int.init) else { return nil }
            guard let known = Self.slots.first(where: { $0.slot == slot }) else { continue }
            guard word(offset) == constraintMagic, let size = word(offset + 4),
                  size >= 8, offset + Int(size) <= Int(length) else { return nil }
            found.insert(known.constraint)
        }
        return found
    }

    /// The constraints of the image the kernel validated for `pid` and enforces
    /// (`CS_OPS_BLOB`, open to any caller: xnu bsd/kern/kern_proc.c `csops_internal`),
    /// or nil when it cannot be read (no valid signature, no such process).
    public static func running(pid: pid_t) -> LaunchConstraints? {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2) /* RTLD_DEFAULT */, "csops") else { return nil }
        let csops = unsafeBitCast(symbol, to: CodeSigningOperation.self)
        // The kernel copies only the 8-byte header when the buffer is short; its length field says what to ask for.
        var header = [UInt8](repeating: 0, count: 8)
        let first = csops(pid, csOpsBlob, &header, header.count)
        guard first == 0 || errno == ERANGE else { return nil }
        let length = header[4..<8].reduce(0) { $0 << 8 | Int($1) }
        guard (12...64 << 20).contains(length) else { return nil }
        var blob = [UInt8](repeating: 0, count: length)
        guard csops(pid, csOpsBlob, &blob, blob.count) == 0 else { return nil }
        return inSignature(blob)
    }

    /// This process's own constraints, as the kernel holds them.
    public static var current: LaunchConstraints? { running(pid: getpid()) }

    private typealias CodeSigningOperation = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
    private static let csOpsBlob: UInt32 = 10

    /// The constraints of the embedded signature of the thin 64-bit Mach-O file
    /// at `path` (every shipped executable is one), or nil when it has none or
    /// is not one. Read from the file: a launcher compares the running image's
    /// cdhash with the file's before it trusts this (`running(pid:)` reads the
    /// kernel's own copy).
    public static func file(at path: String) -> LaunchConstraints? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 32), header.count == 32,
              header.prefix(4).elementsEqual([0xcf, 0xfa, 0xed, 0xfe]) /* MH_MAGIC_64 */ else { return nil }
        func little(_ data: Data, _ offset: Int) -> Int {
            data[data.startIndex + offset..<data.startIndex + offset + 4].reversed().reduce(0) { $0 << 8 | Int($1) }
        }
        let commandsSize = little(header, 20)
        guard (1...1 << 20).contains(commandsSize), let commands = try? handle.read(upToCount: commandsSize),
              commands.count == commandsSize else { return nil }
        var offset = 0
        while offset + 16 <= commands.count {
            let command = little(commands, offset), size = little(commands, offset + 4)
            guard size >= 8, offset + size <= commands.count else { return nil }
            if command == 0x1d /* LC_CODE_SIGNATURE */ {
                let start = little(commands, offset + 8), length = little(commands, offset + 12)
                guard (12...64 << 20).contains(length), (try? handle.seek(toOffset: UInt64(start))) != nil,
                      let signature = try? handle.read(upToCount: length), signature.count == length else { return nil }
                return inSignature([UInt8](signature))
            }
            offset += size
        }
        return nil
    }
}
