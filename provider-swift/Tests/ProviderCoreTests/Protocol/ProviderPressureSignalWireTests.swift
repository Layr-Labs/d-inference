import Foundation
import Testing

@testable import ProviderCore

/// `pressure_protocol` and the optional `pressure` object are additive on
/// `register` and `heartbeat`: omitted when absent (legacy frames stay
/// byte-identical), unknown future enum values and fields decode without
/// failing the frame, and old coordinators ignore the whole object.
@Suite("Provider pressure signal wire fields")
struct ProviderPressureSignalWireTests {
    private static let hardware = HardwareInfo(
        machineModel: "Mac16,5", chipName: "Apple M4 Max", chipFamily: .m4, chipTier: .max,
        memoryGb: 64, memoryAvailableGb: 60, cpuCores: .init(total: 16, performance: 12, efficiency: 4),
        gpuCores: 40, memoryBandwidthGbs: 546)

    private static let fullSignal = ProviderPressureSignal(
        state: .shedding,
        drainReason: .thermal,
        admitAfterMs: 2_000,
        shedFraction: 0.5,
        queueDepth: 1,
        queueLimit: 8,
        inflight: 2,
        effectiveConcurrency: 4,
        thermal: .serious,
        memoryPressure: .warning,
        acceptingNewWork: false,
        drainDeadlineMs: 1_800_000_000_500,
        availableSlots: 0,
        observedAtMs: 1_800_000_000_000,
        seq: 7)

    private func object(_ data: Data) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func heartbeat(pressure: ProviderPressureSignal?) -> ProviderMessage {
        .heartbeat(.init(
            status: pressure == nil ? .idle : .draining,
            stats: ProviderStats(),
            systemMetrics: SystemMetrics(memoryPressure: 0, cpuUsage: 0, thermalState: .nominal),
            pressureProtocol: pressure == nil ? nil : ProviderPressureSignal.protocolVersion,
            pressure: pressure))
    }

    private func register(attestation: RawJSON? = nil, pressure: ProviderPressureSignal?) -> ProviderMessage {
        .register(.init(
            hardware: Self.hardware,
            models: [],
            backend: "mlx-swift",
            attestation: attestation,
            pressureProtocol: pressure == nil ? nil : ProviderPressureSignal.protocolVersion,
            pressure: pressure))
    }

