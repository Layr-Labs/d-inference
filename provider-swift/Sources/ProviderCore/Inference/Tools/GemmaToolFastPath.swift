// Copyright © 2026 Eigen Labs.

import Foundation

/// Roll back Gemma tool optimizations independently of schema checks.
enum GemmaToolFastPath {
    static let environmentKey = "DARKBLOOM_GEMMA_TOOL_FAST_PATH"
    static let enabled = !ToolOutputLeniencySwitch.isOff(ProcessInfo.processInfo.environment[environmentKey])
}
