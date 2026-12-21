import CryptoKit
import Foundation

final class ScriptedLaunchd: @unchecked Sendable {
    private let lock = NSLock()
    private var loadedLabels: Set<String> = []
    private var commands: [[String]] = []
    private var stderrByVerb: [String: String] = [:]
    private var statusByVerb: [String: Int32] = [:]
    private var failOnceVerbs: Set<String> = []
    var uptime: TimeInterval = 100
    var sleepIntervals: [TimeInterval] = []

    func reset() {
        lock.withLock {
            loadedLabels = []; commands = []; stderrByVerb = [:]; statusByVerb = [:]; failOnceVerbs = []; uptime = 100; sleepIntervals = []
        }
    }
    func preload(_ label: String) { lock.withLock { _ = loadedLabels.insert(label) } }
    func isLoaded(_ label: String) -> Bool { lock.withLock { loadedLabels.contains(label) } }
    var recorded: [[String]] { lock.withLock { commands } }
    func setFailure(verb: String, status: Int32, stderr: String, once: Bool = false) {
        lock.withLock {
            statusByVerb[verb] = status; stderrByVerb[verb] = stderr
            if once { _ = failOnceVerbs.insert(verb) } else { failOnceVerbs.remove(verb) }
        }
    }
    func clearFailure(_ verb: String) { lock.withLock { statusByVerb[verb] = nil; stderrByVerb[verb] = nil; failOnceVerbs.remove(verb) } }
    func advance(by interval: TimeInterval) { lock.withLock { uptime += interval; sleepIntervals.append(interval) } }
    var now: TimeInterval { lock.withLock { uptime } }

    private func label(fromTarget target: String) -> String {
        target.split(separator: "/").last.map(String.init) ?? target
    }
    private func labelFromPlist(_ path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let label = plist["Label"] as? String else { return nil }
        return label
    }

    func run(_ arguments: [String]) throws -> LaunchctlControl.Output {
        lock.withLock {
            commands.append(arguments)
            guard let verb = arguments.first else { return LaunchctlControl.Output(status: 2, stdout: "", stderr: "no verb") }
            if failOnceVerbs.contains(verb) {
                let status = statusByVerb[verb] ?? 1
                let stderr = stderrByVerb[verb] ?? "injected failure"
                failOnceVerbs.remove(verb)
                statusByVerb[verb] = nil
                stderrByVerb[verb] = nil
                if verb == "bootout", stderr.contains("3:") || stderr.lowercased().contains("no such process") {
                    let target = arguments.count > 1 ? arguments[1] : ""
                    loadedLabels.remove(label(fromTarget: target))
                }
                if verb == "bootstrap", stderr.lowercased().contains("already loaded"), arguments.count > 2,
                   let label = labelFromPlist(arguments[2]) {
                    loadedLabels.insert(label)
                }
                return LaunchctlControl.Output(status: status, stdout: "", stderr: stderr)
            }
            if let status = statusByVerb[verb], status != 0 {
                return LaunchctlControl.Output(status: status, stdout: "", stderr: stderrByVerb[verb] ?? "injected failure")
            }
            switch verb {
            case "print":
                let target = arguments.count > 1 ? arguments[1] : ""
                let label = label(fromTarget: target)
                if loadedLabels.contains(label) {
                    return LaunchctlControl.Output(status: 0, stdout: "service = { state = running }", stderr: "")
                }
                return LaunchctlControl.Output(status: 113, stdout: "", stderr: "Could not find service \"\(label)\" in domain for port")
            case "enable", "disable":
                return LaunchctlControl.Output(status: 0, stdout: "", stderr: "")
            case "bootstrap":
                let path = arguments.count > 2 ? arguments[2] : ""
                guard let label = labelFromPlist(path) else {
                    return LaunchctlControl.Output(status: 5, stdout: "", stderr: "Bootstrap failed: invalid plist")
                }
                if loadedLabels.contains(label) {
                    return LaunchctlControl.Output(status: 37, stdout: "", stderr: "Bootstrap failed: 5: Service is already loaded")
                }
                loadedLabels.insert(label)
                return LaunchctlControl.Output(status: 0, stdout: "", stderr: "")
            case "bootout":
                let target = arguments.count > 1 ? arguments[1] : ""
                let label = label(fromTarget: target)
                if loadedLabels.remove(label) != nil {
                    return LaunchctlControl.Output(status: 0, stdout: "", stderr: "")
                }
                return LaunchctlControl.Output(status: 113, stdout: "", stderr: "Boot-out failed: 3: No such process")
            case "kickstart":
                let target = arguments.last ?? ""
                let label = label(fromTarget: target)
                if loadedLabels.contains(label) {
                    return LaunchctlControl.Output(status: 0, stdout: "", stderr: "")
                }
                return LaunchctlControl.Output(status: 113, stdout: "", stderr: "Could not find service \"\(label)\" in domain for port")
            default:
                return LaunchctlControl.Output(status: 0, stdout: "", stderr: "")
            }
        }
    }
}

