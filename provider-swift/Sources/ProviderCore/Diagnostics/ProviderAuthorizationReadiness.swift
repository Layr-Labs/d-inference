import Foundation

/// Pure freshness checks for operator guidance. The coordinator independently
/// checks authorization before dispatching each private inference request.
public enum ProviderAuthorizationReadiness {
    public static let snapshotMaxAge: Double = 10

    /// Status and doctor: an unexpired App Attest lease is still the
    /// coordinator's grant when its latest renewal arrived more than
    /// `snapshotMaxAge` ago, so one delayed renewal does not show legacy trust.
    /// Other decisions keep the renewal window.
    public static func displayedStatus(
        _ authorization: ProviderAuthorizationStatus?,
        status: String?, writtenAt: Double, receivedAt: Double,
        startedAt: Double, now: Double, processMatches: Bool,
        coordinatorMatches: Bool
    ) -> ProviderAuthorizationStatus? {
        guard let live = liveDecision(authorization, status: status, writtenAt: writtenAt,
                                      receivedAt: receivedAt, startedAt: startedAt, now: now,
                                      processMatches: processMatches, coordinatorMatches: coordinatorMatches),
              now - receivedAt <= snapshotMaxAge || live.hasCurrentAppAttestAuthorization(now: now)
        else { return nil }
        return live
    }

    /// Paths whose last coordinator report may be shown after `snapshotMaxAge`.
    /// Neither is an App Attest lease, so showing one grants nothing.
    private static let lastReportedPaths: Set<String> = ["none", "legacy"]

    /// Display only, where `displayedStatus` returns nil: an older `none` or
    /// `legacy` report, which would otherwise vanish after `snapshotMaxAge`
    /// and let a denied Mac look healthy. Only the receipt's age is relaxed;
    /// the snapshot write must still be at most `snapshotMaxAge` old and every
    /// identity guard still applies. Never a serving decision.
    public static func lastReportedStatus(
        _ authorization: ProviderAuthorizationStatus?,
        status: String?, writtenAt: Double, receivedAt: Double,
        startedAt: Double, now: Double, processMatches: Bool,
        coordinatorMatches: Bool
    ) -> ProviderAuthorizationStatus? {
        guard displayedStatus(authorization, status: status, writtenAt: writtenAt, receivedAt: receivedAt,
                              startedAt: startedAt, now: now, processMatches: processMatches,
                              coordinatorMatches: coordinatorMatches) == nil,
              let live = liveDecision(authorization, status: status, writtenAt: writtenAt,
                                      receivedAt: receivedAt, startedAt: startedAt, now: now,
                                      processMatches: processMatches, coordinatorMatches: coordinatorMatches),
              lastReportedPaths.contains(live.path)
        else { return nil }
        return live
    }

    /// The latest decision this live process received from the expected
    /// coordinator, written by a daemon that is still updating its snapshot.
    private static func liveDecision(
        _ authorization: ProviderAuthorizationStatus?,
        status: String?, writtenAt: Double, receivedAt: Double,
        startedAt: Double, now: Double, processMatches: Bool,
        coordinatorMatches: Bool
    ) -> ProviderAuthorizationStatus? {
        guard processMatches, coordinatorMatches, now.isFinite,
              writtenAt.isFinite, receivedAt.isFinite, startedAt.isFinite,
              writtenAt <= now + 2, now - writtenAt <= snapshotMaxAge,
              receivedAt >= startedAt, receivedAt <= now + 2,
              status == "online", let authorization,
              authorization.protocolVersion == 1
        else { return nil }
        return authorization
    }

    /// Operator wording for the coordinator's decision. App Attest is the only
    /// way to serve; the legacy path is retired.
    public static func summary(
        _ authorization: ProviderAuthorizationStatus?, now: Double,
        macOSMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    ) -> String {
        guard let authorization else {
            return "App Attest authorization is unconfirmed."
        }
        if authorization.hasCurrentAppAttestAuthorization(now: now) {
            return "App Attest authorizes this connection."
        }
        let appAttestOS = ProviderOnboardingPolicy.usesAppAttest(macOSMajorVersion: macOSMajorVersion)
        if authorization.path == "legacy" {
            return "Serving through legacy verification, which Darkbloom has retired. " + (appAttestOS
                ? "Serving continues only with App Attest authorization; check `\(BuildEnvironment.current.cliName) doctor`."
                : ProviderOnboardingPolicy.appAttestRequirement + " " + ProviderOnboardingPolicy.upgradeGuidance)
        }
        if authorization.path == "none", let reason = legacyDenialDescription(authorization.reason) {
            return "Legacy serving is retired; " + reason + " App Attest has not authorized this connection."
        }
        if authorization.appAttestAvailable {
            return "The coordinator supports App Attest, but this connection is not currently qualified. " + authorization.reason
        }
        if appAttestOS {
            return "This coordinator has not enabled App Attest serving. New macOS 27+ setup remains pending; "
                + "check `\(BuildEnvironment.current.cliName) doctor` and contact support."
        }
        return "This coordinator has not enabled App Attest serving. " + ProviderOnboardingPolicy.appAttestRequirement
    }

