import Foundation
import Darwin
import Security
import DarkbloomClusterProtocol
import DarkbloomClusterProcess
@testable import DarkbloomClusterRemote
@testable import InstalledContract

extension InstalledSessionCheck {
    /// The cdhash read from an executable's bytes is the one Code Signing
    /// Services reports for it, whatever the read sizes; a file without a
    /// usable signature has none and cannot be launched as verified.
    static func codeDirectoryFromVerifiedBytes(_ f: InstalledFixture) throws {
        func parsed(_ data: Data, chunk: Int = 64 << 10) -> Set<Data> {
            var reader = DistributedInstalledCodeDirectory(fileSize: data.count)
            var offset = 0
            while offset < data.count {
                let end = min(data.count, offset + chunk)
                reader.update(data.subdata(in: offset..<end)); offset = end
            }
            return reader.finish()
        }
        func parsedSHA256(_ data: Data, chunk: Int = 64 << 10) -> Set<String> {
            var reader = DistributedInstalledCodeDirectory(fileSize: data.count)
            var offset = 0
            while offset < data.count {
                let end = min(data.count, offset + chunk)
                reader.update(data.subdata(in: offset..<end)); offset = end
            }
            return reader.finishSHA256()
        }
        func reported(_ url: URL) throws -> Data {
            var code: SecStaticCode?, information: CFDictionary?
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
                  SecCodeCopySigningInformation(code, [], &information) == errSecSuccess,
                  let unique = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else {
                throw CheckFailure(message: "Code Signing Services reports no cdhash for \(url.lastPathComponent)")
            }
            return unique
        }
        func reportedFullSHA256(_ url: URL) throws -> String {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            proc.arguments = ["-dvvv", url.path]
            let stderrPipe = Pipe()
            proc.standardOutput = Pipe()
            proc.standardError = stderrPipe
            try proc.run()
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            try require(proc.terminationStatus == 0, "codesign -dvvv failed for \(url.lastPathComponent)")
            let text = String(decoding: errData, as: UTF8.self)
            for line in text.split(whereSeparator: \.isNewline) {
                if line.hasPrefix("CandidateCDHashFull sha256=") {
                    return String(line.dropFirst("CandidateCDHashFull sha256=".count))
                }
            }
            throw CheckFailure(message: "codesign -dvvv reported no CandidateCDHashFull sha256 for \(url.lastPathComponent)")
        }
        // A universal system binary: the slice Code Signing Services picks is among the arm64 slices read.
        let ls = URL(fileURLWithPath: "/bin/ls"), universal = try Data(contentsOf: ls)
        try require(parsed(universal).contains(try reported(ls)) && parsed(universal, chunk: 7) == parsed(universal),
            "the cdhash read from /bin/ls differs from Code Signing Services'")
        // A thin binary this lane built (linker-signed).
        let thin = try Data(contentsOf: f.probe), expected = try reported(f.probe), expectedFull = try reportedFullSHA256(f.probe)
        try require(parsed(thin) == [expected] && parsed(thin, chunk: 13) == [expected],
            "the cdhash read from the probe differs from Code Signing Services'")
        try require(parsedSHA256(thin) == [expectedFull] && parsedSHA256(thin, chunk: 13) == [expectedFull],
            "the full SHA-256 CodeDirectory read from the probe differs from codesign -dvvv CandidateCDHashFull")

        let directory = f.root.appendingPathComponent("code-directory")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        func verified(_ name: String, _ bytes: Data) throws -> DistributedInstalledFiles.Identity {
            let file = directory.appendingPathComponent(name)
            try bytes.write(to: file); chmod(file.path, 0o700)
            return try DistributedInstalledFiles.verify(file, expectedSHA256: ClusterConfigurationCodec.sha256(bytes),
                maximumBytes: 256 << 20, executable: true, deadline: DispatchTime.now().uptimeNanoseconds + 10_000_000_000)
        }
        let installed = try verified("probe", thin)
        try require(installed.codeDirectoryHashes == [expected], "installed verification did not keep the probe's cdhash")
        try require(installed.singleCodeDirectorySHA256 == expectedFull,
            "installed full SHA-256 CodeDirectory digest (\(installed.singleCodeDirectorySHA256 ?? "nil")) differs from CandidateCDHashFull (\(expectedFull))")
        _ = try installed.launchVerifier(.worker)

        let stripped = directory.appendingPathComponent("stripped")
        try thin.write(to: stripped)
        let codesign = Process()
        codesign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        codesign.arguments = ["--remove-signature", stripped.path]
        try codesign.run(); codesign.waitUntilExit()
        try require(codesign.terminationStatus == 0, "could not remove the probe's signature")
        let unsigned = try Data(contentsOf: stripped)
        try FileManager.default.removeItem(at: stripped)
        for (name, bytes) in [("truncated", thin.prefix(thin.count - 64)), ("unsigned", unsigned),
                              ("garbage", Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 37) })),
                              ("script", Data("#!/bin/sh\nexec /bin/cat\n".utf8))] {
            try require(parsed(bytes).isEmpty, "a \(name) executable has a cdhash")
            try require(parsedSHA256(bytes).isEmpty, "a \(name) executable has a full SHA-256 CodeDirectory digest")
            let identity = try verified(name, bytes)
            try require(identity.codeDirectoryHashes.isEmpty, "a \(name) installed executable kept a cdhash")
            try require(identity.codeDirectorySHA256s.isEmpty && identity.singleCodeDirectorySHA256 == nil,
                "a \(name) installed executable kept a full SHA-256 CodeDirectory digest")
            try rejected { _ = try identity.launchVerifier(.worker) }
        }

        // Synthetic Mach-O / fat-binary fixtures exercising hash-type ranking and P2-1 mixed-slice fail-closed behavior.
        func appendBE32(_ out: inout Data, _ v: UInt32) {
            out.append(contentsOf: [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)])
        }
        func appendLE32(_ out: inout Data, _ v: UInt32) {
            out.append(contentsOf: [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 24) & 0xff)])
        }
        func makeCodeDirectory(hashType: UInt8, tag: UInt8) -> Data {
            var cd = Data()
            appendBE32(&cd, 0xfade_0c02) // CSMAGIC_CODEDIRECTORY
            appendBE32(&cd, 48)          // length
            cd.append(Data(count: 29))   // bytes 8..36
            cd.append(hashType)          // byte 37: hashType
            cd.append(contentsOf: [UInt8](repeating: tag, count: 10))
            return cd
        }
        func makeThinArm64(directories: [(slot: UInt32, blob: Data)]) -> Data {
            var superBlob = Data()
            let headerSize = 12 + directories.count * 8
            let totalSize = headerSize + directories.reduce(0) { $0 + $1.blob.count }
            appendBE32(&superBlob, 0xfade_0cc0)
            appendBE32(&superBlob, UInt32(totalSize))
            appendBE32(&superBlob, UInt32(directories.count))
            var cursor = headerSize
            for entry in directories {
                appendBE32(&superBlob, entry.slot)
                appendBE32(&superBlob, UInt32(cursor))
                cursor += entry.blob.count
            }
            for entry in directories { superBlob.append(entry.blob) }

            var macho = Data()
            appendLE32(&macho, 0xfeed_facf) // MH_MAGIC_64
            appendLE32(&macho, 0x0100_000c) // CPU_TYPE_ARM64
            appendLE32(&macho, 0)           // cpusubtype
            appendLE32(&macho, 2)           // MH_EXECUTE
            appendLE32(&macho, 1)           // ncmds
            appendLE32(&macho, 16)          // sizeofcmds
            appendLE32(&macho, 0)           // flags
            appendLE32(&macho, 0)           // reserved
            // LC_CODE_SIGNATURE (16 bytes at offset 32)
            appendLE32(&macho, 0x1d)
            appendLE32(&macho, 16)
            appendLE32(&macho, 48)
            appendLE32(&macho, UInt32(superBlob.count))
            macho.append(superBlob)
            return macho
        }
        func makeFatArm64(slices: [Data]) -> Data {
            let headerLen = 8 + slices.count * 20
            var fat = Data()
            appendBE32(&fat, 0xcafe_babe)
            appendBE32(&fat, UInt32(slices.count))
            var offset = headerLen
            for (idx, slice) in slices.enumerated() {
                appendBE32(&fat, 0x0100_000c) // CPU_TYPE_ARM64
                appendBE32(&fat, UInt32(idx)) // distinct subtype (arm64 / arm64e)
                appendBE32(&fat, UInt32(offset))
                appendBE32(&fat, UInt32(slice.count))
                appendBE32(&fat, 0)
                offset += slice.count
            }
            for slice in slices { fat.append(slice) }
            return fat
        }

        // 1. SHA-384-only (type 4) and truncated-SHA-256-only (type 3): 20-byte cdhash kept, full SHA-256 omitted.
        let sha384Slice = makeThinArm64(directories: [(0, makeCodeDirectory(hashType: 4, tag: 0x38))])
        try require(parsed(sha384Slice).count == 1 && parsedSHA256(sha384Slice).isEmpty,
            "SHA-384-only CodeDirectory must produce no SHA-256 digest")
        let trunc256Slice = makeThinArm64(directories: [(0, makeCodeDirectory(hashType: 3, tag: 0x25))])
        try require(parsed(trunc256Slice).count == 1 && parsedSHA256(trunc256Slice).isEmpty,
            "truncated-SHA-256-only CodeDirectory must produce no full SHA-256 digest")

        // 2. Dual SHA-1 (slot 0) + SHA-256 (alternate slot 0x1000): kernel selects SHA-256 and full 64-hex digest matches.
        let cdSha1 = makeCodeDirectory(hashType: 1, tag: 0x11)
        let cdSha256 = makeCodeDirectory(hashType: 2, tag: 0x22)
        let dualSlice = makeThinArm64(directories: [(0, cdSha1), (0x1000, cdSha256)])
        let expectedDualFull = ClusterConfigurationCodec.sha256(cdSha256)
        try require(parsed(dualSlice).count == 1 && parsedSHA256(dualSlice) == [expectedDualFull],
            "dual SHA-1 + SHA-256 signature must select SHA-256 CodeDirectory digest")

        // 3. Mixed fat binary (arm64 SHA-256 + arm64e SHA-384): P2-1 fail-closed -> empty SHA-256 set.
        let sha256SliceA = makeThinArm64(directories: [(0, makeCodeDirectory(hashType: 2, tag: 0xaa))])
        let mixedFat = makeFatArm64(slices: [sha256SliceA, sha384Slice])
        try require(parsed(mixedFat).count == 2 && parsedSHA256(mixedFat).isEmpty,
            "mixed fat binary (SHA-256 + SHA-384 slices) must fail closed with empty SHA-256 set")
        let mixedIdentity = try verified("mixed-fat", mixedFat)
        try require(mixedIdentity.singleCodeDirectorySHA256 == nil,
            "mixed fat binary identity must report nil singleCodeDirectorySHA256")

        // 4. Two distinct arm64 SHA-256 slices in one fat binary: ambiguous -> singleCodeDirectorySHA256 is nil.
        let sha256SliceB = makeThinArm64(directories: [(0, makeCodeDirectory(hashType: 2, tag: 0xbb))])
        let twoArm64Fat = makeFatArm64(slices: [sha256SliceA, sha256SliceB])
        try require(parsed(twoArm64Fat).count == 2 && parsedSHA256(twoArm64Fat).count == 2,
            "two-slice arm64 SHA-256 fat binary should record both digests")
        let twoArm64Identity = try verified("two-arm64-fat", twoArm64Fat)
        try require(twoArm64Identity.singleCodeDirectorySHA256 == nil,
            "ambiguous two-slice arm64 fat binary must report nil singleCodeDirectorySHA256")
    }
}
