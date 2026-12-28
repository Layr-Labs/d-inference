// Copyright © 2026 Eigen Labs.

import Foundation
import Logging
import MLXLMCommon

/// Published weight files this build knows by the sum over their 1 MiB parts.
///
/// A file's SHA-256 runs on one core, which decides how long a model in one
/// big file takes to verify. The parts are hashed on many cores, and a file
/// with a known part sum has the bytes, and so the SHA-256, listed beside it.
/// The load goes on with that SHA-256 exactly as with one it calculated: the
/// coordinator must accept the model's digest, the catalog manifest must list
/// the file, and every chunk is checked again in the buffer it is loaded into.
/// Weights kept from the check (`HeldWeightTensors`) are not read a second
/// time: they are the checked bytes, and read-only until the load takes them.
///
/// Nothing notices a wrong pair in this table, so a line only comes from
/// `scripts/weight-file-parts.py`, which takes both sums from one read and
/// refuses a file that is not the published one, and is calculated again by
/// somebody else with their own program. Downloads never use it.
struct KnownWeightFiles: Sendable {
    /// One file, its sums in lowercase hex.
    struct Line: Equatable, Sendable {
        var sha256: String
        var byteCount: Int
        var chunkSize: Int
        var partSum: String
    }

    /// Off unless exactly `1`, the default on an M5 Ultra
    /// (`SDKFeatureDefaults.startupReadsOnce`).
    static let environmentKey = "DARKBLOOM_KNOWN_WEIGHT_FILES"

    static let shipped = KnownWeightFiles(shippedLines)

    static let shippedLines: [Line] = [
        // Inkling 2 Mini, model-00001-of-00001.safetensors
        .init(sha256: "65e60f51aa1284d4fb022584908c315270334d991828bb774af60584523539d1",
              byteCount: 19_526_019_168, chunkSize: 1_048_576,
              partSum: "6cf860a834cecfb40e14ae93715dded0f3a3f7b2bd9ee12dbb761f2383b9202d"),
    ]

    private static let logger = Logger(label: "darkbloom.KnownWeightFiles")
    private static let warned = OnceEach()

    /// The warnings given in this process, each once: a load that fails is
    /// tried again with the next request and would only repeat them.
    final class OnceEach: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: Set<String> = []
        func isFirst(_ line: String) -> Bool { lock.withLock { lines.insert(line).inserted } }
    }

    /// `url` tells two files of one name apart, and isn't logged.
    private static func warn(_ line: String, about url: URL) {
        if warned.isFirst("\(url.path)\n\(line)") { logger.warning("\(line)") }
    }

    /// Empty when any line is unusable: every file is then read as if this
    /// build knew none.
    let files: [KnownWeightFile]

    init(_ lines: [Line]) { files = Self.parse(lines) ?? [] }

    /// Nil unless every sum is a SHA-256 and no two lines name the same file
    /// or the same parts.
    static func parse(_ lines: [Line]) -> [KnownWeightFile]? {
        let files = lines.compactMap { line -> KnownWeightFile? in
            guard line.byteCount > 0, line.chunkSize > 0,
                let sha256 = bytes(line.sha256), let partSum = bytes(line.partSum)
            else { return nil }
            return KnownWeightFile(
                sha256: sha256, byteCount: line.byteCount, chunkSize: line.chunkSize, partSum: partSum)
        }
        guard files.count == lines.count, Set(files.map(\.sha256)).count == files.count,
            Set(files.map(\.partSum)).count == files.count
        else { return nil }
        return files
    }

    private static func bytes(_ hex: String) -> Data? {
        let digits = hex.utf8.compactMap { digit -> UInt8? in
            switch digit {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
            default: nil
            }
        }
        guard digits.count == 64, hex.utf8.count == 64 else { return nil }
        return Data(stride(from: 0, to: 64, by: 2).map { digits[$0] << 4 | digits[$0 + 1] })
    }

    /// Whether the file at `url` is as large as a known one.
    func hasSize(of url: URL) -> Bool {
        let size = (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        return files.contains { $0.byteCount == size }
    }

    /// The file at `url` once its parts prove it is a known one. Nil for any
    /// other file, and for one that could not be read: it is then read as if
    /// this build knew none. With `holds` the tensors it passes stay in the
    /// memory they were checked in, for the load to take (`HeldWeightTensors`).
    func verified(
        _ url: URL, cached: Bool, holds: ((String) -> Bool)? = nil
    ) -> (file: ChunkVerifiedWeightFile, sha256: Data, held: HeldWeightTensors?)? {
        guard !files.isEmpty else { return nil }
        let start = ContinuousClock.now
        let name = url.lastPathComponent
        do {
            let (check, held) = if let holds {
                try ChunkVerifiedWeightFile.checkingPartsAndHolding(url: url, known: files, holds: holds)
            } else {
                (try ChunkVerifiedWeightFile.checkingParts(url: url, known: files, cached: cached), nil)
            }
            switch check {
            case .unknown:
                return nil
            case .different:
                Self.warn("\(name) has the size of a known file and other parts; reading it in full", about: url)
                return nil
            case .matched(let file, let known):
                Self.logger.info("\(name) verified by its parts in \(start.duration(to: .now))")
                return (file, known.sha256, held)
            }
        } catch {
            Self.warn("\(name) could not be checked by its parts (\(error)); reading it in full", about: url)
            return nil
        }
    }
}
