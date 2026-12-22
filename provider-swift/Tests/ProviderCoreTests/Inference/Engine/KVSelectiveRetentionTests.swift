import Foundation
import MLXLLM
import MLXLMCommon
import Testing
@testable import ProviderCore

struct KVSelectiveRetentionTests {
    @Test func providerRequiresExplicitBenchmarkAndKnownModel() throws {
        let data = Data("""
        {"model_type":"gpt_oss", "num_hidden_layers":2,
         "num_local_experts":4,"num_experts_per_tok":2,"vocab_size":128,
         "rms_norm_eps":0.00001,"hidden_size":64,"intermediate_size":64,
         "head_dim":64,"num_attention_heads":4,"num_key_value_heads":2,"sliding_window":32}
        """.utf8)
        let model = GPTOSSModel(try JSONDecoder().decode(GPTOSSConfiguration.self, from: data))
        let environment = [EngineV2Factory.selectiveKVEnvKey: "full",
            "DARKBLOOM_PREFIX_CACHE": "0", "DARKBLOOM_PREFIX_CACHE_MEMORY": "0"]
        #expect(throws: (any Error).self) {
            try EngineV2Factory.selectiveKVPolicy(model: model, purpose: .benchmark,
                backend: .contiguous, environment: [EngineV2Factory.selectiveKVEnvKey: "half"])
        }
        let policy = try EngineV2Factory.selectiveKVPolicy(model: model, purpose: .benchmark,
                                                          backend: .contiguous, environment: environment)
        #expect(policy?.olderHistoryFraction == 1)
        #expect(throws: (any Error).self) {
            try EngineV2Factory.selectiveKVPolicy(model: model, purpose: .serving,
                                                  backend: .contiguous, environment: environment)
        }
        #expect(throws: (any Error).self) {
            try EngineV2Factory.selectiveKVPolicy(model: model, purpose: .benchmark,
                                                  backend: .auto, environment: environment)
        }
        #expect(try EngineV2Factory.selectiveKVPolicy(model: model, purpose: .serving,
            backend: .auto, environment: [:]) == nil)
    }
}
