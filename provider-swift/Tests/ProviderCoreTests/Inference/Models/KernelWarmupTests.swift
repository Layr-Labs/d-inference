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

    /// Inkling 2 has a list of her own on each Ultra, and two switches turn it off.
    @Test func inkling2HasItsOwnListOnTwoChipsAndZeroTurnsItOff() {
        let gpus = ["applegpu_g17d", "applegpu_g15d"]
        #expect(Set(gpus.compactMap { list("inkling2_loop", $0) }).count == 2)
        for gpu in gpus {
            #expect(list("inkling2_loop", gpu) != list("gemma4", gpu))
            for environment in [["DARKBLOOM_KERNEL_WARMUP": "0"], ["DARKBLOOM_INKLING2_KERNEL_LIST": "0"]] {
                #expect(
                    KernelWarmup.list(modelType: "inkling2_loop", architecture: gpu, environment: environment) == nil)
            }
        }
        for gpu in ["applegpu_g17s", "applegpu_g17p", ""] { #expect(list("inkling2_loop", gpu) == nil) }
    }

    /// The embedded file is what scripts/kernel_list.py writes: kernels in the order of first use,
    /// with every pipeline after its library.
    @Test(arguments: [
        ("qwen4_moe", "applegpu_g17d"), ("qwen4_moe", "applegpu_g17s"), ("gemma4", "applegpu_g17d"),
        ("gemma4", "applegpu_g15d"), ("inkling2_loop", "applegpu_g15d"),
        ("inkling2_loop", "applegpu_g17d"),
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

@Suite struct KeptKernelsTests {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _waits = 0, _frees = 0
        var onWait: @Sendable () -> Void = {}
        var waits: Int { lock.withLock { _waits } }
        var frees: Int { lock.withLock { _frees } }
        func wait() { lock.withLock { _waits += 1 }; onWait() }
        func free() { lock.withLock { _frees += 1 } }
    }

    private func make() -> (KeptKernels, Calls) {
        let calls = Calls()
        return (KeptKernels(wait: { calls.wait() }, free: { calls.free() }), calls)
    }

    @Test func areReadyOnlyForTheirModelAndOnceCompiled() async {
        let (kept, calls) = make()
        #expect(await !kept.areReady(for: "a"))
        kept.keep(for: "a")
        #expect(await !kept.areReady(for: "b"))
        #expect(calls.waits == 0)
        #expect(await kept.areReady(for: "a"))
        #expect(calls.waits == 1 && calls.frees == 0)
    }

    @Test func theNextLoadFreesThemOnceAndALoadWithoutAnyFreesNothing() async {
        let (kept, calls) = make()
        kept.free()
        #expect(calls.frees == 0)
        kept.keep(for: "a")
        kept.free()
        kept.free()
        #expect(calls.frees == 1)
        #expect(await !kept.areReady(for: "a"))
    }

    /// Another load began while the last kernels compiled: the texts run.
    @Test func freedWhileWaitingIsNotReady() async {
        let (kept, calls) = make()
        calls.onWait = { kept.free() }
        kept.keep(for: "a")
        #expect(await !kept.areReady(for: "a"))
    }

    @Test func aTimerFreesOnlyWhatItWasSetFor() async throws {
        let (kept, calls) = make()
        kept.keep(for: "a", .seconds(600))
        kept.keep(for: "a", .milliseconds(20))
        kept.free(turn: 1)
        #expect(calls.frees == 0)
        for _ in 0..<500 where calls.frees == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(calls.frees == 1)
        #expect(await !kept.areReady(for: "a"))
    }
}
