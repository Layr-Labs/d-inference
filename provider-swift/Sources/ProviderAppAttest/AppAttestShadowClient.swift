import Foundation

/// Serializes Apple/keychain work without occupying the serving actor. Reentrant
/// calls get a bounded busy result rather than spawning additional Apple calls;
/// one that arrives while an attestation is with Apple first waits for its answer.
public actor AppAttestShadowClient {
    /// How long the next exchange or a planned stop waits for an attestation
    /// already with Apple: its 25 s callback deadline plus time to persist it.
    public static let outstandingAttestationWaitSeconds: Double = 30

    private let service: any AppAttestService
    private let storage: any ShadowKeyStorage
    private let scope: String
    private let runtimeContext: @Sendable () -> AppAttestRuntimeContext
    private let now: @Sendable () -> Date
    private let processDiagnostics: @Sendable () async -> AppAttestProcessDiagnostics
    /// Waits between retries of an unavailable Apple service; takes seconds.
    private let retrySleep: @Sendable (Double) async throws -> Void
    private var busy = false
    /// The exchange holding `busy` has handed Apple a one-time attestation.
    /// Cleared with `busy` when that exchange ends, after it records Apple's
    /// answer, even if it was cancelled.
    private var attestationOutstanding = false
    private var session: String?
    private var record: ShadowKeyRecord?
    private var preparedEnvironment: String?
    private var preparedScope: String?
    private var preparedAccountScope: String?
    private var localStatus: AppAttestLocalStatus?
    /// The generation budget does not change during proofs. Keep the prepare
    /// observation so proof diagnostics need no additional Keychain reads.
    private var localKeyContext: (scope: String, budget: ShadowKeyRecord?)?
    private var lastAppleFailure: AppAttestLastAppleFailure?

    /// `processDiagnostics` supplies the process-level `ready` context owned
    /// by ProviderCore (run marker, SIP probes, preflight, APNs history).
    /// `retrySleep` nil keeps the real backoff; the retry schedule itself is fixed here.
    public init(scope: String, service: any AppAttestService = AppleAppAttestService(), storage: any ShadowKeyStorage = KeychainShadowKeyStorage(),
                runtimeContext: @escaping @Sendable () -> AppAttestRuntimeContext = { AppAttestRuntimeContext.current() },
                now: @escaping @Sendable () -> Date = Date.init,
                processDiagnostics: @escaping @Sendable () async -> AppAttestProcessDiagnostics = { AppAttestProcessDiagnostics() },
                retrySleep: (@Sendable (Double) async throws -> Void)? = nil) {
        self.scope = scope; self.service = service; self.storage = storage
        self.runtimeContext = runtimeContext; self.now = now; self.processDiagnostics = processDiagnostics
        self.retrySleep = retrySleep ?? { try await appAttestSleep(seconds: $0) }
    }

    /// Last local observation for the daemon state file; nil before any `prepare`.
    public func currentLocalStatus() -> AppAttestLocalStatus? { localStatus }

    /// When the outstanding uncancellable Apple call was admitted, or nil when
    /// idle. Readable while an exchange is in flight.
    public func appleOperationHeldSince() async -> Date? {
        await service.operationHeldSince()
    }

    /// Waits at most `seconds` for an attestation this process handed to Apple
    /// to be answered and persisted. False while one is still outstanding.
    public func waitForOutstandingAttestation(atMostSeconds seconds: Double) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while attestationOutstanding, ContinuousClock.now < deadline {
            do { try await appAttestSleep(seconds: 0.05) } catch { break }
        }
        return !attestationOutstanding
    }

    public func respond(to request: AppAttestShadowPayload, publicKey: String, status: AppAttestStatus? = nil) async -> AppAttestShadowPayload {
        guard request.action == "prepare" else {
            let response = await exchange(request, publicKey: publicKey, status: status)
            refreshLocalKeyStatus()
            recordAppleFailure(response)
            return response
        }
        let context = runtimeContext()
        var response: AppAttestShadowPayload
        if let stalled = AppleOperationStall.reportedSeconds(heldSince: await appleOperationHeldSince(), now: now()) {
            // Apple never answered an earlier call; only a new process frees
            // its admission, so every Apple call would answer busy anyway.
            response = AppAttestShadowPayload(action: "ready", session: request.session)
            response.protocolVersion = request.protocolVersion
            response.result = ShadowFailure.busy.rawValue
            response.operationStalledSeconds = stalled
        } else {
            response = await exchange(request, publicKey: publicKey, status: status)
        }
        response.launchSession = context.launchSession
        response.bootTime = context.bootTime
        let diagnostics = await processDiagnostics()
        response.attach(diagnostics)
        response.keyHistory = recordLocalStatus(request: request, response: response, context: context, diagnostics: diagnostics)
        return response
    }

    /// Returns the `key_history` it derived from the same Keychain reads.
    private func recordLocalStatus(request: AppAttestShadowPayload, response: AppAttestShadowPayload,
                                   context: AppAttestRuntimeContext, diagnostics: AppAttestProcessDiagnostics) -> AppAttestKeyHistory? {
        let current = now()
        var key: AppAttestKeyState?
        var history: AppAttestKeyHistory?
        localKeyContext = nil
        // An availability failure never reaches Keychain in the exchange; keep it that way.
        if response.availabilityReason == nil, let environment = request.environment,
           let keyScope = keyScope(for: request, environment: environment) {
            // A Keychain read error leaves both nil (doctor reports it); a
            // missing record is a valid "no key" state.
            do {
                let record: ShadowKeyRecord?
                if response.result == "ok", preparedScope == keyScope, session == request.session {
                    record = self.record
                } else {
                    record = try storage.load(scope: keyScope)
                }
                let budget = try storage.load(scope: KeyGenerationBudget.scope(scope, environment: environment))
                key = AppAttestKeyState(record: record, budget: budget, now: current)
                history = AppAttestKeyHistory.build(record: record, budget: budget, now: current, bootTime: context.bootTime)
                localKeyContext = (keyScope, budget)
            } catch {}
        }
        localStatus = AppAttestLocalStatus(
            observedAt: current.timeIntervalSince1970, launchSession: context.launchSession, bootTime: context.bootTime,
            availabilityReason: response.availabilityReason, operationStalledSeconds: response.operationStalledSeconds, key: key,
            process: diagnostics, keyHistory: history, lastAppleFailure: lastAppleFailure)
        return history
    }

    private func refreshLocalKeyStatus() {
        guard let record, let context = localKeyContext, context.scope == preparedScope,
              var status = localStatus else { return }
        let current = now()
        status.observedAt = current.timeIntervalSince1970
        status.key = AppAttestKeyState(record: record, budget: context.budget, now: current)
        status.keyHistory = AppAttestKeyHistory.build(
            record: record, budget: context.budget, now: current, bootTime: status.bootTime)
        status.keyHistoryObservedAt = current.timeIntervalSince1970
        localStatus = status
    }

    /// Keeps the last Apple failure of an attestation/assertion for doctor.
    private func recordAppleFailure(_ response: AppAttestShadowPayload) {
        guard let failure = AppAttestLastAppleFailure(response: response, observedAt: now().timeIntervalSince1970) else { return }
        lastAppleFailure = failure
        localStatus?.lastAppleFailure = failure
    }

    private func keyScope(for request: AppAttestShadowPayload, environment: String) -> String? {
        guard ["production", "development"].contains(environment) else { return nil }
        guard let account = request.accountScope, account.utf8.count == 64,
              account.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return scope + ":" + environment + ":account:" + account
    }

    /// Apple attests a key once, and a key whose answer is lost must be retired.
    /// So the call runs in its own task, outside this exchange's cancellation (a
    /// connection end, a planned stop): the exchange still waits for the answer,
    /// bounded by the service's callback deadline, and persists it as usual.
    private func attestToCompletion(_ keyID: String, hash: Data) async throws -> Data {
        attestationOutstanding = true
        let service = self.service
        return try await Task { try await service.attestKey(keyID, hash: hash) }.value
    }

    private func exchange(_ request: AppAttestShadowPayload, publicKey: String, status: AppAttestStatus?) async -> AppAttestShadowPayload {
        var response = AppAttestShadowPayload(action: ["prepare":"ready", "attest":"attestation", "assert":"assertion"][request.action] ?? "error", session: request.session)
        response.protocolVersion=request.protocolVersion
        response.keyID = request.keyID
        response.challenge = request.challenge
        // A connection end may have cancelled the previous exchange while Apple
        // was attesting. Wait for that answer instead of answering busy: this
        // exchange then finds the cached proof, or the key a failure retired.
        if attestationOutstanding {
            _ = await waitForOutstandingAttestation(atMostSeconds: Self.outstandingAttestationWaitSeconds)
        }
        guard !busy else { response.result = ShadowFailure.busy.rawValue; return response }
        busy = true
        defer { busy = false; attestationOutstanding = false }
        var calledAttestation = false
        var assertionFailures = 0
        do {
            // Retain the canonical session check for both transcript versions.
            guard AppAttestTranscript.isSupported(request.protocolVersion),
                  WorkerRequestValidation.canonical32(request.session),
                  let environment = request.environment, ["production", "development"].contains(environment),
                  WorkerRequestValidation.canonical32(publicKey) else { throw ShadowFailure.invalidRequest }
            try Task.checkCancellation()
            if request.action == "prepare" {
                try await service.checkAvailability(environment: environment)
                guard let keyScope = keyScope(for: request, environment: environment) else { throw ShadowFailure.invalidRequest }
                var key = try storage.load(scope: keyScope)
                if var interrupted = key, interrupted.attestationStartedAt != nil, interrupted.pendingProof == nil {
                    interrupted.retireEnrollment()
                    try storage.save(interrupted, scope: keyScope)
                    key = interrupted
                }
                if var stale = key, let attempt = stale.retryEnrollment,
                   !attempt.canResume(keyID: stale.keyID, session: request.session, protocolVersion: request.protocolVersion, now: Date()) {
                    stale.retireEnrollment()
                    try storage.save(stale, scope: keyScope)
                    key = stale
                }
                if var expired=key, expired.pendingProof != nil, Date().timeIntervalSince(expired.pendingCreatedAt ?? expired.createdAt)>86400 {
                    expired.retireEnrollment()
                    try storage.save(expired,scope:keyScope); key=expired
                }
                if key == nil || key?.keyID.isEmpty == true {
                    key = try await ShadowKeyGeneration(
                        service: service, storage: storage,
                        budgetScope: KeyGenerationBudget.scope(scope, environment: environment), keyScope: keyScope,
                        bootTime: runtimeContext().bootTime, appVersion: status?.appVersion
                    ).generate(replacing: key)
                }
                record = key; session = request.session; preparedEnvironment = environment; preparedScope = keyScope; preparedAccountScope=request.accountScope
                response.keyID = key?.keyID
            } else {
                guard session == request.session, preparedEnvironment == environment, preparedAccountScope == request.accountScope,
                      var key = record, key.keyID == request.keyID,
                      // Only the canonical text of a 32-byte nonce, the one challenge shape the coordinator sends,
                      // reaches Apple: any other text is refused before it can use up the key.
                      let challenge = request.challenge, WorkerRequestValidation.canonical32(challenge)
                else { throw ShadowFailure.invalidRequest }
                guard let keyScope=preparedScope else { throw ShadowFailure.invalidRequest }
                var signedRequest=request
                guard let status else { throw ShadowFailure.invalidRequest }
                // Version 3 names no serving mode or coordinator peer: only a
                // serving process that authenticated its coordinator signs
                // it. Any other process signs version 4, which says what it is.
                guard request.protocolVersion == AppAttestTranscript.v4 || status.isAuthenticatedServing
                else { throw ShadowFailure.invalidRequest }
                signedRequest.status=status; response.status=status
                let hash = signedRequest.clientHash(publicKey: publicKey)
                if request.action == "attest" {
                    // A recorded enrollment signs the status it was made with, not
                    // this one: it is replayed only to a process it describes.
                    if key.pendingProof != nil || key.retryEnrollment != nil {
                        let recorded = key.pendingProof != nil ? key.pendingStatus : key.retryEnrollment?.status
                        guard status.mayReplayEnrollment(signedWith: recorded) else { throw ShadowFailure.invalidRequest }
                    }
                    if let proof=key.pendingProof, let enrollment=key.pendingEnrollment {
                        response.proof=proof; response.enrollmentSession=enrollment; response.status=key.pendingStatus
                        response.result="ok"; return response
                    }
                    guard !key.attested else {
                        key.keyID = ""; record = key
                        try storage.save(key, scope: keyScope)
                        throw ShadowFailure.keyUnregistered
                    }
                    // Retry only an unavailable Apple service, with the SAME key/hash.
                    // Persist the original transcript across coordinator retries,
                    // reconnects and upgrades, not just the immediate loop below.
                    let enrollment = key.retryEnrollment ?? ShadowEnrollmentAttempt(
                        keyID: key.keyID, clientHash: hash, session: request.session,
                        protocolVersion: request.protocolVersion, status: status, createdAt: Date())
                    key.retryEnrollment = enrollment
                    var proof: Data?
                    for attempt in 0..<3 {
                        do {
                            // A cancelled exchange hands Apple no new attestation.
                            try Task.checkCancellation()
                            key.attestationStartedAt = Date()
                            try storage.save(key, scope: keyScope)
                            record = key
                            calledAttestation = true
                            proof = try await attestToCompletion(key.keyID, hash: enrollment.clientHash)
                            break
                        } catch where appAttestFailure(error) == .appleUnavailable && attempt < 2 {
                            // Apple answered: this key is safe to retry. A
                            // cancellation/crash during backoff is not an
                            // interrupted one-time call and must not retire it.
                            calledAttestation = false
                            key.attestationStartedAt = nil
                            record = key
                            try storage.save(key, scope: keyScope)
                            try await retrySleep(attempt == 0 ? 2 : 8)
                        }
                    }
                    guard let proof else { throw ShadowFailure.appleError }
                    guard proof.count <= 32*1024 else { throw AppAttestAppleErrorSource.proofOversize }
                    key.attested = true
                    key.attestationStartedAt = nil
                    key.retryEnrollment = nil
                    key.pendingProof = proof.base64EncodedString()
                    key.pendingEnrollment = enrollment.session
                    key.pendingStatus = enrollment.status
                    key.pendingCreatedAt = enrollment.createdAt
                    response.enrollmentSession = enrollment.session
                    response.status = enrollment.status
                    key.recordAppleSuccess(at: now())
                    record = key
                    try storage.save(key, scope: keyScope)
                    response.proof = proof.base64EncodedString()
                } else if request.action == "assert" {
                    // The coordinator may have persisted an attestation whose local
                    // acknowledgement was lost. A real assertion establishes usability.
                    // A definite serverUnavailable response has no proof to send.
                    // Retry this exchange only, with its original key and signed
                    // challenge; the coordinator still verifies the counter.
                    var proof: Data?
                    // Each Apple callback has a 25s deadline. One retry stays
                    // well inside the coordinator's 90s exchange timeout.
                    for attempt in 0..<2 {
                        do { proof = try await service.generateAssertion(key.keyID, hash: hash); break }
                        catch {
                            if ShadowKeyRecord.isAppleCallFailure(error) { assertionFailures += 1 }
                            guard appAttestFailure(error) == .appleUnavailable && attempt == 0 else { throw error }
                            try await retrySleep(2)
                        }
                    }
                    guard let proof else { throw ShadowFailure.appleError }
                    guard proof.count <= 32*1024 else { throw AppAttestAppleErrorSource.proofOversize }
                    key.attested=true; key.pendingProof=nil; key.pendingEnrollment=nil; key.pendingStatus=nil; key.pendingCreatedAt=nil; key.attestationStartedAt=nil; key.retryEnrollment=nil
                    key.recordAppleSuccess(at: now())
                    record=key; try storage.save(key, scope:keyScope)
                    response.proof = proof.base64EncodedString()
                } else { throw ShadowFailure.invalidRequest }
            }
            try Task.checkCancellation()
            response.result = "ok"
        } catch {
            let failure = appAttestFailure(error)
            response.appleError = (error as? AppleAppAttestFailure)?.details
            response.availabilityReason = (error as? AppAttestAvailabilityFailure)?.reason
            response.appleErrorSource = error as? AppAttestAppleErrorSource
            if request.action != "prepare", failure == .appleError || failure == .appleInvalidKey,
               let chain = (error as? AppleAppAttestFailure)?.chain, !chain.isEmpty {
                response.nativeErrorChain = chain
            }
            let persistsKey = calledAttestation || (request.action == "assert" && failure == .appleInvalidKey)
            if !persistsKey, assertionFailures > 0, var key = record, let keyScope = preparedScope {
                // Diagnostic counter only: a failed write never changes the result.
                key.recordAssertionFailures(assertionFailures)
                record = key
                try? storage.save(key, scope: keyScope)
            }
            if persistsKey, var key = record, let keyScope = preparedScope {
                // A successfully cached proof remains recoverable after a local
                // write/cancellation failure. Never replace it with an error.
                if failure == .appleInvalidKey || (calledAttestation && key.pendingProof == nil && shouldRetireEnrollmentKey(after: failure)) {
                    key.retireEnrollment()
                } else if failure == .appleUnavailable || failure == .busy {
                    key.attestationStartedAt = nil
                }
                record = key
                do { try storage.save(key, scope: keyScope) }
                catch {
                    response.result = ShadowFailure.keychainError.rawValue
                    response.appleError = nil
                    response.availabilityReason = nil
                    response.appleErrorSource = nil
                    response.nativeErrorChain = nil
                    return response
                }
            }
            response.result = failure.rawValue
        }
        return response
    }
}
