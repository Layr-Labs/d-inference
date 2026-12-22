import Foundation

/// Wire codec for provider/coordinator protocol messages.
///
/// Most messages can use the Codable envelopes directly. Register messages with
/// attestation need a small custom path because JSONEncoder cannot emit an
/// already-encoded raw JSON fragment.
public enum ProviderProtocolCodec {
    public static func encodeProviderMessage(_ message: ProviderMessage) throws -> Data {
        if case .register(let register) = message, register.attestation != nil {
            return try encodeRegisterPreservingRawAttestation(register)
        }

        return try encoder.encode(message)
    }

    public static func encodeProviderMessageString(_ message: ProviderMessage) throws -> String {
        let data = try encodeProviderMessage(message)
        guard let string = String(data: data, encoding: .utf8) else {
            throw ProtocolCodecError.nonUTF8Output
        }
        return string
    }

    public static func decodeProviderMessage(from data: Data) throws -> ProviderMessage {
        if try containsAppAttestResumeType(data) {
            try AppAttestResumeWire.validateMessage(data, action: "response")
        }
        var message = try JSONDecoder().decode(ProviderMessage.self, from: data)

        if case .register(var register) = message,
           register.attestation != nil,
           let rawAttestation = JSONRawValueExtractor.rawValue(forKey: "attestation", in: data) {
            register.attestation = RawJSON(rawBytes: rawAttestation)
            message = .register(register)
        }

        return message
    }

    public static func decodeProviderMessage(from string: String) throws -> ProviderMessage {
        guard let data = string.data(using: .utf8) else {
            throw ProtocolCodecError.nonUTF8Input
        }
        return try decodeProviderMessage(from: data)
    }

    public static func encodeCoordinatorMessage(_ message: CoordinatorMessage) throws -> Data {
        try encoder.encode(message)
    }

    public static func encodeCoordinatorMessageString(_ message: CoordinatorMessage) throws -> String {
        let data = try encodeCoordinatorMessage(message)
        guard let string = String(data: data, encoding: .utf8) else {
            throw ProtocolCodecError.nonUTF8Output
        }
        return string
    }

    public static func decodeCoordinatorMessage(from data: Data) throws -> CoordinatorMessage {
        if try containsAppAttestResumeType(data) {
            try AppAttestResumeWire.validateMessage(data, action: "challenge")
        }
        return try JSONDecoder().decode(CoordinatorMessage.self, from: data)
    }

    public static func decodeCoordinatorMessage(from string: String) throws -> CoordinatorMessage {
        guard let data = string.data(using: .utf8) else {
            throw ProtocolCodecError.nonUTF8Input
        }
        return try decodeCoordinatorMessage(from: data)
    }

