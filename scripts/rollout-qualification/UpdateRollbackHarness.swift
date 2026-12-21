import CryptoKit
import Foundation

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
func fileSha(_ url: URL) -> String {
    guard let data = try? Data(contentsOf: url) else { return "missing" }
    return sha256Hex(data)
}
func fileSha(_ path: String) -> String { fileSha(URL(fileURLWithPath: path)) }

struct ScenarioReceipt: Encodable {
    let name: String
    let status: String
    let checks: [Checks.Entry]
    let observed: [String: String]
    let durationMs: Int
}

struct InjectedFault: Error, CustomStringConvertible {
    let point: String
    var description: String { "injected fault at \(point)" }
}

final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func claim() -> Bool { lock.withLock { if fired { return false }; fired = true; return true } }
}

enum AnyJSONValue: Codable {
    case int(Int), double(Double), string(String), bool(Bool), object([String: AnyJSONValue]), array([AnyJSONValue]), null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let v = try? container.decode(Bool.self) { self = .bool(v) }
        else if let v = try? container.decode(Int.self) { self = .int(v) }
        else if let v = try? container.decode(Double.self) { self = .double(v) }
        else if let v = try? container.decode(String.self) { self = .string(v) }
        else if let v = try? container.decode([String: AnyJSONValue].self) { self = .object(v) }
        else if let v = try? container.decode([AnyJSONValue].self) { self = .array(v) }
        else { throw DecodingError.dataCorruptedError(in: container, debugDescription: "unsupported JSON value") }
    }
    func encode(to encoder: Encoder) throws {}
    var intValue: Int? { if case .int(let v) = self { return v }; return nil }
}

@main
struct UpdateRollbackQualification {
    static let fm = FileManager.default

    static func writeApp(version: String, root: URL) throws {
        let contents = root.appendingPathComponent("Darkbloom.app/Contents")
        let bin = contents.appendingPathComponent("MacOS")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try Data("<plist/>".utf8).write(to: contents.appendingPathComponent("Info.plist"))
        try Data("\(version)-darkbloom".utf8).write(to: bin.appendingPathComponent("darkbloom"))
        try Data("\(version)-enclave".utf8).write(to: bin.appendingPathComponent("darkbloom-enclave"))
        try Data("\(version)-metallib".utf8).write(to: bin.appendingPathComponent("mlx.metallib"))
    }

    static func writeCanonicalLinks(root: URL) throws {
        let bin = root.appendingPathComponent("bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in ["darkbloom", "darkbloom-enclave", "mlx.metallib"] {
            let link = bin.appendingPathComponent(name)
            if (try? fm.destinationOfSymbolicLink(atPath: link.path)) == nil {
                try fm.createSymbolicLink(atPath: link.path,
                                          withDestinationPath: "../Darkbloom.app/Contents/MacOS/\(name)")
            }
        }
    }

    static func liveApp(_ root: URL) -> URL { root.appendingPathComponent("Darkbloom.app") }