final class Checks: @unchecked Sendable {
    struct Entry: Encodable { let name: String; let ok: Bool; let detail: String }
    private var entries: [Entry] = []
    func expect(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        entries.append(Entry(name: name, ok: ok, detail: detail()))
    }
    var allPassed: Bool { entries.allSatisfy(\.ok) }
    var list: [Entry] { entries }
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
func fileSha(_ path: String) -> String {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return "missing" }
    return sha256Hex(data)
}
func readPlist(_ url: URL) -> [String: Any]? {
    guard let data = try? Data(contentsOf: url),
          let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
    return plist
}

struct ScenarioReceipt: Encodable {
    let name: String
    let status: String
    let checks: [Checks.Entry]
    let commands: [[String]]
    let plistPath: String?
    let plistSha256: String?
    let observed: [String: String]
    let durationMs: Int
}

@main
struct LaunchAgentQualification {
    static func main() {
        let args = CommandLine.arguments
        let workRoot = URL(fileURLWithPath: args.count > 1 ? args[1] : NSTemporaryDirectory(), isDirectory: true).standardizedFileURL
        let outPath = URL(fileURLWithPath: args.count > 2 ? args[2] : workRoot.appendingPathComponent("launchagent-receipt.json").path)
        let sourceRoot = args.count > 3 ? args[3] : ""
        let fm = FileManager.default
        let launchd = ScriptedLaunchd()
        var receipts: [ScenarioReceipt] = []

        func runScenario(_ name: String, _ body: (Checks, URL, ScriptedLaunchd) throws -> Void) {
            let started = Date()
            let home = workRoot.appendingPathComponent("scenarios/\(name)/home", isDirectory: true)
            try? fm.removeItem(at: home)
            try? fm.createDirectory(at: home, withIntermediateDirectories: true)
            launchd.reset()
            let checks = Checks()
            var plistPathAfter = home.appendingPathComponent("Library/LaunchAgents/\(LaunchAgent.label).plist").path
            var plistShaAfter: String? = nil
            var commands: [[String]] = []
            do {
                try LaunchctlControl.$homeDirectoryForTesting.withValue(home) {
                    try LaunchctlControl.$runnerForTesting.withValue({ try launchd.run($0) }) {
                        try LaunchctlControl.$uptimeForTesting.withValue({ launchd.now }) {
                            try LaunchctlControl.$sleepForTesting.withValue({ launchd.advance(by: $0) }) {
                                try body(checks, home, launchd)
                                let resolved = LaunchAgent.plistPath()
                                plistPathAfter = resolved.path
                                checks.expect("plist path resolves inside isolated HOME", resolved.standardizedFileURL.path.hasPrefix(home.standardizedFileURL.path + "/"), resolved.path)
                                plistShaAfter = fm.fileExists(atPath: resolved.path) ? fileSha(resolved.path) : nil
                            }
                        }
                    }
                }
            } catch {
                checks.expect("scenario throws no unexpected error", false, "\(error)")
            }
            commands = launchd.recorded
            let outsideCommands = commands.filter { cmd in
                cmd.contains { arg in
                    (arg.hasPrefix("/") && !arg.hasPrefix(home.path))
                        && !arg.hasPrefix("gui/")
                        && arg != CommandLine.arguments[0]
                }
            }
            checks.expect("no recorded launchctl command references a path outside isolated HOME", outsideCommands.isEmpty, "\(outsideCommands)")
            let receipt = ScenarioReceipt(
                name: name, status: checks.allPassed ? "PASS" : "FAIL", checks: checks.list,
                commands: commands, plistPath: plistPathAfter,
                plistSha256: plistShaAfter,
                observed: ["launchdLoadedAfter": launchd.isLoaded(LaunchAgent.label) ? "true" : "false",
                           "isolatedHome": home.path], durationMs: Int(Date().timeIntervalSince(started) * 1000))
            receipts.append(receipt)
        }

        runScenario("fresh-install-plist-and-launch-sequence") { c, home, l in
            c.expect("not installed before start", !LaunchAgent.isInstalled())
            c.expect("not loaded before start", !LaunchAgent.isLoaded())
            l.reset()
            let config = home.appendingPathComponent("provider.toml")
            try LaunchAgent.installAndStart(
                coordinatorURL: "wss://qualification.invalid/ws/provider",
                models: ["gemma-4-26b-qat-4bit"],
                configPath: config,
                localEndpoint: .init(enabled: true, port: 18080, bind: "127.0.0.1", noAuth: true))
            let plistURL = LaunchAgent.plistPath()
            c.expect("plist exists at isolated HOME path", fm.fileExists(atPath: plistURL.path), plistURL.path)
            c.expect("plist is under Library/LaunchAgents", plistURL.path.hasPrefix(home.path + "/Library/LaunchAgents/"))
            let plist = readPlist(plistURL) ?? [:]
            c.expect("label is provider label", (plist["Label"] as? String) == LaunchAgent.label, "\(plist["Label"] ?? "nil")")
            c.expect("KeepAlive false", (plist["KeepAlive"] as? Bool) == false)
            c.expect("RunAtLoad true", (plist["RunAtLoad"] as? Bool) == true)
            c.expect("ExitTimeOut 3660", (plist["ExitTimeOut"] as? Int) == 3660)
            c.expect("ProcessType Interactive", (plist["ProcessType"] as? String) == "Interactive")
            c.expect("Nice -5", (plist["Nice"] as? Int) == -5)
            let expectedLog = home.appendingPathComponent(".darkbloom/provider.log").path
            c.expect("StandardOutPath under isolated HOME", (plist["StandardOutPath"] as? String) == expectedLog, "\(plist["StandardOutPath"] ?? "nil")")
            c.expect("log path equals LaunchAgent.logPath", LaunchAgent.logPath().path == expectedLog, LaunchAgent.logPath().path)
            let program = plist["ProgramArguments"] as? [String] ?? []
            c.expect("program starts with executable then start --foreground", program.count >= 4 && program[1] == "start" && program[2] == "--foreground")
            c.expect("coordinator URL passed", program.contains("wss://qualification.invalid/ws/provider"))
            c.expect("config path passed", program.contains(config.standardizedFileURL.path))
            c.expect("model passed", program.contains("gemma-4-26b-qat-4bit"))
            c.expect("local endpoint args passed", program.contains("--local-endpoint") && program.contains("18080") && program.contains("--no-auth"))
            let commands = l.recorded
            let expected: [[String]] = [
                ["print", "gui/\(getuid())/\(LaunchAgent.label)"],
                ["enable", "gui/\(getuid())/\(LaunchAgent.label)"],
                ["bootstrap", "gui/\(getuid())", plistURL.path],
                ["kickstart", "gui/\(getuid())/\(LaunchAgent.label)"],
            ]
            c.expect("launchctl sequence print, enable, bootstrap, kickstart", commands == expected, "\(commands)")
            c.expect("service loaded after start", l.isLoaded(LaunchAgent.label))
        }

        runScenario("reinstall-while-loaded-reloads-plist") { c, _, l in
            try LaunchAgent.installAndStart(coordinatorURL: "wss://a.invalid", models: ["model-a"])
            let first = fileSha(LaunchAgent.plistPath().path)
            l.reset(); l.preload(LaunchAgent.label)
            try LaunchAgent.installAndStart(coordinatorURL: "wss://b.invalid", models: ["model-b"])
            let commands = l.recorded
            c.expect("print then bootout to reload existing job", commands.map { $0.first ?? "" } == ["print", "bootout", "print", "enable", "bootstrap", "kickstart"], "\(commands)")
            c.expect("re-enables, bootstraps and kickstarts", commands.contains(["enable", "gui/\(getuid())/\(LaunchAgent.label)"]) && commands.contains(where: { $0.first == "bootstrap" }) && commands.contains(["kickstart", "gui/\(getuid())/\(LaunchAgent.label)"]))
            c.expect("plist rewritten", fileSha(LaunchAgent.plistPath().path) != first)
            let program = (readPlist(LaunchAgent.plistPath())?["ProgramArguments"] as? [String]) ?? []
            c.expect("new program arguments installed", program.contains("model-b") && !program.contains("model-a"), "\(program)")
            c.expect("still loaded", l.isLoaded(LaunchAgent.label))
        }

        runScenario("restart-loaded-kickstart-in-place") { c, _, l in
            try LaunchAgent.installAndStart(coordinatorURL: "wss://a.invalid", models: ["model-a"])
            let before = fileSha(LaunchAgent.plistPath().path)
            l.reset(); l.preload(LaunchAgent.label)
            try LaunchAgent.restart()
            c.expect("launchctl commands are print, enable then kickstart -k", l.recorded == [
                ["print", "gui/\(getuid())/\(LaunchAgent.label)"],
                ["enable", "gui/\(getuid())/\(LaunchAgent.label)"],
                ["kickstart", "-k", "gui/\(getuid())/\(LaunchAgent.label)"],
            ], "\(l.recorded)")
            c.expect("restart does not rewrite plist", fileSha(LaunchAgent.plistPath().path) == before)
            c.expect("still loaded", l.isLoaded(LaunchAgent.label))
        }

        runScenario("restart-installed-not-loaded-bootstraps") { c, _, l in
            try LaunchAgent.installAndStart(coordinatorURL: "wss://a.invalid", models: ["model-a"])
            l.reset()
            try LaunchAgent.restart()
            c.expect("print then enable, bootstrap, kickstart", l.recorded.map { $0.first ?? "" } == ["print", "enable", "bootstrap", "kickstart"], "\(l.recorded)")
            c.expect("loaded after restart", l.isLoaded(LaunchAgent.label))
        }

        runScenario("restart-not-installed-refuses") { c, _, l in
            do { try LaunchAgent.restart(); c.expect("restart throws notInstalled", false, "no error") }
            catch LaunchAgentError.notInstalled { c.expect("restart throws notInstalled", true) }
            catch { c.expect("restart throws notInstalled", false, "\(error)") }
            c.expect("only a print probe, no mutating launchctl calls", l.recorded.map { $0.first ?? "" } == ["print"], "\(l.recorded)")
        }

        runScenario("stop-disables-and-boots-out-keeps-plist") { c, _, l in
            try LaunchAgent.installAndStart(coordinatorURL: "wss://a.invalid", models: ["model-a"])
            l.reset(); l.preload(LaunchAgent.label)
            try LaunchAgent.stop()
            c.expect("first launchctl call is disable", l.recorded.first == ["disable", "gui/\(getuid())/\(LaunchAgent.label)"], "\(l.recorded)")
            c.expect("then print, bootout, print", l.recorded.map { $0.first ?? "" } == ["disable", "print", "bootout", "print"], "\(l.recorded)")
            c.expect("plist kept for restart", LaunchAgent.isInstalled())
            c.expect("not loaded", !l.isLoaded(LaunchAgent.label))
        }

        runScenario("restart-after-drain-refreshes-exit-timeout") { c, _, l in
            try LaunchAgent.installAndStart(coordinatorURL: "wss://a.invalid", models: ["model-a"])
            let path = LaunchAgent.plistPath()
            var plist = readPlist(path) ?? [:]
            plist["ExitTimeOut"] = 10
            plist["QualificationMarker"] = "preserved"
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: path, options: .atomic)
            l.reset(); l.preload(LaunchAgent.label)
            try LaunchAgent.restartAfterDrain()
            let updated = readPlist(path) ?? [:]
            c.expect("ExitTimeOut refreshed to 3660", (updated["ExitTimeOut"] as? Int) == 3660, "\(updated["ExitTimeOut"] ?? "nil")")
            c.expect("unrelated plist fields preserved", (updated["QualificationMarker"] as? String) == "preserved")
            c.expect("print, bootout, print, enable, bootstrap, kickstart", l.recorded.map { $0.first ?? "" } == ["print", "bootout", "print", "enable", "bootstrap", "kickstart"], "\(l.recorded)")
            c.expect("loaded after reload", l.isLoaded(LaunchAgent.label))
        }

