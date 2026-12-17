import DarkbloomClusterStageServing
import Foundation

private struct StageProofCheckFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

private func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw StageProofCheckFailure(message: message()) }
}

private final class StageProofRecorder {
    var checks: [StageProofCheck] = []
    var measurements: [StageProofMeasurement] = []
    var digests: [StageProofDigest] = []

    func check(id: String, domain: StageProofDomain, title: String,
               evidence: StageProofEvidenceClass, _ body: () throws -> String) {
        do {
            let detail = try body()
            checks.append(StageProofCheck(id: id, domain: domain, title: title, status: .pass,
                                          evidenceClass: evidence, detail: detail))
        } catch {
            checks.append(StageProofCheck(id: id, domain: domain, title: title, status: .fail,
                                          evidenceClass: evidence, detail: "failed: \(error)"))
        }
    }

    func measure(_ id: String, value: Double, unit: String, evidence: StageProofEvidenceClass, note: String) {
        measurements.append(StageProofMeasurement(id: id, value: value, unit: unit,
                                                  evidenceClass: evidence, note: note))
    }

    func digest(_ id: String, words: [UInt32], evidence: StageProofEvidenceClass, description: String) {
        digests.append(StageProofDigest(id: id, algorithm: "sha256",
                                        hex: StageProofJSON.sha256Hex(StageProofJSON.wordData(words)),
                                        evidenceClass: evidence, description: description))
    }
}

/// Runs the offline ARCH-05 proof matrix and emits a versioned receipt. Every
/// check declares whether its evidence is local executed CPU arithmetic, a
/// model over assumed rates, or unrun two-Mac hardware evidence. Hardware
/// checks never run in this harness, so a local receipt is never promotion
/// ready until an assigned lane supplies those results.
public struct StageProofHarness: Sendable {
    public init() {}

    public func run(now: Date = Date(), sourceRevision: String = StageProofSchema.unrecordedRevision) -> StageProofReceipt {
        let started = Date()
        let recorder = StageProofRecorder()
        let referenceConfig = StageReferenceConfig()

        recordGeometryAndPlacement(recorder)
        recordHandoff(recorder)
        recordReference(recorder, config: referenceConfig)
        recordScheduler(recorder)
        recordFallbackStateMachine(recorder)
        recordHardwareUnrun(recorder)

        let elapsedMs = Date().timeIntervalSince(started) * 1000
        recorder.measure("harness_elapsed_ms", value: elapsedMs, unit: "ms", evidence: .executedLocalCPU,
                         note: "Wall-clock time of this offline harness run on the local CPU; not a performance measurement of serving.")
        let checks = recorder.checks
        let summary = StageProofSummary.make(checks: checks)
        return StageProofReceipt(
            schema: StageProofSchema.receiptVersion,
            generatedAt: StageProofJSON.timestamp(now),
            harness: StageProofHarnessIdentity(name: StageProofSchema.harnessName, version: StageProofSchema.harnessVersion),
            environment: StageProofEnvironment(
                platform: "macOS", architecture: Self.architecture,
                executionMode: StageProofSchema.offlineExecutionMode, hardwareLane: nil),
            sourceRevision: sourceRevision,
            rollback: StageProofRollback(
                defaultOff: true, importedByExistingTargets: false,
                description: "No existing provider, worker, cluster runtime or package target imports DarkbloomClusterStageServing or DarkbloomClusterStageServingProof; removing the new files and Package.swift targets restores the parent path byte for byte."),
            summary: summary,
            checks: checks,
            measurements: recorder.measurements,
            digests: recorder.digests)
    }

