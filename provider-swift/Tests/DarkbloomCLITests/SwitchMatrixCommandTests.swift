import ArgumentParser
import Foundation
import ProviderCore
import Testing
#if canImport(Darwin)
import Darwin
#endif

@testable import darkbloom
@testable import ProviderCore

@Suite("switch-matrix CLI")
struct SwitchMatrixCommandTests {
    static let key = "DARKBLOOM_QWEN4_A3B_PREFILL_STRIPE"

    @Test func flagsParseAndValidateAtTheRoot() throws {
        let defaultCommand = try #require(
            try Darkbloom.parseAsRoot(["switch-matrix"]) as? SwitchMatrix)
        try defaultCommand.validate()
        let keyed = try #require(
            try Darkbloom.parseAsRoot(["switch-matrix", "--key", Self.key, "--json"]) as? SwitchMatrix)
        try keyed.validate()
        #expect(keyed.key == Self.key && keyed.json)
        let markdown = try #require(
            try Darkbloom.parseAsRoot(["switch-matrix", "--markdown"]) as? SwitchMatrix)
        try markdown.validate()
        #expect(markdown.markdown)
        let environment = try #require(
            try Darkbloom.parseAsRoot(["switch-matrix", "--environment", "--key", Self.key]) as? SwitchMatrix)
        try environment.validate()
        #expect(environment.environment && environment.key == Self.key)
    }

    @Test func invalidFlagCombinationsAndUnknownKeysExit64() throws {
        let cases: [([String], String)] = [
            (["--json", "--markdown"], "choose --json or --markdown, not both"),
            (["--environment", "--markdown"], "choose --environment or --markdown, not both"),
            (["--key", "NOT_A_REAL_SWITCH"], "unknown switch key: NOT_A_REAL_SWITCH"),
            (["--environment", "--key", "NOT_A_REAL_SWITCH"], "unknown switch key: NOT_A_REAL_SWITCH"),
            (["--json", "--key", "NOT_A_REAL_SWITCH"], "unknown switch key: NOT_A_REAL_SWITCH"),
        ]
        for (arguments, message) in cases {
            let error = try #require(#expect(throws: (any Error).self) {
                _ = try Darkbloom.parseAsRoot(["switch-matrix"] + arguments)
            })
            #expect(Darkbloom.message(for: error) == message, "\(arguments)")
            #expect(Darkbloom.exitCode(for: error) == .validationFailure, "\(arguments)")
        }
    }

    @Test func renderedViewsCoverEveryFlagAndJSONShape() throws {
        let rows = ProviderSwitchActivationMatrix.rows()
        var json = try SwitchMatrix.parse(["--json"])
        try json.validate()
        let report = try JSONDecoder().decode(
            SwitchMatrixReport.self, from: Data(try json.rendered(environmentValues: [:]).utf8))
        #expect(report.rows == rows)
        #expect(report.summary == ProviderSwitchActivationMatrix.summary(rows))

        var keyJSON = try SwitchMatrix.parse(["--json", "--key", Self.key])
        try keyJSON.validate()
        let oneReport = try JSONDecoder().decode(
            SwitchMatrixReport.self, from: Data(try keyJSON.rendered(environmentValues: [:]).utf8))
        #expect(oneReport.rows.map(\.key) == [Self.key])
        #expect(oneReport.summary.keys == 1)

        var markdown = try SwitchMatrix.parse(["--markdown"])
        try markdown.validate()
        #expect(try markdown.rendered(environmentValues: [:])
            == ProviderSwitchActivationMatrix.markdown(rows))

        var text = try SwitchMatrix.parse([])
        try text.validate()
        let textOutput = try text.rendered(environmentValues: [:])
        #expect(textOutput.contains("Switches: \(rows.count)"))
        #expect(textOutput.contains(ProviderSwitchActivationMatrix.textTable(rows)))

        var environment = try SwitchMatrix.parse(["--environment"])
        try environment.validate()
        let envValues = [
            "DARKBLOOM_COMPACT_FRAMING": "1",
            "DARKBLOOM_GEMMA_SCHEMA_COERCION": "1",
            SDKFeatureDefaults.injectedMarkerKey: "DARKBLOOM_GEMMA_SCHEMA_COERCION",
        ]
        let envOutput = try environment.rendered(environmentValues: envValues)
        #expect(envOutput.contains("DARKBLOOM_COMPACT_FRAMING"))
        #expect(!envOutput.contains("DARKBLOOM_GEMMA_SCHEMA_COERCION"))
        #expect(!envOutput.contains(SDKFeatureDefaults.injectedMarkerKey))
        #expect(try environment.rendered(environmentValues: [:])
            == "No known provider switch keys are set in this process's environment.")

        var envJSON = try SwitchMatrix.parse(["--environment", "--json"])
        try envJSON.validate()
        let entries = try JSONDecoder().decode(
            [ProviderSwitchActivationMatrix.EnvironmentEntry].self,
            from: Data(try envJSON.rendered(environmentValues: ["DARKBLOOM_COMPACT_FRAMING": "1"]).utf8))
        #expect(entries.map(\.key) == ["DARKBLOOM_COMPACT_FRAMING"])

        var envKey = try SwitchMatrix.parse(["--environment", "--key", "DARKBLOOM_COMPACT_FRAMING"])
        try envKey.validate()
        #expect(try envKey.rendered(environmentValues: envValues)
            == ProviderSwitchActivationMatrix.textTable(
                ProviderSwitchActivationMatrix.currentEnvironment(envValues)))
    }

    @Test func defaultCommandPrintsTheSelectedRow() async {
        let result = await #expect(
            processExitsWith: .success, observing: [\.standardOutputContent]
        ) {
            try await runCLICommand(SwitchMatrix.self, ["switch-matrix", "--key", Self.key])
        }
        let output = String(decoding: result?.standardOutputContent ?? [], as: UTF8.self)
        #expect(output.contains("Switches: 1"))
        #expect(output.contains(Self.key))
    }

    @Test func unknownKeyExits64ThroughTheCLI() async {
        let result = await #expect(
            processExitsWith: .exitCode(64), observing: [\.standardErrorContent]
        ) {
            do {
                _ = try Darkbloom.parseAsRoot(["switch-matrix", "--key", "NOT_A_REAL_SWITCH"])
            } catch {
                Darkbloom.exit(afterRunWithError: error)
            }
        }
        let errorText = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(errorText.contains("unknown switch key: NOT_A_REAL_SWITCH"))
    }

    @Test func environmentViewOmitsDefaultsInjectedByApply() async {
        await #expect(processExitsWith: .success) {
            setenv("DARKBLOOM_COMPACT_FRAMING", "1", 1)
            let injected = SDKFeatureDefaults.apply(
                onByDefault: ["DARKBLOOM_GEMMA_SCHEMA_COERCION"],
                environment: ProcessInfo.processInfo.environment)
            #expect(injected == ["DARKBLOOM_GEMMA_SCHEMA_COERCION"])
            let environment = ProcessInfo.processInfo.environment
            #expect(environment["DARKBLOOM_GEMMA_SCHEMA_COERCION"] == "1")
            #expect(SDKFeatureDefaults.isInjected("DARKBLOOM_GEMMA_SCHEMA_COERCION", in: environment))
            var command = try SwitchMatrix.parse(["--environment"])
            try command.validate()
            let output = try command.rendered(environmentValues: environment)
            #expect(output.contains("DARKBLOOM_COMPACT_FRAMING"))
            #expect(!output.contains("DARKBLOOM_GEMMA_SCHEMA_COERCION"))
        }
    }
}
