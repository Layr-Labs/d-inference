import Foundation
import Testing
@testable import ProviderCore

private final class ProviderLogRecorder: @unchecked Sendable {
    struct Entry: Equatable {
        let level: ProviderLogLevel
        let visibility: ProviderLogVisibility
        let message: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func append(level: ProviderLogLevel, visibility: ProviderLogVisibility, message: String) {
        lock.withLock {
            entries.append(Entry(level: level, visibility: visibility, message: message))
        }
    }

    func snapshot() -> [Entry] {
        lock.withLock { entries }
    }
}

@Test func providerLoggerKeepsStringsPrivateAndTypedMessagesPublic() {
    let recorder = ProviderLogRecorder()
    let logger = ProviderLogger(
        subsystem: "test",
        category: "privacy",
        sink: { level, visibility, message in
            recorder.append(level: level, visibility: visibility, message: message)
        }
    )

    let secret = "request=req-secret url=https://private.invalid model=user/model error=raw"
    logger.warning(secret)
    logger.info(.coordinatorConnected)

    #expect(recorder.snapshot() == [
        .init(level: .warning, visibility: .private, message: secret),
        .init(
            level: .info,
            visibility: .public,
            message: ProviderOperationalMessage.coordinatorConnected.rawValue
        ),
    ])
}

/// A release build hands unified logging a fixed line for each free-form message, never the message: an
/// administrator can turn on the recording of private log data.
@Test func releaseFormatterNeverEmitsTheFreeFormText() {
    let site = ProviderLogSite(fileID: "ProviderCore/Example.swift", line: 42)
    let secrets = [
        "request=req-secret url=https://private.invalid model=user/model error=raw",
        "[req-1234] prompt: tell me a secret",
        "loop: detail withheld (ProviderCore/Other.swift:7)",
        "",
    ]
    for secret in secrets {
        let release = ProviderLogger.unifiedLogRecord(secret, category: "loop", site: site, release: true)
        #expect(release.visibility == .public)
        #expect(release.text == "loop: detail withheld (ProviderCore/Example.swift:42)")
        #expect(secret.isEmpty || !release.text.contains(secret))
        #expect(!release.text.contains("secret"))

        let debug = ProviderLogger.unifiedLogRecord(secret, category: "loop", site: site, release: false)
        #expect(debug.visibility == .private)
        #expect(debug.text == secret)
    }
}

@Test func freeFormLinesRecordTheirCallSite() {
    let site = ProviderLogSite(fileID: #fileID, line: #line)
    #expect(site.fileID == "ProviderCoreTests/ProviderLoggerPrivacyTests.swift")
    #expect(site.line > 0)
}

@Test func inferenceFailurePublishesOnlyItsClosedCategory() {
    let recorder = ProviderLogRecorder()
    let logger = ProviderLogger(
        subsystem: "test",
        category: "privacy",
        sink: { level, visibility, message in
            recorder.append(level: level, visibility: visibility, message: message)
        }
    )

    InferenceFailureLogger(logger: logger).record(
        requestId: "private-request-id",
        failure: InferenceFailure(
            code: .generationFailure,
            statusCode: 500,
            errorReason: .jinjaTemplate
        )
    )

    let entries = recorder.snapshot()
    #expect(entries.first == .init(
        level: .error,
        visibility: .public,
        message: ProviderOperationalMessage.inferenceFailureGeneration.rawValue
    ))
    #expect(entries.dropFirst().allSatisfy { $0.visibility == .private })
    #expect(entries.first?.message.contains("private-request-id") == false)
    #expect(entries.first?.message.contains("jinja_template") == false)
}

@Test func refusalPublishesOnlyItsFixedReason() {
    let recorder = ProviderLogRecorder()
    let logger = ProviderLogger(
        subsystem: "test",
        category: "privacy",
        sink: { level, visibility, message in
            recorder.append(level: level, visibility: visibility, message: message)
        }
    )

    InferenceFailureLogger(logger: logger).record(
        requestId: "private-request-id",
        failure: InferenceFailure(code: .invalidRequest, statusCode: 400, refusal: .unsupportedReasoningControl)
    )

    #expect(recorder.snapshot() == [
        .init(
            level: .error,
            visibility: .public,
            message: ProviderOperationalMessage.refusalUnsupportedReasoningControl.rawValue
        ),
        .init(
            level: .error,
            visibility: .private,
            message: "[private-request-id] inference failure code=invalid_request status=400"
                + " refusal=unsupported_reasoning_control"
        ),
    ])
}

@Test func publicProviderLogVocabularyIsFixedBoundedText() {
    let messages = ProviderOperationalMessage.allCases.map(\.rawValue)

    #expect(Set(messages).count == messages.count)
    #expect(messages.allSatisfy { !$0.isEmpty && $0.utf8.count <= 96 })
    #expect(messages.allSatisfy { !$0.contains("\n") && !$0.contains("\r") })
}

