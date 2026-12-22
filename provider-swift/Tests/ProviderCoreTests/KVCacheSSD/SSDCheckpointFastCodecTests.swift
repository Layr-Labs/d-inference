import CryptoKit
import Foundation
@testable import MLXLMCommon
import Testing

@testable import ProviderCore

/// Default-off complete-checkpoint codec opt-in: the streaming prefix digest
/// and direct-range assistant token tensor bytes stay byte-identical to the
/// parent append paths, so files and read manifests are interchangeable.
@Suite("Complete checkpoint fast codec", .serialized)
struct SSDCheckpointFastCodecTests {
    private static let flag = "DARKBLOOM_PREFIX_CACHE_SSD_FAST_CHECKPOINT_CODEC"

    private func identity() -> CBv2CompleteCheckpointIdentity {
        .init(modelAggregateHash: String(repeating: "a", count: 64),
              promptContractID: String(repeating: "b", count: 64),
              buildID: String(repeating: "c", count: 64),
              numericsFingerprint: String(repeating: "d", count: 64))
    }

    private func promptTokens(_ count: Int) -> [Int] {
        (0..<count).map { 100 + $0 % 1_000 }
    }

    private func truncationTokens(_ count: Int) -> [Int] {
        (0..<count).map { index in
            switch index % 7 {
            case 0: return 0
            case 1: return 1
            case 2: return 65_535
            case 3: return 262_144
            case 4: return Int(Int32.max)
            case 5: return Int(UInt32.max)
            default: return 151_643 + index % 1_009
            }
        }
    }

    /// Independent byte oracle: HKDF-derived K_lookup over the domain tag, the
    /// u64le token count and each token as u32le.
    private func oracleDigest(_ tokens: ArraySlice<Int>, kek: SymmetricKey) -> Data {
        let lookup = SymmetricKey(data: HKDF<SHA256>.expand(
            pseudoRandomKey: kek, info: Data("dbkv3-lookup-v1".utf8), outputByteCount: 32))
        var bytes = [UInt8]("dbkv3-checkpoint-prefix-v1".utf8)
        withUnsafeBytes(of: UInt64(tokens.count).littleEndian) { bytes.append(contentsOf: $0) }
        for token in tokens {
            withUnsafeBytes(of: UInt32(truncatingIfNeeded: token).littleEndian) {
                bytes.append(contentsOf: $0)
            }
        }
        return Data(HMAC<SHA256>.authenticationCode(for: Data(bytes), using: lookup))
    }

    private func tokenManifest(position: Int) throws -> CBv2CompleteCheckpointManifest {
        let tensor = try CBv2CheckpointTensorDescriptor(
            role: .assistantTokens, shape: [1, position - 1], dtype: .int32)
        return .init(identity: identity(), position: position, chunkSize: 256,
            prefixTokens: promptTokens(position), cacheSalt: "tenant-a",
            assistantCodecID: "fixture-assistant", tensors: [tensor])
    }

    private func kvManifest(position: Int) throws -> CBv2CompleteCheckpointManifest {
        let tensors = try [position, 16].enumerated().flatMap { layer, rows in
            try [CBv2CheckpointTensorRole.keys, .values].map {
                try CBv2CheckpointTensorDescriptor(
                    role: $0, layer: layer, shape: [1, 1, rows, 8], dtype: .bfloat16)
            }
        }
        return .init(identity: identity(), position: position, chunkSize: 256,
            prefixTokens: promptTokens(position), cacheSalt: "tenant-a",
            assistantCodecID: nil, tensors: tensors,
            backendLayout: CBv2CompleteCheckpointManifest.layout)
    }

    private func oracleTokenBytes(_ manifest: CBv2CompleteCheckpointManifest) -> Data {
        let tensor = manifest.tensors[0]
        let elements = tensor.byteCount / 4
        var out = Data(capacity: tensor.byteCount)
        for token in manifest.prefixTokens.suffix(elements) {
            var value = Int32(truncatingIfNeeded: token).littleEndian
            withUnsafeBytes(of: &value) { out.append(contentsOf: $0) }
        }
        return out
    }

    @Test func optInFlagParsingAndForwarding() {
        #expect(SSDPrefixCachePolicy.fastCheckpointCodecFlag == Self.flag)
        #expect(SSDPrefixCachePolicy.fastCheckpointCodec(environment: [:]))
        for value in ["1", "true", "yes", "on", " TRUE ", "\ton\n", "", "2", "enabled"] {
            #expect(SSDPrefixCachePolicy.fastCheckpointCodec(environment: [Self.flag: value]), "\(value)")
        }
        for value in ["0", "false", "no", "off", " FALSE ", "\toff\t"] {
            #expect(!SSDPrefixCachePolicy.fastCheckpointCodec(environment: [Self.flag: value]), "\(value)")
        }
        #expect(LaunchAgent.inferencePassthroughEnvKeys.contains(Self.flag))
    }

