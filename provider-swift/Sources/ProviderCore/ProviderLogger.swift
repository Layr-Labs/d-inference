import Foundation
#if canImport(os)
import os
#endif

/// Unified provider logger.
///
/// Free-form `String` messages are private in debug builds. A release build
/// never hands them to unified logging: an administrator can turn on the
/// recording of private log data, so it logs a fixed line naming only the
/// category and call site instead (`unifiedLogRecord`). The public overloads
/// accept only `ProviderOperationalMessage`, whose fixed cases are the complete
/// public vocabulary. This prevents request-derived text, URLs, model names,
/// identifiers, or error descriptions from becoming public unified-log data.
/// It is defense in depth for macOS unified logging, not a boundary against a
/// malicious host owner.
///
/// Internal access lets `ProviderLoop` companion files and the coordinator
/// client share the same privacy contract.
struct ProviderLogger: Sendable {
    typealias Sink = @Sendable (ProviderLogLevel, ProviderLogVisibility, String) -> Void

    #if canImport(os)
    private let osLogger: os.Logger
    #endif
    private let category: String
    private let sink: Sink?

    init(subsystem: String, category: String, sink: Sink? = nil) {
        self.category = category
        self.sink = sink
        #if canImport(os)
        self.osLogger = os.Logger(subsystem: subsystem, category: category)
        #endif
    }

    func info(_ message: ProviderOperationalMessage) {
        publicLog(.info, message)
    }

    /// At the level unified logging keeps on disk, so `darkbloom logs --last` still shows it hours later (an info
    /// line lives only in memory). For the rare lines a person reads after the fact.
    func notice(_ message: ProviderOperationalMessage) {
        publicLog(.notice, message)
    }

    func warning(_ message: ProviderOperationalMessage) {
        publicLog(.warning, message)
    }

    func error(_ message: ProviderOperationalMessage) {
        publicLog(.error, message)
    }

    func info(_ message: String, fileID: StaticString = #fileID, line: UInt = #line) {
        privateLog(.info, message, site: ProviderLogSite(fileID: fileID, line: line))
    }

    func warning(_ message: String, fileID: StaticString = #fileID, line: UInt = #line) {
        privateLog(.warning, message, site: ProviderLogSite(fileID: fileID, line: line))
    }

    func error(_ message: String, fileID: StaticString = #fileID, line: UInt = #line) {
        privateLog(.error, message, site: ProviderLogSite(fileID: fileID, line: line))
    }

    /// What unified logging receives for a free-form line. A release build
    /// logs a fixed public line in its place, naming only this logger's
    /// category and the call site: free-form text can carry request-derived
    /// data, and the Mac's administrator can turn on the recording of private
    /// log data. Debug builds keep the text, marked private.
    static func unifiedLogRecord(
        _ message: String, category: String, site: ProviderLogSite, release: Bool
    ) -> (text: String, visibility: ProviderLogVisibility) {
        guard release else { return (message, .private) }
        return (ProviderLogRedaction.withheldLine(label: category, fileID: site.fileID, line: site.line), .public)
    }

    private func publicLog(_ level: ProviderLogLevel, _ message: ProviderOperationalMessage) {
        if let sink {
            sink(level, .public, message.text)
            return
        }
        #if canImport(os)
        osLogPublic(level, message.text)
        #else
        print("[\(category)] \(level.label): \(message.text)")
        #endif
    }

    #if canImport(os)
    private func osLogPublic(_ level: ProviderLogLevel, _ text: String) {
        switch level {
        case .info:
            osLogger.info("\(text, privacy: .public)")
        case .notice:
            osLogger.notice("\(text, privacy: .public)")
        case .warning:
            osLogger.warning("\(text, privacy: .public)")
        case .error:
            osLogger.error("\(text, privacy: .public)")
        }
    }
    #endif

