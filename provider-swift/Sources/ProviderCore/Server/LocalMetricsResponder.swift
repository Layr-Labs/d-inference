// Copyright © 2026 Eigen Labs.
//
// Provider-local MTP observability on the local `/metrics` endpoint.
//
// WHY THIS EXISTS: the MTP acceptance/proposed/accepted counters live in the
// engine (`CBv2MTPMetrics`, polled via `EngineV2Bridge.mtpStatusSnapshot()`)
// and until now surfaced ONLY through the `engine_v2_slot_posture` telemetry
// event — i.e. Datadog Logs. A headless operator (sandboxes have no os_log
// store access) had no way to observe whether MTP is producing drafts, what
// the acceptance ratio is, or that MTP silently never activated (e.g.
// `inline_artifact_invalid` on a symlinked HF snapshot). `/metrics` is the
// provider-local operator surface, so the posture trio the daemon state and
// telemetry already agreed on (`mtp_enabled` / `mtp_active` /
// `mtp_inactive_reason`) plus the cumulative counters are appended here.
//
// The upstream `/metrics` handler lives in `MLXLMServer`
// (`ServerMetrics.prometheusText()`), whose router is already built when the
// provider wraps it — the same reason `LocalChatUploadResponder` exists. This
// responder therefore serves GET `/metrics` itself: the upstream body (same
// public `MLXOpenAIService.prometheusMetrics()` entry point the upstream
// handler calls) plus the provider-owned MTP lines, in the same Prometheus
// text style. Everything else forwards to the wrapped router unchanged.
//
// Deliberately NOT touched: the coordinator telemetry wire types. Those are
// mirrored in Go/Swift/TS and adding fields there is a three-language sync;
// `/metrics` is provider-local and free to carry the full posture.

import Foundation
import Hummingbird
import MLXLMServer
import NIOCore

/// One slot's MTP posture sample for the local `/metrics` endpoint —
/// `EngineV2Bridge.mtpStatusSnapshot()` keyed by the registry's model id,
/// the same pairing `DaemonSlotPostureBuilder.LiveSlot` uses.
public struct MTPSlotMetricsSample: Sendable {
    let model: String
    let snapshot: ProviderMTPStatusSnapshot
    let posture: LocalServingPosture?

    init(model: String, snapshot: ProviderMTPStatusSnapshot, posture: LocalServingPosture? = nil) {
        self.model = model
        self.snapshot = snapshot
        self.posture = posture
    }
}

