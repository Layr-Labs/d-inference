import Foundation

/// The single-Mac provider job as its arguments say it serves, and its rewrite to the saved choice: the background
/// service always serves `[local] mode`, so `restart` and `update` bring back that choice, never the way an earlier
/// build or start left the job.
extension LaunchAgent {
    /// What the installed single-Mac job serves, and with what.
    public struct ServingJob: Equatable, Sendable {
        public var binaryPath: String
        public var mode: LocalSettings.Mode
        public var models: [String]
        public var allModels: Bool
        public var configPath: String?
        public var coordinatorURL: String?
        public var port: UInt16?
        public var bind: String?
        public var noAuth: Bool

        /// The job of a single-Mac `start` argv (`isSingleMacStartJob`); nil for any other.
        public init?(arguments: [String]) {
            guard LaunchAgent.isSingleMacStartJob(arguments) else { return nil }
            func values(_ flag: String) -> [String] {
                arguments.indices.compactMap { arguments[$0] == flag && $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
            }
            binaryPath = arguments[0]
            mode = arguments.contains("--local") ? .local : arguments.contains("--local-endpoint") ? .both : .network
            models = values("--model")
            allModels = arguments.contains("--all")
            configPath = values("--config").last
            coordinatorURL = values("--coordinator-url").last
            port = values("--port").last.flatMap { UInt16($0) }
            bind = values("--bind").last
            noAuth = arguments.contains("--no-auth")
        }
    }

    /// An empty result means discovery. A managed network job may pin that
    /// choice explicitly, even when the installed argv still names models.
    public static func effectiveModels(named: [String], saved: [String], all: Bool, pinned: Bool) -> [String] {
        if pinned { return saved }
        if !named.isEmpty { return named }
        return all ? [] : saved
    }

    /// Whether a network `start --foreground` serves the config's `[backend] enabled_models` instead of its `--model`s:
    /// only the process launchd actually runs ignores its stale baked argv, once the config at `configPath` names that
    /// key (`darkbloom switch` saves it there). A manually launched foreground command keeps explicit `--model`
    /// priority. `launchManaged` is asked only when the key is present.
    public static func usesPinnedModelSelection(configPath: URL, launchManaged: @autoclosure () -> Bool) -> Bool {
        guard let content = try? String(contentsOf: configPath, encoding: .utf8),
              tomlKeyPresent(content, section: "backend", key: "enabled_models") else { return false }
        return launchManaged()
    }

    /// Whether a job's argv is a single-Mac `start`: neither a cluster member's (`--cluster-member`) nor a cluster
    /// session's (`--distributed`).
    static func isSingleMacStartJob(_ arguments: [String]) -> Bool {
        arguments.count >= 2 && arguments[1] == "start" && !isClusterMemberJob(arguments)
            && !arguments.contains("--distributed")
    }

    /// The installed job; nil without one, or for a job `ServingJob` doesn't read.
    public static func installedServingJob(at path: URL = plistPath()) -> ServingJob? {
        (try? servingJobPlist(at: path))?.job
    }

    /// `job`'s arguments to serve `mode`, its local API on `port` and `bind`: the same binary, models, config and
    /// coordinator (`coordinatorURL` when it names none), as `start` writes them.
    public static func programArguments(for job: ServingJob, serving mode: LocalSettings.Mode, port: UInt16,
                                        bind: String, coordinatorURL: String) -> [String] {
        let configPath = job.configPath.map { URL(fileURLWithPath: $0) }
        guard mode != .local else {
            return localProgramArguments(binaryPath: job.binaryPath, models: job.models, configPath: configPath,
                                         port: port, bind: bind, noAuth: job.noAuth)
        }
        return serviceProgramArguments(
            binaryPath: job.binaryPath, coordinatorURL: job.coordinatorURL ?? coordinatorURL, models: job.models,
            configPath: configPath,
            localEndpoint: LocalEndpointOptions(enabled: mode == .both, port: port, bind: bind, noAuth: job.noAuth))
    }

    /// Rewrites the installed job's arguments to serve `mode`, keeping every other key of its plist; false when they
    /// already do, or without a job this build reads (nothing written). The caller restarts it.
    @discardableResult
    public static func rewriteInstalledJob(serving mode: LocalSettings.Mode, port: UInt16, bind: String,
                                           coordinatorURL: String, at path: URL = plistPath()) throws -> Bool {
        guard let installed = try servingJobPlist(at: path) else { return false }
        let wanted = programArguments(for: installed.job, serving: mode, port: port, bind: bind,
                                      coordinatorURL: coordinatorURL)
        guard wanted != installed.arguments else { return false }
        var plist = installed.plist
        plist["ProgramArguments"] = wanted
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: path, options: .atomic)
        return true
    }

    /// The plist at `path`, its arguments and its job; nil without a file, or for a job `ServingJob` doesn't read.
    /// Throws when the file isn't a property list.
    private static func servingJobPlist(at path: URL) throws -> (plist: [String: Any], arguments: [String],
                                                                  job: ServingJob)? {
        guard let data = try? Data(contentsOf: path),
              let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let arguments = plist["ProgramArguments"] as? [String], let job = ServingJob(arguments: arguments)
        else { return nil }
        return (plist, arguments, job)
    }
}
