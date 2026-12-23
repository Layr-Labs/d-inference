/// ModelCatalog -- coordinator-side catalog client and on-disk model
/// download / removal.
///
/// The coordinator owns the canonical catalog at `GET /v1/models/catalog`.
/// Providers fetch it to know which model IDs are servable; the same
/// endpoint is consumed by the console UI and the `darkbloom models`
/// CLI verb.
///
/// Downloads prefer a pinned Hugging Face artifact when configured, with R2
/// fallback (the coordinator never fronts model
/// weights). The model lives in the standard HuggingFace cache layout
/// at `{hf-cache}/models--{org}--{name}/snapshots/{hash}/`. The shared
/// `ModelScanner.cacheDirectory` resolver selects the explicitly saved location
/// or the unchanged home default for discovery and downloads alike.

import Foundation

// MARK: - Download progress tracking & rendering
//
// Progress state (`ManifestDownloadProgress`) and terminal rendering
// (`DownloadProgressRenderer`) live in `ModelDownloadProgress.swift` so this
// file stays focused on catalog + download orchestration.

// MARK: - Catalog model

public struct CatalogModel: Codable, Sendable, Equatable {
    public let id: String
    public let s3Name: String
    public let displayName: String
    public let modelType: String
    public let sizeGb: Double
    public let architecture: String?
    public let description: String?
    public let minRamGb: Int?
    public let active: Bool?
    public let weightHash: String?
    public let version: String?
    public let r2Prefix: String?
    public let huggingFaceArtifact: HuggingFaceArtifact?
    public let aggregateSHA256: String?
    public let totalSizeBytes: Int64?
    public let fileCount: Int?
    public let family: String?
    public let quantization: String?
    public let maxContextLength: Int?
    public let maxOutputLength: Int?
    public let capabilities: [String]?
    public let runtimeParameters: [String: JSONValue]?
    public let metadata: [String: JSONValue]?
    public let requiredProviderCapabilities: [ProviderRuntimeCapability]?

    enum CodingKeys: String, CodingKey {
        case id
        case s3Name = "s3_name"
        case displayName = "display_name"
        case modelType = "model_type"
        case sizeGb = "size_gb"
        case architecture
        case description
        case minRamGb = "min_ram_gb"
        case active
        case weightHash = "weight_hash"
        case version
        case r2Prefix = "r2_prefix"
        case huggingFaceArtifact = "hugging_face_artifact"
        case aggregateSHA256 = "aggregate_sha256"
        case totalSizeBytes = "total_size_bytes"
        case fileCount = "file_count"
        case family
        case quantization
        case maxContextLength = "max_context_length"
        case maxOutputLength = "max_output_length"
        case capabilities
        case runtimeParameters = "runtime_parameters"
        case metadata
        case requiredProviderCapabilities = "required_provider_capabilities"
    }

    public init(
        id: String,
        s3Name: String,
        displayName: String,
        modelType: String = "text",
        sizeGb: Double,
        architecture: String? = nil,
        description: String? = nil,
        minRamGb: Int? = nil,
        active: Bool? = nil,
        weightHash: String? = nil,
        version: String? = nil,
        r2Prefix: String? = nil,
        huggingFaceArtifact: HuggingFaceArtifact? = nil,
        aggregateSHA256: String? = nil,
        totalSizeBytes: Int64? = nil,
        fileCount: Int? = nil,
        family: String? = nil,
        quantization: String? = nil,
        maxContextLength: Int? = nil,
        maxOutputLength: Int? = nil,
        capabilities: [String]? = nil,
        runtimeParameters: [String: JSONValue]? = nil,
        metadata: [String: JSONValue]? = nil,
        requiredProviderCapabilities: [ProviderRuntimeCapability]? = nil
    ) {
        self.id = id
        self.s3Name = s3Name
        self.displayName = displayName
        self.modelType = modelType
        self.sizeGb = sizeGb
        self.architecture = architecture
        self.description = description
        self.minRamGb = minRamGb
        self.active = active
        self.weightHash = weightHash
        self.version = version
        self.r2Prefix = r2Prefix
        self.huggingFaceArtifact = huggingFaceArtifact
        self.aggregateSHA256 = aggregateSHA256
        self.totalSizeBytes = totalSizeBytes
        self.fileCount = fileCount
        self.family = family
        self.quantization = quantization
        self.maxContextLength = maxContextLength
        self.maxOutputLength = maxOutputLength
        self.capabilities = capabilities
        self.runtimeParameters = runtimeParameters
        self.metadata = metadata
        self.requiredProviderCapabilities = requiredProviderCapabilities
    }