/// Renders the provider-owned MTP lines appended to the upstream
/// `ServerMetrics.prometheusText()` body, following its `# TYPE` + bare-line
/// convention. Counters are CUMULATIVE per slot lifetime — the standard
/// counter contract, matching the slot-posture telemetry event — so any
/// scraper can difference two samples; the acceptance ratio is
/// `mtp_tokens_accepted_total / mtp_tokens_proposed_total`.
enum MTPPrometheusRenderer {
    static func render(_ slots: [MTPSlotMetricsSample]) -> String {
        guard !slots.isEmpty else { return "" }
        var out = ""
        // One `# TYPE` header per family with every slot's sample beneath it,
        // as the Prometheus text format requires.
        func family(
            _ name: String, _ type: String,
            _ sample: (MTPSlotMetricsSample) -> String?
        ) {
            let lines = slots.compactMap(sample)
            guard !lines.isEmpty else { return }
            out += "# TYPE \(name) \(type)\n"
            for line in lines { out += line + "\n" }
        }
        func label(_ sample: MTPSlotMetricsSample) -> String {
            "model=\"\(escapeLabel(sample.model))\""
        }
        family("mtp_enabled", "gauge") {
            "mtp_enabled{\(label($0))} \($0.snapshot.configured ? 1 : 0)"
        }
        family("mtp_active", "gauge") {
            "mtp_active{\(label($0))} \($0.snapshot.active ? 1 : 0)"
        }
        family("mtp_rounds_total", "counter") {
            "mtp_rounds_total{\(label($0))} \($0.snapshot.rounds)"
        }
        family("mtp_tokens_proposed_total", "counter") {
            "mtp_tokens_proposed_total{\(label($0))} \($0.snapshot.proposedTokens)"
        }
        family("mtp_tokens_accepted_total", "counter") {
            "mtp_tokens_accepted_total{\(label($0))} \($0.snapshot.acceptedDraftTokens)"
        }
        // Exact accounting, only where the SDK counts the plain loop
        // (`DARKBLOOM_CBV2_MTP_ACCOUNTING`): every token the slot emitted while
        // its drafter was attached, verify rounds plus the plain loop
        // (`CBv2MTPMetrics.totalEmittedTokens`), and the plain share alone.
        family("mtp_tokens_emitted_total", "counter") { sample in
            guard let plain = sample.snapshot.plainEmittedTokens else { return nil }
            return "mtp_tokens_emitted_total{\(label(sample))} \(sample.snapshot.committedEmittedTokens + plain)"
        }
        family("mtp_tokens_plain_emitted_total", "counter") { sample in
            guard let plain = sample.snapshot.plainEmittedTokens else { return nil }
            return "mtp_tokens_plain_emitted_total{\(label(sample))} \(plain)"
        }
        // The depth controller's reasons as the SDK counts them
        // (`CBv2MTPMetrics.controllerFallbacks`): every planned round with
        // decode rows under its decision reason, plus skipped rows and
        // recorded fallbacks. `ineligible`: a row of the step could not draft
        // (one inside a held call frame stops its whole decode step on targets
        // without the row-exact fallback); `cohort_rows`: the cap on
        // speculating rows. `ineligible` over all plans is the share of steps a
        // non-drafting row kept plain.
        family("mtp_controller_fallbacks_total", "counter") { sample in
            let reasons = sample.snapshot.controllerFallbacks.sorted { $0.key < $1.key }
            guard !reasons.isEmpty else { return nil }
            return reasons.map {
                "mtp_controller_fallbacks_total{\(label(sample)),reason=\"\(escapeLabel($0.key))\"} \($0.value)"
            }.joined(separator: "\n")
        }
        // Verify windows folded into the drafter's head ahead of their round
        // (`CBv2MTPMetrics.prefoldWindows`, Qwen4 A3B): the fast path, so its
        // own counter rather than a controller reason. Omitted until the first
        // folded window, so other targets' bodies are unchanged.
        family("mtp_prefold_windows_total", "counter") { sample in
            guard sample.snapshot.prefoldWindows > 0 else { return nil }
            return "mtp_prefold_windows_total{\(label(sample))} \(sample.snapshot.prefoldWindows)"
        }
        // The controller's chosen depth: planned decode steps by final draft
        // depth, depth zero (ordinary decode) included. Each plan is counted
        // once after its last clamp, so the counter never decreases.
        family("mtp_depth_steps_total", "counter") { sample in
            let depths = sample.snapshot.plannedDepthSteps.sorted { $0.key < $1.key }
            guard !depths.isEmpty else { return nil }
            return depths.map { "mtp_depth_steps_total{\(label(sample)),depth=\"\($0.key)\"} \($0.value)" }
                .joined(separator: "\n")
        }
        // Request-probe mode only: completed probe windows by outcome.
        family("mtp_probe_windows_total", "counter") { sample in
            let outcomes = sample.snapshot.probeOutcomes.sorted { $0.key < $1.key }
            guard !outcomes.isEmpty else { return nil }
            return outcomes.map {
                "mtp_probe_windows_total{\(label(sample)),outcome=\"\(escapeLabel($0.key))\"} \($0.value)"
            }.joined(separator: "\n")
        }
        // Present whenever MTP is not PRODUCTIVELY running — the same
        // omitted-when-healthy contract as the telemetry field, and the line
        // that makes a silently-disabled drafter (`inline_artifact_invalid`,
        // `inert_kv_unsupported`, …) operationally visible.
        family("mtp_inactive_reason", "gauge") { sample in
            guard let reason = sample.snapshot.fallbackReason?.rawValue else { return nil }
            return "mtp_inactive_reason{\(label(sample)),reason=\"\(escapeLabel(reason))\"} 1"
        }
        return out + LocalServingPostureRenderer.render(slots)
    }

    /// Joins the upstream exposition body and the rendered MTP block with
    /// exactly one newline at the seam. The upstream body's trailing newline
    /// is an implementation detail of `ServerMetrics.prometheusText()` (a
    /// blank line before its closing delimiter); relying on it silently would
    /// let a submodule bump glue the upstream's final sample and our first
    /// `# TYPE` header into one invalid line (e.g.
    /// `mlx_server_uptime_seconds 12# TYPE mtp_enabled gauge`), which makes
    /// Prometheus reject the whole scrape. An empty MTP block leaves the
    /// upstream body byte-identical; an empty upstream body yields the MTP
    /// block alone. `render` already terminates every line, so the joined
    /// body keeps the single trailing newline the text format expects.
    static func joinedBody(upstream: String, mtp: String) -> String {
        guard !mtp.isEmpty else { return upstream }
        guard !upstream.isEmpty else { return mtp }
        return upstream.hasSuffix("\n") ? upstream + mtp : upstream + "\n" + mtp
    }

