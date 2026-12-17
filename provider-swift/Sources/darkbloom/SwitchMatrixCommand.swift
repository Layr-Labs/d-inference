import Foundation
import ArgumentParser
import ProviderCore

/// Read-only view of the LaunchAgent switch forwarding activation matrix.
/// It evaluates the pure forwarding functions `darkbloom start` uses and never
/// reads or writes the installed plist, never calls `launchctl` and never
/// changes the environment of a running service.
struct SwitchMatrix: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "switch-matrix",
        abstract: "Show which provider switches reach a foreground process and an installed service.",
        discussion: """
        For each known switch, probes LaunchAgent.passthroughEnvironment, the
        single-Mac LaunchAgent plist environment and the reviewed-serving-profile
        gate for non-Qwen4 and Qwen4 model types. Read-only: no installed plist,
        launchd job or running service is read or changed. A restart reuses the
        saved plist; stop and start with the intended environment to regenerate it.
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

    func validate() throws {
        if json && markdown {
            throw ValidationError("choose --json or --markdown, not both")
        }
        if environment && markdown {
            throw ValidationError("choose --environment or --markdown, not both")
        }
        if let key {
            guard ProviderSwitchActivationMatrix.candidateKeys().contains(key) else {
                throw ValidationError("unknown switch key: \(key)")
            }
        }
    }

    func rendered(environmentValues: [String: String]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if environment {
            var entries = ProviderSwitchActivationMatrix.currentEnvironment(environmentValues)
            if let key {
                entries = entries.filter { $0.key == key }
            }
            if json {
                return String(decoding: try encoder.encode(entries), as: UTF8.self)
            }
            if entries.isEmpty {
                return "No known provider switch keys are set in this process's environment."
            }
            return ProviderSwitchActivationMatrix.textTable(entries)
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
            return String(decoding: try encoder.encode(report), as: UTF8.self)
        }
        if markdown {
            return ProviderSwitchActivationMatrix.markdown(rows)
        }
        return ProviderSwitchActivationMatrix.summaryLines(ProviderSwitchActivationMatrix.summary(rows))
            .joined(separator: "\n")
            + "\n\n"
            + ProviderSwitchActivationMatrix.textTable(rows)
    }

    mutating func run() async throws {
        try validate()
        print(try rendered(environmentValues: ProcessInfo.processInfo.environment))
    }
}

struct SwitchMatrixReport: Codable, Equatable {
    let summary: ProviderSwitchActivationMatrix.Summary
    let rows: [ProviderSwitchActivationMatrix.Row]
}
