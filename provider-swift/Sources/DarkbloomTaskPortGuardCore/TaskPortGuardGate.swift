import Darwin
import Foundation
import Security

/// The installed guard, read from its signature at `TaskPortGuardIdentity.helperPath`.
public enum TaskPortGuardInstallation: Sendable, Equatable {
    case absent
    /// Darkbloom's guard, signed without Apple's Endpoint Security entitlement:
    /// it can't create a client, so it only reports.
    case withoutEntitlement
    /// Darkbloom's guard, signed with the entitlement: release network serving
    /// requires its heartbeat.
    case entitled
    /// Something is at the path that can't be read as Darkbloom's guard.
    case unreadable(String)

    /// Reads the file at `path`: its Darkbloom guard signature (`requirement`)
    /// and the entitlements that signature seals.
    public static func read(path: String = TaskPortGuardIdentity.helperPath,
                            requirement: String = TaskPortGuardIdentity.helperRequirement) -> Self {
        var metadata = stat()
        guard lstat(path, &metadata) == 0 else {
            return errno == ENOENT ? .absent : .unreadable("cannot read it (errno \(errno))")
        }
        guard metadata.st_mode & S_IFMT == S_IFREG else { return .unreadable("not a regular file") }
        guard metadata.st_uid == 0, metadata.st_mode & (S_IWGRP | S_IWOTH) == 0 else {
            return .unreadable("not owned by root, or writable by others")
        }
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code else { return .unreadable("no code signature") }
        var requirementRef: SecRequirement?
        guard SecRequirementCreateWithString(requirement as CFString, [], &requirementRef) == errSecSuccess,
              let requirementRef else { return .unreadable("invalid requirement") }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        guard SecStaticCodeCheckValidity(code, flags, requirementRef) == errSecSuccess else {
            return .unreadable("not signed as Darkbloom's guard")
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information)
                == errSecSuccess,
              let dictionary = information as? [String: Any] else { return .unreadable("signing information unread") }
        let entitlements = dictionary[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        return entitlements?[TaskPortGuardIdentity.endpointSecurityEntitlement] as? Bool == true
            ? .entitled : .withoutEntitlement
    }
}

/// What the guard means for network serving right now.
public enum TaskPortGuardStatus: Sendable, Equatable {
    /// The guard is answering for the provider: serving may go on.
    case active(deniedControl: UInt64, deniedRead: UInt64)
    /// Not required: reported only. Serving goes on.
    case off(String)
    /// Required and missing: release network serving refuses.
    case refused(String)

    public var refusesServing: Bool {
        if case .refused = self { return true }
        return false
    }

    public var detail: String {
        switch self {
        case .active(let control, let read):
            return "active: \(control) control and \(read) read port request(s) for the provider denied"
        case .off(let reason), .refused(let reason):
            return reason
        }
    }
}

public enum TaskPortGuardGate {
    /// The guard is required only once an entitled guard is installed, and
    /// only in a release build (`enforced`). A guard installed but unreadable
    /// counts as required: an unread fact fails closed.
    public static func evaluate(installation: TaskPortGuardInstallation, heartbeat: TaskPortGuardHeartbeat?,
                                failure: String? = nil, enforced: Bool) -> TaskPortGuardStatus {
        let missing: String
        switch installation {
        case .absent:
            return .off("not installed; reported only until Apple grants the Endpoint Security entitlement")
        case .withoutEntitlement:
            return .off("installed without Apple's Endpoint Security entitlement; reported only")
        case .unreadable(let reason):
            missing = "the installed guard can't be read (\(reason))"
        case .entitled:
            switch heartbeat {
            case let heartbeat? where heartbeat.endpointSecurity == .active:
                return .active(deniedControl: heartbeat.deniedControl, deniedRead: heartbeat.deniedRead)
            case let heartbeat?:
                missing = "the guard's Endpoint Security client is not running (\(heartbeat.endpointSecurity.rawValue))"
            case nil:
                missing = "no heartbeat from the guard" + (failure.map { " (\($0))" } ?? "")
            }
        }
        return enforced ? .refused(missing) : .off(missing + "; not enforced in this build")
    }
}
