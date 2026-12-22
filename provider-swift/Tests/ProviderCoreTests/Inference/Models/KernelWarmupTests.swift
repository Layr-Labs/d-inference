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

    @Test func onlyQwen4OnAnM5UltraHasAListAndZeroTurnsItOff() {
        for type in ["qwen4_moe", "qwen4_moe_text"] {
            #expect(list(type) != nil)
            #expect(list(type, "applegpu_g17d", "1") != nil)
            #expect(list(type, "applegpu_g17d", "0") == nil)
            for gpu in ["applegpu_g17s", "applegpu_g17p", "applegpu_g15d", ""] {
                #expect(list(type, gpu) == nil)
            }
        }
        for type in [nil, "gemma4", "glm5_next", "qwen3_5_moe"] { #expect(list(type) == nil) }
    }

    /// The embedded file is what scripts/kernel_list.py writes: kernels in the order of first use,
    /// with every pipeline after its library.
    @Test func theEmbeddedListIsARecording() throws {
        let text = String(decoding: try #require(list("qwen4_moe")), as: UTF8.self)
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
