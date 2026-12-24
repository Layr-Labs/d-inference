import Foundation
import Logging
import MLX

/// What a release build writes in place of free-form log text, for each log
/// sink of the provider process besides `ProviderLogger`: swift-log, which
/// writes to stderr (`~/.darkbloom/provider.log` under launchd), and MLX's
/// `MLXLogger`, which writes public unified-log lines. Free-form text can carry
/// request-derived data (request IDs, token counts, error descriptions, names a
/// request supplied), and the Mac's owner can read both sinks. A release build
/// writes the logger's label and the call site in its place (`withheldLine`);
/// debug builds keep the text.
public enum ProviderLogRedaction {
    /// The fixed line logged in place of free-form text: the label and the
    /// call site only (`ProviderLogger.unifiedLogRecord` uses it too).
    public static func withheldLine(label: String, fileID: String, line: UInt) -> String {
        "\(label): detail withheld (\(fileID):\(line))"
    }

    /// swift-log labels whose lines keep their text in a release build. Each
    /// runs apart from any request: release checks, model discovery, weight
    /// hashing, downloads, drafter selection and startup load and warm-up. A
    /// label not listed is withheld, so a new logger starts withheld.
    public static let freeFormLabels: Set<String> = [
        "darkbloom.update",
        "darkbloom.ModelScanner",
        "darkbloom.ModelScanner.Discovery",
        "darkbloom.WeightHasher",
        "darkbloom.ManifestBuilder",
        "ai.darkbloom.ModelDownloader",
        "darkbloom.SpecDecStore",
        "darkbloom.SpecDecResolver",
        "darkbloom.GLM5NextLoad",
        "darkbloom.ShapeWarmup",
        "darkbloom.KernelWarmup",
    ]

    /// Has MLX's loggers write `withheldLine` in place of their text, as
    /// `MLXLogger`'s default unified-log handler would otherwise log it public.
    /// Call before the first MLX log line: an `MLXLogger` keeps the handler it
    /// first logged through.
    public static func installMLXLogHandler() {
        #if canImport(OSLog)
        MLXLogger.factory = { WithheldMLXLogHandler(label: $0, inner: OSLogHandler(label: $0)) }
        #else
        MLXLogger.factory = { WithheldMLXLogHandler(label: $0, inner: StderrHandler(label: $0)) }
        #endif
    }
}

/// swift-log's handler in a release build: a line from a label outside
/// `ProviderLogRedaction.freeFormLabels` reaches `inner` as the fixed
/// `withheldLine`, without metadata or an attached error. This handler keeps
/// the logger's own metadata, so `inner` never holds any to add.
public struct WithheldLogLineHandler: LogHandler {
    private var inner: any LogHandler
    private let label: String
    private let keepsText: Bool

    public var metadata: Logger.Metadata = [:]
    public var metadataProvider: Logger.MetadataProvider?

    public init(label: String, inner: any LogHandler) {
        self.inner = inner
        self.label = label
        keepsText = ProviderLogRedaction.freeFormLabels.contains(label)
    }

    public func log(event: LogEvent) {
        var event = event
        if keepsText {
            var merged = metadata
            if let provided = metadataProvider?.get() { merged.merge(provided) { _, new in new } }
            if let own = event.metadata { merged.merge(own) { _, new in new } }
            event.metadata = merged.isEmpty ? nil : merged
        } else {
            event.message = "\(ProviderLogRedaction.withheldLine(label: label, fileID: event.file, line: event.line))"
            event.metadata = nil
            event.error = nil
        }
        inner.log(event: event)
    }

    public subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    public var logLevel: Logger.Level {
        get { inner.logLevel }
        set { inner.logLevel = newValue }
    }
}

/// An `MLXLogger` handler that logs `withheldLine` for every line
/// (`ProviderLogRedaction.installMLXLogHandler`).
struct WithheldMLXLogHandler: MLXLogHandler {
    let label: String
    let inner: any MLXLogHandler

    func log(level: LogLevel, message: () -> String, metadata: () -> [String: String]?,
             file: StaticString, function: StaticString, line: UInt) {
        let text = ProviderLogRedaction.withheldLine(label: "mlx.\(label)", fileID: "\(file)", line: line)
        inner.log(level: level, message: { text }, metadata: { nil }, file: file, function: function, line: line)
    }
}