    /// Wording for a `lastReportedStatus` result: the report's age, that it is
    /// not a current grant, then what it said. A path outside
    /// `lastReportedPaths` reads as unconfirmed.
    public static func lastReportedSummary(
        _ authorization: ProviderAuthorizationStatus, receivedAt: Double, now: Double,
        macOSMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
    ) -> String {
        let reported = lastReportedPaths.contains(authorization.path) ? authorization : nil
        return "received \(ageDescription(now - receivedAt)); not a fresh dispatch grant. "
            + summary(reported, now: now, macOSMajorVersion: macOSMajorVersion)
    }

    private static func legacyDenialDescription(_ reason: String) -> String? {
        switch reason {
        case "legacy_state_restore_pending": return "the coordinator has not completed state restoration."
        case "legacy_runtime_unverified", "legacy_runtime_manifest_unverified":
            return "the coordinator has not verified the signed runtime."
        case "legacy_private_transport_unavailable": return "the private inference transport is unavailable."
        case "legacy_sip_unverified": return "the current challenge has not verified System Integrity Protection."
        case "legacy_release_evidence_missing": return "current signed-release evidence is missing."
        case "legacy_code_identity_unverified": return "APNs code identity has not been verified for this connection."
        case "legacy_privacy_posture_unverified": return "the required private-inference posture is unverified."
        case "legacy_challenge_stale": return "there is no fresh coordinator challenge proof."
        case "legacy_connection_unavailable", "legacy_trust_below_minimum", "legacy_serving_gate_unavailable":
            return "a required coordinator serving gate is unavailable."
        default: return nil
        }
    }

    private static func ageDescription(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "at an unknown time" }
        let age = max(0, seconds)
        if age < 120 { return "\(Int(age))s ago" }
        if age < 7200 { return "\(Int(age / 60))m ago" }
        return "\(Int(min(age / 3600, 1_000_000)))h ago"
    }
}

extension DaemonState {
    /// For `status` and `doctor` output. Uses the kernel process identity,
    /// never a PID-only existence test; this snapshot is read-only local
    /// guidance and is not a serving credential.
    public func displayedProviderAuthorization(
        coordinatorURL expectedCoordinator: String,
        now: Double = Date().timeIntervalSince1970,
        readProcessIdentity: (Int32) -> ProcessIdentity? = ProcessIdentity.read
    ) -> ProviderAuthorizationStatus? {
        let matches = snapshotMatches(coordinatorURL: expectedCoordinator, readProcessIdentity: readProcessIdentity)
        return ProviderAuthorizationReadiness.displayedStatus(
            trust?.authorization, status: trust?.status,
            writtenAt: writtenAt, receivedAt: trust?.receivedAt ?? 0,
            startedAt: startedAt, now: now,
            processMatches: matches.process, coordinatorMatches: matches.coordinator)
    }

    /// For `status`, `doctor` and `verify` when `displayedProviderAuthorization`
    /// is nil: an older `none` or `legacy` report as dated history, never a
    /// grant (`ProviderAuthorizationReadiness.lastReportedStatus`).
    public func lastReportedProviderAuthorization(
        coordinatorURL expectedCoordinator: String,
        now: Double = Date().timeIntervalSince1970,
        readProcessIdentity: (Int32) -> ProcessIdentity? = ProcessIdentity.read
    ) -> ProviderAuthorizationStatus? {
        let matches = snapshotMatches(coordinatorURL: expectedCoordinator, readProcessIdentity: readProcessIdentity)
        return ProviderAuthorizationReadiness.lastReportedStatus(
            trust?.authorization, status: trust?.status,
            writtenAt: writtenAt, receivedAt: trust?.receivedAt ?? 0,
            startedAt: startedAt, now: now,
            processMatches: matches.process, coordinatorMatches: matches.coordinator)
    }

    /// Whether this snapshot was written by the still-running daemon process
    /// and describes a connection to the expected coordinator.
    private func snapshotMatches(
        coordinatorURL expectedCoordinator: String,
        readProcessIdentity: (Int32) -> ProcessIdentity?
    ) -> (process: Bool, coordinator: Bool) {
        let process = processIdentity.map {
            $0.pid == pid && readProcessIdentity(pid) == $0
        } ?? false
        let coordinator = coordinatorUrl.map {
            coordinatorHTTPBase($0) == coordinatorHTTPBase(expectedCoordinator)
        } ?? false
        return (process, coordinator)
    }
}