    /// Select the strict control-message gate without decoding/copying a large
    /// inference payload. Any matching top-level type wins, including duplicates;
    /// the strict validator or Codable still owns all syntax/schema validation.
    private static func containsAppAttestResumeType(_ data: Data) throws -> Bool {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            // JSON starts with ASCII or a BOM. Reject UTF-16/32 before Foundation
            // can transcode it and bypass this UTF-8 discriminator scan.
            guard !bytes.prefix(4).contains(0),
                  !bytes.starts(with: [0xFE, 0xFF]), !bytes.starts(with: [0xFF, 0xFE]) else {
                throw ProtocolCodecError.nonUTF8Input
            }
            var index = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
            func whitespace() {
                while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
            }
            func stringRange() -> Range<Int>? {
                guard index < bytes.count, bytes[index] == 34 else { return nil }
                let start = index
                index += 1
                while index < bytes.count {
                    let byte = bytes[index]
                    index += 1
                    if byte == 34 { return start..<index }
                    if byte == 92 { index += 1 }
                }
                return nil
            }
            func matches(_ range: Range<Int>?, _ expected: String) -> Bool {
                // Each ASCII character can occupy at most six bytes as \uXXXX.
                guard let range, range.count <= expected.utf8.count * 6 + 2 else { return false }
                return (try? JSONDecoder().decode(String.self, from: Data(bytes[range]))) == expected
            }

            whitespace()
            guard index < bytes.count, bytes[index] == 123 else { return false }
            index += 1
            while index < bytes.count {
                whitespace()
                guard let key = stringRange() else { return false }
                whitespace()
                guard index < bytes.count, bytes[index] == 58 else { return false }
                index += 1
                whitespace()
                if matches(key, "type"), matches(stringRange(), "app_attest_resume") { return true }

                // Skip arbitrary values with constant storage, even at hostile nesting depths.
                var depth = 0
                while index < bytes.count {
                    let byte = bytes[index]
                    if byte == 34 {
                        guard stringRange() != nil else { return false }
                        continue
                    }
                    if byte == 123 || byte == 91 { depth += 1 }
                    if byte == 125 || byte == 93 {
                        if depth == 0 { break }
                        depth -= 1
                    }
                    if byte == 44, depth == 0 { break }
                    index += 1
                }
                guard index < bytes.count, bytes[index] == 44 else { return false }
                index += 1
            }
            return false
        }
    }

    /// Shared encoder for every outbound message, cached to avoid a fresh
    /// JSONEncoder allocation per message on the per-token chunk hot path.
    ///
    /// Concurrency: JSONEncoder does have mutable configuration properties
    /// (`outputFormatting`, key/date strategies, ...), but this instance is
    /// configured once in the initializer below and never mutated afterward.
    /// JSONEncoder is Sendable, and `encode(_:)` allocates its own private
    /// encoding storage per call, so calling it concurrently on a shared,
    /// unmutated instance is safe.
    ///
    /// WARNING: mutating `outputFormatting` (or any other property) at
    /// runtime would be both a data race with concurrent encodes AND a
    /// silent wire-format change — the options below define the wire format.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static func encodeRegisterPreservingRawAttestation(
        _ register: ProviderMessage.Register
    ) throws -> Data {
        var fields: [(String, Data)] = []

        try fields.append(("type", encodeValue("register")))
        try fields.append(("hardware", encodeValue(register.hardware)))
        try fields.append(("models", encodeValue(register.models)))
        try appendIfPresent(register.modelAutopilot, key: "model_autopilot", to: &fields)
        try appendIfPresent(register.autopilotInventory, key: "autopilot_inventory", to: &fields)
        try fields.append(("backend", encodeValue(register.backend)))
        try appendIfPresent(register.version, key: "version", to: &fields)
        try appendIfPresent(register.publicKey, key: "public_key", to: &fields)
        if register.encryptedResponseChunks {
            try fields.append(("encrypted_response_chunks", encodeValue(true)))
        }
        if let attestation = register.attestation {
            try validateRawJSON(attestation.rawBytes)
            fields.append(("attestation", attestation.rawBytes))
        }
        try appendIfPresent(register.prefillTps, key: "prefill_tps", to: &fields)
        try appendIfPresent(register.decodeTps, key: "decode_tps", to: &fields)
        try appendIfPresent(register.authToken, key: "auth_token", to: &fields)
        if !register.templateHashes.isEmpty {
            try fields.append(("template_hashes", encodeValue(register.templateHashes)))
        }
        try appendIfPresent(register.privacyCapabilities, key: "privacy_capabilities", to: &fields)
        if !register.runtimeCapabilities.isEmpty {
            try fields.append((
                "runtime_capabilities",
                encodeValue(register.runtimeCapabilities.sorted())))
        }
        // IMPORTANT: this raw-attestation path bypasses the Codable encoder in
        // Messages.swift, so EVERY Register field must be mirrored here too or it
        // silently drops for every ATTESTED registration (the production-common
        // case). `attestedRegistrationCarriesEveryFieldAnUnattestedOneSends`
        // (ProtocolTests) fails for a field that is not.
        if register.executionRole != .solo {
            try fields.append(("execution_role", encodeValue(register.executionRole)))
            try appendIfPresent(register.memberRegistrationNonce, key: "member_registration_nonce", to: &fields)
            try appendIfPresent(register.clusterModels, key: "cluster_models", to: &fields)
            try appendIfPresent(register.clusterMembership, key: "cluster_membership", to: &fields)
        }
        if register.privateOnly {
            try fields.append(("private_only", encodeValue(true)))
        }
        try appendIfPresent(register.apnsDeviceToken, key: "apns_device_token", to: &fields)
        try appendIfPresent(register.apnsEnvironment, key: "apns_environment", to: &fields)
        try appendIfPresent(register.appAttestProtocol, key: "app_attest_protocol", to: &fields)
        try appendIfPresent(register.appAttestTranscript, key: "app_attest_transcript", to: &fields)
        try appendIfPresent(register.modelArtifactProtocol, key: "model_artifact_protocol", to: &fields)
        try appendIfPresent(register.appAttestResumeProtocol, key: "app_attest_resume_protocol", to: &fields)
        try appendIfPresent(register.appAttestResumeNonce, key: "app_attest_resume_nonce", to: &fields)
        if let version = register.prefixCacheProtocol, version != 0 {
            try fields.append(("prefix_cache_protocol", encodeValue(version)))
        }
        if let models = register.prefixCacheV2Models, !models.isEmpty {
            try fields.append(("prefix_cache_v2_models", encodeValue(models)))
        }
        if let models = register.prefixCacheMemoryModels, !models.isEmpty {
            try fields.append(("prefix_cache_memory_models", encodeValue(models)))
        }
        if let statuses = register.prefixCacheStatuses {
            try fields.append(("prefix_cache_statuses", encodeValue(statuses)))
        }
        if let outcomes = register.prefixCacheDonationOutcomes {
            try fields.append(("prefix_cache_donation_outcomes", encodeValue(outcomes)))
        }
        if let version = register.toolConstraintProtocol, version != 0 {
            try fields.append(("tool_constraint_protocol", encodeValue(version)))
        }
        if let models = register.toolConstraintModels, !models.isEmpty {
            try fields.append(("tool_constraint_models", encodeValue(models)))
        }
        if let version = register.gemmaPromptContract, version > 1 {
            try fields.append(("gemma_prompt_contract", encodeValue(version)))
        }
        try appendIfPresent(register.terminalFieldsSealed, key: "terminal_fields_sealed", to: &fields)
        try appendIfPresent(register.responsePadding, key: "response_padding", to: &fields)
        try appendIfPresent(register.sealedCacheScope, key: "sealed_cache_scope", to: &fields)
        try appendIfPresent(register.blindProtocol, key: "blind_protocol", to: &fields)
        try appendIfPresent(register.attestationSigningProtocol, key: "attestation_signing_protocol", to: &fields)
        try appendIfPresent(register.sepEphemeralKeyAgreement, key: "sep_ephemeral_key_agreement", to: &fields)
        try appendIfPresent(register.requestSigning, key: "request_signing", to: &fields)
        if let version = register.chunkFramingProtocol, version != 0 {
            try fields.append(("chunk_framing_protocol", encodeValue(version)))
        }
        if let version = register.wireProtocol, version != 0 {
            try fields.append(("wire_protocol", encodeValue(version)))
        }
        try appendIfPresent(register.wireSessionID, key: "wire_session_id", to: &fields)
        try appendIfPresent(register.wireSessionPublicKey, key: "wire_session_public_key", to: &fields)
        try appendIfPresent(register.requestResumeProtocol, key: RequestResume.registerProtocolKey, to: &fields)
        if let held = register.resumableRequests, !held.isEmpty {
            try fields.append((RequestResume.registerHeldKey, encodeValue(held)))
        }
        if let busy = register.busy {
            try fields.append(("busy_reason", encodeValue(busy.reason)))
            try fields.append(("busy_since_ms", encodeValue(busy.sinceMs)))
            try appendIfPresent(busy.addon, key: "busy_addon", to: &fields)
        }
        try appendIfPresent(register.pressureProtocol, key: "pressure_protocol", to: &fields)
        try appendIfPresent(register.pressure, key: "pressure", to: &fields)

        return makeObject(fields)
    }

    private static func appendIfPresent<T: Encodable>(
        _ value: T?,
        key: String,
        to fields: inout [(String, Data)]
    ) throws {
        guard let value else { return }
        try fields.append((key, encodeValue(value)))
    }

    private static func encodeValue<T: Encodable>(_ value: T) throws -> Data {
        try encoder.encode(value)
    }

    private static func validateRawJSON(_ data: Data) throws {
        _ = try JSONSerialization.jsonObject(with: data)
    }

    private static func makeObject(_ fields: [(String, Data)]) -> Data {
        var data = Data()
        data.appendUTF8("{")

        for (index, field) in fields.enumerated() {
            if index > 0 {
                data.appendUTF8(",")
            }
            data.appendUTF8("\"\(field.0)\":")
            data.append(field.1)
        }

        data.appendUTF8("}")
        return data
    }
}

