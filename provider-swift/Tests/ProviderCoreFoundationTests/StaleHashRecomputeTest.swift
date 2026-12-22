import XCTest

@testable import ProviderCoreFoundation

/// Regression for the stale-model-hash bug: the provider daemon used to compute
/// weight hashes ONCE at startup and report that frozen value forever. When a
/// model was re-published and re-downloaded while the daemon ran, the daemon
/// kept reporting the old hash and the coordinator hard-untrusted it for a
/// "model swap" even though the disk was correct.
///
/// The fix re-runs `WeightHasher.computeHash(snapshotDir:)` at model (re)load.
/// This test pins the primitive that fix relies on: re-hashing the same
/// snapshot directory reflects changed bytes, and is stable when nothing
/// changed.
final class StaleHashRecomputeTest: XCTestCase {

    private var snapshotDir: URL!

    override func setUpWithError() throws {
        snapshotDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("stale-hash-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        try Data("{\"model_type\":\"test\"}".utf8)
            .write(to: snapshotDir.appendingPathComponent("config.json"))
        try Data("original-weights-v1".utf8)
            .write(to: snapshotDir.appendingPathComponent("model.safetensors"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: snapshotDir)
    }

    func testRecomputeIsStableWhenFilesUnchanged() throws {
        let first = WeightHasher.computeHash(snapshotDir: snapshotDir)
        let second = WeightHasher.computeHash(snapshotDir: snapshotDir)
        XCTAssertNotNil(first)
        XCTAssertEqual(first, second, "re-hashing unchanged files must be deterministic")
    }

    func testRecomputeReflectsChangedWeights() throws {
        let before = WeightHasher.computeHash(snapshotDir: snapshotDir)
        XCTAssertNotNil(before)

        // Simulate a model re-publish landing on disk: same file name, new bytes.
        try Data("republished-weights-v2".utf8)
            .write(to: snapshotDir.appendingPathComponent("model.safetensors"))

        let after = WeightHasher.computeHash(snapshotDir: snapshotDir)
        XCTAssertNotNil(after)
        XCTAssertNotEqual(
            before, after,
            "recompute must reflect the bytes on disk — a frozen value here is the stale-hash bug")

        // Restoring the original bytes restores the original hash (content-,
        // not mtime-, addressed).
        try Data("original-weights-v1".utf8)
            .write(to: snapshotDir.appendingPathComponent("model.safetensors"))
        XCTAssertEqual(WeightHasher.computeHash(snapshotDir: snapshotDir), before)
    }

    /// A captured file (here the chat template) edited to the same size, with
    /// its mtime restored, still changes the fingerprint, so a reload cannot
    /// reuse the hash of the bytes it replaced.
    func testSnapshotFingerprintDetectsAnArtifactEditThatKeepsSizeAndMtime() throws {
        let template = snapshotDir.appendingPathComponent("chat_template.jinja")
        try Data("{{ messages[0].content }}".utf8).write(to: template)
        // A whole-second time survives the round trip through the file system
        // exactly, so the restored mtime equals the first one.
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: template.path)
        let first = try XCTUnwrap(WeightHasher.snapshotFingerprint(snapshotDir: snapshotDir))
        try Data("{{ messages[1].content }}".utf8).write(to: template)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: template.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: template.path)
        XCTAssertEqual(attributes[.modificationDate] as? Date, mtime)
        XCTAssertEqual(attributes[.size] as? UInt64, UInt64("{{ messages[0].content }}".utf8.count))
        XCTAssertNotEqual(WeightHasher.snapshotFingerprint(snapshotDir: snapshotDir), first)
    }

    func testSnapshotFingerprintDetectsChange() throws {
        // The fingerprint is the cheap stand-in that lets reloads skip the full
        // re-hash: it must be stable while files are untouched and change when
        // a file is rewritten (size or mtime moves).
        let first = WeightHasher.snapshotFingerprint(snapshotDir: snapshotDir)
        XCTAssertNotNil(first)
        XCTAssertEqual(WeightHasher.snapshotFingerprint(snapshotDir: snapshotDir), first)

        // Rewrite with different content (size changes).
        try Data("republished-weights-v2-longer".utf8)
            .write(to: snapshotDir.appendingPathComponent("model.safetensors"))
        let after = WeightHasher.snapshotFingerprint(snapshotDir: snapshotDir)
        XCTAssertNotNil(after)
        XCTAssertNotEqual(first, after, "fingerprint must change when a weight file is rewritten")

        // Empty/missing dir → nil (callers must re-hash).
        let empty = FileManager.default.temporaryDirectory
            .appendingPathComponent("fp-empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        XCTAssertNil(WeightHasher.snapshotFingerprint(snapshotDir: empty))
    }

    /// The digest addresses content alone: rewriting a weight file with
    /// same-size bytes and restoring its modification time still changes it.
    func testRecomputeReflectsSameSizeEditWithRestoredModificationTime() throws {
        let weights = snapshotDir.appendingPathComponent("model.safetensors")
        let before = try XCTUnwrap(WeightHasher.computeHash(snapshotDir: snapshotDir))
        let modified = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: weights.path)

        var bytes = try Data(contentsOf: weights)
        bytes[bytes.count - 1] ^= 0x01
        try bytes.write(to: weights)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: weights.path)
        let restored = try FileManager.default.attributesOfItem(atPath: weights.path)
        XCTAssertEqual(restored[.modificationDate] as? Date, modified)

        XCTAssertNotEqual(WeightHasher.computeHash(snapshotDir: snapshotDir), before)
    }
}
