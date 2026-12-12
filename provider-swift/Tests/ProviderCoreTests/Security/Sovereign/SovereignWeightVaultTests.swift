import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import ProviderCore
#if canImport(Metal)
import Metal
#endif

final class SovereignWeightVaultTests: XCTestCase {
    private let content = Data("abcdefghij".utf8)
    private let merkle = "e7d05febdc3ef15dccc9935d54c4fadd7456fc043fa991a7429ef279122120cf"
    private let sha = "72399361da6a7754fec986dca5b7cbaf1c810a28ded4abaf56b2106d06cb78b0"

    func testMerkleOnlyLoadKeepsAnonymousBytesAcrossDiskChanges() throws {
        try withWeights { file in
            let poison = Data(repeating: 0x3f, count: content.count)
            let vault = try SovereignWeightVault.loadVerified(
                from: file, expectedPin: .merkleRoot(merkle, chunkSizeBytes: 4),
                beforeVerifyHook: { try poison.write(to: file) })
            XCTAssertEqual(try Data(contentsOf: file), poison)
            XCTAssertEqual(vault.verification.chunkCount, 3)
            XCTAssertEqual(vault.verification.byteCount, content.count)
            XCTAssertEqual(vault.verification.mappedLength % Int(getpagesize()), 0)
            XCTAssertTrue(vault.verification.readOnlyProtected)
            XCTAssertEqual(vault.verification.merkleRootHex, merkle)
            XCTAssertNil(vault.verification.sha256Hex)
            XCTAssertEqual(try vault.withBytes { Data($0) }, content)
            vault.release()
            vault.release()
            XCTAssertThrowsError(try vault.withBytes { Data($0) })
            XCTAssertThrowsError(try SovereignWeightVault.loadVerified(from: file, expectedPin: .sha256(sha)))
        }
    }

    func testOddLeafPromotionBindsLeafAndByteCount() {
        let leaves = ["a", "b", "c"].map { Data(SHA256.hash(data: Data($0.utf8))) }
        let odd = SovereignWeightVault.merkleRoot(fromChunkDigests: leaves, totalByteCount: 3)
        let duplicate = SovereignWeightVault.merkleRoot(
            fromChunkDigests: leaves + [leaves[2]], totalByteCount: 4)
        XCTAssertEqual(hex(odd), "78bc4ad2ac89bfcc796cddcc212a62ae00242f3d1cc340c9e35a7c28dec00a60")
        XCTAssertEqual(hex(duplicate), "82dc4928eda279b40bd3d2fdc1b10051954279671c06bbc1d574231999ba0c78")
        XCTAssertNotEqual(odd, SovereignWeightVault.merkleRoot(fromChunkDigests: leaves, totalByteCount: 4))
    }

    #if canImport(Metal)
    func testZeroCopyMetalBufferRetainsReadOnlyMappingThroughRelease() throws {
        let device = try XCTUnwrapOrSkip(MTLCreateSystemDefaultDevice(), "No Metal device")
        try withWeights { file in
            let vault = try SovereignWeightVault.loadVerified(
                from: file, expectedPin: .both(sha256: sha, merkleRoot: merkle, chunkSizeBytes: 4))
            XCTAssertEqual(vault.verification.sha256Hex, sha)
            let owner = try SovereignMetalWeightBuffer(vault: vault, device: device)
            let buffer = try XCTUnwrap(owner.buffer)
            XCTAssertEqual(owner.byteCount, content.count)
            try vault.withBytes { XCTAssertEqual($0.baseAddress, UnsafeRawPointer(buffer.contents())) }
            // Prove the GPU itself can read from the read-only vaulted mapping.
            let queue = try XCTUnwrap(device.makeCommandQueue())
            let readback = try XCTUnwrap(device.makeBuffer(length: content.count, options: .storageModeShared))
            let command = try XCTUnwrap(queue.makeCommandBuffer())
            let blit = try XCTUnwrap(command.makeBlitCommandEncoder())
            blit.copy(from: buffer, sourceOffset: 0, to: readback, destinationOffset: 0, size: content.count)
            blit.endEncoding()
            command.commit()
            command.waitUntilCompleted()
            XCTAssertEqual(command.status, .completed)
            XCTAssertEqual(Data(bytes: readback.contents(), count: content.count), content)
            owner.release()
            vault.release()
            XCTAssertNil(owner.buffer)
            XCTAssertEqual(Data(bytes: buffer.contents(), count: content.count), content)
        }
    }
    #endif

    func testSensitiveArenaCapAndWipeBeforeUnlock() throws {
        for capacity in [0, -1, SovereignSensitiveArena.maximumCapacityBytes + 1] {
            XCTAssertThrowsError(try SovereignSensitiveArena(capacityBytes: capacity, memoryLock: { _, _ in
                XCTFail("Invalid capacity reached mlock")
                return -1
            })) { XCTAssertEqual($0 as? SovereignWeightVaultError, .sensitiveArenaTooLarge) }
        }

        let unlock = expectation(description: "Wiped allocation reaches munlock once")
        let arena = try SovereignSensitiveArena(
            capacityBytes: 64, memoryLock: { _, _ in 0 },
            memoryUnlock: { address, length in
                XCTAssertTrue(UnsafeRawBufferPointer(start: address, count: length).allSatisfy { $0 == 0 })
                unlock.fulfill()
                return 0
            })
        try arena.withMutableBytes { _ = $0.initializeMemory(as: UInt8.self, repeating: 0x56) }
        XCTAssertEqual(try arena.withBytes { $0.first }, 0x56)
        arena.release()
        arena.release()
        wait(for: [unlock], timeout: 1)
        XCTAssertThrowsError(try arena.withBytes { $0.count })
    }