    /// Prometheus text-format label escaping: backslash, quote, newline.
    static func escapeLabel(_ value: String) -> String {
        var escaped = ""
        escaped.reserveCapacity(value.utf8.count)
        for character in value {
            switch character {
            case "\\": escaped += "\\\\"
            case "\"": escaped += "\\\""
            case "\n": escaped += "\\n"
            default: escaped.append(character)
            }
        }
        return escaped
    }
}

/// Low-cardinality pressure/drain metrics for operator routing visibility.
/// Labels are closed enum raw values, never provider or model IDs.
public struct PressureMetricsSample: Sendable {
    public var pressure: ProviderPressureSignal?
    public var shedRefusals: UInt64

    public init(pressure: ProviderPressureSignal?, shedRefusals: UInt64) {
        self.pressure = pressure
        self.shedRefusals = shedRefusals
    }
}

public enum PressurePrometheusRenderer {
    public static func render(_ sample: PressureMetricsSample?) -> String {
        guard let sample else { return "" }
        let signal = sample.pressure
        let state = (signal?.state ?? .nominal).rawValue
        let accepting = (signal?.acceptingNewWork ?? true) ? 1 : 0
        var out = "# TYPE provider_pressure_state gauge\n"
        out += "provider_pressure_state{state=\"\(escapeLabel(state))\"} 1\n"
        out += "# TYPE provider_pressure_accepting_new_work gauge\n"
        out += "provider_pressure_accepting_new_work \(accepting)\n"
        out += "# TYPE provider_pressure_shed_refusals_total counter\n"
        out += "provider_pressure_shed_refusals_total \(sample.shedRefusals)\n"
        return out
    }

    private static func escapeLabel(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
}

/// Serves GET `/metrics` itself (upstream body + MTP posture lines) and
/// forwards every other request to the wrapped upstream router. Sits INSIDE
/// `CORSResponder` so its response carries the CORS header, exactly like
/// `LocalChatUploadResponder`.
public struct LocalMetricsResponder<Inner: HTTPResponder>: HTTPResponder
where Inner.Context == BasicRequestContext {
    public typealias Context = BasicRequestContext

    public let inner: Inner
    let service: MLXOpenAIService
    let mtpSlots: @Sendable () async -> [MTPSlotMetricsSample]
    let pressureSample: @Sendable () async -> PressureMetricsSample?
    let admissionMetricsSample: @Sendable () async -> ProviderAdmissionMetricsSnapshot?
    let hardwareMetrics: (@Sendable () async -> String)?

    init(
        inner: Inner,
        service: MLXOpenAIService,
        mtpSlots: @escaping @Sendable () async -> [MTPSlotMetricsSample],
        pressureSample: @escaping @Sendable () async -> PressureMetricsSample? = { nil },
        admissionMetricsSample: @escaping @Sendable () async -> ProviderAdmissionMetricsSnapshot? = { nil },
        hardwareMetrics: (@Sendable () async -> String)? = nil
    ) {
        self.inner = inner
        self.service = service
        self.mtpSlots = mtpSlots
        self.pressureSample = pressureSample
        self.admissionMetricsSample = admissionMetricsSample
        self.hardwareMetrics = hardwareMetrics
    }

    public func respond(to request: Request, context: Context) async throws -> Response {
        guard request.method == .get, request.uri.path == "/metrics" else {
            return try await inner.respond(to: request, context: context)
        }
        var extra = MTPPrometheusRenderer.render(await mtpSlots()) + GLM5NextLoadFaultState.diagnosticMetrics
            + RequestCachePolicyCounters.shared.prometheusMetrics
            + ToolCallSchemaCounters.shared.prometheusMetrics
            + Qwen4StreamedCallCounters.shared.prometheusMetrics
            + MemoryOnlyCheckpointPool.shared.prometheusMetrics
            + SSDHeldFiles.shared.prometheusMetrics
            + SSDWriteAdmissionMetrics.shared.prometheusMetrics
            + SharedWayMetrics.prometheusMetrics
            + PressurePrometheusRenderer.render(await pressureSample())
            + ProviderAdmissionPrometheusRenderer.render(await admissionMetricsSample())
        if let hardwareMetrics { extra += await hardwareMetrics() }
        let body = MTPPrometheusRenderer.joinedBody(
            upstream: await service.prometheusMetrics(),
            mtp: extra)
        return Response(
            status: .ok,
            headers: [.contentType: "text/plain; charset=utf-8"],
            body: .init(byteBuffer: ByteBuffer(string: body)))
    }
}