        runScenario("uninstall-removes-plist") { c, _, l in
            try LaunchAgent.installAndStart(coordinatorURL: "wss://a.invalid", models: ["model-a"])
            l.reset(); l.preload(LaunchAgent.label)
            try LaunchAgent.uninstall()
            c.expect("uninstall calls disable then bootout", l.recorded.map { $0.first ?? "" }.prefix(3).elementsEqual(["disable", "print", "bootout"]), "\(l.recorded)")
            c.expect("plist removed", !LaunchAgent.isInstalled())
            c.expect("not loaded", !l.isLoaded(LaunchAgent.label))
        }

        runScenario("kickstart-if-loaded-false-when-unloaded") { c, _, l in
            try LaunchAgent.installAndStart(coordinatorURL: "wss://a.invalid", models: ["model-a"])
            l.reset()
            let started = try LaunchAgent.kickstartIfLoaded()
            c.expect("returns false when unloaded", started == false)
            c.expect("only print called", l.recorded == [["print", "gui/\(getuid())/\(LaunchAgent.label)"]], "\(l.recorded)")
        }

        runScenario("bootstrap-error-and-already-loaded") { c, _, l in
            l.setFailure(verb: "bootstrap", status: 5, stderr: "Bootstrap failed: 5: Input/output error", once: true)
            do { try LaunchAgent.installAndStart(coordinatorURL: "wss://a.invalid", models: ["m"]); c.expect("bootstrap failure throws", false) }
            catch LaunchAgentError.bootstrapFailed(let detail) { c.expect("bootstrap failure throws with launchctl text", detail.contains("Input/output error"), detail) }
            catch { c.expect("bootstrap failure throws LaunchAgentError", false, "\(error)") }

            l.reset()
            l.setFailure(verb: "bootstrap", status: 37, stderr: "Bootstrap failed: 5: Service is already loaded", once: true)
            do {
                try LaunchAgent.restart()
                c.expect("already-loaded bootstrap is tolerated", true)
            } catch { c.expect("already-loaded bootstrap is tolerated", false, "\(error)") }
        }