    @Test(arguments: [0, 1, 2, 3, 1_023, 1_024, 1_025, 4_096, 65_537, 87_040])
    func prefixDigestMatchesParentAndByteOracle(size: Int) {
        let kek = SymmetricKey(size: .bits256)
        let parent = SSDLookupKeys(kek: kek)
        let fast = SSDLookupKeys(kek: kek, fastCheckpointCodec: true)
        #expect(!parent.usesFastCheckpointCodec)
        #expect(fast.usesFastCheckpointCodec)
        let slice = truncationTokens(size)[...]
        let expected = oracleDigest(slice, kek: kek)
        #expect(parent.checkpointPrefixDigest(tokens: slice) == expected)
        #expect(fast.checkpointPrefixDigest(tokens: slice) == expected)
    }

    @Test(arguments: [2, 3, 257, 2_051, 65_537])
    func tokenTensorBytesAndStoredSegmentMatchParentAtEveryRange(position: Int) throws {
        let manifest = try tokenManifest(position: position)
        let bytes = manifest.tensors[0].byteCount
        let oracle = oracleTokenBytes(manifest)
        #expect(oracle.count == bytes)
        let ranges: [(Int, Int)] = [
            (0, bytes), (bytes, 0), (0, 0), (0, min(1, bytes)),
            (1, min(4, bytes - 1)), (0, min(3, bytes)), (3, min(5, bytes - 3)),
            (bytes / 8, bytes / 3), (bytes - min(9, bytes), min(9, bytes)),
        ]
        for (offset, count) in ranges where offset >= 0 && count >= 0 && offset + count <= bytes {
            let expected = oracle.subdata(in: offset..<offset + count)
            let parent = try SSDHybridCheckpointEnvelope.tokenTensorBytes(
                manifest: manifest, tensor: 0, offset: offset, count: count)
            let fast = try SSDHybridCheckpointEnvelope.tokenTensorBytes(
                manifest: manifest, tensor: 0, offset: offset, count: count, fast: true)
            #expect(parent == expected, "parent offset=\(offset) count=\(count)")
            #expect(fast == expected, "fast offset=\(offset) count=\(count)")
            let storedParent = try SSDHybridCheckpointEnvelope.storedSegment(
                expected, manifest: manifest, tensor: 0, offset: offset)
            let storedFast = try SSDHybridCheckpointEnvelope.storedSegment(
                expected, manifest: manifest, tensor: 0, offset: offset, fast: true)
            #expect(storedParent == Data(count: count))
            #expect(storedFast == Data(count: count))
        }

        var wrong = oracle.subdata(in: 0..<min(16, bytes))
        wrong[wrong.startIndex] ^= 0xff
        #expect(throws: CBv2CompleteCheckpointError.invalidSegment) {
            _ = try SSDHybridCheckpointEnvelope.storedSegment(
                wrong, manifest: manifest, tensor: 0, offset: 0)
        }
        #expect(throws: CBv2CompleteCheckpointError.invalidSegment) {
            _ = try SSDHybridCheckpointEnvelope.storedSegment(
                wrong, manifest: manifest, tensor: 0, offset: 0, fast: true)
        }
    }

    @Test func nonAssistantTensorAndInvalidRangesMatchParent() throws {
        let keyManifest: CBv2CompleteCheckpointManifest = try {
            let tensor = try CBv2CheckpointTensorDescriptor(
                role: .keys, layer: 0, shape: [1, 1, 512, 8], dtype: .float32)
            return .init(identity: identity(), position: 512, chunkSize: 256,
                prefixTokens: promptTokens(512), cacheSalt: "tenant-a",
                assistantCodecID: nil, tensors: [tensor])
        }()
        for fast in [false, true] {
            #expect(try SSDHybridCheckpointEnvelope.tokenTensorBytes(
                manifest: keyManifest, tensor: 0, offset: 0, count: 4, fast: fast) == nil)
            let data = Data([1, 2, 3, 4])
            #expect(try SSDHybridCheckpointEnvelope.storedSegment(
                data, manifest: keyManifest, tensor: 0, offset: 0, fast: fast) == data)
        }

        let manifest = try tokenManifest(position: 512)
        let bytes = manifest.tensors[0].byteCount
        for (offset, count) in [(-1, 4), (0, -1), (bytes - 3, 4), (bytes + 1, 0)] {
            for fast in [false, true] {
                #expect(throws: CBv2CompleteCheckpointError.invalidSegment) {
                    _ = try SSDHybridCheckpointEnvelope.tokenTensorBytes(
                        manifest: manifest, tensor: 0, offset: offset, count: count, fast: fast)
                }
            }
        }
        let floatTensor = try CBv2CheckpointTensorDescriptor(
            role: .assistantTokens, shape: [1, 10], dtype: .float32)
        let floatManifest = CBv2CompleteCheckpointManifest(identity: identity(), position: 512,
            chunkSize: 256, prefixTokens: promptTokens(512), cacheSalt: "tenant-a",
            assistantCodecID: "fixture-assistant", tensors: [floatTensor])
        let longTensor = try CBv2CheckpointTensorDescriptor(
            role: .assistantTokens, shape: [1, 512], dtype: .int32)
        let longManifest = CBv2CompleteCheckpointManifest(identity: identity(), position: 511,
            chunkSize: 256, prefixTokens: promptTokens(511), cacheSalt: "tenant-a",
            assistantCodecID: "fixture-assistant", tensors: [longTensor])
        for bad in [floatManifest, longManifest] {
            for fast in [false, true] {
                #expect(throws: CBv2CompleteCheckpointError.invalidSegment) {
                    _ = try SSDHybridCheckpointEnvelope.tokenTensorBytes(
                        manifest: bad, tensor: 0, offset: 0, count: 4, fast: fast)
                }
            }
        }
    }

    @Test(arguments: [256, 512, 65_536, 65_792])
    func storedManifestAndEnvelopeMatchParentForFastKeys(position: Int) throws {
        let manifest = try kvManifest(position: position)
        let kek = SymmetricKey(size: .bits256)
        let parentKeys = SSDLookupKeys(kek: kek)
        let fastKeys = SSDLookupKeys(kek: kek, fastCheckpointCodec: true)
        let storedParent = try SSDHybridCheckpointEnvelope.storedManifestBytes(
            manifest, lookupKeys: parentKeys)
        let storedFast = try SSDHybridCheckpointEnvelope.storedManifestBytes(
            manifest, lookupKeys: fastKeys)
        #expect(storedFast == storedParent)
        let decodedParent = try SSDHybridCheckpointEnvelope.decodeManifest(
            storedParent, promptTokens: manifest.prefixTokens, lookupKeys: parentKeys)
        let decodedFast = try SSDHybridCheckpointEnvelope.decodeManifest(
            storedParent, promptTokens: manifest.prefixTokens, lookupKeys: fastKeys)
        #expect(decodedParent == manifest)
        #expect(decodedFast == manifest)
        var other = manifest.prefixTokens
        other[position - 1] += 1
        #expect(throws: CBv2CompleteCheckpointError.incompatibleCheckpoint) {
            _ = try SSDHybridCheckpointEnvelope.decodeManifest(
                storedParent, promptTokens: other, lookupKeys: fastKeys)
        }
        let envelopeParent = try SSDHybridCheckpointEnvelope(
            manifest: manifest, lookupKeys: parentKeys, maximumPlaintextBytes: 1 << 30)
        let envelopeFast = try SSDHybridCheckpointEnvelope(
            manifest: manifest, lookupKeys: fastKeys, maximumPlaintextBytes: 1 << 30)
        #expect(envelopeFast.manifestBytes == envelopeParent.manifestBytes)
        #expect(envelopeFast.segments.count == envelopeParent.segments.count)
        #expect(envelopeFast.plaintextBytes == envelopeParent.plaintextBytes)
    }

    @Test func storeConfigPlumbsFastCodecIntoLookupKeys() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("fast-codec-store-" + UUID().uuidString)
        let modelRoot = root.appendingPathComponent("0123456789ab")
        try SSDBlockStore.prepareModelRoot(dedicatedRoot: root, modelRoot: modelRoot)
        defer { try? FileManager.default.removeItem(at: root) }
        func make(fast: Bool) -> SSDHybridCheckpointStore {
            SSDHybridCheckpointStore(config: .init(
                modelId: "fixture-model", identity: identity(), root: modelRoot, dedicatedRoot: root,
                epochStore: nil, maxReadBytes: 1 << 20, maxStageMillis: 1_000,
                minEffectiveTokens: 256, ttlSeconds: 1_800, strictFsync: false,
                nowSeconds: { 0 }, diskBudgetBytes: { 1 << 20 }, maintainWholeRoot: {},
                fastCheckpointCodec: fast),
                kekKey: SymmetricKey(size: .bits256), kvBudget: nil, diskBudget: SSDDiskBudget(),
                maxWriteBytesPerDay: 1 << 20)
        }
        let parent = make(fast: false)
        defer { parent.close() }
        let fast = make(fast: true)
        defer { fast.close() }
        #expect(!parent.lookupKeys.usesFastCheckpointCodec)
        #expect(fast.lookupKeys.usesFastCheckpointCodec)
    }
}
