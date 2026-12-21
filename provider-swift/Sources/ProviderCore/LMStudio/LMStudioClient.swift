import Foundation

struct LMStudioLoadedModel: Sendable, Equatable {
    let darkbloomID: String
    let instanceID: String
    let sizeBytes: UInt64
    let quantization: String
    let contextLength: Int64
    let maxConcurrency: UInt32
    let isVision: Bool

    var modelInfo: ModelInfo {
        ModelInfo(
            id: darkbloomID,
            modelType: "chat",
            quantization: quantization,
            sizeBytes: sizeBytes,
            estimatedMemoryGb: Double(sizeBytes) / 1_073_741_824,
            isVision: isVision
        )
    }
}

enum LMStudioClientError: Error {
    case invalidResponse
    case httpStatus(Int)
    case invalidRequest

    var statusCode: UInt16 {
        switch self {
        case .httpStatus(let status) where (400..<500).contains(status):
            return UInt16(status)
        default:
            return 502
        }
    }
}

private final class LMStudioLoopbackOnly: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public struct LMStudioClient: Sendable {
    /// Called only for explicit local discovery. Never advertise through coordinator registration.
    public static func discoverLocalModels() async throws -> [ModelInfo] {
        guard ProcessInfo.processInfo.environment["DARKBLOOM_LM_STUDIO_DISCOVERY"] != "0" else { return [] }
        let session = URLSession(configuration: .ephemeral, delegate: LMStudioLoopbackOnly(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await LMStudioClient(session: session).loadedModels().map(\.modelInfo)
    }

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 256 && id.utf8.allSatisfy { (33...126).contains($0) }
            && id.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static let defaultBaseURL = URL(string: "http://127.0.0.1:1234")!

    let baseURL: URL
    let session: URLSession

    init(baseURL: URL = defaultBaseURL, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.session = session
    }

    func loadedModels() async throws -> [LMStudioLoadedModel] {
        guard baseURL == Self.defaultBaseURL else { throw LMStudioClientError.invalidRequest }
        var request = URLRequest(url: baseURL.appending(path: "api/v1/models"))
        request.timeoutInterval = 1
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LMStudioClientError.invalidResponse
        }
        guard http.statusCode == 200 else {
            throw LMStudioClientError.httpStatus(http.statusCode)
        }

        let payload = try JSONDecoder().decode(ModelsResponse.self, from: data)
        let counts = Dictionary(grouping: payload.models, by: \.key)
        return payload.models.compactMap { model in
            guard model.type == "llm", Self.validID(model.key), counts[model.key]?.count == 1,
                let instance = model.loadedInstances.first, Self.validID(instance.id)
            else { return nil }
            return LMStudioLoadedModel(
                darkbloomID: "lmstudio/\(model.key)",
                instanceID: instance.id,
                sizeBytes: model.sizeBytes,
                quantization: model.quantization?.name ?? "",
                contextLength: instance.config?.contextLength ?? model.maxContextLength ?? 0,
                maxConcurrency: UInt32(clamping: max(1, instance.config?.parallel ?? 1)),
                isVision: model.capabilities?.vision ?? false
            )
        }.sorted { $0.darkbloomID < $1.darkbloomID }
    }

    func streamChatCompletion(
        body: Data,
        instanceID: String,
        onEvent: (String) async throws -> Void
    ) async throws {
        var request = URLRequest(url: baseURL.appending(path: "v1/chat/completions"))
        request.httpMethod = "POST"
        request.timeoutInterval = 60 * 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try Self.streamingRequestBody(body, instanceID: instanceID)

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw LMStudioClientError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LMStudioClientError.httpStatus(http.statusCode)
        }

        var eventBytes = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            eventBytes.append(byte)
            if eventBytes.count > 1_048_576 {
                throw LMStudioClientError.invalidResponse
            }
            let separatorLength: Int
            if eventBytes.suffix(2).elementsEqual([10, 10]) {
                separatorLength = 2
            } else if eventBytes.suffix(4).elementsEqual([13, 10, 13, 10]) {
                separatorLength = 4
            } else {
                continue
            }
            let payload = eventBytes.dropLast(separatorLength)
            if !payload.isEmpty {
                let event = String(decoding: payload, as: UTF8.self)
                    .replacingOccurrences(of: "\r\n", with: "\n")
                try await onEvent(event + "\n\n")
            }
            eventBytes.removeAll(keepingCapacity: true)
        }
        if !eventBytes.isEmpty {
            let event = String(decoding: eventBytes, as: UTF8.self)
                .replacingOccurrences(of: "\r\n", with: "\n")
            try await onEvent(event + "\n\n")
        }
    }

    static func streamingRequestBody(_ body: Data, instanceID: String) throws -> Data {
        guard var object = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw LMStudioClientError.invalidRequest
        }
        object["model"] = instanceID
        object["stream"] = true
        var streamOptions = object["stream_options"] as? [String: Any] ?? [:]
        streamOptions["include_usage"] = true
        object["stream_options"] = streamOptions
        return try JSONSerialization.data(withJSONObject: object)
    }
}

private extension LMStudioClient {
    struct ModelsResponse: Decodable {
        let models: [Model]
    }

    struct Model: Decodable {
        let type: String
        let key: String
        let sizeBytes: UInt64
        let maxContextLength: Int64?
        let quantization: Quantization?
        let loadedInstances: [LoadedInstance]
        let capabilities: Capabilities?

        enum CodingKeys: String, CodingKey {
            case type, key, quantization, capabilities
            case sizeBytes = "size_bytes"
            case maxContextLength = "max_context_length"
            case loadedInstances = "loaded_instances"
        }
    }

    struct Quantization: Decodable {
        let name: String
    }

    struct Capabilities: Decodable {
        let vision: Bool?
    }

    struct LoadedInstance: Decodable {
        let id: String
        let config: InstanceConfig?
    }

    struct InstanceConfig: Decodable {
        let contextLength: Int64?
        let parallel: Int?

        enum CodingKeys: String, CodingKey {
            case contextLength = "context_length"
            case parallel
        }
    }
}
