import Foundation
import XCTest

@testable import ProviderCoreFoundation

/// Qwen4-35B-A3B (`qwen4_moe`) serves image and video input only under its
/// qualified IDs and with its exact published geometry (text 2,048 x 40,
/// `qwen4_moe_vision` tower 27 x 1,152, 16 heads, out 2,048), as Flash-Next
/// does with its own.
final class Qwen4MoEMediaPolicyTests: XCTestCase {
    static let qualifiedIDs = [
        "qwen4-35b-a3b", "mlx-community/Qwen4-35B-A3B-oQ4e-mtp", "EigenLabs/Qwen4-35B-A3B-MLX-4bit-mtp",
    ]

    /// The published `config.json` fields the gate reads
    /// (mlx-community/Qwen4-35B-A3B-oQ4e-mtp @ 1818a053), as JSON parses them.
    static func publishedConfiguration() -> [String: Any] {
        let literal: [String: Any] = [
            "model_type": "qwen4_moe",
            "language_model_only": false,
            "text_config": [
                "model_type": "qwen4_moe_text", "hidden_size": 2048, "num_hidden_layers": 40,
                "max_position_embeddings": 1_048_576,
            ] as [String: Any],
            "vision_config": [
                "deepstack_visual_indexes": [Any](), "depth": 27, "hidden_act": "gelu_pytorch_tanh",
                "hidden_size": 1152, "in_channels": 3, "intermediate_size": 4304,
                "model_type": "qwen4_moe_vision", "num_heads": 16, "num_position_embeddings": 2304,
                "out_hidden_size": 2048, "patch_size": 16, "spatial_merge_size": 2,
                "temporal_patch_size": 2,
            ] as [String: Any],
        ]
        let data = try! JSONSerialization.data(withJSONObject: literal)
        return try! JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    func testQualifiedIDsServeImagesAndVideoWithThePublishedGeometry() {
        let configuration = Self.publishedConfiguration()
        for id in Self.qualifiedIDs {
            XCTAssertEqual(Qwen4ModelIdentity.build(for: id), .qwen4MoE35BA3B, id)
            XCTAssertTrue(ModelMediaPolicy.advertisesMedia(configuration, modelID: id), id)
            XCTAssertTrue(ModelMediaPolicy.advertisesVideo(configuration, modelID: id), id)
        }
    }

    func testUnqualifiedIDsAndAliasesStayTextOnly() {
        let configuration = Self.publishedConfiguration()
        for id in [nil, "", "Qwen/Qwen4-35B-A3B", "QWEN4-35B-A3B", "qwen4-35b-a3b ", "qwen4-35b-a3b-mtp",
                   "mlx-community/qwen4-35b-a3b-oq4e-mtp", "other/qwen4-35b-a3b",
                   Qwen4ModelIdentity.registryModelID, Qwen4ModelIdentity.legacyModelID] as [String?] {
            XCTAssertFalse(ModelMediaPolicy.advertisesMedia(configuration, modelID: id), id ?? "nil")
        }
    }

    func testEveryGeometryFieldIsPinned() {
        let id = Qwen4ModelIdentity.qwen4MoERegistryModelID
        let changes: [(String, String, Any?)] = [
            ("text_config", "hidden_size", 2560), ("text_config", "num_hidden_layers", 48),
            ("vision_config", "model_type", "qwen4_exp"), ("vision_config", "hidden_act", "gelu"),
            ("vision_config", "depth", 24), ("vision_config", "hidden_size", 1024),
            ("vision_config", "num_heads", 12), ("vision_config", "out_hidden_size", 2560),
            ("vision_config", "patch_size", 14), ("vision_config", "spatial_merge_size", 4),
            ("vision_config", "temporal_patch_size", 1), ("vision_config", "deepstack_visual_indexes", [8, 16]),
            ("vision_config", "deepstack_visual_indexes", nil),
        ]
        for (section, key, value) in changes {
            var configuration = Self.publishedConfiguration()
            var nested = configuration[section] as! [String: Any]
            nested[key] = value
            configuration[section] = nested
            XCTAssertFalse(ModelMediaPolicy.advertisesMedia(configuration, modelID: id), "\(section).\(key)")
        }
    }

    func testOverlayTypeAndAnotherBuildsDeclarationStayTextOnly() {
        let id = Qwen4ModelIdentity.qwen4MoERegistryModelID
        for overlay in [nil, true, "false", 0] as [Any?] {
            var configuration = Self.publishedConfiguration()
            configuration["language_model_only"] = overlay
            XCTAssertFalse(ModelMediaPolicy.advertisesMedia(configuration, modelID: id), "\(String(describing: overlay))")
        }
        for type in ["qwen4_moe_text", "qwen4_exp", "qwen4_exp_text"] {
            var configuration = Self.publishedConfiguration()
            configuration["model_type"] = type
            XCTAssertFalse(ModelMediaPolicy.advertisesMedia(configuration, modelID: id), type)
        }
        // Flash-Next's identity never qualifies the A3B declaration either.
        XCTAssertFalse(ModelMediaPolicy.advertisesMedia(
            Self.publishedConfiguration(), modelID: Qwen4ModelIdentity.registryModelID))
    }

    func testIdentityPairsEachBuildWithItsOwnType() {
        XCTAssertTrue(ModelMediaPolicy.isNativeQwen4Type("qwen4_moe"))
        XCTAssertTrue(ModelMediaPolicy.isNativeQwen4Type(" QWEN4_MOE_TEXT "))
        for id in Self.qualifiedIDs {
            XCTAssertTrue(Qwen4ModelIdentity.isQualified(id))
            XCTAssertTrue(Qwen4ModelIdentity.isQualified(id, nativeModelType: "qwen4_moe"))
            for type in [nil, "qwen4_moe_text", "qwen4_exp", "QWEN4_MOE", " qwen4_moe"] as [String?] {
                XCTAssertFalse(Qwen4ModelIdentity.isQualified(id, nativeModelType: type), "\(id) \(type ?? "nil")")
            }
        }
        for id in [Qwen4ModelIdentity.registryModelID, Qwen4ModelIdentity.legacyModelID] {
            XCTAssertEqual(Qwen4ModelIdentity.build(for: id), .flashNext)
            XCTAssertTrue(Qwen4ModelIdentity.isQualified(id, nativeModelType: "qwen4_exp"))
            XCTAssertFalse(Qwen4ModelIdentity.isQualified(id, nativeModelType: "qwen4_moe"))
        }
        XCTAssertEqual(Qwen4ModelIdentity.Build.qwen4MoE35BA3B.nativeContextTokens, 1_048_576)
        XCTAssertEqual(Qwen4ModelIdentity.Build.flashNext.nativeContextTokens, 262_144)
    }
}
