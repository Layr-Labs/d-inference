import Foundation
public protocol ClusterEdgeSecretVault: AnyObject {}
public enum DistributedInstalledLinkSecret {
    public typealias Vaults = (URL) -> (any ClusterEdgeSecretVault)?
    public static let installVaults: Vaults = { _ in nil }
}