    private static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    private func recordGeometryAndPlacement(_ recorder: StageProofRecorder) {
        let qwen4 = StageModelGeometry.qwen4MoE35BA3B
        let gemma4 = StageModelGeometry.gemma4_26B

        recorder.check(id: "geometry.qwen4_registered_shape", domain: .geometry,
                       title: "Qwen4-35B-A3B geometry separates 30 GDN and 10 sparse-attention layers",
                       evidence: .modeled) {
            let gdn = qwen4.layerKinds.filter { $0 == .gatedDeltaNet }.count
            let sparse = qwen4.layerKinds.filter { $0 == .sparseAttention }.count
            try require(qwen4.family == .qwen4MoE35BA3B, "wrong family")
            try require(qwen4.layerCount == 40 && gdn == 30 && sparse == 10, "layer kind mix differs")
            try require(qwen4.residualStreams == 4 && qwen4.boundaryBytesPerToken == 16_384, "boundary geometry differs")
            try require(qwen4.maximumContextTokens == 1_048_576, "context window differs")
            try require(qwen4.totalFixedStateBytes > 0 && qwen4.totalWeightBytes > 0, "byte estimates missing")
            return "40 layers (30 gated_delta_net, 10 sparse_attention), boundary \(qwen4.boundaryBytesPerToken) B/token, max context \(qwen4.maximumContextTokens), fixed state \(qwen4.totalFixedStateBytes) B, estimated weights \(qwen4.totalWeightBytes) B"
        }

        recorder.check(id: "geometry.gemma4_registered_shape", domain: .geometry,
                       title: "Gemma 4 26B geometry keeps 25 sliding and 5 full-attention layers",
                       evidence: .modeled) {
            let sliding = gemma4.layerKinds.filter { $0 == .slidingAttention }.count
            let full = gemma4.layerKinds.filter { $0 == .fullAttention }.count
            try require(gemma4.family == .gemma4_26B, "wrong family")
            try require(gemma4.layerCount == 30 && sliding == 25 && full == 5, "layer kind mix differs")
            try require(gemma4.residualStreams == 1 && gemma4.boundaryBytesPerToken == 5_632, "boundary geometry differs")
            try require(gemma4.maximumContextTokens == 262_144, "context window differs")
            try require(gemma4.totalWeightBytes == 16_819_251_260, "registered weight byte count differs")
            return "30 layers (25 sliding_attention, 5 full_attention), boundary \(gemma4.boundaryBytesPerToken) B/token, max context \(gemma4.maximumContextTokens), registered weights \(gemma4.totalWeightBytes) B"
        }

        recorder.check(id: "placement.qwen4_capacity_unlock_32gib", domain: .placement,
                       title: "Pair unlocks 1M Qwen4 context and more concurrent requests in a 32 GiB budget",
                       evidence: .modeled) {
            let device = StageDeviceProfile(name: "co-resident-free-32gib", prefillTokensPerSecond: 8300,
                                            decodeTokensPerSecond: 82, availableMemoryBytes: 32 << 30,
                                            workspaceBytes: 2 << 30)
            guard let cut = qwen4.balancedCut(contextTokens: 131_072) else {
                throw StageProofCheckFailure(message: "no balanced cut")
            }
            let soloMax = qwen4.soloMaxContextTokens(device: device)
            guard let pairCaps = qwen4.pairMaxContextTokens(devices: [device, device], cut: cut),
                  let pairMax = pairCaps.min() else {
                throw StageProofCheckFailure(message: "no pair context quote")
            }
            try require((1..<qwen4.layerCount).contains(cut), "cut is not interior")
            try require(soloMax > 0 && soloMax < qwen4.maximumContextTokens, "solo cap did not stay below the hard cap")
            try require(pairMax == qwen4.maximumContextTokens && pairMax > soloMax, "pair did not unlock full context")
            let at262k = qwen4.concurrentRequestCapacity(contextTokens: 262_144, devices: [device, device], cut: cut)
            let soloConcurrent = at262k.soloRequestsByDevice.first ?? 0
            let pairConcurrent = at262k.pairRequests ?? 0
            try require(pairConcurrent > soloConcurrent, "pair did not add capacity at 262K")
            recorder.measure("qwen4_solo_max_context_tokens_32gib", value: Double(soloMax), unit: "tokens",
                             evidence: .modeled,
                             note: "Modeled one-Mac cap for Qwen4-35B-A3B with 32 GiB free and 2 GiB workspace; derived from registered geometry, not a hardware run.")
            recorder.measure("qwen4_pair_max_context_tokens_32gib", value: Double(pairMax), unit: "tokens",
                             evidence: .modeled,
                             note: "Modeled pair cap at cut \(cut) with 32 GiB free per Mac and 2 GiB workspace; bounded by the 1,048,576-token model cap.")
            recorder.measure("qwen4_solo_concurrent_requests_262k_32gib", value: Double(soloConcurrent), unit: "requests",
                             evidence: .modeled,
                             note: "Modeled concurrent requests at 262,144 context on one Mac with 32 GiB free.")
            recorder.measure("qwen4_pair_concurrent_requests_262k_32gib", value: Double(pairConcurrent), unit: "requests",
                             evidence: .modeled,
                             note: "Modeled concurrent requests at 262,144 context on a layer-split pair with 32 GiB free per Mac.")
            return "cut \(cut): solo max context \(soloMax) vs pair \(pairMax); at 262K concurrent \(soloConcurrent) solo vs \(pairConcurrent) paired"
        }

        recorder.check(id: "placement.qwen4_equal_pair_crossover", domain: .placement,
                       title: "Qwen4 first-token crossover is finite on an equal modeled pair",
                       evidence: .modeled) {
            let device = StageDeviceProfile(name: "M5-Ultra-like-modeled", prefillTokensPerSecond: 8300,
                                            decodeTokensPerSecond: 82, availableMemoryBytes: 256 << 30,
                                            workspaceBytes: 4 << 30)
            guard let cut = qwen4.balancedCut(contextTokens: 131_072) else {
                throw StageProofCheckFailure(message: "no balanced cut")
            }
            guard let crossover = try qwen4.firstTokenCrossoverPrompt(
                devices: [device, device], cut: cut, link: .exampleRDMA, outputTokens: 141, chunkTokens: 4096) else {
                throw StageProofCheckFailure(message: "no first-token crossover")
            }
            try require(crossover > 0 && crossover < 131_072, "crossover outside expected range")
            recorder.measure("qwen4_first_token_crossover_prompt_tokens", value: Double(crossover), unit: "tokens",
                             evidence: .modeled,
                             note: "Modeled first-token crossover on an equal 8,300 prefill/82 decode tok/s pair with the example TB5 RDMA link, cut \(cut), chunk 4096.")
            return "equal modeled pair crosses at prompt \(crossover) tokens (cut \(cut), chunk 4096, output 141)"
        }

        recorder.check(id: "placement.gemma4_equal_pair_crossover", domain: .placement,
                       title: "Gemma 4 first-token crossover is finite on an equal modeled pair",
                       evidence: .modeled) {
            let device = StageDeviceProfile(name: "M5-Ultra-like-gemma-modeled", prefillTokensPerSecond: 3600,
                                            decodeTokensPerSecond: 81, availableMemoryBytes: 256 << 30,
                                            workspaceBytes: 4 << 30)
            guard let cut = gemma4.balancedCut(contextTokens: 131_072) else {
                throw StageProofCheckFailure(message: "no balanced cut")
            }
            guard let crossover = try gemma4.firstTokenCrossoverPrompt(
                devices: [device, device], cut: cut, link: .exampleRDMA, outputTokens: 141, chunkTokens: 512) else {
                throw StageProofCheckFailure(message: "no first-token crossover")
            }
            try require(crossover > 0 && crossover < 131_072, "crossover outside expected range")
            recorder.measure("gemma4_first_token_crossover_prompt_tokens", value: Double(crossover), unit: "tokens",
                             evidence: .modeled,
                             note: "Modeled first-token crossover on an equal 3,600 prefill/81 decode tok/s pair with the example TB5 RDMA link, cut \(cut), chunk 512.")
            return "equal modeled pair crosses at prompt \(crossover) tokens (cut \(cut), chunk 512, output 141)"
        }

        recorder.check(id: "placement.long_prompt_selects_pair_short_selects_solo", domain: .placement,
                       title: "Placement policy selects pair for long prompts and solo for short prompts",
                       evidence: .modeled) {
            let qwenDevice = StageDeviceProfile(name: "M5-Ultra-like-modeled", prefillTokensPerSecond: 8300,
                                                decodeTokensPerSecond: 82, availableMemoryBytes: 256 << 30,
                                                workspaceBytes: 4 << 30)
            let gemmaDevice = StageDeviceProfile(name: "M5-Ultra-like-gemma-modeled", prefillTokensPerSecond: 3600,
                                                 decodeTokensPerSecond: 81, availableMemoryBytes: 256 << 30,
                                                 workspaceBytes: 4 << 30)
            let qwenLong = try qwen4.decidePlacement(
                devices: [qwenDevice, qwenDevice], link: .exampleRDMA,
                shape: StageRequestShape(promptTokens: 131_072, outputTokens: 141, chunkTokens: 4096))
            guard case .pair = qwenLong.choice, qwenLong.reason == .pairFaster else {
                throw StageProofCheckFailure(message: "Qwen4 long prompt did not select a faster pair")
            }
            let qwenShort = try qwen4.decidePlacement(
                devices: [qwenDevice, qwenDevice], link: .exampleRDMA,
                shape: StageRequestShape(promptTokens: 1024, outputTokens: 141, chunkTokens: 4096))
            guard case .solo = qwenShort.choice, qwenShort.reason == .soloFaster else {
                throw StageProofCheckFailure(message: "Qwen4 short prompt did not keep solo")
            }
            let gemmaLong = try gemma4.decidePlacement(
                devices: [gemmaDevice, gemmaDevice], link: .exampleRDMA,
                shape: StageRequestShape(promptTokens: 131_072, outputTokens: 141, chunkTokens: 512))
            guard case .pair = gemmaLong.choice, gemmaLong.reason == .pairFaster else {
                throw StageProofCheckFailure(message: "Gemma 4 long prompt did not select a faster pair")
            }
            let gemmaShort = try gemma4.decidePlacement(
                devices: [gemmaDevice, gemmaDevice], link: .exampleRDMA,
                shape: StageRequestShape(promptTokens: 1024, outputTokens: 141, chunkTokens: 512))
            guard case .solo = gemmaShort.choice, gemmaShort.reason == .soloFaster else {
                throw StageProofCheckFailure(message: "Gemma 4 short prompt did not keep solo")
            }
            return "Qwen4 128K/1024 prompts chose pair/solo; Gemma 4 128K/1024 prompts chose pair/solo"
        }

        recorder.check(id: "placement.mixed_pair_policy", domain: .placement,
                       title: "Mixed M3-like and M5-like pair follows modeled policy boundary",
                       evidence: .modeled) {
            let m3 = StageDeviceProfile(name: "M3-Ultra-like-modeled", prefillTokensPerSecond: 3500,
                                        decodeTokensPerSecond: 55, availableMemoryBytes: 192 << 30,
                                        workspaceBytes: 4 << 30)
            let m5 = StageDeviceProfile(name: "M5-Ultra-like-modeled", prefillTokensPerSecond: 8300,
                                        decodeTokensPerSecond: 82, availableMemoryBytes: 256 << 30,
                                        workspaceBytes: 4 << 30)
            let short = try qwen4.decidePlacement(
                devices: [m3, m5], link: .exampleRDMA,
                shape: StageRequestShape(promptTokens: 16_384, outputTokens: 141, chunkTokens: 4096))
            guard case .solo = short.choice, short.reason == .soloFaster else {
                throw StageProofCheckFailure(message: "mixed pair 16K prompt did not keep solo")
            }
            let long = try qwen4.decidePlacement(
                devices: [m3, m5], link: .exampleRDMA,
                shape: StageRequestShape(promptTokens: 131_072, outputTokens: 141, chunkTokens: 4096))
            guard case .pair = long.choice, long.reason == .pairFaster, let pair = long.pair else {
                throw StageProofCheckFailure(message: "mixed pair 128K prompt did not select pair")
            }
            recorder.measure("qwen4_mixed_pair_128k_ttft_ms", value: pair.firstTokenSeconds * 1000, unit: "ms",
                             evidence: .modeled,
                             note: "Modeled TTFT for Qwen4 131,072-token prompt/141 output on M3-Ultra-like plus M5-Ultra-like pair with the example TB5 RDMA link.")
            return "mixed pair: 16K prompt solo, 128K prompt pair (\(String(format: "%.1f", pair.firstTokenSeconds * 1000)) ms modeled TTFT)"
        }
    }

