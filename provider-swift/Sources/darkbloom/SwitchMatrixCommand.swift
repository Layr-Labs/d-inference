import Foundation
import ArgumentParser
import ProviderCore

/// Read-only view of the LaunchAgent switch forwarding activation matrix.
/// It evaluates the same pure forwarding functions `darkbloom start` uses and
/// never reads or writes the installed plist, never calls `launchctl` and never
/// changes the environment of a running service.
struct SwitchMatrix: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "switch-matrix",
        abstract: "Show which provider switches reach a foreground process and an installed service.",
        discussion: """
        For each known switch, probes LaunchAgent.passthroughEnvironment, the
        single-Mac LaunchAgent plist environment and the reviewed-serving-profile
        gate. Read-only: no installed plist, launchd job or running service is
        read or changed. A restart reuses the saved plist; stop and start with
        the intended environment to regenerate it.
        """
    )

    @Flag(help: "Emit the matrix as JSON.")
    var json = false

    @Flag(help: "Emit the matrix as a Markdown table.")
    var markdown = false

    @Option(help: "Show only this environment key.")
    var key: String?

    @Flag(name: .customLong("environment"), help: "Show rows for keys set in this process's environment.")
    var environment = false

    mutating func run() async throws {
        if json && markdown {
            throw ValidationError("choose --json or --markdown, not both")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if environment {
            var entries = ProviderSwitchActivationMatrix.currentEnvironment(ProcessInfo.processInfo.environment)
            if let key {
                entries = entries.filter { $0.key == key }
            }
            if json {
                print(String(decoding: try encoder.encode(entries), as: UTF8.self))
            } else if entries.isEmpty {
                print("No known provider switch keys are set in this process's environment.")
            } else {
                print(ProviderSwitchActivationMatrix.textTable(entries))
            }
            return
        }
        let all = ProviderSwitchActivationMatrix.rows()
        let rows: [ProviderSwitchActivationMatrix.Row]
        if let key {
            guard let row = all.first(where: { $0.key == key }) else {
                throw ValidationError("unknown switch key: \(key)")
            }
            rows = [row]
        } else {
            rows = all
        }
        if json {
            let report = SwitchMatrixReport(
                summary: ProviderSwitchActivationMatrix.summary(rows), rows: rows)
            print(String(decoding: try encoder.encode(report), as: UTF8.self))
        } else if markdown {
            print(ProviderSwitchActivationMatrix.markdown(rows))
        } else {
            for line in ProviderSwitchActivationMatrix.summaryLines(ProviderSwitchActivationMatrix.summary(rows)) {
                print(line)
            }
            print("")
            print(ProviderSwitchActivationMatrix.textTable(rows))
        }
    }
}

struct SwitchMatrixReport: Encodable {
    let summary: ProviderSwitchActivationMatrix.Summary
    let rows: [ProviderSwitchActivationMatrix.Row]
}