    private func privateLog(_ level: ProviderLogLevel, _ message: String, site: ProviderLogSite) {
        if let sink {
            sink(level, .private, message)
            return
        }
        #if canImport(os)
        let record = Self.unifiedLogRecord(
            message, category: category, site: site, release: ServiceLaunchCheck.enforcedInThisBuild)
        guard record.visibility == .private else {
            osLogPublic(level, record.text)
            return
        }
        switch level {
        case .info:
            osLogger.info("\(record.text, privacy: .private)")
        case .notice:
            osLogger.notice("\(record.text, privacy: .private)")
        case .warning:
            osLogger.warning("\(record.text, privacy: .private)")
        case .error:
            osLogger.error("\(record.text, privacy: .private)")
        }
        #else
        // Match unified-log redaction instead of exposing private text on
        // platforms without os.Logger.
        print("[\(category)] \(level.label): <private>")
        #endif
    }
}

enum ProviderLogLevel: Sendable, Equatable {
    case info
    case notice
    case warning
    case error

    fileprivate var label: String {
        switch self {
        case .info: "INFO"
        case .notice: "NOTICE"
        case .warning: "WARN"
        case .error: "ERROR"
        }
    }
}

enum ProviderLogVisibility: Sendable, Equatable {
    case `public`
    case `private`
}

/// Where a free-form line was logged (`#fileID`, `#line`): the fixed code a
/// release build logs in its place (`ProviderLogger.unifiedLogRecord`).
struct ProviderLogSite: Sendable, Equatable {
    let fileID: String
    let line: UInt

    init(fileID: StaticString, line: UInt) {
        self.fileID = "\(fileID)"
        self.line = line
    }
}

/// Fixed, bounded text that may be exposed by `darkbloom logs`.
///
/// Do not add associated values or `ExpressibleByStringLiteral` conformance:
/// public log text must remain a closed vocabulary.
enum ProviderOperationalMessage: String, CaseIterable, Sendable {
    case formatMissSyntax = "Committed Chat response_format miss: syntax"
    case formatMissFence = "Committed Chat response_format miss: fence"
    case formatMissType = "Committed Chat response_format miss: type"
    case formatMissRequired = "Committed Chat response_format miss: required"
    case formatMissLength = "Committed Chat response_format miss: length"
    case formatMissEnum = "Committed Chat response_format miss: enum"
    case formatMissOther = "Committed Chat response_format miss: other"

    /// The published text. `{cli}` names this build's command
    /// (`BuildEnvironment.cliName`); no other substitution exists.
    var text: String {
        rawValue.replacingOccurrences(of: "{cli}", with: BuildEnvironment.current.cliName)
    }

    // Startup and shutdown.
    case providerStarting = "Provider starting"
    case startupPreloadInsufficientMemory = "Startup preload skipped: low free memory. Run {cli} status or doctor."
    case coordinatorClientStarted = "Coordinator client started"
    case coordinatorEventStreamEnded = "Coordinator event stream ended; shutting down"

    // Coordinator connection lifecycle.
    case connectingToCoordinator = "Connecting to coordinator"
    case coordinatorConnectionClosed = "Coordinator connection closed; reconnecting"
    case coordinatorConnectionFailed = "Coordinator connection failed; reconnecting"
    case coordinatorClientShutdown = "Coordinator client shut down"
    case coordinatorRegistrationRefused = "Not connecting: this Mac's boot settings keep Darkbloom serving off. Run {cli} status."
    case coordinatorTransportReady = "Coordinator transport ready; sending registration"
    case coordinatorHostNotPinned = "Coordinator host is not this build's coordinator; the connection continues"
    case coordinatorCertificateNotPinned = "Coordinator certificate is not from an expected authority; the connection continues"
    case coordinatorHostRefused = "Coordinator host is not this build's coordinator; the connection is refused"
    case coordinatorCertificateRefused = "Coordinator certificate is not from a pinned authority; the connection is refused"
    case coordinatorRegistrationSent = "Coordinator registration sent"
    case coordinatorConnected = "Connected to coordinator"
    case coordinatorDisconnected = "Disconnected from coordinator"
    case coordinatorSendFailed = "Coordinator WebSocket send failed"
    case coordinatorChunkEncodeFailed = "Coordinator chunk encode failed"
    case coordinatorChunkSendFailed = "Coordinator chunk send failed"
    case coordinatorNotRoutingConnection = "Coordinator is not routing work to this connection. Run {cli} status for the reason."
    case coordinatorRoutingConnection = "Coordinator authorizes this connection for work"
    case coordinatorRefusalUnconfirmed = "Coordinator refusal of this connection is no longer current; routing is unconfirmed"
    case unauthorizedConnectionReregistering = "Coordinator has not authorized this connection for at least 15 min; re-registering it"