public enum ProtocolCodecError: Error, Equatable {
    case nonUTF8Input
    case nonUTF8Output
}

private enum JSONRawValueExtractor {
    static func rawValue(forKey targetKey: String, in data: Data) -> Data? {
        var parser = Parser(bytes: [UInt8](data))
        return parser.rawTopLevelValue(forKey: targetKey).map { range in
            data.subdata(in: range)
        }
    }

    private struct Parser {
        private let bytes: [UInt8]
        private var index: Int = 0

        init(bytes: [UInt8]) {
            self.bytes = bytes
        }

        mutating func rawTopLevelValue(forKey targetKey: String) -> Range<Int>? {
            skipWhitespace()
            guard consume(UInt8(ascii: "{")) else { return nil }

            while index < bytes.count {
                skipWhitespace()
                if consume(UInt8(ascii: "}")) {
                    return nil
                }

                guard let key = parseString() else { return nil }
                skipWhitespace()
                guard consume(UInt8(ascii: ":")) else { return nil }
                skipWhitespace()

                let valueStart = index
                guard skipValue() else { return nil }
                let valueEnd = index

                if key == targetKey {
                    return valueStart..<valueEnd
                }

                skipWhitespace()
                if consume(UInt8(ascii: ",")) {
                    continue
                }
                if consume(UInt8(ascii: "}")) {
                    return nil
                }
            }

            return nil
        }

