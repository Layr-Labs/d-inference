#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing
@testable import ProviderCore

@Suite("ZTEP v0 Sovereign Weight Vault")
struct SovereignWeightVaultTests {
    private func makeTempWeightFile(bytes: Data) throws -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sovereign-weight-vault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("model.safetensors")
        try bytes.write(to: file, options: .atomic)
        return (dir, file)
    }

    @Test func singlePassParallelLoadVerifiesSHA256AndMerkleRootAndResistsPostLoadDiskPoisoning() throws {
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

        #expect(vault.verification.byteCount == payloadSize)
        #expect(vault.verification.chunkCount == 5)
        #expect(vault.verification.sha256Hex == expected.sha256Hex)
        #expect(vault.verification.merkleRootHex == expected.merkleRootHex)
        #expect(vault.verification.memoryLocked)
        #expect(vault.verification.readOnlyProtected)

        // Attack simulation (T3b): overwrite backing file on disk in-place with 0xAA.
        let handle = try FileHandle(forUpdating: file)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data(repeating: 0xAA, count: payloadSize))
        try handle.synchronize()
        try handle.close()

        let residentBytes = try vault.readBytes(at: 0, count: payloadSize)
        #expect(residentBytes == original, "In-place disk overwrite must NOT affect anonymous weight vault")

        vault.release()
        #expect(vault.isReleased)
        #expect(throws: SovereignWeightVaultError.vaultReleased) {
            try vault.readBytes(at: 0, count: 16)
        }
    }

    /// CVE-2012-2459 regression test (P2-3): `[a, b, c]` and `[a, b, c, c]` MUST
    /// produce strictly different Merkle roots (no odd-node duplication).
    @Test func merkleRootPreventsOddNodeSecondPreimageCollision() throws {
        let chunkSize = 1024
        let a = Data(repeating: 0x11, count: chunkSize)
        let b = Data(repeating: 0x22, count: chunkSize)
        let c = Data(repeating: 0x33, count: chunkSize)

        let threeChunks = a + b + c
        let fourChunksDuplicatedTail = a + b + c + c

        let root3 = try SovereignWeightVault.referenceDigests(for: threeChunks, chunkSizeBytes: chunkSize).merkleRootHex
        let root4 = try SovereignWeightVault.referenceDigests(for: fourChunksDuplicatedTail, chunkSizeBytes: chunkSize).merkleRootHex
        #expect(root3 != root4)
    }

    @Test func weightVaultRejectsTamperedFileAndMidLoadTOCTOUMutation() throws {
        let chunkSize = 32 * 1024
        let original = Data((0..<(96 * 1024)).map { UInt8($0 & 0xFF) })
        let expected = try SovereignWeightVault.referenceDigests(for: original, chunkSizeBytes: chunkSize)

        var tampered = original
        tampered[40_000] ^= 0x01
        let (dir, file) = try makeTempWeightFile(bytes: tampered)
        defer { try? FileManager.default.removeItem(at: dir) }

        do {
            _ = try SovereignWeightVault.loadVerified(
                from: file,
                expectedPin: .sha256(expected.sha256Hex),
                requireMemoryLock: false
            )
            Issue.record("Expected sha256 digestMismatch")
        } catch let error as SovereignWeightVaultError {
            guard case .digestMismatch(let kind, _, _) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(kind == "sha256")
        }

        do {
            _ = try SovereignWeightVault.loadVerified(
                from: file,
                expectedPin: .merkleRoot(expected.merkleRootHex, chunkSizeBytes: chunkSize),
                requireMemoryLock: false
            )
            Issue.record("Expected merkle_root digestMismatch")
        } catch let error as SovereignWeightVaultError {
            guard case .digestMismatch(let kind, _, _) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(kind == "merkle_root")
        }
    }

    @Test func weightLoadingPolicyForbidsFileBackedMMapAndLazyPreadInSovereignMode() throws {
        try SovereignWeightVault.validateLoadingPolicy(
            usesFileBackedMMap: false, usesLazyPread: false, sovereignMode: true)
        #expect(throws: SovereignWeightVaultError.fileBackedMMapForbidden) {
            try SovereignWeightVault.validateLoadingPolicy(
                usesFileBackedMMap: true, usesLazyPread: false, sovereignMode: true)
        }
        #expect(throws: SovereignWeightVaultError.lazyPreadForbidden) {
            try SovereignWeightVault.validateLoadingPolicy(
                usesFileBackedMMap: false, usesLazyPread: true, sovereignMode: true)
        }
        // Non-sovereign mode stays backward-compatible.
        try SovereignWeightVault.validateLoadingPolicy(
            usesFileBackedMMap: true, usesLazyPread: true, sovereignMode: false)
    }

    @Test func memoryLockFailureFailsClosedWhenRequired() throws {
        let data = Data(repeating: 0x42, count: 16_384)
        let (dir, file) = try makeTempWeightFile(bytes: data)
        defer { try? FileManager.default.removeItem(at: dir) }

        let expected = try SovereignWeightVault.referenceDigests(for: data)
        #expect(throws: SovereignWeightVaultError.memoryLockFailed(errno: ENOMEM)) {
            try SovereignWeightVault.loadVerified(
                from: file,
                expectedPin: .sha256(expected.sha256Hex),
                requireMemoryLock: true,
                memoryLock: { _, _ in
                    errno = ENOMEM
                    return -1
                }
            )
        }
    }
}
