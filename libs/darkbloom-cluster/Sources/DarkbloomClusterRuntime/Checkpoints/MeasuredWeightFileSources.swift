import Foundation
import MLX
import MLXLMCommon

/// Serves the SDK's by-path weight reads of a verified artifact from one measured read of each file, so a loader
/// that opens files by path (the Qwen speculative head) uses exactly the bytes that matched the manifest.
enum MeasuredWeightFileSources {
    private struct Scope {
        let root: String
        let files: [String: ChunkVerifiedWeightFile]
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var scope: Scope?
    nonisolated(unsafe) private static var installed = false

    /// Measures each entry once and requires its manifest digest and size. While `body` runs, every SDK read of a
    /// file under `directory` comes from those measurements, checked chunk by chunk; any other file there fails.
    static func serving<T>(directory: URL, entries: [CheckpointManifest.Entry], _ body: () throws -> T) throws -> T {
        var files: [String: ChunkVerifiedWeightFile] = [:]
        for entry in entries {
            let url = directory.appendingPathComponent(entry.path)
            let (file, digest) = try ChunkVerifiedWeightFile.measuring(url: url)
            guard file.byteCount == entry.size_bytes,
                  digest.map({ String(format: "%02x", $0) }).joined() == entry.sha256 else {
                throw ProbeError("Weight file differs from the verified manifest: \(entry.path)")
            }
            files[url.standardizedFileURL.path] = file
        }
        try lock.withLock {
            guard scope == nil else { throw ProbeError("Measured weight files are already being served") }
            scope = Scope(root: directory.standardizedFileURL.path + "/", files: files)
            // The worker installs no other opener; outside a scope this one reads files as before.
            if !installed { WeightFileSources.setOpener(source(for:)); installed = true }
        }
        defer { lock.withLock { scope = nil } }
        return try body()
    }

    @Sendable private static func source(for url: URL) throws -> (any WeightFileSource)? {
        let path = url.standardizedFileURL.path
        return try lock.withLock {
            guard let scope, path.hasPrefix(scope.root) else { return nil }
            guard let file = scope.files[path] else {
                throw ProbeError("Weight file was not measured for this load: \(url.lastPathComponent)")
            }
            return file
        }
    }
}