        private mutating func skipValue() -> Bool {
            skipWhitespace()
            guard index < bytes.count else { return false }

            switch bytes[index] {
            case UInt8(ascii: "{"):
                return skipObject()
            case UInt8(ascii: "["):
                return skipArray()
            case UInt8(ascii: "\""):
                return parseString() != nil
            default:
                return skipPrimitive()
            }
        }

        private mutating func skipObject() -> Bool {
            guard consume(UInt8(ascii: "{")) else { return false }

            while index < bytes.count {
                skipWhitespace()
                if consume(UInt8(ascii: "}")) {
                    return true
                }

                guard parseString() != nil else { return false }
                skipWhitespace()
                guard consume(UInt8(ascii: ":")) else { return false }
                skipWhitespace()
                guard skipValue() else { return false }
                skipWhitespace()

                if consume(UInt8(ascii: ",")) {
                    continue
                }
                if consume(UInt8(ascii: "}")) {
                    return true
                }
            }

            return false
        }

        private mutating func skipArray() -> Bool {
            guard consume(UInt8(ascii: "[")) else { return false }

            while index < bytes.count {
                skipWhitespace()
                if consume(UInt8(ascii: "]")) {
                    return true
                }

                guard skipValue() else { return false }
                skipWhitespace()

                if consume(UInt8(ascii: ",")) {
                    continue
                }
                if consume(UInt8(ascii: "]")) {
                    return true
                }
            }

            return false
        }

        private mutating func skipPrimitive() -> Bool {
            let start = index
            while index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: ","), UInt8(ascii: "}"), UInt8(ascii: "]"),
                     UInt8(ascii: " "), UInt8(ascii: "\n"), UInt8(ascii: "\r"), UInt8(ascii: "\t"):
                    return index > start
                default:
                    index += 1
                }
            }
            return index > start
        }

        private mutating func parseString() -> String? {
            guard consume(UInt8(ascii: "\"")) else { return nil }

            var scalarBytes: [UInt8] = []
            while index < bytes.count {
                let byte = bytes[index]
                index += 1

                if byte == UInt8(ascii: "\"") {
                    return String(data: Data(scalarBytes), encoding: .utf8)
                }

                if byte == UInt8(ascii: "\\") {
                    guard index < bytes.count else { return nil }
                    scalarBytes.append(byte)
                    scalarBytes.append(bytes[index])
                    index += 1
                    continue
                }

                scalarBytes.append(byte)
            }

            return nil
        }

        private mutating func skipWhitespace() {
            while index < bytes.count {
                switch bytes[index] {
                case UInt8(ascii: " "), UInt8(ascii: "\n"), UInt8(ascii: "\r"), UInt8(ascii: "\t"):
                    index += 1
                default:
                    return
                }
            }
        }

        private mutating func consume(_ byte: UInt8) -> Bool {
            guard index < bytes.count, bytes[index] == byte else {
                return false
            }
            index += 1
            return true
        }
    }
}

private extension Data {
    mutating func appendUTF8(_ string: String) {
        append(contentsOf: string.utf8)
    }
}
