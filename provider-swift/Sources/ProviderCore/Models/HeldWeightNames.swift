// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLLM
import MLXLMCommon
import ProviderCoreFoundation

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
    /// Nor for Inkling 2 without the check of its big file by its parts
    /// (`KnownWeightFiles`): keeping weights was only ever measured together
    /// with that for it.
    static func taken(
        byLoadOf modelID: String?, in directory: URL, known: KnownWeightFiles = .shipped,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Filter? {
        func object(_ name: String) -> [String: Any]? {
            Qwen4ExpMmapFootprint.boundedIndex(directory.appendingPathComponent(name)).flatMap {
                (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any]
            }
        }
        guard let config = object("config.json"),
            let weightMap = object(Qwen4ExpMmapFootprint.indexFileName)?["weight_map"] as? [String: String]
        else { return nil }
        let modelType = config["model_type"] as? String
        let files = Set(weightMap.values)
        // Whether the load builds the model with its picture tower, and so reads it.
        let servesVision = ModelContainerLoading.factorySelection(for: config, modelID: modelID) == .vision
            && config["vision_config"] is [String: Any] && config["language_model_only"] as? Bool != true
        if Inkling2ModelIdentity.isNativeType(modelType) {
            guard environment[KnownWeightFiles.environmentKey] == "1",
                files.allSatisfy({ name in
                    let file = directory.appendingPathComponent(name).resolvingSymlinksInPath()
                    let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
                    return known.files.contains { $0.byteCount == bytes }
                })
            else { return nil }
            // What `Inkling2VLM` and `Inkling2Model` leave out. Its drafter's
            // file is not in the index and is loaded by itself.
            let unread = CheckpointNameMapping(
                (servesVision ? [] : Inkling2Model.unreadNamespaces).map { .excludePrefix($0) })
            return { file, tensor in files.contains(file) && unread.mapName(tensor) != nil }
        }
        guard Qwen4ExpPLEResidency.isQwen4ExpModelType(modelType) else { return nil }
        // What `Qwen4Exp` and `Qwen4ExpTextModel` decide when they are built.
        let text = (config["text_config"] as? [String: Any])?["model_type"] ?? config["model_type"]
        let isRead = Qwen4ExpCheckpointLoad.filter(
            mmapPLE: Qwen4ExpPLEResidency.useMmap(forModelType: text as? String), keepVisionTower: servesVision)
        return { file, tensor in files.contains(file) && isRead(tensor) }
    }
}
