import DarkbloomProcessHardening
import Darwin
import Foundation
import Security

@_silgen_name("csops")
private func csops(_ pid: pid_t, _ operation: UInt32, _ buffer: UnsafeMutableRawPointer?, _ size: Int) -> Int32

/// Binds a launched child to the executable bytes that were verified.
///
/// A file is verified by path and then executed by path, so the same user
/// could replace it in between. The kernel fixes the image's CodeDirectory at
/// exec and enforces it page by page, so a child whose running cdhash is one
/// derived from the verified bytes runs exactly those bytes. Launchers call
/// this with the identifier of a child spawned suspended, before it has run
/// any instruction (`ClusterChildProcess`); a refusal kills the child.
enum DistributedInstalledLaunchImage {
    static func verifier(expected: Set<Data>) throws -> @Sendable (pid_t) throws -> Void {
        guard !expected.isEmpty else {
            throw ClusterConfigurationError.invalid("The installed executable has no code signature to launch")
        }
        return { pid in try require(pid: pid, expected: expected) }
    }

    /// Called on the suspended child; a child that already exited is refused.
    /// Code Signing Services must find it valid (and, given one, satisfying
    /// `requirement`: `DistributedInstalledHelperSignature`), and both the
    /// kernel's cdhash of the running image (`CS_OPS_CDHASH`) and the one
    /// Code Signing Services reports must be expected. The kernel's own value
    /// is required because the reported one is read from the file on disk.
    /// The image the kernel validated must moreover carry `constraints`
    /// (`LaunchConstraints.running`): the launch constraints the kernel had
    /// AMFI enforce when it started the child.
    static func require(pid: pid_t, expected: Set<Data>, requirement text: String? = nil,
                        constraints: LaunchConstraints = []) throws {
        var code: SecCode?
        var information: CFDictionary?
        var requirement: SecRequirement?
        if let text, SecRequirementCreateWithString(text as CFString, [], &requirement) != errSecSuccess || requirement == nil {
            throw ClusterConfigurationError.invalid("The launched executable is not the verified installed one")
        }
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary,
                                             [], &code) == errSecSuccess, let code,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess,
              SecCodeCopySigningInformation(unsafeBitCast(code, to: SecStaticCode.self),
                                            SecCSFlags(rawValue: kSecCSDynamicInformation), &information) == errSecSuccess,
              let reported = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              expected.contains(reported), let running = kernelHash(pid), expected.contains(running),
              constraints.isEmpty || LaunchConstraints.running(pid: pid)?.isSuperset(of: constraints) == true else {
            throw ClusterConfigurationError.invalid("The launched executable is not the verified installed one")
        }
    }

    private static let csOpsCDHash: UInt32 = 5
    static func kernelHash(_ pid: pid_t) -> Data? {
        var hash = [UInt8](repeating: 0, count: DistributedInstalledCodeDirectory.hashBytes)
        guard csops(pid, csOpsCDHash, &hash, hash.count) == 0 else { return nil }
        return Data(hash)
    }
}
