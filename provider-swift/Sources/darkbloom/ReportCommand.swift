import ArgumentParser
import Foundation
import ProviderCore

private struct ReportUploadResponse: Decodable {
    let reportID: Int64

    enum CodingKeys: String, CodingKey {
        case reportID = "report_id"
    }
}

private enum ReportLogAccess: Error { case denied }

private final class LockedText: @unchecked Sendable {
    private let lock = NSLock()
    private var text = ""
    func set(_ value: String) { lock.withLock { text = value } }
    var value: String { lock.withLock { text } }
}

/// Explicit, operator-initiated support report.
///
/// Automatic log upload is intentionally not part of this command's lifecycle.
/// The collector scopes `log show` to Darkbloom's provider subsystem and does
/// not request private fields, so macOS unified-log redaction is preserved.
/// App Attest evidence (the daemon's closed local snapshot, APNs push history
/// and closed-pattern device-wide matches, not attributable to Darkbloom)
/// is appended to the same upload.
struct Report: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Upload recent provider unified logs for troubleshooting.",
        discussion: """
        Collects recent macOS unified logs for the \(BuildEnvironment.current.serviceLogSubsystem)
        subsystem and uploads them to the coordinator only when you invoke this
        command. macOS privacy redactions are preserved. Use --dry-run to review
        the exact report locally before uploading it.

        Also appends a summary of each darkbloom crash report from the last 7
        days that is not a memory kill: exception type and signal, the provider's
        own thread label and code frames, an MLX error tag, the app version and
        the report's file name. Never a message body, path or request data.

        Also appends App Attest evidence: the provider's last local App Attest
        snapshot, APNs push receipt/reply history, and device-wide devicecheckd /
        App Attest log observations from the last 2 hours reduced to a closed
        set of failure patterns and numeric codes. These observations may come
        from other apps and are not attributable to Darkbloom. One residency
        line comes from the provider's own state file: the models it advertised,
        selected and held warm, its latest unloads and their causes, the model
        and time of its last model-load failure (not the message), and when the
        coordinator last sent work. macOS lets only
        administrator accounts read the system log: run this from an
        administrator account, or `sudo \(BuildEnvironment.current.cliName) report` if this account is
        allowed to use sudo.

        No other application or operating-system logs are included.
        """
    )

    @OptionGroup var configOptions: ConfigOptions

    @Option(name: .long, help: "Time window to collect (e.g. 1h, 6h, 24h).")
    var last: String = "24h"

    @Flag(name: .long, help: "Print the exact report instead of uploading it.")
    var dryRun = false

    static let subsystem = Logs.subsystem

    /// Pure argv builder kept separate from Process execution so scope and
    /// verbosity remain pinned by tests.
    static func logShowArguments(last: String) -> [String] {
        Array(
            Logs.showArgv(predicate: Logs.predicate, duration: last, debug: false)
                .dropFirst()
        )
    }

    static func decodeUploadReportID(_ data: Data) throws -> Int64 {
        try JSONDecoder().decode(ReportUploadResponse.self, from: data).reportID
    }

    mutating func run() async throws {
        try await run(
            collectLogs: Self.collectUnifiedLogs,
            collectEvidence: { DeviceCheckEvidence.collect() },
            loadPushHistory: { APNsPushHistoryStore().load() })
    }

    mutating func run(
        collectLogs: (String) throws -> Data,
        collectEvidence: () -> DeviceCheckEvidence.Outcome,
        loadPushHistory: () -> APNsPushHistory,
        collectCrashes: (URL) -> [FatalCrashReport.Summary] = { ReportCrashSummaries.collect(home: $0) }
    ) async throws {
        let invokingHome = ReportAppAttestEvidence.adoptInvokingUserFiles()
        await runUpdateBannerIfEnabled()

        let snapshot: RuntimeSnapshot
        if invokingHome != nil {
            // Under sudo: read the invoking user's config, not root's.
            Darkbloom.ensureLogging()
            snapshot = try loadRuntimeSnapshot(
                configPath: ReportAppAttestEvidence.configPath(explicit: configOptions.config, invokingHome: invokingHome))
        } else {
            snapshot = try loadRuntimeSnapshot(configOptions: configOptions)
        }

        print("Darkbloom Log Report")
        print("  Window:  \(last)")
        print("  Scope:   \(Self.subsystem) unified logs")
        print()

        print("Collecting unified logs...")
        var logData = Data()
        do {
            logData = try collectLogs(last)
            if logData.isEmpty {
                print("  No provider logs for the given time window (is the provider running? Try: \(BuildEnvironment.current.cliName) start).")
            }
        } catch ReportLogAccess.denied {
            // Standard accounts cannot open the log store at all. Keep going:
            // the App Attest snapshot below is still worth sending.
            print("  Provider logs: not included — macOS denied log access (Operation not permitted).")
            print("  Fix: \(DeviceCheckEvidence.accessDeniedFix)")
        } catch {
            printError("Failed to collect logs: \(error.localizedDescription)")
            throw ExitCode.failure
        }

        print("Collecting App Attest evidence...")
        let daemonState = DaemonStateFile.read()
        var diagnosticData = ReportAppAttestEvidence.snapshotLine(
            state: daemonState, pushHistory: loadPushHistory(), now: Date())
        diagnosticData.append(ReportResidencyEvidence.line(state: daemonState))
        print("  \(ReportResidencyEvidence.summary)")
        let evidence = collectEvidence()
        diagnosticData.append(DeviceCheckEvidence.reportLines(evidence))
        // This install's own crash reports (not memory kills) from the last
        // week, as closed-field summaries; under sudo, the invoking user's.
        let crashes = collectCrashes(invokingHome ?? FileManager.default.homeDirectoryForCurrentUser)
        diagnosticData.append(ReportCrashSummaries.lines(crashes))
        let originalBytes = logData.count
        logData = try ReportPayload.assemble(logs: logData, evidence: diagnosticData)
        if logData.count < originalBytes + diagnosticData.count {
            print("  Provider logs trimmed to the newest complete lines to reserve room for diagnostics.")
        }
        switch evidence {
        case .collected(let events):
            print("  devicecheckd: \(DeviceCheckEvidence.summary(events))")
        case .accessDenied:
            print("  devicecheckd: not included — macOS denied log access (Operation not permitted).")
            print("  Fix: \(DeviceCheckEvidence.accessDeniedFix)")
        case .failed(let reason):
            print("  devicecheckd: not included — \(reason).")
        }
        print("  Provider crash reports (last 7 days): \(min(crashes.count, ReportCrashSummaries.maxReports))")

        let sizeMB = Double(logData.count) / 1_048_576.0
        print("  Collected \(logData.count) bytes (\(String(format: "%.1f", sizeMB)) MB)")

        if dryRun {
            print()
            guard let text = String(data: logData, encoding: .utf8) else {
                printError("Log data is not valid UTF-8")
                throw ExitCode.failure
            }
            print(text)
            return
        }

        guard logData.count <= ReportPayload.maxBytes else {
            printError("Log data exceeds 10 MB limit (\(String(format: "%.1f", sizeMB)) MB).")
            printError("Try a shorter time window: --last 6h or --last 1h")
            throw ExitCode.failure
        }

        print("Uploading to coordinator...")
        do {
            let token = ReportAppAttestEvidence.authToken(invokingHome: invokingHome)
            let issuer = token.flatMap { ReportAppAttestEvidence.authTokenIssuer(for: $0, invokingHome: invokingHome) }
            let reportID = try await uploadReport(
                coordinatorURL: snapshot.config.coordinator.url, logData: logData, token: token, tokenIssuerURL: issuer)
            print()
            print("  Report uploaded successfully!")
            print("  Report ID: \(reportID)")
            print("  Share this report ID with the Darkbloom team for troubleshooting.")
        } catch {
            printError("Upload failed: \(error.localizedDescription)")
            throw ExitCode.failure
        }
    }

    private static func collectUnifiedLogs(last: String) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = Self.logShowArguments(last: last)

        let pipe = Pipe()
        let errors = Pipe()
        process.standardOutput = pipe
        process.standardError = errors

        let childExit = ProcessExitObserver()
        try childExit.run(process)
        // Drain stderr concurrently so a chatty failure cannot block stdout.
        let errorText = LockedText()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            errorText.set(String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            drained.signal()
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        childExit.wait()
        drained.wait()

        if DeviceCheckEvidence.isAccessDenied(status: process.terminationStatus, stderr: errorText.value) {
            throw ReportLogAccess.denied
        }
        guard process.terminationStatus == 0 else {
            throw NSError(
                domain: "darkbloom.report",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "log show exited with status \(process.terminationStatus)"]
            )
        }
        return data
    }

    static func buildUploadRequest(
        coordinatorURL: String, logData: Data, token: String?, tokenIssuerURL: String?,
        requireHTTPS: Bool = ServiceLaunchCheck.enforcedInThisBuild
    ) throws -> (request: URLRequest, origin: AuthTokenStore.Origin) {
        guard var components = URLComponents(string: coordinatorURL),
              let origin = AuthTokenStore.normalizedOrigin(of: coordinatorURL) else { throw URLError(.badURL) }
        if token != nil, requireHTTPS, origin.scheme != "https" {
            throw NSError(domain: "darkbloom.report", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "Authenticated report uploads require HTTPS in release builds"])
        }
        components.scheme = origin.scheme
        let providerPath = "/ws/provider"
        var basePath = components.percentEncodedPath
        while basePath.hasSuffix("/") { basePath.removeLast() }
        if basePath.hasSuffix(providerPath) { basePath.removeLast(providerPath.count) }
        while basePath.hasSuffix("/") { basePath.removeLast() }
        components.percentEncodedPath = basePath + "/v1/provider/log-report"
        components.query = nil
        components.fragment = nil
        guard let url = components.url else { throw URLError(.badURL) }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-ndjson", forHTTPHeaderField: "Content-Type")
        request.httpBody = logData
        request.timeoutInterval = 60

        if let token, tokenIssuerURL.flatMap(AuthTokenStore.normalizedOrigin(of:)) == origin {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return (request, origin)
    }

    private func uploadReport(coordinatorURL: String, logData: Data, token: String?, tokenIssuerURL: String?) async throws -> Int64 {
        let requireHTTPS = ServiceLaunchCheck.enforcedInThisBuild
        let (request, origin) = try Self.buildUploadRequest(
            coordinatorURL: coordinatorURL, logData: logData, token: token, tokenIssuerURL: tokenIssuerURL,
            requireHTTPS: requireHTTPS)
        let redirect = ReportRedirectDelegate(origin: origin, requireHTTPS: requireHTTPS)
        let (data, response) = try await CoordinatorURLSession.shared.data(for: request, delegate: redirect)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        guard httpResponse.statusCode == 201 else {
            let body = String(data: data, encoding: .utf8) ?? "(no body)"
            throw NSError(
                domain: "darkbloom.report",
                code: httpResponse.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpResponse.statusCode): \(body)"]
            )
        }
        return try Self.decodeUploadReportID(data)
    }

}

final class ReportRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let origin: AuthTokenStore.Origin
    let requireHTTPS: Bool

    init(origin: AuthTokenStore.Origin, requireHTTPS: Bool) {
        self.origin = origin
        self.requireHTTPS = requireHTTPS
    }

    static func allowsRedirect(from origin: AuthTokenStore.Origin, to url: URL, requireHTTPS: Bool) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || (!requireHTTPS && scheme == "http") else {
            return false
        }
        return AuthTokenStore.normalizedOrigin(of: url) == origin
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        let allowed = request.url.map { Self.allowsRedirect(from: origin, to: $0, requireHTTPS: requireHTTPS) } ?? false
        completionHandler(allowed ? request : nil)
    }
}