        runScenario("bootout-missing-service-tolerated") { c, _, l in
            try LaunchAgent.installAndStart(coordinatorURL: "wss://a.invalid", models: ["m"])
            l.reset()
            l.preload(LaunchAgent.label)
            l.setFailure(verb: "bootout", status: 113, stderr: "Boot-out failed: 3: No such process", once: true)
            do { try LaunchAgent.stop(); c.expect("bootout error 3 tolerated", true) }
            catch { c.expect("bootout error 3 tolerated", false, "\(error)") }
        }

        runScenario("kickstart-missing-falls-back-to-bootstrap") { c, _, l in
            try LaunchAgent.installAndStart(coordinatorURL: "wss://a.invalid", models: ["m"])
            l.reset(); l.preload(LaunchAgent.label)
            l.setFailure(verb: "kickstart", status: 113, stderr: "Could not find service", once: true)
            do {
                try LaunchAgent.restart()
                c.expect("falls back to bootstrap after missing-service kickstart", l.recorded.map { $0.first ?? "" }.contains("bootstrap"), "\(l.recorded)")
                c.expect("loaded at end", l.isLoaded(LaunchAgent.label))
            } catch { c.expect("fallback succeeds", false, "\(error)") }
        }

        runScenario("disable-failure-surfaces-in-stop") { c, _, l in
            try LaunchAgent.installAndStart(coordinatorURL: "wss://a.invalid", models: ["m"])
            l.reset(); l.preload(LaunchAgent.label)
            l.setFailure(verb: "disable", status: 1, stderr: "Could not disable service")
            do { try LaunchAgent.stop(); c.expect("disable failure throws", false) }
            catch LaunchAgentError.disableFailed(let detail) { c.expect("disable failure throws with text", detail.contains("Could not disable"), detail) }
            catch { c.expect("disable failure throws LaunchAgentError", false, "\(error)") }
            c.expect("no bootout after failed disable", !l.recorded.contains(where: { $0.first == "bootout" }), "\(l.recorded)")
        }

