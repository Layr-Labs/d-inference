// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLLM

/// Which tensors of a model's files its load will take, known before the files
/// are read and the model is built.
///
/// A read that keeps weights for the load (`VerifiedReadMode.holds`) keeps
/// exactly these. Memory for a tensor the load leaves out, such as Qwen4's
/// n-gram tables when they stay on disk or a draft head loaded later, would lie
/// there for nothing, and could not be given back.
///
/// The answer comes from files nobody has accepted yet, and decides only what is
/// kept: a load that asks for a tensor that was not kept reads and checks the
/// files as it does without any of this.
enum HeldWeightNames {
    /// `file` is a path below the snapshot directory.
    typealias Filter = @Sendable (_ file: String, _ tensor: String) -> Bool

    /// Nil for a model whose load is not known here: nothing is kept for it.
    static func taken(byLoadOf modelID: String?, in directory: URL) -> Filter? {
        func object(_ name: String) -> [String: Any]? {
            Qwen4ExpMmapFootprint.boundedIndex(directory.appendingPathComponent(name)).flatMap {
                (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
            }
        }
        guard let config = object("config.json"),
            Qwen4ExpPLEResidency.isQwen4ExpModelType(config["model_type"] as? String),
            let weightMap = object(Qwen4ExpMmapFootprint.indexFileName)?["weight_map"] as? [String: String]
        else { return nil }
        // What `Qwen4Exp` and `Qwen4ExpTextModel` decide when they are built.
        let text = (config["text_config"] as? [String: Any])?["model_type"] ?? config["model_type"]
        let servesVision = ModelContainerLoading.factorySelection(for: config, modelID: modelID) == .vision
            && config["vision_config"] is [String: Any] && config["language_model_only"] as? Bool != true
        let isRead = Qwen4ExpCheckpointLoad.filter(
            mmapPLE: Qwen4ExpPLEResidency.useMmap(forModelType: text as? String), keepVisionTower: servesVision)
        let files = Set(weightMap.values)
        return { file, tensor in files.contains(file) && isRead(tensor) }
    }
}