    private func recordHandoff(_ recorder: StageProofRecorder) {
        let stream = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        func payload(_ count: Int) -> Data {
            var data = Data(count: count)
            for index in 0..<count { data[index] = UInt8((index * 37 + 11) & 0xff) }
            return data
        }

        recorder.check(id: "handoff.roundtrip_segmented_exact", domain: .handoff,
                       title: "Segmented handoff reassembles exact bytes across bounded frames",
                       evidence: .executedLocalCPU) {
            let data = payload(3000)
            let maxPayload = 97
            var encoder = try StageHandoffEncoder(data: data, kind: .activation, streamID: stream,
                                                  epoch: 9, boundary: 20, maxPayloadBytes: maxPayload)
            var receiver = try StageHandoffReceiver(kind: .activation, streamID: stream, epoch: 9,
                                                    boundary: 20, maxPayloadBytes: maxPayload,
                                                    expectedTotalBytes: UInt64(data.count))
            var assembled = Data()
            var frameCount = 0
            while let frame = try encoder.nextFrame() {
                frameCount += 1
                try require(frame.count <= StageHandoffCodec.maximumFrameBytes, "frame exceeded bound")
                assembled.append(try receiver.ingest(frame))
            }
            try receiver.finish()
            let expectedFrames = (data.count + maxPayload - 1) / maxPayload
            try require(frameCount == expectedFrames, "frame count \(frameCount) differs from \(expectedFrames)")
            try require(assembled == data, "reassembled payload differs")
            try require(receiver.finished && receiver.remainingBytes == 0, "receiver not finished cleanly")
            return "3000 bytes in \(frameCount) frames of max \(maxPayload) B reassembled byte-for-byte"
        }

        recorder.check(id: "handoff.corrupt_frame_refused", domain: .handoff,
                       title: "Corrupted header or payload bytes are refused without advancing receiver",
                       evidence: .executedLocalCPU) {
            let data = payload(240)
            var encoder = try StageHandoffEncoder(data: data, kind: .kvSnapshot, streamID: stream,
                                                  epoch: 4, boundary: 17, maxPayloadBytes: 80)
            var all: [Data] = []
            while let frame = try encoder.nextFrame() { all.append(frame) }
            try require(all.count == 3, "expected 3 frames")
            var receiver = try StageHandoffReceiver(kind: .kvSnapshot, streamID: stream, epoch: 4,
                                                    boundary: 17, maxPayloadBytes: 80, expectedTotalBytes: 240)
            _ = try receiver.ingest(all[0])
            let offsetAfterFirst = receiver.nextOffset
            var badFrames: [Data] = []
            var payloadFlip = all[1]
            payloadFlip[StageHandoffHeader.byteCount + 3] ^= 0x01
            badFrames.append(payloadFlip)
            var digestFlip = all[1]
            digestFlip[StageHandoffHeader.digestOffset + 2] ^= 0x80
            badFrames.append(digestFlip)
            var magicFlip = all[1]
            magicFlip[0] ^= 0x01
            badFrames.append(magicFlip)
            var truncated = all[1]
            truncated.removeLast()
            badFrames.append(truncated)
            var extended = all[1]
            extended.append(0)
            badFrames.append(extended)
            for bad in badFrames {
                var refused = false
                do { _ = try receiver.ingest(bad) } catch is StageError { refused = true }
                try require(refused, "corrupt frame was accepted")
                try require(receiver.nextOffset == offsetAfterFirst, "receiver offset advanced on refusal")
            }
            return "5 corruption variants refused; receiver stayed at offset \(offsetAfterFirst)"
        }

        recorder.check(id: "handoff.reorder_and_duplicate_refused", domain: .handoff,
                       title: "Duplicate and out-of-order segments are refused",
                       evidence: .executedLocalCPU) {
            let data = payload(200)
            var encoder = try StageHandoffEncoder(data: data, kind: .activation, streamID: stream,
                                                  epoch: 4, boundary: 20, maxPayloadBytes: 50)
            var frames: [Data] = []
            while let frame = try encoder.nextFrame() { frames.append(frame) }
            try require(frames.count == 4, "expected 4 frames")
            var receiver = try StageHandoffReceiver(kind: .activation, streamID: stream, epoch: 4,
                                                    boundary: 20, maxPayloadBytes: 50)
            _ = try receiver.ingest(frames[0])
            var duplicateRefused = false
            do { _ = try receiver.ingest(frames[0]) } catch is StageError { duplicateRefused = true }
            try require(duplicateRefused, "duplicate segment accepted")
            var gapRefused = false
            do { _ = try receiver.ingest(frames[2]) } catch is StageError { gapRefused = true }
            try require(gapRefused, "out-of-order segment accepted")
            try require(receiver.nextOffset == 50, "receiver offset advanced on refused segment")
            return "duplicate and skipped sequence refused at offset 50"
        }

        recorder.check(id: "handoff.cross_stream_epoch_cut_kind_refused", domain: .handoff,
                       title: "Segments from another stream, epoch, cut or kind are refused",
                       evidence: .executedLocalCPU) {
            let data = payload(200)
            let other = UUID(uuidString: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")!
            let variants: [(String, UUID, UInt64, UInt16, StageHandoffKind)] = [
                ("stream", other, 4, 20, .activation),
                ("epoch", stream, 5, 20, .activation),
                ("boundary", stream, 4, 19, .activation),
                ("kind", stream, 4, 20, .kvSnapshot),
            ]
            for (label, streamID, epoch, boundary, kind) in variants {
                var encoder = try StageHandoffEncoder(data: data, kind: kind, streamID: streamID,
                                                      epoch: epoch, boundary: boundary, maxPayloadBytes: 50)
                guard let frame = try encoder.nextFrame() else {
                    throw StageProofCheckFailure(message: "no \(label) frame")
                }
                var receiver = try StageHandoffReceiver(kind: .activation, streamID: stream, epoch: 4,
                                                        boundary: 20, maxPayloadBytes: 50)
                var refused = false
                do { _ = try receiver.ingest(frame) } catch is StageError { refused = true }
                try require(refused, "\(label) variant accepted")
            }
            return "stream, epoch, boundary and kind mismatches all refused"
        }

        recorder.check(id: "handoff.resume_and_abort_idempotent", domain: .handoff,
                       title: "Resume at an offset continues exact bytes and abort is idempotent",
                       evidence: .executedLocalCPU) {
            let data = payload(1000)
            var encoder = try StageHandoffEncoder(data: data, kind: .recurrentState, streamID: stream,
                                                  epoch: 12, boundary: 10, maxPayloadBytes: 128)
            var frames: [Data] = []
            while let frame = try encoder.nextFrame() { frames.append(frame) }
            try require(frames.count == 8, "expected 8 frames")
            var first = try StageHandoffReceiver(kind: .recurrentState, streamID: stream, epoch: 12,
                                                 boundary: 10, maxPayloadBytes: 128)
            var received = Data()
            for frame in frames.prefix(3) { received.append(try first.ingest(frame)) }
            first.abort()
            first.abort()
            try require(first.aborted, "abort did not mark receiver")
            var resumed = try StageHandoffReceiver(kind: .recurrentState, streamID: stream, epoch: 12,
                                                   boundary: 10, maxPayloadBytes: 128,
                                                   expectedTotalBytes: 1000, resumeOffset: 384, firstSequence: 3)
            for frame in frames.dropFirst(3) { received.append(try resumed.ingest(frame)) }
            try resumed.finish()
            try require(received == data, "resumed payload differs")
            return "1000 bytes resumed at offset 384, 5 remaining frames reassembled exactly"
        }
    }

    private func recordReference(_ recorder: StageProofRecorder, config: StageReferenceConfig) {
        let stream = UUID(uuidString: "22222222-3333-4444-5555-666666666666")!
        let prompt = [3, 11, 4, 27, 9]

        for cut in 1..<config.layers {
            recorder.check(id: "reference.cut_\(cut)_bit_exact", domain: .reference,
                           title: "Reference cut \(cut) matches solo logits and greedy tokens bit-for-bit",
                           evidence: .executedLocalCPU) {
                let solo = StageReferenceSoloModel(config: config)
                let staged = try StageReferenceStagedModel(config: config, cut: cut, streamID: stream,
                                                            epochBase: 1, maxFramePayload: 7)
                let soloLogits = try solo.prefill(prompt)
                let stagedLogits = try staged.prefill(prompt, chunkTokens: 2)
                try require(bits(stagedLogits) == bits(soloLogits), "prefill logits differ")
                if cut == 3 {
                    recorder.digest("reference.cut3_prefill_logits_sha256", words: soloLogits.map(\.bitPattern),
                                    evidence: .executedLocalCPU,
                                    description: "SHA-256 of the 5 big-endian UInt32 IEEE-754 bit patterns of the solo reference prefill logits for prompt [3,11,4,27,9] at cut 3; matched bit-for-bit by the staged reference.")
                }
                var soloToken = solo.greedy(soloLogits)
                var stagedToken = staged.greedy(stagedLogits)
                try require(stagedToken == soloToken, "first greedy token differs")
                for _ in 0..<8 {
                    let a = try solo.decode(soloToken)
                    let b = try staged.decode(stagedToken)
                    try require(bits(a) == bits(b), "decode logits differ")
                    soloToken = solo.greedy(a)
                    stagedToken = staged.greedy(b)
                    try require(stagedToken == soloToken, "decode greedy token differs")
                }
                try require(staged.activationFrameCount > 0, "staged model emitted no activation frames")
                return "bit-equal logits and 9 greedy tokens; \(staged.activationFrameCount) activation frames across the cut"
            }
        }

        recorder.check(id: "reference.chunked_prefill_bit_exact", domain: .reference,
                       title: "Chunked staged prefill is invariant across chunk sizes 1-4",
                       evidence: .executedLocalCPU) {
            let chunkPrompt = [1, 5, 8, 13, 21, 2, 7]
            for chunk in 1...4 {
                let soloLogits = try StageReferenceSoloModel(config: config).prefill(chunkPrompt)
                let staged = try StageReferenceStagedModel(config: config, cut: 3, streamID: stream,
                                                            epochBase: 1, maxFramePayload: 13)
                let stagedLogits = try staged.prefill(chunkPrompt, chunkTokens: chunk)
                try require(bits(stagedLogits) == bits(soloLogits), "chunk \(chunk) logits differ")
                let expectedFrames = chunkPrompt.count * 10
                try require(staged.activationFrameCount == expectedFrames,
                            "chunk \(chunk) frames \(staged.activationFrameCount) differ from \(expectedFrames)")
                if chunk == 4 {
                    recorder.measure("reference_chunk4_activation_frames_observed", value: Double(staged.activationFrameCount),
                                     unit: "frames", evidence: .executedLocalCPU,
                                     note: "Segmented 13-byte frames actually encoded and ingested by the CPU reference oracle for a 7-token prompt at cut 3.")
                }
            }
            return "chunks 1, 2, 3, 4 all bit-equal to solo; 70 frames observed at max payload 13 bytes"
        }

        recorder.check(id: "reference.state_export_import_bit_exact", domain: .reference,
                       title: "KV and recurrent state export/import through frames continues bit-exactly",
                       evidence: .executedLocalCPU) {
            let statePrompt = [3, 9, 1, 17, 6, 2]
            let key = UUID(uuidString: "33333333-4444-5555-6666-777777777777")!
            let cut = 3
            let solo = StageReferenceSoloModel(config: config)
            _ = try solo.prefill(statePrompt)
            let staged = try StageReferenceStagedModel(config: config, cut: cut, streamID: stream,
                                                        epochBase: 1, maxFramePayload: 11)
            let stage0 = try solo.stateFrames(layers: 0..<cut, boundary: UInt16(cut), streamID: key,
                                              epoch: 77, maxPayloadBytes: 11)
            let stage1 = try solo.stateFrames(layers: cut..<config.layers, boundary: UInt16(cut), streamID: key,
                                              epoch: 78, maxPayloadBytes: 11)
            try require(!stage0.isEmpty && !stage1.isEmpty, "state frames missing")
            try staged.loadState(stage: 0, frames: stage0, streamID: key, epoch: 77)
            try staged.loadState(stage: 1, frames: stage1, streamID: key, epoch: 78)
            var soloLogits = try solo.decode(2)
            var stagedLogits = try staged.decode(2)
            try require(bits(soloLogits) == bits(stagedLogits), "first continuation logits differ")
            var token = solo.greedy(soloLogits)
            try require(token == staged.greedy(stagedLogits), "first continuation token differs")
            for _ in 0..<5 {
                soloLogits = try solo.decode(token)
                stagedLogits = try staged.decode(token)
                try require(bits(soloLogits) == bits(stagedLogits), "continuation logits differ")
                token = solo.greedy(soloLogits)
                try require(token == staged.greedy(stagedLogits), "continuation token differs")
            }
            return "exported \(stage0.count)+\(stage1.count) state frames across 2 ranks; 6 continuation decodes bit-equal"
        }

        recorder.check(id: "reference.fallback_replay_token_exact", domain: .reference,
                       title: "Solo fallback after a committed prefix reproduces the solo token trace",
                       evidence: .executedLocalCPU) {
            let fallbackPrompt = [7, 3, 9, 1]
            let outputCount = 12
            let expected = try StageReferenceSoloModel(config: config).generate(prompt: fallbackPrompt,
                                                                               outputs: outputCount)
            let staged = try StageReferenceStagedModel(config: config, cut: 3, streamID: stream,
                                                        epochBase: 1, maxFramePayload: 17)
            var session = try StageServingSession(
                promptTokenIDs: fallbackPrompt, outputCount: outputCount,
                capacity: StageSoloFallbackCapacity(featureEnabled: true, maximumSoloContextTokens: 4096,
                                                    canReplayColdPrefix: true))
            try session.admit()
            try session.finishPrefill()
            var logits = try staged.prefill(fallbackPrompt)
            var token = staged.greedy(logits)
            try session.observePairedToken(ordinal: 0, token: token, committed: true)
            var committed = [token]
            for ordinal in 1..<4 {
                logits = try staged.decode(token)
                token = staged.greedy(logits)
                try session.observePairedToken(ordinal: ordinal, token: token, committed: true)
                committed.append(token)
            }
            try require(committed == Array(expected.prefix(4)), "staged prefix differs from solo")
            let decision = session.fault(.handoffStall(sequence: 9, waitedSeconds: 1.5))
            guard case let .continueSolo(promptIDs, committedIDs, remaining, replay) = decision.action else {
                throw StageProofCheckFailure(message: "expected continueSolo, got \(decision.action)")
            }
            try require(promptIDs == fallbackPrompt && committedIDs == committed, "fallback frontier differs")
            try require(remaining == outputCount - committed.count && replay, "fallback remaining/replay differs")
            let soloFallback = StageReferenceSoloModel(config: config)
            var fallbackLogits = try soloFallback.prefill(promptIDs + committedIDs)
            var next = soloFallback.greedy(fallbackLogits)
            for _ in 0..<remaining {
                try session.acceptSoloToken(next)
                fallbackLogits = try soloFallback.decode(next)
                next = soloFallback.greedy(fallbackLogits)
            }
            try require(session.committedTokenIDs == expected, "fallback token trace differs from solo")
            recorder.digest("reference.fallback_token_trace_sha256",
                            words: expected.map { UInt32($0) }, evidence: .executedLocalCPU,
                            description: "SHA-256 of the 12 big-endian UInt32 greedy token IDs for prompt [7,3,9,1] from the solo reference model; staged execution plus solo fallback matched all 12.")
            recorder.measure("reference_fallback_output_tokens", value: Double(expected.count), unit: "tokens",
                             evidence: .executedLocalCPU,
                             note: "Greedy output tokens reproduced exactly by the CPU staged oracle after a committed-prefix solo fallback.")
            return "matched solo tokens \(expected) after committed frontier 4 and 8 solo fallback outputs"
        }

        recorder.check(id: "reference.deterministic_repeat_bit_exact", domain: .reference,
                       title: "Repeated staged reference generation is bit-identical",
                       evidence: .executedLocalCPU) {
            func trace() throws -> ([UInt32], [Int], Int) {
                let model = try StageReferenceStagedModel(config: config, cut: 4, streamID: stream,
                                                           epochBase: 3, maxFramePayload: 17)
                var logits = try model.prefill([2, 4, 6, 8], chunkTokens: 2)
                var words = logits.map(\.bitPattern)
                var tokens: [Int] = []
                var token = model.greedy(logits)
                tokens.append(token)
                for _ in 1..<6 {
                    logits = try model.decode(token)
                    words.append(contentsOf: logits.map(\.bitPattern))
                    token = model.greedy(logits)
                    tokens.append(token)
                }
                return (words, tokens, model.activationFrameCount)
            }
            let first = try trace()
            let second = try trace()
            try require(first.0 == second.0, "logit bit patterns differ across runs")
            try require(first.1 == second.1, "token sequences differ across runs")
            try require(first.2 == second.2, "activation frame counts differ across runs")
            return "two runs produced identical \(first.0.count) logit bit patterns, \(first.1.count) tokens and \(first.2) frames"
        }
    }

    private func recordScheduler(_ recorder: StageProofRecorder) {
        let qwen4 = StageModelGeometry.qwen4MoE35BA3B
        let device = StageDeviceProfile(name: "M5-Ultra-like-modeled", prefillTokensPerSecond: 8300,
                                        decodeTokensPerSecond: 82, availableMemoryBytes: 256 << 30,
                                        workspaceBytes: 4 << 30)
        let devices = [device, device]
        let cut = 20

        recorder.check(id: "scheduler.single_request_lookahead_faster", domain: .scheduler,
                       title: "One-chunk lookahead completes a single long request sooner",
                       evidence: .modeled) {
            let requests = [StageRequest(id: 1, arrivalTime: 0, promptTokens: 32_768, outputTokens: 128,
                                         chunkTokens: 4096)]
            let serial = try StageScheduleSimulator.run(requests: requests, geometry: qwen4, cut: cut,
                                                         devices: devices, link: .exampleRDMA, configuration: .serial)
            let lookahead = try StageScheduleSimulator.run(requests: requests, geometry: qwen4, cut: cut,
                                                            devices: devices, link: .exampleRDMA,
                                                            configuration: .lookahead)
            try require(lookahead.makespan < serial.makespan, "lookahead did not shorten makespan")
            try require(lookahead.requests[0].firstTokenSeconds < serial.requests[0].firstTokenSeconds,
                        "lookahead did not shorten first token")
            try verifySchedule(serial, requests: requests, configuration: .serial)
            try verifySchedule(lookahead, requests: requests, configuration: .lookahead)
            recorder.measure("qwen4_single_32k_serial_makespan_seconds", value: serial.makespan, unit: "s",
                             evidence: .modeled,
                             note: "Modeled makespan for 32,768-token prompt/128 outputs on an equal M5-Ultra-like pair, cut 20, serial pipeline.")
            recorder.measure("qwen4_single_32k_lookahead_makespan_seconds", value: lookahead.makespan, unit: "s",
                             evidence: .modeled,
                             note: "Modeled makespan for the same request with one-chunk lookahead.")
            return "serial \(String(format: "%.3f", serial.makespan)) s vs lookahead \(String(format: "%.3f", lookahead.makespan)) s"
        }

        recorder.check(id: "scheduler.stage_aware_four_lanes_faster", domain: .scheduler,
                       title: "Stage-aware admission improves four-lane makespan",
                       evidence: .modeled) {
            let lanes = (1...4).map {
                StageRequest(id: $0, arrivalTime: 0, promptTokens: 4096, outputTokens: 64, chunkTokens: 512)
            }
            let lookahead = try StageScheduleSimulator.run(
                requests: lanes, geometry: qwen4, cut: cut, devices: devices, link: .exampleRDMA,
                configuration: .lookahead)
            let adaptiveConfig = StageScheduleConfiguration.stageAware(
                maxActiveRequests: 4, prefetchChunks: 1, priority: .oldestReady)
            let adaptive = try StageScheduleSimulator.run(
                requests: lanes, geometry: qwen4, cut: cut, devices: devices, link: .exampleRDMA,
                configuration: adaptiveConfig)
            try require(adaptive.makespan < lookahead.makespan, "stage-aware lanes did not finish sooner")
            try verifySchedule(lookahead, requests: lanes, configuration: .lookahead)
            try verifySchedule(adaptive, requests: lanes, configuration: adaptiveConfig)
            recorder.measure("qwen4_four_lanes_lookahead_makespan_seconds", value: lookahead.makespan, unit: "s",
                             evidence: .modeled,
                             note: "Modeled makespan for four concurrent 4,096-token prompt/64 output lanes on the equal pair, cut 20, lookahead.")
            recorder.measure("qwen4_four_lanes_stage_aware_makespan_seconds", value: adaptive.makespan, unit: "s",
                             evidence: .modeled,
                             note: "Modeled makespan for the same four lanes with stage-aware admission, prefetch 1, oldest-ready priority.")
            return "lookahead \(String(format: "%.3f", lookahead.makespan)) s vs stage-aware \(String(format: "%.3f", adaptive.makespan)) s"
        }

        recorder.check(id: "scheduler.mixed_requests_reduce_short_ttft", domain: .scheduler,
                       title: "Stage-aware scheduling admits a short request beside a long prompt",
                       evidence: .modeled) {
            let mixed = [
                StageRequest(id: 1, arrivalTime: 0, promptTokens: 16_384, outputTokens: 8, chunkTokens: 1024),
                StageRequest(id: 2, arrivalTime: 0, promptTokens: 512, outputTokens: 64, chunkTokens: 512),
            ]
            let lookahead = try StageScheduleSimulator.run(
                requests: mixed, geometry: qwen4, cut: cut, devices: devices, link: .exampleRDMA,
                configuration: .lookahead)
            let config = StageScheduleConfiguration.stageAware(
                maxActiveRequests: 2, prefetchChunks: 1, priority: .oldestReady)
            let adaptive = try StageScheduleSimulator.run(
                requests: mixed, geometry: qwen4, cut: cut, devices: devices, link: .exampleRDMA,
                configuration: config)
            guard let shortLookahead = lookahead.requests.first(where: { $0.id == 2 }),
                  let shortAdaptive = adaptive.requests.first(where: { $0.id == 2 }) else {
                throw StageProofCheckFailure(message: "short request missing from schedule")
            }
            try require(adaptive.makespan < lookahead.makespan, "mixed makespan did not improve")
            try require(shortAdaptive.firstTokenSeconds < shortLookahead.firstTokenSeconds,
                        "short request TTFT did not improve")
            try verifySchedule(lookahead, requests: mixed, configuration: .lookahead)
            try verifySchedule(adaptive, requests: mixed, configuration: config)
            recorder.measure("qwen4_mixed_short_ttft_lookahead_ms", value: shortLookahead.firstTokenSeconds * 1000,
                             unit: "ms", evidence: .modeled,
                             note: "Modeled TTFT of a 512-token/64 short request queued behind a 16K/8 request on the equal pair, lookahead.")
            recorder.measure("qwen4_mixed_short_ttft_stage_aware_ms", value: shortAdaptive.firstTokenSeconds * 1000,
                             unit: "ms", evidence: .modeled,
                             note: "Modeled TTFT of the same short request with stage-aware admission.")
            return "short TTFT \(String(format: "%.3f", shortLookahead.firstTokenSeconds)) s -> \(String(format: "%.3f", shortAdaptive.firstTokenSeconds)) s; makespan \(String(format: "%.3f", lookahead.makespan)) s -> \(String(format: "%.3f", adaptive.makespan)) s"
        }

        recorder.check(id: "scheduler.invariants_and_determinism", domain: .scheduler,
                       title: "Schedule dependencies, rank exclusivity, prefetch bounds and determinism hold",
                       evidence: .modeled) {
            let mixed = [
                StageRequest(id: 1, arrivalTime: 0, promptTokens: 16_384, outputTokens: 8, chunkTokens: 1024),
                StageRequest(id: 2, arrivalTime: 0, promptTokens: 512, outputTokens: 64, chunkTokens: 512),
            ]
            let lanes = (1...4).map {
                StageRequest(id: $0, arrivalTime: 0, promptTokens: 4096, outputTokens: 64, chunkTokens: 512)
            }
            let configurations: [StageScheduleConfiguration] = [
                .serial, .lookahead,
                .stageAware(maxActiveRequests: 2, prefetchChunks: 1, priority: .oldestReady),
                .stageAware(maxActiveRequests: 4, prefetchChunks: 1, priority: .decodeFirst),
            ]
            var schedules = 0
            for configuration in configurations {
                let requestSet = configuration.maxActiveRequests > 2 ? lanes : mixed
                let first = try StageScheduleSimulator.run(
                    requests: requestSet, geometry: qwen4, cut: cut, devices: devices, link: .exampleRDMA,
                    configuration: configuration)
                let second = try StageScheduleSimulator.run(
                    requests: requestSet, geometry: qwen4, cut: cut, devices: devices, link: .exampleRDMA,
                    configuration: configuration)
                try verifySchedule(first, requests: requestSet, configuration: configuration)
                try require(first == second, "schedule is not deterministic for \(configuration.policy.rawValue)")
                schedules += 1
            }
            return "verified dependencies, rank exclusivity, prefetch bound and repeatability across \(schedules) configurations"
        }
    }

    private func verifySchedule(_ result: StageScheduleResult, requests: [StageRequest],
                                configuration: StageScheduleConfiguration) throws {
        let epsilon = 1e-9
        try require(result.policy == configuration.policy && result.priority == configuration.priority,
                    "result metadata differs from configuration")
        try require(result.maxActiveRequests == configuration.maxActiveRequests
                    && result.prefetchChunks == configuration.prefetchChunks,
                    "result bounds differ from configuration")
        try require(!result.operations.isEmpty, "schedule has no operations")
        try require(result.maximumPrefetchChunks <= configuration.prefetchChunks,
                    "maximum prefetch \(result.maximumPrefetchChunks) exceeds bound \(configuration.prefetchChunks)")
        for operation in result.operations {
            try require(operation.stage == 0 || operation.stage == 1, "invalid stage")
            try require(operation.finishTime >= operation.startTime - epsilon, "operation finishes before it starts")
            try require(operation.startTime >= operation.readyTime - epsilon, "operation starts before ready")
            try require(operation.handoffBytes >= 0, "negative handoff bytes")
        }
        for stage in 0...1 {
            let stageOps = result.operations.filter { $0.stage == stage }
                .sorted { lhs, rhs in
                    if lhs.startTime != rhs.startTime { return lhs.startTime < rhs.startTime }
                    return lhs.finishTime < rhs.finishTime
                }
            if stageOps.count > 1 {
                for index in 1..<stageOps.count {
                    try require(stageOps[index].startTime >= stageOps[index - 1].finishTime - epsilon,
                                "stage \(stage) operations overlap")
                }
            }
        }
        var stage0Finish: [String: Double] = [:]
        for operation in result.operations where operation.stage == 0 {
            stage0Finish["\(operation.requestID)|\(operation.kind.rawValue)|\(operation.index)"] = operation.finishTime
        }
        for operation in result.operations where operation.stage == 1 {
            let key = "\(operation.requestID)|\(operation.kind.rawValue)|\(operation.index)"
            guard let finish = stage0Finish[key] else {
                throw StageProofCheckFailure(message: "stage 1 operation \(key) lacks stage 0 predecessor")
            }
            try require(operation.readyTime >= finish - epsilon, "stage 1 ready before stage 0 finish for \(key)")
        }
        for request in requests {
            guard let scheduled = result.requests.first(where: { $0.id == request.id }) else {
                throw StageProofCheckFailure(message: "request \(request.id) missing")
            }
            let expectedChunks = (request.promptTokens + request.chunkTokens - 1) / request.chunkTokens
            try require(scheduled.chunks == expectedChunks, "request \(request.id) chunk count differs")
            try require(scheduled.completionTime >= scheduled.firstTokenTime - epsilon,
                        "request \(request.id) completes before first token")
            try require(scheduled.firstTokenTime >= scheduled.arrivalTime - epsilon,
                        "request \(request.id) first token precedes arrival")
            let ops = result.operations.filter { $0.requestID == request.id }
            let stage1Chunks = ops.filter { $0.stage == 1 && $0.kind == .prefillChunk }.count
            let stage1Decodes = ops.filter { $0.stage == 1 && $0.kind == .decodeStep }.count
            try require(stage1Chunks == scheduled.chunks, "request \(request.id) prefill operation count differs")
            try require(stage1Decodes == scheduled.decodeSteps, "request \(request.id) decode operation count differs")
            if let lastFinish = ops.map(\.finishTime).max() {
                try require(lastFinish <= scheduled.completionTime + epsilon,
                            "request \(request.id) completion precedes an operation")
            }
        }
        let maxCompletion = result.requests.map(\.completionTime).max() ?? 0
        try require(abs(result.makespan - maxCompletion) <= epsilon, "makespan differs from max completion")
    }

    private func recordFallbackStateMachine(_ recorder: StageProofRecorder) {
        let faults: [StageFailure] = [
            .handoffStall(sequence: 1, waitedSeconds: 2), .handoffCorrupt(sequence: 2),
            .handoffOffsetOrOrder(sequence: 3), .peerAbort(rank: 1), .peerLost, .deadlineExceeded,
        ]

        recorder.check(id: "fallback.fault_matrix_falls_back_at_frontier", domain: .fallback,
                       title: "Every injected fault continues solo from the committed frontier",
                       evidence: .executedLocalCPU) {
            for fault in faults {
                var session = try StageServingSession(
                    promptTokenIDs: [1, 2, 3], outputCount: 4,
                    capacity: StageSoloFallbackCapacity(featureEnabled: true, maximumSoloContextTokens: 64,
                                                        canReplayColdPrefix: true))
                try session.admit()
                try session.finishPrefill()
                try session.observePairedToken(ordinal: 0, token: 7, committed: true)
                let decision = session.fault(fault)
                let expected = StageFallbackAction.continueSolo(
                    promptTokenIDs: [1, 2, 3], committedTokenIDs: [7], remainingOutputs: 3, replayColdPrefix: true)
                try require(decision.action == expected && decision.reason == fault,
                            "fault \(fault) produced \(decision.action)")
                guard case .fallbackSolo(let stateReason) = session.state, stateReason == fault else {
                    throw StageProofCheckFailure(message: "fault \(fault) state differs")
                }
                try session.acceptSoloToken(8)
                let second = session.fault(fault)
                try require(second.action == .failClosed(fault), "fault during solo fallback did not fail closed")
                try require(session.committedTokenIDs == [7, 8], "committed prefix changed after fallback fault")
                try require(session.fault(fault) == second, "repeated fail-closed fault changed decision")
            }
            return "all 6 faults continued solo from committed [7], then failed closed on a second fault"
        }

        recorder.check(id: "fallback.capacity_or_no_replay_fail_closed", domain: .fallback,
                       title: "Insufficient solo capacity or disabled cold replay fails closed",
                       evidence: .executedLocalCPU) {
            for fault in faults {
                for capacity in [
                    StageSoloFallbackCapacity(featureEnabled: true, maximumSoloContextTokens: 6,
                                              canReplayColdPrefix: true),
                    StageSoloFallbackCapacity(featureEnabled: true, maximumSoloContextTokens: 64,
                                              canReplayColdPrefix: false),
                ] {
                    var session = try StageServingSession(promptTokenIDs: [1, 2, 3], outputCount: 4,
                                                          capacity: capacity)
                    try session.admit()
                    try session.finishPrefill()
                    try session.observePairedToken(ordinal: 0, token: 7, committed: true)
                    let decision = session.fault(fault)
                    try require(decision.action == .failClosed(fault), "fault \(fault) did not fail closed")
                    try require(session.state == .failed(fault), "failed state differs")
                    try require(session.committedTokenIDs == [7], "committed prefix changed")
                    var refused = false
                    do { try session.acceptSoloToken(8) } catch is StageSessionError { refused = true }
                    try require(refused, "failed session accepted a solo token")
                }
            }
            return "all 6 faults fail closed for too-small solo capacity and disabled cold-prefix replay"
        }

        recorder.check(id: "fallback.rollback_off_returns_parent_behaviour", domain: .fallback,
                       title: "Rollback switch off returns the parent path with no solo fallback",
                       evidence: .executedLocalCPU) {
            for fault in faults {
                var session = try StageServingSession(promptTokenIDs: [1, 2], outputCount: 3, capacity: .disabled)
                try session.admit()
                try session.finishPrefill()
                try session.observePairedToken(ordinal: 0, token: 8, committed: true)
                let decision = session.fault(fault)
                try require(decision.action == .parentBehaviour && decision.reason == fault,
                            "disabled fallback did not return parent behaviour for \(fault)")
                try require(session.state == .failed(fault), "disabled fallback state differs")
                try require(session.committedTokenIDs == [8], "disabled fallback changed committed tokens")
                var refused = false
                do { try session.acceptSoloToken(9) } catch is StageSessionError { refused = true }
                try require(refused, "disabled fallback accepted a solo token")
            }
            return "all 6 faults returned parentBehaviour with committed state untouched"
        }

        recorder.check(id: "fallback.cancel_is_idempotent", domain: .fallback,
                       title: "Cancellation is idempotent and refuses further paired or solo tokens",
                       evidence: .executedLocalCPU) {
            var session = try StageServingSession(promptTokenIDs: [1, 2], outputCount: 4,
                                                  capacity: StageSoloFallbackCapacity(
                                                    featureEnabled: true, maximumSoloContextTokens: 64,
                                                    canReplayColdPrefix: true))
            try session.admit()
            try session.finishPrefill()
            try session.observePairedToken(ordinal: 0, token: 8, committed: true)
            session.cancel()
            session.cancel()
            try require(session.state == .cancelled && session.isClosed, "cancel did not close session")
            try require(session.committedTokenIDs == [8], "cancel changed committed tokens")
            var pairedRefused = false
            do { _ = try session.observePairedToken(ordinal: 1, token: 9, committed: true) } catch is StageSessionError {
                pairedRefused = true
            }
            try require(pairedRefused, "cancelled session accepted a paired token")
            var soloRefused = false
            do { _ = try session.acceptSoloToken(9) } catch is StageSessionError { soloRefused = true }
            try require(soloRefused, "cancelled session accepted a solo token")
            return "double cancel idempotent; paired and solo tokens refused after close"
        }
    }

    private func recordHardwareUnrun(_ recorder: StageProofRecorder) {
        let items: [(String, String)] = [
            ("hardware.link_roundtrip_probe",
             "Measure link fixed cost, per-byte cost and frame-hop latency on the assigned two-Mac pair"),
            ("hardware.gpu_token_parity",
             "Prove GPU token parity across every cut and chunk size against solo for Qwen4 and Gemma 4"),
            ("hardware.state_export_import_parity",
             "Prove GPU KV and recurrent state export/import exactness across ranks"),
            ("hardware.peak_memory_1m_context",
             "Measure peak memory at 1M context paired and solo against the modeled 32 GiB budget"),
            ("hardware.injected_handoff_faults",
             "Inject stall, corrupt, reorder, peer-abort/loss and deadline faults on hardware and verify solo fallback"),
            ("hardware.sustained_ttft_decode_contention",
             "Measure sustained TTFT, decode, mixed-load contention and aggregate throughput ABBA on a cleared same-chip pair"),
        ]
        for (id, title) in items {
            recorder.checks.append(StageProofCheck(
                id: id, domain: .hardware, title: title, status: .unrun, evidenceClass: .twoMacHardware,
                detail: "UNRUN: requires an assigned two-Mac hardware proof lane (T3-HW / BIG-05). This offline harness executes no GPU, Metal, weights or cross-Mac transfer."))
        }
    }

    private func bits(_ values: [Float]) -> [UInt32] { values.map(\.bitPattern) }
}