    /// True when the catalog marks this entry for local-only serving
    /// (`metadata["local_only"] == true`): downloadable and runnable locally
    /// (`--local` / Desktop Studio), never offered for network serving or
    /// enrolled in Autopilot.
    public var isLocalOnly: Bool {
        metadata?["local_only"] == .bool(true)
    }
}

/// Persists the set of catalog model IDs marked `metadata["local_only"] == true`
/// so network start, switch, registration, and Autopilot enforcement fail closed
/// for any generic local-only catalog entry even when offline.
public enum LocalOnlyCatalogStore {
    public static let filename = "local-only-models.json"

    public static func localOnlyModelIDs(from catalog: [CatalogModel]) -> Set<String> {
        Set(catalog.filter(\.isLocalOnly).map(\.id))
    }

    public static func url(configDirectory: URL) -> URL {
        configDirectory.appendingPathComponent(filename)
    }

    public static func read(from configDirectory: URL) -> Set<String> {
        let file = url(configDirectory: configDirectory)
        guard let data = try? Data(contentsOf: file),
              let ids = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Set(ids)
    }

    public static func write(_ ids: Set<String>, to configDirectory: URL) {
        let file = url(configDirectory: configDirectory)
        try? FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(ids.sorted()) else { return }
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    public static func resolve(
        coordinatorURL: String,
        configDirectory: URL,
        urlSession: URLSession? = nil
    ) async -> Set<String> {
        let session: URLSession
        let ephemeral: Bool
        if let urlSession {
            session = urlSession
            ephemeral = false
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 3
            configuration.timeoutIntervalForResource = 3
            session = URLSession(configuration: configuration)
            ephemeral = true
        }
        defer {
            if ephemeral { session.finishTasksAndInvalidate() }
        }
        let client = ModelCatalogClient(coordinatorURL: coordinatorURL, urlSession: session)
        if let catalog = try? await client.fetchCatalog(typeFilter: "text") {
            let ids = localOnlyModelIDs(from: catalog)
            write(ids, to: configDirectory)
            return ids
        }
        return read(from: configDirectory)
    }
}

public struct CatalogAlias: Codable, Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let desiredBuild: String
    public let previousBuild: String?
    public let retiredBuilds: [String]?
    public let primaryBuild: String?

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case desiredBuild = "desired_build"
        case previousBuild = "previous_build"
        case retiredBuilds = "retired_builds"
        case primaryBuild = "primary_build"
    }
}

public struct CatalogSnapshot: Sendable, Equatable {
    public let models: [CatalogModel]
    public let aliases: [CatalogAlias]
}

internal struct CatalogResponse: Codable {
    let models: [CatalogModel]
    let aliases: [CatalogAlias]?
}

// MARK: - Errors

public enum ModelCatalogError: Error, CustomStringConvertible, LocalizedError, Sendable {
    case unreachable(String)
    case http(Int, String)
    case decodeFailed(String)
    case modelNotInCatalog(String)
    case downloadFailed(String)
    /// A background download or a file copy needs more free disk than there is.
    case insufficientDiskSpace(required: Int64, available: Int64)
    case ineligible(String)

    public var description: String {
        switch self {
        case .unreachable(let d):           "coordinator unreachable: \(d)"
        case .http(let code, let body):     "coordinator HTTP \(code): \(body)"
        case .decodeFailed(let d):          "could not decode catalog response: \(d)"
        case .modelNotInCatalog(let id):    "model '\(id)' is not in the coordinator catalog"
        case .downloadFailed(let d):        "download failed: \(d)"
        case .insufficientDiskSpace(let required, let available):
            "download failed: insufficient disk space: need \(required) bytes, available \(available) bytes"
        case .ineligible(let d):            d
        }
    }

    public var errorDescription: String? { description }
}