    // Attestation and integrity lifecycle.
    case attestationChallengeReceived = "Attestation challenge received"
    case attestationIdentityUnavailable = "Attestation identity unavailable"
    case attestationResponseSent = "Attestation challenge response sent"
    case attestationSigningFailed = "Attestation challenge signing failed"
    case attestationSigningProtocolRefused = "Attestation challenge asked for an unknown signing protocol; not answered"
    case codeAttestationSignerUnavailable = "Code-attestation signer unavailable"
    case codeAttestationResponseSent = "Code-attestation challenge response sent"
    case codeAttestationSigningFailed = "Code-attestation challenge signing failed"
    case runtimeIntegrityVerified = "Runtime integrity verified by coordinator"
    case runtimeIntegrityFailed = "Runtime integrity verification failed"

    // Closed inference-failure categories.
    case inferenceFailureInvalidRequest = "Inference failure: invalid request"
    case inferenceFailureInvalidMedia = "Inference failure: invalid media"
    case inferenceFailureMediaTooLarge = "Inference failure: media too large"
    case inferenceFailureUnsupportedMedia = "Inference failure: unsupported media"
    case inferenceFailureTemplateRender = "Inference failure: template render"
    case inferenceFailureModelUnavailable = "Inference failure: model unavailable"
    case inferenceFailureCapacity = "Inference failure: capacity"
    case inferenceFailureCancelled = "Inference failure: cancelled"
    case inferenceFailureEncryption = "Inference failure: encryption"
    case inferenceFailureGeneration = "Inference failure: generation"
    case inferenceFailureInternal = "Inference failure: internal"
    case inferenceFailureBlindRefused = "Inference failure: blind request refused"

    // Which check an Inkling 2 call frame failed (`Inkling2ToolFrameFailure`):
    // the check's name only, never the frame.
    case inklingToolFrameInvalidJSON = "Inference failure: Inkling tool frame (invalid JSON)"
    case inklingToolFrameWrongShape = "Inference failure: Inkling tool frame (wrong shape)"
    case inklingToolFrameNameMismatch = "Inference failure: Inkling tool frame (name mismatch)"
    case inklingToolFrameNestingTooDeep = "Inference failure: Inkling tool frame (nesting too deep)"
    case inklingToolFrameBodyTooLarge = "Inference failure: Inkling tool frame (body too large)"
    case inklingToolFrameUnterminated = "Inference failure: Inkling tool frame (unterminated)"

