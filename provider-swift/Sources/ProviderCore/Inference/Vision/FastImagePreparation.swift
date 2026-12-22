// Copyright © 2026 Eigen Labs.

import Foundation

/// Two steps of an image or video request before its prompt is read:
/// - a base64 payload without whitespace is decoded from its bytes instead of
///   character by character (`MediaIngest.dataFromDataURI`);
/// - `Qwen4Exp` prepares media on a GPU stream of its own, as Qwen 3.5-family
///   wrappers do (`EngineV2VisionPrefill.preparesOnOwnStream`).
enum FastImagePreparation {
    /// On unless exactly `0`, which restores both.
    static let environmentKey = "DARKBLOOM_FAST_IMAGE_PREPARATION"

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[environmentKey] != "0"
    }

    static let enabledInProcess = isEnabled()
}
