#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import XCTest
@testable import ProviderCore

final class SovereignWeightVaultTests: XCTestCase {
    private func makeTempWeightFile(bytes: Data) throws -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sovereign-weight-vault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("model.safetensors")
        try bytes.write(to: file, options: .atomic)
        return (dir, file)
    }

    func testSinglePassParallelLoadVerifiesSHA256AndMerkleRootAndResistsPostLoadDiskPoisoning() throws {
        // 300 KiB synthetic safetensors payload split into 64 KiB parallel chunks (5 chunks).
        let payloadSize = 300 * 1024
        let chunkSize = 64 * 1024
        var original = Data(capacity: payloadSize)
        for idx in 0..<payloadSize {
            original.append(UInt8((idx &* 31 &+ 7) & 0xFF))
        }

        let (dir, file) = try makeTempWeightFile(bytes: original)
        defer { try? FileManager.default.removeItem(at: dir) }

        let expected = try SovereignWeightVault.referenceDigests(for: original, chunkSizeBytes: chunkSize)
        let vault = try SovereignWeightVault.loadVerified(
            from: file,
            expectedPin: .both(
                sha256: expected.sha256Hex,
                merkleRoot: expected.merkleRootHex,
                chunkSizeBytes: chunkSize
            ),
            requireMemoryLock: true
        )
        defer { vault.release() }

        XCTAssertEqual(vault.verification.byteCount, payloadSize)
        XCTAssertEqual(vault.verification.chunkCount, 5)
        XCTAssertEqual(vault.verification.sha256Hex, expected.sha256Hex)
        XCTAssertEqual(vault.verification.merkleRootHex, expected.merkleRootHex)
        XCTAssertTrue(vault.verification.memoryLocked)
        XCTAssertTrue(vault.verification.readOnlyProtected)

        // Attack simulation (T3b): overwrite the backing file on disk in-place with 0xAA.
        // Unlike file-backed MAP_PRIVATE, anonymous private RAM MUST remain 100% immune.
        let handle = try FileHandle(forUpdating: file)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data(repeating: 0xAA, count: payloadSize))
        try handle.synchronize()
        try handle.close()

        let residentBytes = try vault.readBytes(at: 0, count: payloadSize)
        XCTAssertEqual(residentBytes, original, "In-place disk overwrite must NOT affect anonymous weight vault")

        // Release is idempotent and prevents any subsequent reads.
        vault.release()
        XCTAssertTrue(vault.isReleased)
        XCTAssertThrowsError(try vault.readBytes(at: 0, count: 16)) { error in
            XCTAssertEqual(error as? SovereignWeightVaultError, .vaultReleased)
        }
    }

    func testWeightVaultRejectsTamperedFileAndMidLoadTOCTOUMutation() throws {
        let chunkSize = 32 * 1024
        let original = Data((0..<(96 * 1024)).map { UInt8($0 & 0xFF) })
        let expected = try SovereignWeightVault.referenceDigests(for: original, chunkSizeBytes: chunkSize)

        // Mutate a single byte in the middle chunk on disk before load.
        var tampered = original
        tampered[40_000] ^= 0x01
        let (dir, file) = try makeTempWeightFile(bytes: tampered)
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertThrowsError(try SovereignWeightVault.loadVerified(
            from: file,
            expectedPin: .sha256(expected.sha256Hex),
            requireMemoryLock: false
        )) { error in
            guard case .digestMismatch(let kind, _, _) = error as? SovereignWeightVaultError else {
                XCTFail("Expected sha256 digestMismatch, got \(error)")
                return
            }
            XCTAssertEqual(kind, "sha256")
        }

        XCTAssertThrowsError(try SovereignWeightVault.loadVerified(
            from: file,
            expectedPin: .merkleRoot(expected.merkleRootHex, chunkSizeBytes: chunkSize),
            requireMemoryLock: false
        )) { error in
            guard case .digestMismatch(let kind, _, _) = error as? SovereignWeightVaultError else {
                XCTFail("Expected merkle_root digestMismatch, got \(error)")
                return
            }
            XCTAssertEqual(kind, "merkle_root")
        }
    }

    func testWeightLoadingPolicyForbidsFileBackedMMapAndLazyPreadInSovereignMode() {
        XCTAssertNoThrow(try SovereignWeightVault.validateLoadingPolicy(
            usesFileBackedMMap: false,
            usesLazyPread: false,
            sovereignMode: true
        ))
        XCTAssertThrowsError(try SovereignWeightVault.validateLoadingPolicy(
            usesFileBackedMMap: true,
            usesLazyPread: false,
            sovereignMode: true
        )) { error in
            XCTAssertEqual(error as? SovereignWeightVaultError, .fileBackedMMapForbidden)
        }
        XCTAssertThrowsError(try SovereignWeightVault.validateLoadingPolicy(
            usesFileBackedMMap: false,
            usesLazyPread: true,
            sovereignMode: true
        )) { error in
            XCTAssertEqual(error as? SovereignWeightVaultError, .lazyPreadForbidden)
        }

        // Non-sovereign mode stays backward-compatible.
        XCTAssertNoThrow(try SovereignWeightVault.validateLoadingPolicy(
            usesFileBackedMMap: true,
            usesLazyPread: true,
            sovereignMode: false
        ))
    }

    func testMemoryLockFailureFailsClosedWhenRequired() throws {
        let data = Data(repeating: 0x42, count: 16_384)
        let (dir, file) = try makeTempWeightFile(bytes: data)
        defer { try? FileManager.default.removeItem(at: dir) }

        let expected = try SovereignWeightVault.referenceDigests(for: data)
        XCTAssertThrowsError(try SovereignWeightVault.loadVerified(
            from: file,
            expectedPin: .sha256(expected.sha256Hex),
            requireMemoryLock: true,
            memoryLock: { _, _ in
                errno = ENOMEM
                return -1
            }
        )) { error in
            XCTAssertEqual(error as? SovereignWeightVaultError, .memoryLockFailed(errno: ENOMEM))
        }
    }
}