    static func makeStaged(version: String, installRoot: URL) throws -> SelfUpdater.StagedBundle {
        let stagingRoot = installRoot.appendingPathComponent(".w210-stage-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        try writeApp(version: version, root: stagingRoot)
        let extracted = stagingRoot.appendingPathComponent("Darkbloom.app")
        let release = ReleaseInfo(version: version, platform: "macos-arm64", url: "mock://release",
                                  bundleHash: "stage-bundle-\(version)")
        return SelfUpdater.StagedBundle(
            stagingRoot: stagingRoot, extractedApp: extracted, installDir: installRoot, release: release,
            stagedTreeHash: try UpdateAtomicFilesystem.treeHash(root: extracted))
    }

    static func freshInstall(version: String = "1.0.0", root: URL) throws -> String {
        try writeApp(version: version, root: root)
        try writeCanonicalLinks(root: root)
        return try UpdateAtomicFilesystem.treeHash(root: liveApp(root))
    }

    static func installAndPromote(root: URL, from old: String = "1.0.0", to new: String = "2.0.0") throws -> (oldTree: String, newTree: String) {
        let oldTree = try freshInstall(version: old, root: root)
        let staged = try makeStaged(version: new, installRoot: root)
        let newTree = try UpdateAtomicFilesystem.treeHash(root: staged.extractedApp)
        let updater = SelfUpdater(installRoot: root, verifyCodeSignatures: false, currentVersion: old, now: { 100 })
        let session = try updater.beginUpdateSession(operation: "qualification-install", timeout: 0)
        defer { session.release() }
        try session.store.commit(staged: staged, currentVersion: old, now: 100)
        var state = try session.store.loadState()
        _ = state.promoteCandidate()
        try session.store.writeState(state)
        return (oldTree, newTree)
    }

    static func stagingLeftovers(_ root: URL) -> [String] {
        let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        return names.filter { $0.hasPrefix(".w210-stage") || $0.hasPrefix(".rollback-staging") || $0.hasPrefix(".recovery-restore") || $0.hasPrefix(".predecessor-retired") }.sorted()
    }

    static func main() {
        let args = CommandLine.arguments
        let workRoot = URL(fileURLWithPath: args.count > 1 ? args[1] : NSTemporaryDirectory(), isDirectory: true).standardizedFileURL
        let outPath = URL(fileURLWithPath: args.count > 2 ? args[2] : workRoot.appendingPathComponent("update-rollback-receipt.json").path)
        let sourceRoot = args.count > 3 ? args[3] : ""
        var receipts: [ScenarioReceipt] = []

        func runScenario(_ name: String, _ body: (Checks, URL, SelfUpdater, SelfUpdater) throws -> Void) {
            let started = Date()
            let root = workRoot.appendingPathComponent("scenarios/\(name)/install", isDirectory: true)
            try? fm.removeItem(at: root)
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
            let checks = Checks()
            let updater = SelfUpdater(installRoot: root, verifyCodeSignatures: false, currentVersion: "2.0.0", now: { 100 })
            let frozenUpdater = SelfUpdater(installRoot: root, verifyCodeSignatures: false, currentVersion: "2.0.0", now: { 100 })
            do {
                try body(checks, root, updater, frozenUpdater)
            } catch {
                checks.expect("scenario throws no unexpected error", false, "\(error)")
            }
            let receipt = ScenarioReceipt(
                name: name, status: checks.allPassed ? "PASS" : "FAIL", checks: checks.list,
                observed: ["installRoot": root.path,
                           "stagingLeftovers": stagingLeftovers(root).joined(separator: ",")],
                durationMs: Int(Date().timeIntervalSince(started) * 1000))
            receipts.append(receipt)
        }

        runScenario("commit-update-then-rollback-restores-byte-for-byte") { c, root, updater, _ in
            let oldTree = try freshInstall(version: "1.0.0", root: root)
            let staged = try makeStaged(version: "2.0.0", installRoot: root)
            let newTree = try UpdateAtomicFilesystem.treeHash(root: staged.extractedApp)
            let installSession = try updater.beginUpdateSession(operation: "qualification-install", timeout: 0)
            try installSession.store.commit(staged: staged, currentVersion: "1.0.0", now: 100)
            installSession.release()
            c.expect("live app is new release after commit", (try UpdateAtomicFilesystem.treeHash(root: liveApp(root))) == newTree)
            var state = try updater.makeStore().loadState()
            c.expect("candidate recorded as new release gen 1", state.candidate?.release.version == "2.0.0" && state.candidate?.release.installGeneration == 1,
                     "\(String(describing: state.candidate?.release))")
            c.expect("predecessor recorded as old release gen 0", state.predecessor?.release.version == "1.0.0" && state.predecessor?.release.installGeneration == 0)
            c.expect("install generation is 1 after commit", state.installGeneration == 1)
            c.expect("promoteCandidate succeeds", state.promoteCandidate())
            try updater.makeStore().writeState(state)
            c.expect("rollbackSource is promoted v2", state.rollbackSource?.version == "2.0.0")

            let session = try updater.beginUpdateSession(operation: "operator-rollback", timeout: 0)
            let plan = try updater.rollbackPlan(session: session)
            c.expect("plan from 2.0.0 to 1.0.0", plan.from == "2.0.0" && plan.to == "1.0.0" && plan.toGeneration == 0 && plan.generation == 2 && !plan.fromIsCandidate,
                     "\(plan)")
            let restored = try updater.rollBackToPredecessor(session: session, plan: plan)
            c.expect("rollback returns restored version", restored == "1.0.0", restored)
            let restoredTree = try UpdateAtomicFilesystem.treeHash(root: liveApp(root))
            c.expect("live app tree matches parent byte-for-byte", restoredTree == oldTree)
            c.expect("live binary content restored", fileSha(root.appendingPathComponent("Darkbloom.app/Contents/MacOS/darkbloom")) == sha256Hex(Data("1.0.0-darkbloom".utf8)))
            let binLink = root.appendingPathComponent("bin/darkbloom")
            let linkTarget = try fm.destinationOfSymbolicLink(atPath: binLink.path)
            c.expect("canonical bin link points at app executable", linkTarget == "../Darkbloom.app/Contents/MacOS/darkbloom")
            c.expect("bin link target binary is restored", fileSha(binLink.resolvingSymlinksInPath()) == sha256Hex(Data("1.0.0-darkbloom".utf8)))
            let after = try updater.makeStore().loadState()
            c.expect("state current is restored version", after.current?.version == "1.0.0")
            c.expect("candidate cleared", after.candidate == nil)
            c.expect("predecessor still v1", after.predecessor?.release.version == "1.0.0")
            c.expect("quarantine records v2", after.quarantine?.version == "2.0.0", "\(String(describing: after.quarantine))")
            c.expect("quarantine reason names operator rollback", after.quarantine?.reason.contains("rolled back by the operator to v1.0.0") == true, after.quarantine?.reason ?? "nil")
            c.expect("install generation advanced to 2", after.installGeneration == 2, "\(after.installGeneration)")
            c.expect("quarantine blocks exact v2 without override", after.quarantineBlocks(version: "2.0.0", manualOverride: false))
            c.expect("manual override bypasses quarantine", !after.quarantineBlocks(version: "2.0.0", manualOverride: true))
            c.expect("quarantine does not block v2.1.0", !after.quarantineBlocks(version: "2.1.0", manualOverride: false))
            c.expect("no transaction journal remains", !fm.fileExists(atPath: root.appendingPathComponent("recovery/transaction.json").path))
            c.expect("no staging leftovers remain", stagingLeftovers(root).isEmpty, "\(stagingLeftovers(root))")
            let stateFile = root.appendingPathComponent("recovery/state.json")
            let stateData = try JSONDecoder().decode([String: AnyJSONValue].self, from: Data(contentsOf: stateFile))
            c.expect("state json has install_generation 2", stateData["install_generation"]?.intValue == 2, "\(String(describing: stateData["install_generation"]))")
            let stateMode = (try fm.attributesOfItem(atPath: stateFile.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
            c.expect("state.json is owner-only 0600", stateMode == 0o600, String(stateMode, radix: 8))
            let manifestURL = root.appendingPathComponent("recovery/predecessor/manifest.json")
            let manifest = try JSONDecoder().decode(VerifiedPredecessor.self, from: Data(contentsOf: manifestURL))
            c.expect("manifest uses relative bundle path", !manifest.bundlePath.hasPrefix("/") && manifest.bundlePath == "predecessor/Darkbloom.app", manifest.bundlePath)
            session.release()
            let probe = try updater.makeStore().loadState()
            c.expect("state readable after session release", probe.current?.version == "1.0.0")
        }

        runScenario("newer-release-installs-normally-after-quarantine") { c, root, updater, _ in
            _ = try installAndPromote(root: root)
            let session = try updater.beginUpdateSession(operation: "operator-rollback", timeout: 0)
            let plan = try updater.rollbackPlan(session: session)
            _ = try updater.rollBackToPredecessor(session: session, plan: plan)
            session.release()
            let staged = try makeStaged(version: "2.1.0", installRoot: root)
            let nextSession = try updater.beginUpdateSession(operation: "qualification-next-install", timeout: 0)
            try nextSession.store.commit(staged: staged, currentVersion: "1.0.0", now: 300)
            nextSession.release()
            let state = try updater.makeStore().loadState()
            c.expect("newer candidate v2.1.0 installed gen 3", state.candidate?.release.version == "2.1.0" && state.candidate?.release.installGeneration == 3,
                     "\(String(describing: state.candidate?.release))")
            c.expect("quarantine remains single-slot v2", state.quarantine?.version == "2.0.0")
            c.expect("v2.1.0 not blocked by v2 quarantine", !state.quarantineBlocks(version: "2.1.0", manualOverride: false))
            c.expect("predecessor snapshot is v1", state.predecessor?.release.version == "1.0.0")
            c.expect("live app is v2.1.0", fileSha(root.appendingPathComponent("Darkbloom.app/Contents/MacOS/darkbloom")) == sha256Hex(Data("2.1.0-darkbloom".utf8)))
        }

        runScenario("rollback-refuses-without-predecessor-and-when-busy") { c, root, updater, _ in
            _ = try freshInstall(version: "1.0.0", root: root)
            let session = try updater.beginUpdateSession(operation: "qualification-plan", timeout: 0)
            do {
                _ = try updater.rollbackPlan(session: session)
                c.expect("fresh install plan refuses noPredecessor", false, "no error")
            } catch let refusal as SelfUpdater.RollbackRefusal {
                c.expect("fresh install plan refuses noPredecessor", refusal == .noPredecessor, "\(refusal)")
                c.expect("noPredecessor description mentions keeps no earlier release", refusal.description.contains("keeps no earlier release to roll back to"))
            } catch { c.expect("fresh install plan refusal type", false, "\(error)") }
            session.release()

            let holder = try UpdateProcessLock.acquire(at: root.appendingPathComponent("recovery/update.lock"), operation: "other-operation", timeout: 0)
            do {
                _ = try updater.rollbackPlan()
                c.expect("busy lock refuses rollback", false, "no error")
            } catch let refusal as SelfUpdater.RollbackRefusal {
                if case .busy(let reason) = refusal {
                    c.expect("busy refusal names holder operation", reason == "other-operation", reason)
                    c.expect("busy description mentions operation running", refusal.description.contains("Another update or recovery operation is running"))
                } else {
                    c.expect("busy refusal case", false, "\(refusal)")
                }
            } catch { c.expect("busy refusal error type", false, "\(error)") }
            holder.release()
            c.expect("live app unchanged after refusals", fileSha(root.appendingPathComponent("Darkbloom.app/Contents/MacOS/darkbloom")) == sha256Hex(Data("1.0.0-darkbloom".utf8)))
            c.expect("no quarantine recorded after refusals", (try updater.makeStore().loadState()).quarantine == nil)
        }

        runScenario("rollback-refuses-after-completed-rollback") { c, root, updater, _ in
            _ = try installAndPromote(root: root)
            let session = try updater.beginUpdateSession(operation: "operator-rollback", timeout: 0)
            let plan = try updater.rollbackPlan(session: session)
            _ = try updater.rollBackToPredecessor(session: session, plan: plan)
            do {
                _ = try updater.rollbackPlan(session: session)
                c.expect("second rollback refuses", false, "no error")
            } catch let refusal as SelfUpdater.RollbackRefusal {
                if case .nothingToRollBack(let installed) = refusal {
                    c.expect("nothingToRollBack names installed v1.0.0", installed == "1.0.0", installed)
                } else { c.expect("nothingToRollBack case", false, "\(refusal)") }
            } catch { c.expect("second rollback error type", false, "\(error)") }
            session.release()
            c.expect("live app remains v1", fileSha(root.appendingPathComponent("Darkbloom.app/Contents/MacOS/darkbloom")) == sha256Hex(Data("1.0.0-darkbloom".utf8)))
        }

        runScenario("rollback-refuses-install-changed-outside-updater") { c, root, updater, _ in
            _ = try installAndPromote(root: root)
            try Data("tampered".utf8).write(to: root.appendingPathComponent("Darkbloom.app/Contents/MacOS/darkbloom"))
            let session = try updater.beginUpdateSession(operation: "qualification-plan", timeout: 0)
            do {
                _ = try updater.rollbackPlan(session: session)
                c.expect("tampered install refuses", false, "no error")
            } catch let refusal as SelfUpdater.RollbackRefusal {
                if case .installNotRecorded(let version) = refusal {
                    c.expect("installNotRecorded names 2.0.0", version == "2.0.0" || version.hasPrefix("2.0.0:"), version)
                } else { c.expect("installNotRecorded case", false, "\(refusal)") }
            } catch { c.expect("tampered install error type", false, "\(error)") }
            session.release()
            let state = try updater.makeStore().loadState()
            c.expect("quarantine not written on refusal", state.quarantine == nil)
            c.expect("tampered live app untouched", fileSha(root.appendingPathComponent("Darkbloom.app/Contents/MacOS/darkbloom")) == sha256Hex(Data("tampered".utf8)))
        }

        runScenario("rollback-refuses-tampered-predecessor") { c, root, updater, _ in
            _ = try installAndPromote(root: root)
            try Data("bad-predecessor".utf8).write(to: root.appendingPathComponent("recovery/predecessor/Darkbloom.app/Contents/MacOS/darkbloom"))
            let session = try updater.beginUpdateSession(operation: "qualification-plan", timeout: 0)
            do {
                _ = try updater.rollbackPlan(session: session)
                c.expect("tampered predecessor refuses", false, "no error")
            } catch let refusal as SelfUpdater.RollbackRefusal {
                if case .predecessorUnusable(let reason) = refusal {
                    c.expect("predecessorUnusable mentions predecessor refused", reason.contains("predecessor refused") || reason.contains("hash mismatch"), reason)
                } else { c.expect("predecessorUnusable case", false, "\(refusal)") }
            } catch { c.expect("tampered predecessor error type", false, "\(error)") }
            session.release()
            c.expect("live app remains v2", fileSha(root.appendingPathComponent("Darkbloom.app/Contents/MacOS/darkbloom")) == sha256Hex(Data("2.0.0-darkbloom".utf8)))
            c.expect("quarantine not written", (try updater.makeStore().loadState()).quarantine == nil)
        }

        runScenario("rollback-refuses-changed-since-confirmation") { c, root, updater, _ in
            _ = try installAndPromote(root: root)
            let session = try updater.beginUpdateSession(operation: "operator-rollback", timeout: 0)
            let plan = try updater.rollbackPlan(session: session)
            var state = try session.store.loadState()
            state.installGeneration += 10
            try session.store.writeState(state)
            do {
                _ = try updater.rollBackToPredecessor(session: session, plan: plan)
                c.expect("changed state refuses at confirmation", false, "no error")
            } catch let refusal as SelfUpdater.RollbackRefusal {
                if case .changedSinceConfirmation(let installed, let predecessor) = refusal {
                    c.expect("changedSinceConfirmation names versions", installed == "2.0.0" && predecessor == "1.0.0", "\(installed)->\(predecessor)")
                } else { c.expect("changedSinceConfirmation case", false, "\(refusal)") }
            } catch { c.expect("changed confirmation error type", false, "\(error)") }
            session.release()
            c.expect("live app remains v2", fileSha(root.appendingPathComponent("Darkbloom.app/Contents/MacOS/darkbloom")) == sha256Hex(Data("2.0.0-darkbloom".utf8)))
            c.expect("quarantine not written", (try updater.makeStore().loadState()).quarantine == nil)
            c.expect("no transaction journal written", !fm.fileExists(atPath: root.appendingPathComponent("recovery/transaction.json").path))
        }

        let rollbackFaults: [UpdateRecoveryStore.FaultPoint] = [
            .transactionPersisted, .liveLayoutExchanged, .liveLayoutReplaced, .statePersisted, .transactionRemoved,
        ]
        for point in rollbackFaults {
            runScenario("interrupted-rollback-recovers-after-\(point)") { c, root, _, _ in
                let fixture = try installAndPromote(root: root)
                let once = Once()
                let injector: @Sendable (UpdateRecoveryStore.FaultPoint) throws -> Void = { fault in
                    if fault == point, once.claim() { throw InjectedFault(point: "\(point)") }
                }
                let crashing = SelfUpdater(installRoot: root, verifyCodeSignatures: false, currentVersion: "2.0.0", now: { 100 }, faultInjector: injector)
                let session = try crashing.beginUpdateSession(operation: "operator-rollback", timeout: 0)
                _ = try crashing.rollbackPlan(session: session)
                do {
                    _ = try session.rollback(now: 150, reason: "rolled back by the operator to v1.0.0 (darkbloom update --rollback)")
                    c.expect("rollback crashes at \(point)", false, "no error")
                } catch is InjectedFault {
                    c.expect("rollback crashes at \(point)", true)
                } catch {
                    c.expect("rollback crashes with injected fault at \(point)", false, "\(error)")
                }
                session.release()
                let recovery = UpdateRecoveryStore(installRoot: root, verifyCodeSignatures: false)
                try recovery.recoverInterruptedTransaction(now: 500)
                let state = try recovery.loadState()
                let restoredTree = try UpdateAtomicFilesystem.treeHash(root: liveApp(root))
                c.expect("recovery restores parent tree byte-for-byte", restoredTree == fixture.oldTree)
                c.expect("recovery completes rollback state", state.current?.version == "1.0.0" && state.candidate == nil)
                c.expect("recovery quarantines v2", state.quarantine?.version == "2.0.0")
                c.expect("recovery advances install generation once to 2", state.installGeneration == 2, "\(state.installGeneration)")
                c.expect("recovery clears rollbackSource", state.rollbackSource == nil)
                c.expect("recovery removes journal", !fm.fileExists(atPath: root.appendingPathComponent("recovery/transaction.json").path))
                if point == .transactionRemoved {
                    c.expect("crash after journal removal leaves only the swapped-out staging copy", stagingLeftovers(root).count == 1 && stagingLeftovers(root)[0].hasPrefix(".rollback-staging"), "\(stagingLeftovers(root))")
                } else {
                    c.expect("recovery cleans staging dirs", stagingLeftovers(root).isEmpty, "\(stagingLeftovers(root))")
                }
                c.expect("second recovery call is idempotent", {
                    let again = UpdateRecoveryStore(installRoot: root, verifyCodeSignatures: false)
                    do {
                        try again.recoverInterruptedTransaction(now: 600)
                        let s2 = try again.loadState()
                        return s2.installGeneration == 2 && s2.current?.version == "1.0.0" && s2.quarantine?.version == "2.0.0"
                    } catch { return false }
                }())
            }
        }

        let installFaults: [UpdateRecoveryStore.FaultPoint] = [
            .predecessorPromoted, .transactionPersisted, .liveLayoutExchanged, .liveLayoutReplaced, .statePersisted, .transactionRemoved,
        ]
        for point in installFaults {
            runScenario("interrupted-install-recovers-after-\(point)") { c, root, _, _ in
                let oldTree = try freshInstall(version: "1.0.0", root: root)
                let staged = try makeStaged(version: "2.0.0", installRoot: root)
                let newTree = try UpdateAtomicFilesystem.treeHash(root: staged.extractedApp)
                let once = Once()
                let injector: @Sendable (UpdateRecoveryStore.FaultPoint) throws -> Void = { fault in
                    if fault == point, once.claim() { throw InjectedFault(point: "\(point)") }
                }
                let crashing = SelfUpdater(installRoot: root, verifyCodeSignatures: false, currentVersion: "1.0.0", now: { 100 }, faultInjector: injector)
                let session = try crashing.beginUpdateSession(operation: "qualification-install", timeout: 0)
                do {
                    try session.store.commit(staged: staged, currentVersion: "1.0.0", now: 100)
                    c.expect("commit crashes at \(point)", false, "no error")
                } catch is InjectedFault {
                    c.expect("commit crashes at \(point)", true)
                } catch {
                    c.expect("commit crashes with injected fault at \(point)", false, "\(error)")
                }
                if point == .predecessorPromoted { staged.discard() }
                session.release()
                let recovery = UpdateRecoveryStore(installRoot: root, verifyCodeSignatures: false)
                try recovery.recoverInterruptedTransaction(now: 500)
                let state = try recovery.loadState()
                c.expect("state predecessor is v1", state.predecessor?.release.version == "1.0.0")
                c.expect("recovery removes journal", !fm.fileExists(atPath: root.appendingPathComponent("recovery/transaction.json").path))
                if point == .predecessorPromoted {
                    c.expect("pre-promotion fault keeps old app live", (try UpdateAtomicFilesystem.treeHash(root: liveApp(root))) == oldTree)
                    c.expect("no candidate recorded before journal", state.candidate == nil)
                    c.expect("predecessor manifest recovered from disk", state.predecessor?.release.installGeneration == 0)
                    let retry = try SelfUpdater(installRoot: root, verifyCodeSignatures: false, currentVersion: "1.0.0", now: { 100 })
                        .beginUpdateSession(operation: "qualification-retry", timeout: 0)
                    let stagedAgain = try makeStaged(version: "2.0.0", installRoot: root)
                    do {
                        try retry.store.commit(staged: stagedAgain, currentVersion: "1.0.0", now: 200)
                        let after = try retry.store.loadState()
                        c.expect("retry commit succeeds with candidate v2 gen1", after.candidate?.release.version == "2.0.0" && after.candidate?.release.installGeneration == 1,
                                 "\(String(describing: after.candidate?.release))")
                    } catch {
                        c.expect("retry commit succeeds", false, "\(error)")
                    }
                    retry.release()
                } else {
                    c.expect("recovery leaves new app live", (try UpdateAtomicFilesystem.treeHash(root: liveApp(root))) == newTree)
                    c.expect("recovery records candidate v2 gen 1", state.candidate?.release.version == "2.0.0" && state.candidate?.release.installGeneration == 1,
                             "\(String(describing: state.candidate?.release))")
                    c.expect("recovery keeps install generation 1", state.installGeneration == 1, "\(state.installGeneration)")
                    if point == .transactionRemoved {
                        c.expect("crash after journal removal leaves only the swapped-out staging copy", stagingLeftovers(root).count == 1 && stagingLeftovers(root)[0].hasPrefix(".w210-stage"), "\(stagingLeftovers(root))")
                    } else {
                        c.expect("recovery cleans staging dirs", stagingLeftovers(root).isEmpty, "\(stagingLeftovers(root))")
                    }
                    c.expect("live app matches candidate record", (try recovery.liveMatches(state.candidate!.release)))
                }
            }
        }

        struct UpdateResult: Encodable {
            let suite: String
            let binary: String
            let isolated: Bool
            let homeOverride: String
            let sourceRoot: String
            let sourceFiles: [String: String]
            let scenarios: [ScenarioReceipt]
            let passed: Int
            let failed: Int
        }
        let result = UpdateResult(
            suite: "rollout-qualification/update-rollback",
            binary: "UpdateRollbackQualification",
            isolated: true,
            homeOverride: "explicit installRoot under harness work dir; no default HOME path used",
            sourceRoot: sourceRoot,
            sourceFiles: [
                "provider-swift/Sources/ProviderCore/Update/UpdateRecoveryStore.swift": fileSha(sourceRoot + "/provider-swift/Sources/ProviderCore/Update/UpdateRecoveryStore.swift"),
                "provider-swift/Sources/ProviderCore/Update/UpdateInstallLayout.swift": fileSha(sourceRoot + "/provider-swift/Sources/ProviderCore/Update/UpdateInstallLayout.swift"),
                "provider-swift/Sources/ProviderCore/Update/UpdateSession.swift": fileSha(sourceRoot + "/provider-swift/Sources/ProviderCore/Update/UpdateSession.swift"),
                "provider-swift/Sources/ProviderCore/Update/UpdateRecoveryState.swift": fileSha(sourceRoot + "/provider-swift/Sources/ProviderCore/Update/UpdateRecoveryState.swift"),
                "provider-swift/Sources/ProviderCore/Update/UpdateAtomicFilesystem.swift": fileSha(sourceRoot + "/provider-swift/Sources/ProviderCore/Update/UpdateAtomicFilesystem.swift"),
                "provider-swift/Sources/ProviderCore/Update/UpdateProcessLock.swift": fileSha(sourceRoot + "/provider-swift/Sources/ProviderCore/Update/UpdateProcessLock.swift"),
                "provider-swift/Sources/ProviderCore/Update/SelfUpdater+Rollback.swift": fileSha(sourceRoot + "/provider-swift/Sources/ProviderCore/Update/SelfUpdater+Rollback.swift"),
                "provider-swift/Sources/ProviderCore/Update/SemanticVersion.swift": fileSha(sourceRoot + "/provider-swift/Sources/ProviderCore/Update/SemanticVersion.swift"),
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
        print("update-rollback: \(receipts.filter { $0.status == "PASS" }.count) passed, \(receipts.filter { $0.status != "PASS" }.count) failed")
        exit(receipts.allSatisfy { $0.status == "PASS" } ? 0 : 1)
    }
}
