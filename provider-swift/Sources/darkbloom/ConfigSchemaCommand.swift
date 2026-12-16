import Foundation
import ArgumentParser
import ProviderCore

struct ConfigSchema: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config-schema",
        abstract: "Print or validate the provider switch/config schema.",
        discussion: """
        Read-only. Reports the provider's single schema for reviewed environment
        kill switches and provider.toml beta toggles; it changes no setting.

        Formats:
          markdown        The generated switch matrix (default).
          json            The versioned schema document.

        Validation checks unique ids, carrier addresses, family prefixes and
        non-empty restoring values. Exits non-zero on any issue.
        """
    )

    enum OutputFormat: String, ExpressibleByArgument, CaseIterable {
        case markdown
        case json
    }

    @Option(name: .long, help: "Output format: markdown (default) or json.")
    var format: OutputFormat = .markdown

    @Flag(name: .long, help: "Validate schema invariants instead of printing the schema.")
    var validate: Bool = false

    mutating func run() async throws {
        if validate {
            let issues = ProviderSwitchSchema.validate()
            guard issues.isEmpty else {
                throw ValidationError(issues.map(\.description).joined(separator: "\n"))
            }
            print(
                "schema ok: \(ProviderSwitchSchema.entries.count) entries (\(ProviderSwitchSchema.version))"
            )
            return
        }
        switch format {
        case .markdown:
            print(ProviderSwitchSchema.markdownMatrix(), terminator: "")
        case .json:
            let data = try ProviderSwitchSchema.jsonData()
            print(String(decoding: data, as: UTF8.self))
        }
    }
}
