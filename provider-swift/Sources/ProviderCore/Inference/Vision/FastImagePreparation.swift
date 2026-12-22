// Copyright © 2026 Eigen Labs.

import Foundation
import Metal

/// The default of the switches that move an image's GPU work: on for the GPU
/// they were measured on, an M5 Ultra, and off for every other one. The switch
/// itself decides anywhere: `1` is on, `0` is off. Deciding the default in code,
/// not by setting the variable, keeps a Mac's saved prompts.
enum ImagePreparationDefault {
    static let measuredGPU = "applegpu_g17d"
    /// Whether they are on there by default. The one value to change to have
    /// them off on every GPU; `1` still turns each of them on.
    static let onWhereMeasured = true

    static let gpu = MTLCreateSystemDefaultDevice()?.architecture.name

    static func isOn(
        _ value: String?, gpu: String? = Self.gpu, onWhereMeasured: Bool = Self.onWhereMeasured
    ) -> Bool {
        switch value {
        case "0": false
        case "1": true
        default: onWhereMeasured && gpu == measuredGPU
        }
    }
}

/// Decodes a base64 payload without whitespace from its bytes instead of
/// character by character (`MediaIngest.dataFromDataURI`). Same bytes, same cap
/// and errors; no GPU work.
enum FastBase64Media {
    /// On unless exactly `0`.
    static let environmentKey = "DARKBLOOM_FAST_BASE64_MEDIA"

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[environmentKey] != "0"
    }

    static let enabledInProcess = isEnabled()
}

/// `Qwen4Exp` prepares an image or video request's media on a GPU stream of its
/// own, as Qwen 3.5-family wrappers do
/// (`EngineV2VisionPrefill.preparesOnOwnStream`).
enum FastImagePreparation {
    /// `1` turns it on, `0` off; unset, `ImagePreparationDefault` decides.
    static let environmentKey = "DARKBLOOM_FAST_IMAGE_PREPARATION"

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        gpu: String? = ImagePreparationDefault.gpu
    ) -> Bool {
        ImagePreparationDefault.isOn(environment[environmentKey], gpu: gpu)
    }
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
