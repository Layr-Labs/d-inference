import Foundation
import Logging
import MLX
import Testing
@testable import ProviderCore

/// What a release build's swift-log and MLX log lines carry (`ProviderLogRedaction`): the label and call site only,
/// for every label outside the free-form list.
@Suite struct ProviderLogRedactionTests {
    private final class Recorder: LogHandler, @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [LogEvent] = []
        var metadata: Logger.Metadata = [:]
        var metadataProvider: Logger.MetadataProvider?
        var logLevel: Logger.Level = .trace
        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }
        func log(event: LogEvent) { lock.withLock { recorded.append(event) } }
        var events: [LogEvent] { lock.withLock { recorded } }
    }

    private struct MLXRecorder: MLXLogHandler {
        let lines: LockedLines
        func log(level: LogLevel, message: () -> String, metadata: () -> [String: String]?,
                 file: StaticString, function: StaticString, line: UInt) {
            lines.append(message(), metadata())
        }
    }

    private final class LockedLines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [(String, [String: String]?)] = []
        func append(_ line: String, _ metadata: [String: String]?) { lock.withLock { stored.append((line, metadata)) } }
        var all: [(String, [String: String]?)] { lock.withLock { stored } }
    }

    private static let secret = "request chatcmpl-7f3a prompt_tokens=4096 \"tell me about…\""

    @Test func aRequestPathLabelLogsOnlyItsLabelAndCallSite() throws {
        let recorder = Recorder()
        var logger = Logger(label: "darkbloom.request.prep") { WithheldLogLineHandler(label: $0, inner: recorder) }
        logger[metadataKey: "session"] = "s-1"
        logger.info("\(Self.secret)", metadata: ["request_id": "chatcmpl-7f3a", "prompt_tokens": "4096"])
        let event = try #require(recorder.events.first)
        #expect(event.message.description.hasPrefix("darkbloom.request.prep: detail withheld ("))
        #expect(event.message.description.hasSuffix(":\(event.line))"))
        #expect(!event.message.description.contains("chatcmpl"))
        #expect(event.metadata == nil && event.error == nil)
        #expect(recorder.metadata.isEmpty, "the inner handler holds no metadata to add")
    }

    @Test func aFreeFormLabelKeepsItsTextAndMetadata() throws {
        #expect(ProviderLogRedaction.freeFormLabels.contains("darkbloom.update"))
        #expect(ProviderLogRedaction.freeFormLabels.contains("darkbloom.KernelWarmup"))
        #expect(!ProviderLogRedaction.freeFormLabels.contains("darkbloom.request.prep"))
        let recorder = Recorder()
        var logger = Logger(label: "darkbloom.update") { WithheldLogLineHandler(label: $0, inner: recorder) }
        logger[metadataKey: "try"] = "1"
        logger.info("release check: try 1 reached the host", metadata: ["http": "2"])
        let event = try #require(recorder.events.first)
        #expect(event.message.description == "release check: try 1 reached the host")
        #expect(event.metadata == ["try": "1", "http": "2"])
    }

    @Test func mlxLinesAreWithheldInFull() throws {
        let lines = LockedLines()
        let handler = WithheldMLXLogHandler(label: "MessageContent", inner: MLXRecorder(lines: lines))
        handler.log(level: .warning, message: { Self.secret }, metadata: { ["name": "photo"] },
                    file: "MLXLMCommon/Chat.swift", function: "f", line: 326)
        let (line, metadata) = try #require(lines.all.first)
        #expect(line == "mlx.MessageContent: detail withheld (MLXLMCommon/Chat.swift:326)")
        #expect(metadata == nil)
    }

    @Test func theUnifiedLogRecordUsesTheSameFixedLine() {
        let site = ProviderLogSite(fileID: "ProviderCore/X.swift", line: 9)
        let record = ProviderLogger.unifiedLogRecord(Self.secret, category: "loop", site: site, release: true)
        #expect(record.text == ProviderLogRedaction.withheldLine(label: "loop", fileID: "ProviderCore/X.swift", line: 9))
        #expect(record.visibility == .public)
    }

    @Test func theLoopGuardLineNamesNoRequestInARelease() {
        let loop = GenerationLoopDetector.Detection(period: 12, span: 96, generatedTokens: 4_321)
        let release = EngineV2Bridge.loopGuardLine(id: "chatcmpl-7f3a", model: "m", modelType: "qwen3",
                                                   detection: loop, endsThought: false, release: true)
        #expect(release == "loop guard stopped a row: m (qwen3) period 12 span 96")
        let debug = EngineV2Bridge.loopGuardLine(id: "chatcmpl-7f3a", model: "m", modelType: nil,
                                                 detection: loop, endsThought: true, release: false)
        #expect(debug == "loop guard stopped chatcmpl-7f3a: m (?) period 12 span 96 at 4321; "
            + "it asks to end the thought and continue the answer")
        let budget = GenerationLoopDetector.Detection(period: 0, span: 0, generatedTokens: 900, thoughtBudget: 800)
        let budgetLine = EngineV2Bridge.loopGuardLine(id: "chatcmpl-7f3a", model: "m", modelType: "inkling",
                                                      detection: budget, endsThought: true, release: true)
        #expect(!budgetLine.contains("chatcmpl") && !budgetLine.contains("900") && budgetLine.contains("budget 800"))
    }
}
