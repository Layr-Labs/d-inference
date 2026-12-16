import Foundation
import DarkbloomClusterSecurity

enum UpdateError: Error, Sendable {
    case lockBusy(String, TimeInterval?)
    case lockFailed(String)
}

public struct ReleaseInfo: Sendable {
    public let version: String
    public let platform: String
    public let url: String
    public let bundleHash: String
    public let binaryHash: String?
    public let metallibHash: String?

    public init(version: String, platform: String, url: String, bundleHash: String,
                binaryHash: String? = nil, metallibHash: String? = nil) {
        self.version = version
        self.platform = platform
        self.url = url
        self.bundleHash = bundleHash
        self.binaryHash = binaryHash
        self.metallibHash = metallibHash
    }
}

public struct ProviderLaunchSnapshot: Codable, Sendable, Equatable {
    public init() {}
    public func provesLaunch(after baseline: ProviderLaunchSnapshot?) -> Bool { false }
}

public struct ProcessIdentity: Codable, Sendable, Equatable {
    public let pid: Int32
    public static func current() -> ProcessIdentity { ProcessIdentity(pid: getpid()) }
}

public enum ProviderInstanceHolder {
    public static let operation = "provider-instance"
    public enum Kind: String, Sendable { case singleMac, clusterMember, unknown }
    public struct Holder: Sendable {
        public let pid: Int32
        public let kind: Kind
    }
    public static func kind(of pid: Int32) -> Kind { .unknown }
    public static func clause(_ holder: Holder) -> String { "provider process \(holder.pid) is running" }
}

enum ClusterLinkKeyRollback {
    static func keep(installRoot: URL, restoring version: String, vault: (any ClusterEdgeSecretVault)?) -> [String] { [] }
    static func pairingDirectory(installRoot: URL) -> URL {
        installRoot.appendingPathComponent("cluster-pairing", isDirectory: true)
    }
}

enum DarkbloomCodeSignature {
    static let teamID = "SLDQ2GJ6TL"
    static let bundleIdentifier = "io.darkbloom.provider"
    static let designatedRequirement = "anchor apple generic"
    enum Policy: Sendable, Equatable { case darkbloomProduction, darkbloomFanHelper, structuralForIsolatedTest }
    static func verify(_ target: URL, deep: Bool, policy: Policy = .darkbloomProduction) throws {
        throw NSError(domain: "DarkbloomCodeSignature", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "codesign verification is stubbed in this harness"])
    }
}

enum FanHelperCapabilityVerifier {
    static func verify(app: URL, executable: URL, signaturePolicy: DarkbloomCodeSignature.Policy) throws {}
}

public struct SelfUpdater: Sendable {
    public struct StagedBundle: Sendable {
        public let stagingRoot: URL
        let extractedApp: URL
        let installDir: URL
        let release: ReleaseInfo
        let stagedTreeHash: String
        public func discard() { try? FileManager.default.removeItem(at: stagingRoot) }
    }

    let installRootOverride: URL?
    let verifyCodeSignatures: Bool
    let currentVersion: String
    let clock: @Sendable () -> Double
    let recoveryFaultInjector: @Sendable (UpdateRecoveryStore.FaultPoint) throws -> Void

    init(coordinatorBaseURL: String = "http://127.0.0.1:9",
                installRoot: URL,
                verifyCodeSignatures: Bool = false,
                currentVersion: String,
                now: @escaping @Sendable () -> Double = { 100 },
                faultInjector: @escaping @Sendable (UpdateRecoveryStore.FaultPoint) throws -> Void = { _ in }) {
        self.installRootOverride = installRoot
        self.verifyCodeSignatures = verifyCodeSignatures
        self.currentVersion = currentVersion
        self.clock = now
        self.recoveryFaultInjector = faultInjector
    }

    var installRoot: URL { installRootOverride! }
    func now() -> Double { clock() }

    func makeStore() -> UpdateRecoveryStore {
        UpdateRecoveryStore(installRoot: installRoot, verifyCodeSignatures: verifyCodeSignatures,
                            faultInjector: recoveryFaultInjector)
    }

    func beginUpdateSession(operation: String, timeout: TimeInterval = 0) throws -> UpdateSession {
        let store = makeStore()
        let lock: UpdateProcessLock
        do {
            lock = try UpdateProcessLock.acquire(at: store.lockPath, operation: operation, timeout: timeout)
        } catch UpdateProcessLock.LockError.busy(let owner) {
            throw UpdateError.lockBusy(owner?.operation ?? "unknown", timeout)
        } catch {
            throw UpdateError.lockFailed("\(error)")
        }
        return UpdateSession(processLock: lock, store: store)
    }

    static func isNewer(latest: String, current: String) -> Bool {
        if let l = SemanticVersion(latest), let c = SemanticVersion(current) { return l > c }
        return latest != current
    }
}
