import Foundation
import MLX
import MLXLMCommon

extension EngineV2Factory {
    /// The caller has already admitted this slot's unified-memory grant. The
    /// pool is the shared serving pool (`PagedKVBackend.segmented`: the same
    /// segment size, commitment and validation the cluster's stage hosts use)
    /// plus free-segment retention, which `segmented` does not take. It starts
    /// empty and follows that grant; it has no second physical-RAM fraction,
    /// eager-pool budget, or model-demand ceiling. Native Admission reserves
    /// complete process C before subsequent page allocation.
    static func makeSegmentedPagedBackend(
        admittedGrantBytes: Int,
        modelType: String? = nil,
        layerKinds: [CBv2LayerKind],
        layerDTypes: [DType],
        schedulerConfig: CBv2SchedulerConfig,
        maxContextLength: Int?,
        maxBufferLength: Int,
        quantization: PagedKVQuantizationConfig? = nil,
        nativeLayerIndices: Set<Int> = [],
        residentPrefixCache: CBv2PagedPrefixCacheConfig? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        deviceName: String? = nil
    ) throws -> PagedKVBackend {
        let retention = segmentRetentionEnabled(environment: environment)
        let chunk = max(schedulerConfig.prefillChunkSize, schedulerConfig.soloPrefillStripeTokens ?? 0)
        let length = max(1, maxContextLength ?? 8192)
        let segmentBytes = PagedKVBackend.servingSegmentBytes
        let segmentTailPolicy: PagedKVSegmentTailPolicy = .powerOfTwo
        if !retention || modelType != nil {
            // Only the SDK knows the model, device and storage gates. Its
            // constructor does not yet accept the provider's retention policy.
            // The validated pool is empty until admission; reuse it directly
            // when no retention is requested, otherwise keep all SDK-selected pool
            // settings and add only the provider retention policy.
            let backend = try PagedKVBackend.segmented(
                admittedGrantBytes: admittedGrantBytes, layerKinds: layerKinds, layerDTypes: layerDTypes,
                maxPrefillChunk: chunk, nominalMaxSequenceLength: length, maxBufferLength: maxBufferLength,
                quantization: quantization, nativeLayerIndices: nativeLayerIndices,
                residentPrefixCache: residentPrefixCache, modelType: modelType,
                environment: environment, gpuName: deviceName)
            if !retention { return backend }
            var config = backend.pool.config
            config.retainedFreeSegmentBytes = PagedKVPoolConfig.retentionAllowance(
                admittedGrantBytes: admittedGrantBytes,
                segmentBytes: config.segmentSizeBytes ?? segmentBytes, modelType: modelType)
            config.hostZeroedSegments = environment[segmentHostZerosEnvironmentKey] != "0"
            return try PagedKVBackend(
                layerKinds: layerKinds, config: config, slabCommitment: .atFirstAdmission,
                residentPrefixCache: residentPrefixCache)
        }
        return try makeRetainedSegmentedPagedBackend(
            admittedGrantBytes: admittedGrantBytes, modelType: modelType,
            layerKinds: layerKinds, layerDTypes: layerDTypes,
            chunk: chunk, length: length, maxBufferLength: maxBufferLength,
            quantization: quantization, nativeLayerIndices: nativeLayerIndices,
            residentPrefixCache: residentPrefixCache, segmentBytes: segmentBytes,
            segmentTailPolicy: segmentTailPolicy, environment: environment)
    }

    /// The retention-carrying constructor, with the SDK-resolved segment target
    /// and tail policy already in hand. Kept separate so tests can exercise both
    /// tail policies without depending on the host GPU's qualification.
    static func makeRetainedSegmentedPagedBackend(
        admittedGrantBytes: Int,
        modelType: String? = nil,
        layerKinds: [CBv2LayerKind],
        layerDTypes: [DType],
        chunk: Int,
        length: Int,
        maxBufferLength: Int,
        quantization: PagedKVQuantizationConfig?,
        nativeLayerIndices: Set<Int>,
        residentPrefixCache: CBv2PagedPrefixCacheConfig?,
        segmentBytes: Int,
        segmentTailPolicy: PagedKVSegmentTailPolicy,
        environment: [String: String]
    ) throws -> PagedKVBackend {
        try PagedKVBackend(
            layerKinds: layerKinds,
            config: PagedKVPoolConfig(
                capacityBytes: admittedGrantBytes,
                dtype: layerDTypes.first ?? .float16,
                maxPrefillChunk: chunk,
                nominalMaxSequenceLength: length,
                maxBufferLength: maxBufferLength,
                segmentSizeBytes: segmentBytes,
                layerDTypes: layerDTypes,
                quantization: quantization,
                nativeLayerIndices: nativeLayerIndices,
                retainedFreeSegmentBytes: PagedKVPoolConfig.retentionAllowance(
                    admittedGrantBytes: admittedGrantBytes, segmentBytes: segmentBytes, modelType: modelType),
                hostZeroedSegments: environment[segmentHostZerosEnvironmentKey] != "0",
                segmentTailPolicy: segmentTailPolicy),
            slabCommitment: .atFirstAdmission,
            residentPrefixCache: residentPrefixCache)
    }

    /// `DARKBLOOM_TTFT_SEGMENT_RETENTION=0` restores release-time segment
    /// retirement and the per-segment device zero fill plus stream fence;
    /// `DARKBLOOM_TTFT_SEGMENT_HOST_ZEROS=0` keeps retention with device fills.
    static let segmentRetentionEnvironmentKey = "DARKBLOOM_TTFT_SEGMENT_RETENTION"
    static let segmentHostZerosEnvironmentKey = "DARKBLOOM_TTFT_SEGMENT_HOST_ZEROS"

    static func segmentRetentionEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[segmentRetentionEnvironmentKey] != "0"
    }
}
