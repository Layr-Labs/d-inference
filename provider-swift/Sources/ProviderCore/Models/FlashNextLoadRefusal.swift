import Foundation

/// Flash-Next traps during GDN preparation with either table residency. Keep
/// this separate from Qwen4 MoE and from the network's memory-budget policy.
public struct FlashNextLoadRefusal: LocalizedError, Equatable {
    public static let code = "model_load_refused_unsupported"
    public static let message = "Flash-Next is unavailable in this version. Select another model."
    public var errorDescription: String? { "\(Self.code): \(Self.message)" }

    // Tests may tighten the debug build. No override can relax a release build.
    @TaskLocal static var simulateRelease = false

    public static var enforced: Bool { ServiceLaunchCheck.enforcedInThisBuild || simulateRelease }

    public static func blocks(_ id: String?, type: String? = nil) -> Bool {
        enforced && Qwen4NetworkPolicy.isFlashNext(modelID: id, modelType: type)
    }

    public static func check(_ id: String?, type: String? = nil) throws {
        if blocks(id, type: type) { throw Self() }
    }

    /// Inspect declarations only. Empty selection means discover the local
    /// snapshots; an absent cache is not evidence of a refused selection.
    public static func onlyRefused(_ selected: [String], config: ProviderConfig, path: URL) -> Bool {
        guard enforced else { return false }
        let directory = try? ConfigManager.modelCacheDirectory(in: config, relativeTo: path)
        let environment = ProcessInfo.processInfo.environment
        var ids = selected
        if ids.isEmpty {
            let root = ModelScanner.resolveCache(configuredDirectory: directory).url
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return false }
            ids = names.filter { $0.hasPrefix("models--") }.map {
                String($0.dropFirst("models--".count)).replacingOccurrences(of: "--", with: "/")
            }
            if Qwen4LocalModelPath.isConfigured(environment: environment) { ids.append(ModelMediaPolicy.ownedQwen4ModelID) }
        }
        var refused = false
        for id in ids {
            if blocks(id) { refused = true; continue }
            guard let snapshot = ModelScanner.resolveLocalPath(modelID: id, environment: environment,
                configuredDirectory: directory) else {
                if selected.isEmpty { continue }
                return false
            }
            if selected.isEmpty && !ModelScanner.isMLXModel(snapshotDir: snapshot, modelName: id) { continue }
            guard blocks(id, type: ModelScanner.declaredModelType(at: snapshot)) else { return false }
            refused = true
        }
        return refused
    }

    /// Direct benchmark loaders bypass the serving factory. Check the actual
    /// declaration too, since a local directory can have an unrelated name.
    public static func checkBenchmark(_ id: String, directory: URL) throws {
        guard enforced else { return }
        try check(id)
        guard let type = ModelScanner.declaredModelType(at: directory) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try check(id, type: type)
    }
}
