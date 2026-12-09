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
}
