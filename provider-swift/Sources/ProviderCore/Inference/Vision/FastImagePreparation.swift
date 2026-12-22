// Copyright © 2026 Eigen Labs.

import Foundation
import Metal

/// The default of the image preparation switches: on for the GPU they were
/// measured on, an M5 Ultra, and off for every other one. On an M5 Max, text
/// beside an image finished later with them. The switch itself decides anywhere:
/// `1` is on, `0` is off. Leaving it unset keeps the checkpoint identity.
enum ImagePreparationDefault {
    static let measuredGPU = "applegpu_g17d"

    static let gpu = MTLCreateSystemDefaultDevice()?.architecture.name

    static func isOn(_ value: String?, gpu: String? = Self.gpu) -> Bool {
        switch value {
        case "0": false
        case "1": true
        default: gpu == measuredGPU
        }
    }
}

/// Two steps of an image or video request before its prompt is read:
/// - a base64 payload without whitespace is decoded from its bytes instead of
///   character by character (`MediaIngest.dataFromDataURI`);
/// - `Qwen4Exp` prepares media on a GPU stream of its own, as Qwen 3.5-family
///   wrappers do (`EngineV2VisionPrefill.preparesOnOwnStream`).
enum FastImagePreparation {
    /// `1` turns both on, `0` off; unset, `ImagePreparationDefault` decides.
    static let environmentKey = "DARKBLOOM_FAST_IMAGE_PREPARATION"

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        gpu: String? = ImagePreparationDefault.gpu
    ) -> Bool {
        ImagePreparationDefault.isOn(environment[environmentKey], gpu: gpu)
    }

    static let enabledInProcess = isEnabled()
}

/// Gemma 4 evaluates a request's images one after another instead of in one
/// run, so a running request's next step can go in between two images instead
/// of waiting for all of them. The features are the same.
enum GemmaImageByImage {
    /// `1` turns it on, `0` evaluates every image in one run; unset,
    /// `ImagePreparationDefault` decides.
    static let environmentKey = "DARKBLOOM_GEMMA_IMAGE_BY_IMAGE"

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        gpu: String? = ImagePreparationDefault.gpu
    ) -> Bool {
        ImagePreparationDefault.isOn(environment[environmentKey], gpu: gpu)
    }

    static let enabledInProcess = isEnabled()
}