        runScenario("plist-environment-exact-values-and-parity") { c, _, _ in
            let env: [String: String] = [
                "DARKBLOOM_PREFIX_CACHE": "0",
                "DARKBLOOM_GRAMMAR_ONLY_TOOL_PARSING": "0",
                "DARKBLOOM_GEMMA_PROMPT_CONTRACT": "v1",
                "DARKBLOOM_PREFIX_CACHE_MIMO_COMPLETE_PREFIX": "0",
                "DARKBLOOM_GEMMA4_NAX_ROW_MAP": "",
                "DARKBLOOM_MEMORY_AVAILABILITY": "free-only",
                "DARKBLOOM_APP_ATTEST_WORKER_QUALIFICATION": "1",
                "DARKBLOOM_GEMMA_SAFE_R1": "1",
                "DARKBLOOM_CBV2_MIXED_PREFILL_CAP_BY_MODEL": "gemma-4-26b-qat-4bit=1024",
                "UNRELATED_SECRET": "must-not-appear",
                "DARKBLOOM_PREFIX_CACHE_MEMORY": "",
                "DARKBLOOM_QWEN4_QSA_HEADPACK_SCORE": " 32 ",
                "DARKBLOOM_QWEN4_QSA_POOLED_OVERLAY": " OFF ",
                "DARKBLOOM_QWEN4_DECODE_MOE_SB20": "true",
                "DARKBLOOM_QWEN4_QSA_GQA8_DEPAD": "1",
                "DARKBLOOM_QWEN4_DETOK_BATCH": "1",
                "DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE": "1",
                "DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH": "off",
                "DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH": "1",
                "DARKBLOOM_QWEN4_GDN_PREFILL_SLIDE": "0",
                "DARKBLOOM_QWEN4_PREFILL_ROW_OWNED_ROUTE": "0",
                "DARKBLOOM_INKLING2_DECODE_CB_OPS": "0",
                "DARKBLOOM_INKLING2_BOUNDED_PREFILL": "0",
                "DARKBLOOM_QWEN4_FAIR_TAIL_TRIO": "1",
                "DARKBLOOM_QWEN4_B3_LONG_TOPK": "p4",
                "DARKBLOOM_QWEN4_HC_FOLD3_WIDTH": "5",
                "DARKBLOOM_QWEN4_MTP_HEAD6_TRACE": "1",
                "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW": "1",
                "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_FORCE_FALLBACK": "1",
                "DARKBLOOM_UNIFIED_MEMORY_BUDGET": "0",
            ]
            let out = LaunchAgent.passthroughEnvironment(from: env)
            c.expect("off value DARKBLOOM_PREFIX_CACHE forwarded", out["DARKBLOOM_PREFIX_CACHE"] == "0", "\(out["DARKBLOOM_PREFIX_CACHE"] ?? "nil")")
            c.expect("off value DARKBLOOM_GRAMMAR_ONLY_TOOL_PARSING forwarded", out["DARKBLOOM_GRAMMAR_ONLY_TOOL_PARSING"] == "0", "\(out["DARKBLOOM_GRAMMAR_ONLY_TOOL_PARSING"] ?? "nil")")
            c.expect("DARKBLOOM_GEMMA_PROMPT_CONTRACT exact value forwarded", out["DARKBLOOM_GEMMA_PROMPT_CONTRACT"] == "v1")
            c.expect("DARKBLOOM_PREFIX_CACHE_MIMO_COMPLETE_PREFIX off forwarded", out["DARKBLOOM_PREFIX_CACHE_MIMO_COMPLETE_PREFIX"] == "0")
            c.expect("empty row map preserved verbatim", out["DARKBLOOM_GEMMA4_NAX_ROW_MAP"] == "", "\(String(describing: out["DARKBLOOM_GEMMA4_NAX_ROW_MAP"]))")
            c.expect("memory availability canonicalized free-only", out["DARKBLOOM_MEMORY_AVAILABILITY"] == "free-only")
            c.expect("worker qualification exact 1 forwarded", out["DARKBLOOM_APP_ATTEST_WORKER_QUALIFICATION"] == "1")
            c.expect("gemma drain passthrough kept", out["MLX_GATHER_QMM_EXPERT_SLICES"] == "1")
            c.expect("unrelated env not forwarded", out["UNRELATED_SECRET"] == nil)
            c.expect("empty exact-value key not forwarded", out["DARKBLOOM_PREFIX_CACHE_MEMORY"] == nil)
            c.expect("mixed prefill global key absent by default", out["DARKBLOOM_CBV2_MIXED_PREFILL_CAP_BY_MODEL"] == nil)
            let args = LaunchAgent.serviceProgramArguments(binaryPath: "/bin/darkbloom", coordinatorURL: "wss://x.invalid", models: ["gemma-4-26b-qat-4bit"], configPath: nil, localEndpoint: .init())
            let plist = LaunchAgent.makeServicePlist(label: LaunchAgent.label, programArguments: args, logPath: "/tmp/x/provider.log", environment: env)
            let plistEnv = plist["EnvironmentVariables"] as? [String: String] ?? [:]
            c.expect("headpack canonicalized", plistEnv["DARKBLOOM_QWEN4_QSA_HEADPACK_SCORE"] == "32")
            c.expect("overlay off canonicalized", plistEnv["DARKBLOOM_QWEN4_QSA_POOLED_OVERLAY"] == "0")
            c.expect("SB20 rejects aliases", plistEnv["DARKBLOOM_QWEN4_DECODE_MOE_SB20"] == nil)
            c.expect("depad opt-in preserved", plistEnv["DARKBLOOM_QWEN4_QSA_GQA8_DEPAD"] == "1")
            c.expect("detok opt-in preserved", plistEnv["DARKBLOOM_QWEN4_DETOK_BATCH"] == "1")
            c.expect("wide opt-in excluded", plistEnv["DARKBLOOM_QWEN4_SPARSE_SELECT_WIDE"] == nil)
            c.expect("verify restore preserved", plistEnv["DARKBLOOM_QWEN4_SPARSE_VERIFY_BATCH"] == "off")
            c.expect("depth opt-in excluded", plistEnv["DARKBLOOM_QWEN4_MTP_COHORT_MAX_DEPTH"] == nil)
            for key in ["DARKBLOOM_QWEN4_GDN_PREFILL_SLIDE", "DARKBLOOM_QWEN4_PREFILL_ROW_OWNED_ROUTE",
                        "DARKBLOOM_INKLING2_DECODE_CB_OPS", "DARKBLOOM_INKLING2_BOUNDED_PREFILL",
                        "DARKBLOOM_UNIFIED_MEMORY_BUDGET",
                        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_MULTI_ROW", "DARKBLOOM_QWEN4_FAIR_TAIL_TRIO",
                        "DARKBLOOM_QWEN4_B3_LONG_TOPK"] {
                c.expect("service preserves \(key)", plistEnv[key] == env[key])
            }
            for key in ["DARKBLOOM_QWEN4_HC_FOLD3_WIDTH", "DARKBLOOM_QWEN4_MTP_HEAD6_TRACE",
                        "DARKBLOOM_GEMMA4_CERTIFIED_HEAD_FORCE_FALLBACK"] {
                c.expect("service rejects \(key)", plistEnv[key] == nil)
            }
            for key in ["DARKBLOOM_MMAP_WEIGHTS", "DARKBLOOM_CBV2_ALLOCATOR_GOVERNOR"] {
                c.expect("no default for \(key)", plistEnv[key] == nil)
                c.expect("preserve explicit \(key)", LaunchAgent.passthroughEnvironment(from: [key: "1"])[key] == "1")
            }
            var plistEnvWithoutPermitted = plistEnv
            plistEnvWithoutPermitted.removeValue(forKey: "DARKBLOOM_CBV2_MIXED_PREFILL_CAP_BY_MODEL")
            c.expect("plist env equals passthroughEnvironment plus only permitted mixed-prefill entry", plistEnvWithoutPermitted == out, "plist=\(plistEnv.sorted { $0.key < $1.key })")
            c.expect("passthroughEnvironment alone never emits mixed-prefill key", out["DARKBLOOM_CBV2_MIXED_PREFILL_CAP_BY_MODEL"] == nil)
            c.expect("plist mixed-prefill exact single-Mac entry allowed", plistEnv["DARKBLOOM_CBV2_MIXED_PREFILL_CAP_BY_MODEL"] == "gemma-4-26b-qat-4bit=1024")
            let clusterArgs = LaunchAgent.clusterMemberProgramArguments(binaryPath: "/bin/darkbloom", coordinatorURL: "wss://x.invalid", configPath: nil)
            let clusterPlist = LaunchAgent.makeServicePlist(label: LaunchAgent.label, programArguments: clusterArgs, logPath: "/tmp/x/provider.log", environment: env)
            let clusterEnv = clusterPlist["EnvironmentVariables"] as? [String: String] ?? [:]
            c.expect("mixed-prefill entry excluded for cluster-member job", clusterEnv["DARKBLOOM_CBV2_MIXED_PREFILL_CAP_BY_MODEL"] == nil)
            let otherLabel = LaunchAgent.makeServicePlist(label: "io.darkbloom.provider.other", programArguments: args, logPath: "/tmp/x/provider.log", environment: env)
            c.expect("mixed-prefill entry excluded for another label", (otherLabel["EnvironmentVariables"] as? [String: String])?["DARKBLOOM_CBV2_MIXED_PREFILL_CAP_BY_MODEL"] == nil)
            let plistA = LaunchAgent.makeServicePlist(label: LaunchAgent.label, programArguments: args, logPath: "/tmp/x/provider.log", environment: [:])
            c.expect("no EnvironmentVariables key when nothing forwarded", plistA["EnvironmentVariables"] == nil)
        }