    // Why Inkling 2's `auto` tool grammar served a request unconstrained, for
    // the grammar's own gaps only (`InklingAutoToolGrammar.Decline`): the
    // reason only, never the request. A request's own options and this Mac's
    // thought budget decline without a line.
    case inklingAutoGrammarDeclinedEngine = "Inkling auto tool calls served unconstrained (no token constraints)"
    case inklingAutoGrammarDeclinedSchema = "Inkling auto tool calls served unconstrained (schema outside the subset)"
    case inklingAutoGrammarDeclinedPromptBoundary = "Inkling auto tool calls served unconstrained (prompt boundary)"
    case inklingAutoGrammarDeclinedVocabulary = "Inkling auto tool calls served unconstrained (vocabulary mismatch)"
    case inklingAutoGrammarDeclinedFraming = "Inkling auto tool calls served unconstrained (tools do not frame)"
    // A request whose functions outside the compiled subset are held to their
    // schemas without the assertions the subset cannot spell (`InklingAutoToolWiden`).
    case inklingAutoGrammarWidened = "Inkling auto tool calls held to a widened schema (assertions dropped)"
    // A request whose functions outside the compiled subset keep only their
    // declared names (`InklingAutoToolFreeArguments`).
    case inklingAutoGrammarFreeArguments = "Inkling auto tool calls held to declared names only (free arguments)"
    // A request whose functions' bounded integer ranges are held as choices
    // (`InklingAutoToolBounds`).
    case inklingAutoGrammarBounded = "Inkling auto tool calls held to integer ranges (bounds)"
    // The Inkling 2 repeat-call guard ended a response at a repeated call
    // (`InklingRepeatCallGuard`): one line per stop, nothing of the call.
    case inklingRepeatCallStopped = "Inkling 2 repeat-call guard: ended the response at an identical consecutive call"
    // An Inkling 2 same-tool rule ended a response at a call (`InklingSameToolGuard`):
    // one line per stop with its reason word, nothing of the call.
    case inklingSameToolUngroundedStopped = "Inkling 2 same-tool guard: ended the response at a call (ungrounded)"
    case inklingSameToolCapStopped = "Inkling 2 same-tool guard: ended the response at a call (cap)"

    // Closed reasons for client refusals before the inference task or while
    // the prompt is prepared (`InferenceRefusalReason`).
    case refusalMissingSenderKey = "Inference failure: invalid request (missing sender key)"
    case refusalUndecryptableRequest = "Inference failure: invalid request (undecryptable request)"
    case refusalReservedToolSchemaMetadata = "Inference failure: invalid request (reserved tool schema metadata)"
    case refusalSealedForBlindRequest = "Inference failure: invalid request (sealed for a blind request)"
    case refusalMalformedBody = "Inference failure: invalid request (malformed body)"
    case refusalInvalidMessages = "Inference failure: invalid request (invalid messages)"
    case refusalUnsupportedMessageRole = "Inference failure: invalid request (unsupported message role)"
    case refusalInvalidToolHistory = "Inference failure: invalid request (invalid tool history)"
    case refusalInvalidToolArguments = "Inference failure: invalid request (invalid tool arguments)"
    case refusalInvalidToolDeclaration = "Inference failure: invalid request (invalid tool declaration)"
    case refusalInvalidToolChoice = "Inference failure: invalid request (invalid tool choice)"
    case refusalUnsupportedResponseFormat = "Inference failure: invalid request (unsupported response format)"
    case refusalInvalidRequestField = "Inference failure: invalid request (invalid request field)"
    case refusalUnsupportedReasoningControl = "Inference failure: invalid request (unsupported reasoning control)"
    case refusalContradictoryReasoningControls = "Inference failure: invalid request (contradictory reasoning controls)"
    case refusalUnsupportedToolType = "Inference failure: invalid request (unsupported tool type)"
    case refusalInvalidToolSchema = "Inference failure: invalid request (invalid tool schema)"
    case refusalUnsupportedAudio = "Inference failure: invalid media (unsupported audio)"
    case refusalUnansweredToolCall = "Inference failure: invalid request (unanswered tool call)"
    case refusalUnmatchedToolResult = "Inference failure: invalid request (unmatched tool result)"
    case refusalNativeDelimiterInHistory = "Inference failure: invalid request (native delimiter in history)"
    case refusalNonTextContent = "Inference failure: invalid request (non-text content)"
    case refusalUnsupportedForcedToolChoice = "Inference failure: invalid request (unsupported forced tool choice)"
    case refusalRequestExceedsContext = "Inference failure: invalid request (request exceeds context)"
    case refusalUnsupportedOutputControl = "Inference failure: invalid request (unsupported output control)"
    case refusalMissingUserQuery = "Inference failure: invalid request (missing user query)"
    case refusalMediaRoleNotRendered = "Inference failure: invalid request (media role not rendered)"
    case refusalEmptyMessages = "Inference failure: invalid request (empty messages)"
    case refusalSamplingOutOfRange = "Inference failure: invalid request (sampling out of range)"
    case refusalInvalidResponseSchema = "Inference failure: invalid request (invalid response schema)"