@Test func publicProviderLogNamesThisBuildsCommand() {
    #expect(ProviderOperationalMessage.startupPreloadInsufficientMemory.text
        == "Startup preload skipped: low free memory. Run \(BuildEnvironment.current.cliName) status or doctor.")
    for message in ProviderOperationalMessage.allCases {
        #expect(!message.text.contains("{"))
    }
}

/// Each reason a resident model leaves memory is its own public notice line (kept on disk, carried by a support
/// report) that names the cause only: which model it was stays in the daemon's own state file.
@Test func residencyUnloadCausesArePublicNoticeLinesWithoutTheModel() {
    let recorder = ProviderLogRecorder()
    let logger = ProviderLogger(subsystem: "test", category: "loop", sink: { level, visibility, message in
        recorder.append(level: level, visibility: visibility, message: message)
    })
    for cause in ResidencyUnloadCause.allCases { logger.notice(cause.publicNotice) }
    let entries = recorder.snapshot()
    #expect(entries.count == ResidencyUnloadCause.allCases.count)
    #expect(entries.allSatisfy { $0.level == .notice && $0.visibility == .public })
    #expect(Set(entries.map(\.message)).count == entries.count, "each cause has its own line")
    #expect(entries.allSatisfy { $0.message.hasPrefix("Model unloaded: ") })
    #expect(Set(ResidencyUnloadCause.allCases.map(\.statusText)).count == ResidencyUnloadCause.allCases.count)
    #expect(Set(ResidencyUnloadCause.allCases.map(\.rawValue)).count == ResidencyUnloadCause.allCases.count)
}

/// A single Mac's update steps are public fixed lines at the level unified logging keeps on disk; the progress lines
/// beside them are private info lines, which unified logging keeps only in memory.
@Test func autoUpdateStepsArePublicNoticeLinesOfTheirOwn() {
    let recorder = ProviderLogRecorder()
    let logger = ProviderLogger(subsystem: "test", category: "loop", sink: { level, visibility, message in
        recorder.append(level: level, visibility: visibility, message: message)
    })
    for step in AutoUpdateController.Step.allCases { logger.notice(ProviderLoop.autoUpdateNotice(step)) }
    let entries = recorder.snapshot()
    #expect(entries.count == AutoUpdateController.Step.allCases.count)
    #expect(entries.allSatisfy { $0.level == .notice && $0.visibility == .public })
    #expect(Set(entries.map(\.message)).count == entries.count, "each step has its own line")
    #expect(entries.allSatisfy { $0.message.hasPrefix("Auto-update") })
    #expect(ProviderLoop.autoUpdateNotice(.restarting).text == "Auto-update: new release installed; restarting into it")
}

/// A GPT-OSS `auto` call that names a function the request did not declare writes one public fixed line, at the
/// request's first release: never the name, its arguments or the prompt. Not again for a second name in the same
/// answer, for a replay of the request's committed tokens on the same instance (the sampler's row rebuild), or for
/// the loop guard's continuation of the same request.
@Test func gptOSSUndeclaredNameReleaseWritesOnePublicLinePerRequest() throws {
    typealias A = GPTOSSAutoFixture
    let recorder = ProviderLogRecorder()
    let logger = ProviderLogger(subsystem: "test", category: "harmony-auto-tool-grammar", sink: { level, visibility, message in
        recorder.append(level: level, visibility: visibility, message: message)
    })
    let constraint = try A.constraint(logger: logger)
    let answer = A.callFirst("lookup_secret", #"{"q":"private"}"#) + "<|end|><|start|>assistant"
        + A.callFirst("other_secret", "{}")
    #expect(A.walk(answer, constraint) == GPTOSSAutoToolConstraint.releasedState)
    // The row rebuild replays the committed tokens from the initial state on the same instance.
    #expect(A.walk(answer, constraint) == GPTOSSAutoToolConstraint.releasedState)
    let continuation = try constraint.withMaxTokens(100)
    #expect(A.walk(A.callFirst("third_secret", "{}"), continuation) == GPTOSSAutoToolConstraint.releasedState)
    let message = ProviderOperationalMessage.gptOSSAutoToolUndeclaredName
    // A notice, the level unified logging keeps on disk, so the lines can be counted after the fact.
    let line = ProviderLogRecorder.Entry(level: .notice, visibility: .public, message: message.text)
    #expect(recorder.snapshot() == [line])
    for secret in ["secret", "lookup", "other", "third", "private", "{"] {
        #expect(!message.text.contains(secret), "\(secret)")
    }
    // Another request writes its own line.
    let next = try A.constraint(logger: logger)
    #expect(A.walk(A.callFirst("lookup_secret", "{}"), next) == GPTOSSAutoToolConstraint.releasedState)
    #expect(recorder.snapshot() == [line, line])
}
