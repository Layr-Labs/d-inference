// Copyright © 2026 Eigen Labs.

import Foundation
import Testing

@testable import ProviderCore

@Suite struct KernelWarmupTests {
    private func list(
        _ modelType: String?, _ architecture: String = "applegpu_g17d", _ value: String? = nil
    ) -> Data? {
        KernelWarmup.list(
            modelType: modelType, architecture: architecture,
            environment: value.map { ["DARKBLOOM_KERNEL_WARMUP": $0] } ?? [:])
    }

    @Test func onlyQwen4OnAnM5UltraOrMaxHasAListAndZeroTurnsItOff() {
        for type in ["qwen4_moe", "qwen4_moe_text"] {
            #expect(list(type) != nil)
            for gpu in ["applegpu_g17d", "applegpu_g17s"] {
                #expect(list(type, gpu, "1") != nil)
                #expect(list(type, gpu, "0") == nil)
            }
            for gpu in ["applegpu_g17p", "applegpu_g15d", ""] {
                #expect(list(type, gpu) == nil)
            }
        }
        for type in [nil, "glm5_next", "qwen3_5_moe"] { #expect(list(type) == nil) }
    }

    @Test func gemma4HasItsOwnListOnTwoChipsAndZeroTurnsItOff() {
        let gpus = ["applegpu_g17d", "applegpu_g15d"]
        #expect(Set(gpus.compactMap { list("gemma4", $0) }).count == 2)
        #expect(list("gemma4") != list("qwen4_moe"))
        for gpu in gpus { #expect(list("gemma4", gpu, "0") == nil) }
        for gpu in ["applegpu_g17s", "applegpu_g17p", "applegpu_g16s", ""] { #expect(list("gemma4", gpu) == nil) }
    }

    /// The first image after an update compiles nothing that the load could have compiled.
    @Test func gemma4sListHoldsTheImageEncodersKernels() throws {
        let text = String(decoding: try #require(list("gemma4")), as: UTF8.self)
        #expect(text.contains("steel_gemm_fused_nax_tn_float32_float32_bm128_bn64_bk512_wm4_wn2"))
        #expect(text.contains("steel_attention_bfloat16_bq32_bk32_bd72_bv72_wm4_wn1_maskbfloat16"))
    }

    /// The embedded file is what scripts/kernel_list.py writes: kernels in the order of first use,
    /// with every pipeline after its library.
    @Test(arguments: [
        ("qwen4_moe", "applegpu_g17d"), ("qwen4_moe", "applegpu_g17s"), ("gemma4", "applegpu_g17d"),
        ("gemma4", "applegpu_g15d"),
    ])
    func theEmbeddedListIsARecording(type: String, gpu: String) throws {
        let text = String(decoding: try #require(list(type, gpu)), as: UTF8.self)
        var libraries: Set<Int> = [0]
        var pipelines = 0
        for line in text.split(separator: "\n") {
            let entry = try #require(
                JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            let library = try #require(entry["library"] as? Int)
            if let source = entry["source"] as? String {
                #expect(!source.isEmpty && entry["utils"] is Bool && entry["options"] is Int)
                #expect(libraries.insert(library).inserted)
            } else {
                #expect(libraries.contains(library) && entry["listed"] as? Bool == true)
                #expect(entry["function"] is String && entry["hash_name"] is String)
                #expect(entry["constants"] is [Any])
                pipelines += 1
            }
        }
        #expect(libraries.count > 100 && pipelines > 100)
    }
}