    // Prompt cache (`ToolCallHistoryNullCache`).
    case promptCacheSkippedToolCallNull = "Prompt cache skipped: an earlier tool call has a null argument; served cold"
    case promptCacheSkippedToolUnionType = "Prompt cache skipped: a tool parameter renders a different type; served cold"
    case promptCacheSkippedToolRawSchema = "Prompt cache skipped: a GPT-OSS tool schema renders as written; served cold"
    case promptCacheSkippedUnsealedScope = "Prompt cache skipped: the cache scope was not sealed; served cold"

    // Why a resident model left memory (`ResidencyUnloadCause`): the cause only, never the model. Notice level,
    // so unified logging keeps them on disk and a support report carries them.
    case modelUnloadIdleTimeout = "Model unloaded: idle timeout (idle_timeout_mins). Run {cli} status."
    case modelUnloadSlotLimit = "Model unloaded: every model slot was in use for another load (max_model_slots)"
    case modelUnloadMemory = "Model unloaded: its memory was needed to load another model"
    case modelUnloadSelectedRecovery = "Model unloaded: an idle model made room for a selected model"
    case modelUnloadAutopilot = "Model unloaded: an Autopilot command"
    case modelUnloadSupersededBuild = "Model unloaded: an older Autopilot build was retired"

    // Memory accounting.
    case superVideoChargesHeldPastDrainWait =
        "Super video frame read outlasted its drain wait; its memory charge returns when the read ends"

    // Tool calls.
    /// A GPT-OSS `auto` call named a function the request did not declare, so
    /// the tool-call grammar released the rest of the answer
    /// (`GPTOSSAutoToolConstraint`) and the stream refuses the call
    /// (`undeclared_name`). Once per request; never the name.
    case gptOSSAutoToolUndeclaredName = "GPT-OSS auto tool call named an undeclared function (grammar released)"

    // A single Mac's background update (`AutoUpdateController.Step`, `ProviderLoop.autoUpdateNotice`).
    case autoUpdateAvailable = "Auto-update: a newer release is available; staging it while serving"
    case autoUpdateInstalledNotRunning = "Auto-update: a newer release is installed; draining requests before the restart"
    case autoUpdateStaged = "Auto-update: new release staged; draining requests before installing it"
    case autoUpdateRestarting = "Auto-update: new release installed; restarting into it"
    case autoUpdateDeferred = "Auto-update deferred: requests did not finish in time; nothing installed"
    case autoUpdateQuarantined = "Auto-update: the latest release is quarantined on this Mac; staying on this one"
    case autoUpdateCheckFailed = "Auto-update: release check failed; the next check tries again"
    case autoUpdateStageFailed = "Auto-update: download or staging failed; staying on this release"
    case autoUpdateInstallFailed = "Auto-update: installing the staged release failed; staying on this release"
    case autoUpdateRestartFailed = "Auto-update: restart into the new release failed; serving on this release"

    // Operator guidance.
    case glmWiredLimitNotice = "GLM-5.3-Flash hit the macOS GPU wired-memory limit. Run {cli} doctor for the fix."
    case prefixCacheUnavailable = "SSD prefix cache did not start for a loaded model; it serves uncached. Run {cli} status."
    /// The launch scan found a crash report, not a memory kill, of any `darkbloom`
    /// process since the last scan: the provider or a CLI command
    /// (`FatalCrashReport`).
    case previousRunCrashed = "A {cli} process crashed since the provider last started; {cli} report has its summary."
}
