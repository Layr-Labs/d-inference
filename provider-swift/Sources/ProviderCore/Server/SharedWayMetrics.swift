// Copyright © 2026 Eigen Labs.

import MLXLMCommon

/// How often the engine really took the ways built for several requests at once
/// (`CBv2WayCounts`), on the local `/metrics` endpoint. A switch in the start line
/// says a way may be taken; this says that it was. Counts of this process since its
/// start, without the checks at load. Nothing of a request but its size class.
enum SharedWayMetrics {
    static var prometheusMetrics: String {
        render(CBv2WayCounts.Way.allCases.map { (way: "\($0)", bySize: CBv2WayCounts.bySize($0)) })
    }

    /// `size` is what the way joins: rows, requests, tokens or drafts, 16 for more. A way that
    /// was never taken has no line, so other models' bodies are unchanged.
    static func render(_ ways: [(way: String, bySize: [Int: UInt64])]) -> String {
        let lines = ways.flatMap { way in
            way.bySize.sorted { $0.key < $1.key }.map {
                "cbv2_way_taken_total{way=\"\(MTPPrometheusRenderer.escapeLabel(way.way))\",size=\"\($0.key)\"} \($0.value)\n"
            }
        }
        return lines.isEmpty ? "" : "# TYPE cbv2_way_taken_total counter\n" + lines.joined()
    }
}