    @Test func enumsAndProtocolVersionMatchTheContract() {
        #expect(ProviderPressureState.allCases.map(\.rawValue) == [
            "nominal", "elevated", "shedding", "draining",
        ])
        #expect(ProviderThermalState.allCases.map(\.rawValue) == [
            "nominal", "fair", "serious", "critical",
        ])
        #expect(ProviderMemoryPressure.allCases.map(\.rawValue) == [
            "normal", "warning", "critical",
        ])
        #expect(ProviderDrainReason.allCases.map(\.rawValue) == [
            "update", "lifecycle", "owner", "addon", "thermal", "memory", "overload", "unknown",
        ])
        #expect(ProviderPressureSignal.protocolVersion == 1)
    }

    @Test func signalEncodesSnakeCaseAndOmitsNilOptionalFields() throws {
        let minimal = ProviderPressureSignal()
        let minimalObject = try object(JSONEncoder().encode(minimal))
        #expect(Set(minimalObject.keys) == ["state"])
        #expect(minimalObject["state"] as? String == "nominal")
        #expect(try JSONDecoder().decode(ProviderPressureSignal.self,
                                        from: JSONEncoder().encode(minimal)) == minimal)

        let fullData = try JSONEncoder().encode(Self.fullSignal)
        let fullObject = try object(fullData)
        #expect(fullObject["state"] as? String == "shedding")
        #expect(fullObject["drain_reason"] as? String == "thermal")
        #expect((fullObject["admit_after_ms"] as? NSNumber)?.int64Value == 2_000)
        #expect((fullObject["shed_fraction"] as? NSNumber)?.doubleValue == 0.5)
        #expect((fullObject["queue_depth"] as? NSNumber)?.intValue == 1)
        #expect((fullObject["queue_limit"] as? NSNumber)?.intValue == 8)
        #expect((fullObject["inflight"] as? NSNumber)?.intValue == 2)
        #expect((fullObject["effective_concurrency"] as? NSNumber)?.intValue == 4)
        #expect(fullObject["thermal"] as? String == "serious")
        #expect(fullObject["memory_pressure"] as? String == "warning")
        #expect(fullObject["accepting_new_work"] as? Bool == false)
        #expect((fullObject["drain_deadline_ms"] as? NSNumber)?.int64Value == 1_800_000_000_500)
        #expect((fullObject["available_slots"] as? NSNumber)?.intValue == 0)
        #expect((fullObject["observed_at_ms"] as? NSNumber)?.int64Value == 1_800_000_000_000)
        #expect((fullObject["seq"] as? NSNumber)?.uint64Value == 7)
        #expect(try JSONDecoder().decode(ProviderPressureSignal.self, from: fullData) == Self.fullSignal)
    }

    @Test func fieldsAreBoundedOnConstruction() {
        let signal = ProviderPressureSignal(
            state: .shedding, admitAfterMs: -20, shedFraction: 4.2,
            queueDepth: -1, queueLimit: -2, inflight: -3, effectiveConcurrency: -4,
            availableSlots: -5)
        #expect(signal.admitAfterMs == 0)
        #expect(signal.shedFraction == 1)
        #expect(signal.queueDepth == 0 && signal.queueLimit == 0 && signal.inflight == 0)
        #expect(signal.effectiveConcurrency == 0 && signal.availableSlots == 0)
        let capped = ProviderPressureSignal(state: .shedding, admitAfterMs: 9_000_000, shedFraction: -1)
        #expect(capped.admitAfterMs == ProviderPressureSignal.maxAdmitAfterMs)
        #expect(capped.shedFraction == 0)
    }

    @Test func heartbeatAndRegisterCarryPressureOnlyWhenPresent() throws {
        for message in [heartbeat(pressure: Self.fullSignal), register(pressure: Self.fullSignal)] {
            let data = try ProviderProtocolCodec.encodeProviderMessage(message)
            let json = try object(data)
            #expect(json["pressure_protocol"] as? Int == 1)
            let pressure = try #require(json["pressure"] as? [String: Any])
            #expect(pressure["state"] as? String == "shedding")
            #expect(pressure["drain_reason"] as? String == "thermal")
            #expect(pressure["accepting_new_work"] as? Bool == false)
            #expect(try ProviderProtocolCodec.decodeProviderMessage(from: data) == message)
        }

        let plainHeartbeat = try object(
            try ProviderProtocolCodec.encodeProviderMessage(heartbeat(pressure: nil)))
        #expect(plainHeartbeat["pressure"] == nil)
        #expect(plainHeartbeat["pressure_protocol"] == nil)
        let plainRegister = try object(
            try ProviderProtocolCodec.encodeProviderMessage(register(pressure: nil)))
        #expect(plainRegister["pressure"] == nil)
        #expect(plainRegister["pressure_protocol"] == nil)
    }

    @Test func registerAdvertisesPressureProtocolOnBothEncodingPaths() throws {
        let attested = register(
            attestation: RawJSON(rawBytes: Data(#"{"signature":"fixture"}"#.utf8)),
            pressure: Self.fullSignal)
        let plain = register(pressure: Self.fullSignal)
        for message in [plain, attested] {
            let data = try ProviderProtocolCodec.encodeProviderMessage(message)
            let json = try object(data)
            #expect(json["pressure_protocol"] as? Int == 1)
            #expect((json["pressure"] as? [String: Any])?["state"] as? String == "shedding")
        }
        let decoded = try ProviderProtocolCodec.decodeProviderMessage(
            from: ProviderProtocolCodec.encodeProviderMessage(plain))
        guard case .register(let register) = decoded else {
            Issue.record("expected a register")
            return
        }
        #expect(register.pressureProtocol == 1)
        #expect(register.pressure == Self.fullSignal)
    }

    @Test func heartbeatCarriesPressureProtocolOnDecode() throws {
        let decoded = try ProviderProtocolCodec.decodeProviderMessage(
            from: ProviderProtocolCodec.encodeProviderMessage(heartbeat(pressure: Self.fullSignal)))
        guard case .heartbeat(let heartbeat) = decoded else {
            Issue.record("expected a heartbeat")
            return
        }
        #expect(heartbeat.pressureProtocol == 1)
        #expect(heartbeat.pressure == Self.fullSignal)
    }

    @Test func oldFramesDecodeAndNewFramesStayReadableByOldCoordinators() throws {
        // 0.10.26/0.10.27 frames carry no pressure fields.
        let old = Data("""
            {"type":"heartbeat","status":"idle","stats":{"requests_served":0,"tokens_generated":0},\
            "system_metrics":{"memory_pressure":0,"cpu_usage":0,"thermal_state":"nominal"}}
            """.utf8)
        guard case .heartbeat(let oldHeartbeat) = try ProviderProtocolCodec.decodeProviderMessage(from: old) else {
            Issue.record("expected a heartbeat")
            return
        }
        #expect(oldHeartbeat.pressure == nil && oldHeartbeat.pressureProtocol == nil)
        let reencoded = try object(try ProviderProtocolCodec.encodeProviderMessage(.heartbeat(oldHeartbeat)))
        #expect(reencoded["pressure"] == nil && reencoded["pressure_protocol"] == nil)

        // An old coordinator's decoder reads only the fields it knows; the
        // new keys are ignored.
        struct OldHeartbeat: Decodable { let status: String }
        let newHeartbeat = try ProviderProtocolCodec.encodeProviderMessage(heartbeat(pressure: Self.fullSignal))
        let oldView = try JSONDecoder().decode(OldHeartbeat.self, from: newHeartbeat)
        #expect(oldView.status == "draining")
    }

    @Test func unknownFieldsAndFutureEnumValuesFoldWithoutFailingTheFrame() throws {
        let future = Data("""
            {"type":"heartbeat","status":"draining","stats":{"requests_served":0,"tokens_generated":0},\
            "system_metrics":{"memory_pressure":0,"cpu_usage":0,"thermal_state":"nominal"},\
            "pressure":{"state":"apocalyptic","thermal":"melting","memory_pressure":"panic",\
            "drain_reason":"maintenance","accepting_new_work":false,"admit_after_ms":1500,"future_field":true}}
            """.utf8)
        guard case .heartbeat(let heartbeat) = try ProviderProtocolCodec.decodeProviderMessage(from: future) else {
            Issue.record("expected a heartbeat")
            return
        }
        let pressure = try #require(heartbeat.pressure)
        #expect(pressure.state == .nominal)
        #expect(pressure.thermal == nil)
        #expect(pressure.memoryPressure == nil)
        #expect(pressure.drainReason == nil)
        #expect(pressure.acceptingNewWork == false)
        #expect(pressure.admitAfterMs == 1500)

        let malformed = Data("""
            {"type":"heartbeat","status":"idle","stats":{"requests_served":0,"tokens_generated":0},\
            "system_metrics":{"memory_pressure":0,"cpu_usage":0,"thermal_state":"nominal"},\
            "pressure":"not-an-object"}
            """.utf8)
        guard case .heartbeat(let plain) = try ProviderProtocolCodec.decodeProviderMessage(from: malformed) else {
            Issue.record("expected a heartbeat")
            return
        }
        #expect(plain.pressure == nil)
    }

    @Test func inferenceErrorCarriesOptionalRetryAfterAndShedReason() throws {
        let shed = ProviderMessage.inferenceError(ProviderMessage.InferenceError(
            requestId: "req-shed",
            failure: InferenceFailure(
                code: .capacity, statusCode: 503, errorReason: .draining,
                rejectionReason: .slotState, feasibleAfterMs: 250),
            retryAfterMs: 250,
            shedReason: .memory))
        let shedData = try ProviderProtocolCodec.encodeProviderMessage(shed)
        let shedObject = try object(shedData)
        #expect((shedObject["retry_after_ms"] as? NSNumber)?.int64Value == 250)
        #expect(shedObject["shed_reason"] as? String == "memory")
        guard case .inferenceError(let decoded) = try ProviderProtocolCodec.decodeProviderMessage(from: shedData) else {
            Issue.record("expected an inference error")
            return
        }
        #expect(decoded.retryAfterMs == 250)
        #expect(decoded.shedReason == .memory)

        let plain = ProviderMessage.inferenceError(ProviderMessage.InferenceError(
            requestId: "req-plain",
            failure: InferenceFailure(code: .modelUnavailable, statusCode: 503)))
        let plainObject = try object(try ProviderProtocolCodec.encodeProviderMessage(plain))
        #expect(plainObject["retry_after_ms"] == nil)
        #expect(plainObject["shed_reason"] == nil)
    }

    @Test func providerDrainKeepsLegacyShapeAndCarriesOptionalNoticeFields() throws {
        let legacyData = try ProviderProtocolCodec.encodeProviderMessage(.drainBarrier("req-legacy"))
        let legacyObject = try object(legacyData)
        #expect(legacyObject["type"] as? String == "provider_drain")
        #expect(legacyObject["request_id"] as? String == "req-legacy")
        #expect(legacyObject["drain_reason"] == nil)
        #expect(legacyObject["drain_deadline_ms"] == nil)
        #expect(try ProviderProtocolCodec.decodeProviderMessage(from: legacyData) == .drainBarrier("req-legacy"))

        let notice = ProviderDrainNotice(
            requestId: "req-notice", drainReason: .update, drainDeadlineMs: 1_800_000_000_999)
        let noticeData = try ProviderProtocolCodec.encodeProviderMessage(.drainBarrierNotice(notice))
        let noticeObject = try object(noticeData)
        #expect(noticeObject["type"] as? String == "provider_drain")
        #expect(noticeObject["request_id"] as? String == "req-notice")
        #expect(noticeObject["drain_reason"] as? String == "update")
        #expect((noticeObject["drain_deadline_ms"] as? NSNumber)?.int64Value == 1_800_000_000_999)
        #expect(try ProviderProtocolCodec.decodeProviderMessage(from: noticeData) == .drainBarrierNotice(notice))

        // A future reason without a deadline decodes as the legacy barrier.
        let future = Data(#"{"type":"provider_drain","request_id":"req-future","drain_reason":"future"}"#.utf8)
        #expect(try ProviderProtocolCodec.decodeProviderMessage(from: future) == .drainBarrier("req-future"))
    }
}