    func testManifestCacheInvalidatesWhenMtimeIsRestored() throws {
        try withWeights { file in
            var times = [timespec(tv_sec: 1_700_000_000, tv_nsec: 0), timespec(tv_sec: 1_700_000_000, tv_nsec: 0)]
            XCTAssertEqual(utimensat(AT_FDCWD, file.path, &times, 0), 0)
            let cache = SovereignWeightManifestCache()
            let vaults = try SovereignWeightAdmissionPolicy.vaultPinnedSafetensors(
                in: file.deletingLastPathComponent(), pins: [file.lastPathComponent: .sha256(sha)],
                manifestCache: cache)
            let original = try XCTUnwrap(vaults.first).verification.fileIdentity
            XCTAssertEqual(cache.verification(for: file)?.sha256Hex, sha)
            usleep(10_000)
            let handle = try FileHandle(forWritingTo: file)
            try handle.write(contentsOf: Data("X".utf8))
            try handle.close()
            XCTAssertEqual(utimensat(AT_FDCWD, file.path, &times, 0), 0)
            let changed = try XCTUnwrap(SovereignWeightManifestCache.FileIdentity.read(at: file))
            XCTAssertEqual(changed.device, original.device)
            XCTAssertEqual(changed.inode, original.inode)
            XCTAssertEqual(changed.size, original.size)
            XCTAssertEqual(changed.mtimeSec, original.mtimeSec)
            XCTAssertEqual(changed.mtimeNsec, original.mtimeNsec)
            XCTAssertTrue(changed.ctimeSec != original.ctimeSec || changed.ctimeNsec != original.ctimeNsec)
            XCTAssertNil(cache.verification(for: file))
        }
    }

    func testManifestCachePublishesOnlyAfterAllPinsVerify() throws {
        try withWeights { file in
            let directory = file.deletingLastPathComponent()
            let second = directory.appendingPathComponent("z-weights.safetensors")
            try Data("wrong shard bytes".utf8).write(to: second)
            let pins: [String: SovereignWeightPin] = [
                file.lastPathComponent: .sha256(sha), second.lastPathComponent: .sha256(sha)
            ]
            let cache = SovereignWeightManifestCache()
            XCTAssertThrowsError(try SovereignWeightAdmissionPolicy.vaultPinnedSafetensors(
                in: directory, pins: pins, manifestCache: cache))
            XCTAssertNil(cache.verification(for: file))
            XCTAssertNil(cache.verification(for: second))

            try content.write(to: second)
            _ = try SovereignWeightAdmissionPolicy.vaultPinnedSafetensors(
                in: directory, pins: pins, manifestCache: cache)
            XCTAssertEqual(cache.verification(for: file)?.sha256Hex, sha)
            XCTAssertEqual(cache.verification(for: second)?.sha256Hex, sha)
        }
    }

    func testAdmissionAndBuildSpecificOperatorBypass() throws {
        let bypass = [SovereignWeightAdmissionPolicy.disableEnvironmentKey: "1"]
        func check(mmap: Bool, pread: Bool, enforced: Bool = true, environment: [String: String] = [:]) throws {
            try SovereignWeightAdmissionPolicy.validateLoadingPolicy(
                usesFileBackedMMap: mmap, usesLazyPread: pread, enforced: enforced, environment: environment)
        }

        XCTAssertNoThrow(try check(mmap: true, pread: true, enforced: false))
        XCTAssertNoThrow(try check(mmap: false, pread: false))
        XCTAssertThrowsError(try check(mmap: true, pread: false)) {
            XCTAssertEqual($0 as? SovereignWeightVaultError, .fileBackedMMapForbidden)
        }
        XCTAssertThrowsError(try check(mmap: false, pread: true)) {
            XCTAssertEqual($0 as? SovereignWeightVaultError, .lazyPreadForbidden)
        }
        #if DEBUG
        XCTAssertTrue(SovereignWeightAdmissionPolicy.isDisableBypassAllowed)
        XCTAssertTrue(SovereignWeightAdmissionPolicy.isDisabledByOperator(in: bypass))
        XCTAssertNoThrow(try check(mmap: true, pread: true, environment: bypass))
        #else
        XCTAssertFalse(SovereignWeightAdmissionPolicy.isDisableBypassAllowed)
        XCTAssertFalse(SovereignWeightAdmissionPolicy.isDisabledByOperator(in: bypass))
        XCTAssertThrowsError(try check(mmap: true, pread: false, environment: bypass)) {
            XCTAssertEqual($0 as? SovereignWeightVaultError, .fileBackedMMapForbidden)
        }
        XCTAssertThrowsError(try check(mmap: false, pread: true, environment: bypass)) {
            XCTAssertEqual($0 as? SovereignWeightVaultError, .lazyPreadForbidden)
        }
        #endif
    }

    private func withWeights(_ body: (URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("weights.safetensors")
        try content.write(to: file)
        try body(file)
    }

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
}

#if canImport(Metal)
private func XCTUnwrapOrSkip<T>(_ value: T?, _ reason: String) throws -> T {
    guard let value else { throw XCTSkip(reason) }
    return value
}
#endif
