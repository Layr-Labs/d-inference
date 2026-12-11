import Foundation
import ProviderCoreFoundation
import Testing

@Suite("Verified non-weight model artifacts")
struct VerifiedModelArtifactsTests {
    @Test func snapshotSymlinkIsReadOnceAndDiskDriftIsRefused() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = Data(#"{"model_type":"qwen4_moe"}"#.utf8)
        let blob = directory.appendingPathComponent("blob")
        try config.write(to: blob)
        try FileManager.default.createSymbolicLink(
            at: directory.appendingPathComponent("config.json"), withDestinationURL: blob)
        let artifacts = try VerifiedModelArtifacts.capture(from: directory)
        try artifacts.verifyMatchesDirectory(directory)
        #expect(try artifacts.parseConfigJSON().modelType == "qwen4_moe")
        #expect(try artifacts.bytes(for: "tokenizer.json") == nil)
        let reloaded = try VerifiedModelArtifacts(files: ["config.json": config],
            expectedFileDigests: artifacts.fileDigests, expectedManifestSHA256: artifacts.manifestSHA256)
        #expect(reloaded.manifestSHA256 == artifacts.manifestSHA256)
        try Data(#"{"model_type":"other"}"#.utf8).write(to: blob)
        #expect(throws: VerifiedModelArtifacts.Failure.digestMismatch("config.json")) {
            try artifacts.verifyMatchesDirectory(directory)
        }
        #expect(try artifacts.requiredBytes(for: "config.json") == config)
        #expect(throws: VerifiedModelArtifacts.Failure.oversizedArtifact("config.json")) {
            _ = try VerifiedModelArtifacts.capture(from: directory, maximumFileBytes: 4)
        }
    }

    @Test func anUnexpectedDigestOrMissingConfigurationFailsClosed() throws {
        #expect(throws: VerifiedModelArtifacts.Failure.missingRequiredArtifact("config.json")) {
            _ = try VerifiedModelArtifacts(files: [:])
        }
        #expect(throws: VerifiedModelArtifacts.Failure.manifestDigestMismatch) {
            _ = try VerifiedModelArtifacts(files: ["config.json": Data("{}".utf8)], expectedManifestSHA256: "wrong")
        }
    }

    @Test func chatTemplateJSONIsCapturedAndDiskMutationsFailVerification() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = Data(#"{"model_type":"gemma4"}"#.utf8)
        let templateJSON = Data(#"{"chat_template":"A:{{ messages[0]['content'] }}"}"#.utf8)
        try config.write(to: directory.appendingPathComponent("config.json"))
        let sidecar = directory.appendingPathComponent("chat_template.json")
        try templateJSON.write(to: sidecar)

        let artifacts = try VerifiedModelArtifacts.capture(from: directory)
        #expect(try artifacts.bytes(for: "chat_template.json") == templateJSON)
        #expect(artifacts.fileDigests["chat_template.json"] != nil)
        try artifacts.verifyMatchesDirectory(directory)

        // Modifying chat_template.json after capture is detected while captured bytes stay intact.
        try Data(#"{"chat_template":"TAMPERED"}"#.utf8).write(to: sidecar)
        #expect(throws: VerifiedModelArtifacts.Failure.digestMismatch("chat_template.json")) {
            try artifacts.verifyMatchesDirectory(directory)
        }
        #expect(try artifacts.bytes(for: "chat_template.json") == templateJSON)

        // Adding chat_template.json after a capture without one is also detected.
        try FileManager.default.removeItem(at: sidecar)
        let withoutSidecar = try VerifiedModelArtifacts.capture(from: directory)
        #expect(try withoutSidecar.bytes(for: "chat_template.json") == nil)
        try templateJSON.write(to: sidecar)
        #expect(throws: VerifiedModelArtifacts.Failure.digestMismatch("chat_template.json")) {
            try withoutSidecar.verifyMatchesDirectory(directory)
        }
    }
}
