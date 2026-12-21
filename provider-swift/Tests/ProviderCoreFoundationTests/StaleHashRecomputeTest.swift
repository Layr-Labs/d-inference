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
