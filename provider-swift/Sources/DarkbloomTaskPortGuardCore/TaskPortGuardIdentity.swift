import DarkbloomSigningIdentity
import Foundation

/// The fixed names of the task port guard: the root helper that answers
/// Endpoint Security's task-port authorization events for the provider, and
/// the heartbeat it sends the provider. Install-environment independent on
/// purpose, like the fan helper's: one guard protects every Darkbloom
/// provider on the Mac, dev and production alike.
public enum TaskPortGuardIdentity {
    /// The guard's code-signing identifier.
    public static let helperIdentifier = "io.darkbloom.task-port-guard"
    /// Where the installed guard runs from, root-owned like the fan helper.
    public static let helperPath = "/Library/PrivilegedHelperTools/io.darkbloom.task-port-guard"
    /// The heartbeat socket's directory: created by the guard as root, mode
    /// 0755, so no other user can place a socket of their own at the path.
    public static let socketDirectory = "/var/run/io.darkbloom.task-port-guard"
    public static let socketPath = socketDirectory + "/heartbeat.sock"

    /// Apple's entitlement for an Endpoint Security client. Without it
    /// `es_new_client` refuses, and the guard only reports.
    public static let endpointSecurityEntitlement = "com.apple.developer.endpoint-security.client"

    /// Signing identifiers of the processes the guard protects: the provider
    /// (the app and its CLI share one identifier) and the cluster worker it
    /// launches for a rank (`scripts/sign-cluster-helpers.sh`). Each counts
    /// only with Darkbloom's team ID.
    public static let protectedSigningIDs: Set<String> = [
        "io.darkbloom.provider",
        "io.darkbloom.darkbloom-cluster-worker",
    ]

    /// The provider's signing identifier, which the guard requires of a
    /// heartbeat peer.
    public static let providerIdentifier = "io.darkbloom.provider"

    public static var helperRequirement: String {
        DarkbloomSigningIdentity.requirement(identifier: helperIdentifier)
    }

    public static var providerRequirement: String {
        DarkbloomSigningIdentity.requirement(identifier: providerIdentifier)
    }

    public static var policy: TaskPortGuardPolicy {
        TaskPortGuardPolicy(teamID: DarkbloomSigningIdentity.teamID, protectedSigningIDs: protectedSigningIDs)
    }
}
