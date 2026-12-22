import Foundation

/// Retains one original enrollment transcript after Apple's serverUnavailable.
/// This hash is used only for attestation, never for fresh serving assertions.
/// The coordinator validates its original transaction and requires a subsequent
/// assertion encrypted to this process's current endpoint before authorization.
public struct ShadowEnrollmentAttempt: Codable, Sendable {
    let keyID: String
    let clientHash: Data
    let session: String
    let protocolVersion: Int?
    let status: AppAttestStatus?
    let createdAt: Date

    func canResume(keyID: String, session: String, protocolVersion: Int?, now: Date) -> Bool {
        // Transcript versions 3 and 4 have a durable enrollment context for
        // cross-session replay, which the coordinator hashes in the version it
        // recorded; an attempt recorded under any other version is never resumed.
        guard self.keyID == keyID, clientHash.count == 32,
              WorkerRequestValidation.canonical32(self.session),
              WorkerRequestValidation.canonical32(session),
              createdAt.timeIntervalSince(now) <= 0, now.timeIntervalSince(createdAt) <= 86400,
              AppAttestTranscript.isSupported(self.protocolVersion), AppAttestTranscript.isSupported(protocolVersion) else { return false }
        return true
    }
}