        runScenario("plist-inspection-helpers") { c, home, _ in
            try LaunchAgent.installAndStart(coordinatorURL: "wss://a.invalid", models: ["model-a", "model-b"], localEndpoint: .init(enabled: true, port: 18081, bind: "127.0.0.1", noAuth: false))
            c.expect("installedLocalModels nil for service job without --local", LaunchAgent.installedLocalModels() == nil, "\(String(describing: LaunchAgent.installedLocalModels()))")
            c.expect("installedLocalAPIPort parses port", LaunchAgent.installedLocalAPIPort() == 18081, "\(String(describing: LaunchAgent.installedLocalAPIPort()))")
            c.expect("installedJobIsClusterMember false", !LaunchAgent.installedJobIsClusterMember())
            let plistURL = LaunchAgent.plistPath()
            let clusterArgs = LaunchAgent.clusterMemberProgramArguments(binaryPath: "/bin/darkbloom", coordinatorURL: "wss://a.invalid", configPath: home.appendingPathComponent("c.toml"))
            let clusterPlist = LaunchAgent.makeServicePlist(label: LaunchAgent.label, programArguments: clusterArgs, logPath: LaunchAgent.logPath().path, environment: [:])
            let data = try PropertyListSerialization.data(fromPropertyList: clusterPlist, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
            c.expect("installedJobIsClusterMember true for cluster-member argv", LaunchAgent.installedJobIsClusterMember())
            c.expect("cluster member has no local API port", LaunchAgent.installedLocalAPIPort() == nil)
        }

        runScenario("plist-valid-xml-and-confined-paths") { c, home, _ in
            try LaunchAgent.installAndStart(coordinatorURL: "wss://a.invalid", models: ["m"])
            let path = LaunchAgent.plistPath()
            let data = try Data(contentsOf: path)
            let xml = String(data: data, encoding: .utf8) ?? ""
            c.expect("plist is xml", xml.hasPrefix("<?xml") && xml.contains("<key>Label</key>"))
            let decoded = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            c.expect("plist decodes", decoded != nil)
            let providerLog = home.path + "/.darkbloom/provider.log"
            c.expect("log file exists under isolated home", fm.fileExists(atPath: providerLog), providerLog)
            let attrs = try fm.attributesOfItem(atPath: providerLog)
            let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            c.expect("log file is owner-only (0600)", posix == 0o600, String(posix, radix: 8))
        }

        struct LaunchResult: Encodable {
            let suite: String
            let binary: String
            let isolated: Bool
            let homeOverride: String
            let launchctlOverride: String
            let sourceRoot: String
            let sourceFiles: [String: String]
            let scenarios: [ScenarioReceipt]
            let passed: Int
            let failed: Int
        }
        let result = LaunchResult(
            suite: "rollout-qualification/launchagent",
            binary: "LaunchAgentQualification",
            isolated: true,
            homeOverride: "LaunchctlControl.homeDirectoryForTesting",
            launchctlOverride: "LaunchctlControl.runnerForTesting (no /bin/launchctl process spawned)",
            sourceRoot: sourceRoot,
            sourceFiles: [
                "libs/mlx-swift-lm/Libraries/MLXLMCommon/Qwen4ExpProductionArms.swift": fileSha(sourceRoot + "/libs/mlx-swift-lm/Libraries/MLXLMCommon/Qwen4ExpProductionArms.swift"),
                "provider-swift/Sources/ProviderCore/Config/Qwen4KillSwitches.swift": fileSha(sourceRoot + "/provider-swift/Sources/ProviderCore/Config/Qwen4KillSwitches.swift"),
                "provider-swift/Sources/ProviderCore/Inference/Qwen4DetokBatch.swift": fileSha(sourceRoot + "/provider-swift/Sources/ProviderCore/Inference/Qwen4DetokBatch.swift"),
                "provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift": fileSha(sourceRoot + "/provider-swift/Sources/ProviderCore/Service/LaunchAgent.swift"),
                "provider-swift/Sources/ProviderCore/Service/LaunchAgentForwardingRegistry.swift": fileSha(sourceRoot + "/provider-swift/Sources/ProviderCore/Service/LaunchAgentForwardingRegistry.swift"),
                "provider-swift/Sources/ProviderCore/Service/EngineRollbackForwarding.swift": fileSha(sourceRoot + "/provider-swift/Sources/ProviderCore/Service/EngineRollbackForwarding.swift"),
                "provider-swift/Sources/ProviderCore/Service/LaunchctlControl.swift": fileSha(sourceRoot + "/provider-swift/Sources/ProviderCore/Service/LaunchctlControl.swift"),
            ],
            scenarios: receipts,
            passed: receipts.filter { $0.status == "PASS" }.count,
            failed: receipts.filter { $0.status != "PASS" }.count
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let json = try! encoder.encode(result)
        try? fm.createDirectory(at: outPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! json.write(to: outPath)
        for receipt in receipts {
            print("\(receipt.status) \(receipt.name)")
            for check in receipt.checks where !check.ok {
                print("  FAILED CHECK: \(check.name) [\(check.detail)]")
            }
        }
        print("launchagent: \(receipts.filter { $0.status == "PASS" }.count) passed, \(receipts.filter { $0.status != "PASS" }.count) failed")
        exit(receipts.allSatisfy { $0.status == "PASS" } ? 0 : 1)
    }
}
