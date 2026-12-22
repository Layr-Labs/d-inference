import CryptoKit
import Foundation
import Security
import Testing
@testable import ProviderCore

/// The coordinator pin, checked during the TLS handshake: the build's host,
/// and a chain that reaches a pinned authority key through signatures this
/// process verifies. A release build refuses a difference; a debug build logs
/// it and continues. All readings here are fixed certificates; nothing
/// connects.
@Suite struct CoordinatorServerPinTests {
    static let servedChain = [
        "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",
    ].map { Data(base64Encoded: $0)! }

    /// A root made for this test and a certificate for api.darkbloom.dev it
    /// issued: what a Mac that trusts an added root could be shown.
    static let localRoot = Data(base64Encoded: "MIIBVTCB/KADAgECAgkArsd/BeTt1VEwCgYIKoZIzj0EAwIwHTEbMBkGA1UEAwwSRXhhbXBsZSBMb2NhbCBSb290MCAXDTI2MTEyMDAxMjUzMloYDzIxMjYxMDI3MDEyNTMyWjAdMRswGQYDVQQDDBJFeGFtcGxlIExvY2FsIFJvb3QwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAASKz+XEuKOE28+X9l//Uwm2asjkcnZvg+OEBthYE6ov/YYlfuCcs1uPdzOljcAzJ2C9zHgv46k3jsPlgFkrFqOkoyMwITAPBgNVHRMBAf8EBTADAQH/MA4GA1UdDwEB/wQEAwIBBjAKBggqhkjOPQQDAgNIADBFAiA4Y6VQ1yZ/QNtBUQaCVgqwlFdXtrKl6raQ4z2WN+9zJwIhALiNthBr82Yxti5YNDL1OTzIZVhq6R03tfPe3/gLo/hF")!
    static let localLeaf = Data(base64Encoded: "MIIBgDCCASagAwIBAgIJAMIoBPrDxDbUMAoGCCqGSM49BAMCMB0xGzAZBgNVBAMMEkV4YW1wbGUgTG9jYWwgUm9vdDAeFw0yNjExMjAwMTI1NDlaFw0yNzA5MTYwMTI1NDlaMBwxGjAYBgNVBAMMEWFwaS5kYXJrYmxvb20uZGV2MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEabFKRX8FBNRAgxhIvio6zTKwaYsJVG4jRPwJqXjD6fzxsAQ9gLPIuFhVHeNo2AK33uNyBAAsPZKmcEwBJ0pJ8KNQME4wCQYDVR0TBAIwADAOBgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAwwCgYIKwYBBQUHAwEwHAYDVR0RBBUwE4IRYXBpLmRhcmtibG9vbS5kZXYwCgYIKoZIzj0EAwIDSAAwRQIhAIWI6aO8Zdz03eF57r+jxDLuQ+htoIFODzbr8bgeDOUxAiAfZBSW+ooelTsJBYw2xWJ4CexvD7UpsKnc3MG3Xd4tpw==")!

    /// The leaf that api.pentest.darkbloom.dev served on 2026-12-12 (Let's
    /// Encrypt YE2, valid 2026-12-06 to 2027-03-06). Its issuers are
    /// `servedChain`'s.
    static let pentestLeaf = Data(base64Encoded: "MIIDmjCCAx+gAwIBAgISBhVVz0M+cY68AZ+TDzs7tMA7MAoGCCqGSM49BAMDMDMxCzAJBgNVBAYTAlVTMRYwFAYDVQQKEw1MZXQncyBFbmNyeXB0MQwwCgYDVQQDEwNZRTIwHhcNMjYxMjA2MTgxNjQ0WhcNMjcwMzA2MTgxNjQzWjAkMSIwIAYDVQQDExlhcGkucGVudGVzdC5kYXJrYmxvb20uZGV2MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE5B6S+Txb+W+1lmST0QrLQ22dA+dg1YUSx9wSdDIqC/XoxI1wWPBuORiTlTxBXOGZnNpyS7bkU9GFiiGjoKeh+6OCAiAwggIcMA4GA1UdDwEB/wQEAwIHgDATBgNVHSUEDDAKBggrBgEFBQcDATAMBgNVHRMBAf8EAjAAMB0GA1UdDgQWBBT66X2glvh+hGa16CUF5fnm0wT0RzAfBgNVHSMEGDAWgBS5WfKOzyLwhtM3SP92FBi6gthVhzAzBggrBgEFBQcBAQQnMCUwIwYIKwYBBQUHMAKGF2h0dHA6Ly95ZTIuaS5sZW5jci5vcmcvMCQGA1UdEQQdMBuCGWFwaS5wZW50ZXN0LmRhcmtibG9vbS5kZXYwEwYDVR0gBAwwCjAIBgZngQwBAgEwLgYDVR0fBCcwJTAjoCGgH4YdaHR0cDovL3llMi5jLmxlbmNyLm9yZy82MC5jcmwwggEFBgorBgEEAdZ5AgQCBIH2BIHzAPEAdwBGojlnxg22RofGbz35mZR2k6amESCEV9VV5+PQodm2RgAAAaJMyCQbAAAEAwBIMEYCIQCMwPNDQG2cC/bJQknH/H+C40OoJMXULOgmhDwGvm/kZAIhAKorLnePWoEg2iTykpYX0q4Xok5PNw8Elots79/ziO2rAHYATGPcmOWcHauI9h6KPd6uj6tEozd7X5uUw/uhnPzBviYAAAGiTMgkLgAABAMARzBFAiEArVuEW6zJpaRb2PXAUZIUikNnerm/0OOn3sDhx2mwkkcCIEUD7/wJCleF85AclynuSVjMzEKkNjUk9zHNXwY1D6WiMAoGCCqGSM49BAMDA2kAMGYCMQCENbHIf8K6vvDGRVNCEwHoMT+h2QXKUp59NU7qcWJFG/KXbifST4ew04dn3rQ7mtkCMQD6ZRwAA50pqXvOtAPMVPAd84jU82+8m55Bo1Z29NoBNjkfcXD1a/qN7k3xSJlbXM0=")!
    static var pentestChain: [Data] { [pentestLeaf] + servedChain.dropFirst() }
    /// Inside the validity of both leaves (the pen-test leaf starts on 2026-12-06).
    static let pentestEvaluationDate = ISO8601DateFormatter().date(from: "2026-12-12T00:00:00Z")!

    /// Inside every fixture certificate's validity.
    static let evaluationDate = ISO8601DateFormatter().date(from: "2026-12-01T00:00:00Z")!
    static let prodPin = CoordinatorServerPin.pin(for: .prod)

    static func key(_ der: Data) -> Data { X509Certificate(der: der)!.publicKey.bits }

    static func check(_ chain: [Data], leaf: Data? = nil, host: String = "api.darkbloom.dev",
                      at date: Date = evaluationDate) -> CoordinatorCertificatePath.Finding? {
        CoordinatorCertificatePath.check(certificates: chain, peerKey: key(leaf ?? chain[0]), host: host,
                                         authorities: prodPin.authorities, at: date)
    }

    static func trust(_ chain: [Data], anchors: [Data]? = nil, host: String = "api.darkbloom.dev") throws -> SecTrust {
        let certificates = try chain.map { try #require(SecCertificateCreateWithData(nil, $0 as CFData)) }
        var created: SecTrust?
        #expect(SecTrustCreateWithCertificates(certificates as CFArray,
                                               SecPolicyCreateSSL(true, host as CFString),
                                               &created) == errSecSuccess)
        let trust = try #require(created)
        if let anchors {
            let roots = try anchors.map { try #require(SecCertificateCreateWithData(nil, $0 as CFData)) }
            SecTrustSetAnchorCertificates(trust, roots as CFArray)
        }
        return trust
    }

    @Test func eachEnvironmentPinsItsOwnCoordinatorHost() {
        #expect(CoordinatorServerPin.pin(for: .prod).host == "api.darkbloom.dev")
        #expect(CoordinatorServerPin.pin(for: .dev).host == "api.dev.darkbloom.dev")
        #expect(CoordinatorServerPin.pin(for: .staging).host == "api.staging.darkbloom.dev")
        #expect(CoordinatorServerPin.pin(for: .pentest).host == "api.pentest.darkbloom.dev")
        for environment in BuildEnvironment.allCases {
            #expect(CoordinatorServerPin.pin(for: environment).authorities == CoordinatorPinnedAuthorities.all.map(\.key))
        }
    }

    /// The pinned set: the current issuer's roots and a second authority's
    /// backup roots, each digest the SHA-256 of its embedded key
    /// (`openssl x509 -pubkey | openssl pkey -pubin -outform der | sha256 | base64`).
    @Test func thePinnedSetHoldsTheCurrentAndBackupAuthorities() {
        let all = CoordinatorPinnedAuthorities.all
        #expect(all.map(\.digest) == [
            "C5+lpZ7tcVwmwQIMcRtPbsQtWLABXhQzejna0wHFr8M=", // ISRG Root X1
            "diGVwiVYbubAI3RW4hB9xU8e/CH2GnkuvVFZE8zmgzI=", // ISRG Root X2
            "sCkq5UWXjg+7mKu9lMhhYF5bGLsy7VI/UNW3tccdR7w=", // ISRG Root YE
            "fk6IOKit1ild5647BH06ujSIq5XbCgqlbYl6ANhhi88=", // ISRG Root YR
            "sLVjNUaFYfW7n6EtgBeEpjOlcnBdNPMrZDRF36iwBdE=", // Sectigo Root E46
            "Douxi77vs4G+Ib/BogbTFymEYq0QSFXwSgVCaZcI09Q=", // Sectigo Root R46
            "ICGRfpgmOUXIWcQ/HXPLQTkFPEFPoDyjvH7ohhQpjzs=", // USERTrust ECC
            "x4QzPSC810K5/cMjb05Qm4k3Bw5zBn4lTdO/nEW/Td4=", // USERTrust RSA
        ])
        for authority in all { #expect(authority.key.digest == authority.digest, "\(authority.name)") }
        #expect(all.filter { !$0.isBackup }.map(\.name)
                == ["ISRG Root X1", "ISRG Root X2", "ISRG Root YE", "ISRG Root YR"])
        #expect(all.filter(\.isBackup).count == 4)
    }

    @Test func theKeyDigestIsOfTheSubjectPublicKeyInfo() throws {
        let expected = [
            "FAF/maFq3S/CzV7v/BcngjqpeR6+GYzjEYdwuYivuZw=", // api.darkbloom.dev
            "s/tdAOmUzd8syaTuqfgGvFcn6DzA5Cmb+Vby1ST+U3Y=", // Let's Encrypt YE2
            "sCkq5UWXjg+7mKu9lMhhYF5bGLsy7VI/UNW3tccdR7w=", // Root YE
            "diGVwiVYbubAI3RW4hB9xU8e/CH2GnkuvVFZE8zmgzI=", // ISRG Root X2
        ]
        #expect(try Self.servedChain.map { try #require(X509Certificate(der: $0)).publicKey.digest } == expected)
        let leaf = try #require(X509Certificate(der: Self.servedChain[0]))
        #expect(leaf.dnsNames == ["api.darkbloom.dev"])
        #expect(!leaf.isCertificateAuthority && !leaf.hasUnreadCriticalExtension)
        #expect(try #require(X509Certificate(der: Self.servedChain[1])).isCertificateAuthority)
    }

    @Test(arguments: [Data(), Data([0x30]), Data([0x30, 0x82, 0xFF]), Data([0x30, 0x03, 0x02, 0x01, 0x00]),
                      Data([0x30, 0x85, 0x01, 0x00, 0x00, 0x00, 0x00]),
                      CoordinatorServerPinTests.servedChain[0] + Data([0x00])])
    func aMalformedCertificateDoesNotParse(der: Data) {
        #expect(X509Certificate(der: der) == nil)
        #expect(CoordinatorCertificatePath.check(certificates: [der], peerKey: Data([0x04]), host: "api.darkbloom.dev",
                                                 authorities: Self.prodPin.authorities, at: Self.evaluationDate)
                == .unreadable)
    }

    /// The served chain reaches Root YE's key in one signature (YE2's), in any
    /// order and with or without the cross-signed certificates.
    @Test func theServedChainReachesAPinnedKey() {
        #expect(Self.check(Self.servedChain) == nil)
        #expect(Self.check(Array(Self.servedChain.prefix(2))) == nil)
        #expect(Self.check(Array(Self.servedChain.reversed()), leaf: Self.servedChain[0]) == nil)
        for host in ["API.darkbloom.dev", "api.darkbloom.dev."] { #expect(Self.check(Self.servedChain, host: host) == nil) }
    }

    /// An RSA signature too: ISRG Root X1's pinned key signs the cross-signed X2.
    @Test func aPinnedRSAKeyVerifiesItsSignature() throws {
        let x1 = try #require(CoordinatorPinnedAuthorities.all.first { $0.name == "ISRG Root X1" })
        #expect(x1.key.verifies(try #require(X509Certificate(der: Self.servedChain[3]))))
        #expect(!x1.key.verifies(try #require(X509Certificate(der: Self.servedChain[1]))))
    }

    @Test func whatTheLeafMustCarry() {
        let formatter = ISO8601DateFormatter()
        #expect(Self.check(Self.servedChain, host: "api.dev.darkbloom.dev") == .nameMismatch)
        #expect(Self.check(Self.servedChain, at: formatter.date(from: "2027-06-01T00:00:00Z")!) == .outsideValidity)
        #expect(Self.check(Self.servedChain, at: formatter.date(from: "2026-11-01T00:00:00Z")!) == .outsideValidity)
        // Only the leaf: no issuer to follow to a pinned key.
        #expect(Self.check([Self.servedChain[0]]) == .unpinnedAuthority)
        // The handshake's key is in none of the certificates.
        #expect(Self.check(Self.servedChain, leaf: Self.localLeaf) == .unreadable)
    }

    @Test func aChangedSignatureDoesNotVerify() {
        var tampered = Self.servedChain[0]
        tampered[tampered.endIndex - 2] ^= 0x01
        #expect(Self.check([tampered, Self.servedChain[1]]) == .unpinnedAuthority)
    }

    /// A Mac that trusts an added root: the system accepts the chain, the
    /// pin does not, so only a debug build continues.
    @Test func aChainToAnAddedRootIsRefusedWhenEnforced() throws {
        for presented in [[Self.localLeaf], nil] {
            let evaluation = CoordinatorServerPin.evaluate(
                try Self.trust([Self.localLeaf], anchors: [Self.localRoot]), host: "api.darkbloom.dev",
                presented: presented, pin: Self.prodPin, at: Self.evaluationDate)
            #expect(evaluation == .init(systemAccepted: true, hostDiffers: false, finding: .unpinnedAuthority))
            #expect(!evaluation.accepts(enforcing: true))
            #expect(evaluation.accepts(enforcing: false))
            #expect(evaluation.refusalReason == "unpinned_authority")
        }
    }

    @Test func theServedChainPassesEveryCheck() throws {
        for presented in [Self.servedChain, nil] {
            let evaluation = CoordinatorServerPin.evaluate(try Self.trust(Self.servedChain), host: "api.darkbloom.dev",
                                                           presented: presented, pin: Self.prodPin, at: Self.evaluationDate)
            #expect(evaluation == .init(systemAccepted: true, hostDiffers: false, finding: nil))
            #expect(evaluation.accepts(enforcing: true) && evaluation.refusalReason == nil)
        }
    }

    @Test func anotherHostIsRefusedWhenEnforced() throws {
        let evaluation = CoordinatorServerPin.evaluate(try Self.trust(Self.servedChain), host: "api.darkbloom.dev",
                                                       presented: Self.servedChain,
                                                       pin: CoordinatorServerPin.pin(for: .dev), at: Self.evaluationDate)
        #expect(evaluation.differences == [.host])
        #expect(!evaluation.accepts(enforcing: true) && evaluation.accepts(enforcing: false))
        #expect(evaluation.refusalReason == "host_not_pinned")
    }

    /// The pen-test build accepts the pen-test coordinator and refuses the
    /// production one, and a production build refuses the pen-test.
    @Test func thePentestBuildAcceptsOnlyThePentestCoordinator() throws {
        let pentestPin = CoordinatorServerPin.pin(for: .pentest)
        let pentest = CoordinatorServerPin.evaluate(try Self.trust(Self.pentestChain, host: "api.pentest.darkbloom.dev"),
                                                    host: "api.pentest.darkbloom.dev", presented: Self.pentestChain,
                                                    pin: pentestPin, at: Self.pentestEvaluationDate)
        #expect(pentest == .init(systemAccepted: true, hostDiffers: false, finding: nil))
        #expect(pentest.accepts(enforcing: true) && pentest.refusalReason == nil)

        let production = CoordinatorServerPin.evaluate(try Self.trust(Self.servedChain), host: "api.darkbloom.dev",
                                                       presented: Self.servedChain, pin: pentestPin,
                                                       at: Self.pentestEvaluationDate)
        #expect(production.differences == [.host])
        #expect(!production.accepts(enforcing: true) && production.refusalReason == "host_not_pinned")

        let pentestFromProduction = CoordinatorServerPin.evaluate(
            try Self.trust(Self.pentestChain, host: "api.pentest.darkbloom.dev"), host: "api.pentest.darkbloom.dev",
            presented: Self.pentestChain, pin: Self.prodPin, at: Self.pentestEvaluationDate)
        #expect(pentestFromProduction.differences == [.host])
        #expect(!pentestFromProduction.accepts(enforcing: true))
    }

    /// What each build does with each result: the system's refusal always
    /// refuses; a pin difference refuses only where it is enforced.
    @Test func whatEachBuildAccepts() {
        typealias Evaluation = CoordinatorServerPin.Evaluation
        let matching = Evaluation(systemAccepted: true, hostDiffers: false, finding: nil)
        #expect(matching.accepts(enforcing: true) && matching.differences.isEmpty)
        let systemRefused = Evaluation(systemAccepted: false, hostDiffers: false, finding: nil)
        #expect(!systemRefused.accepts(enforcing: false) && !systemRefused.accepts(enforcing: true))
        #expect(systemRefused.differences == [.certificateKey])
        #expect(systemRefused.refusalReason == "system_trust_refused")
        let both = Evaluation(systemAccepted: true, hostDiffers: true, finding: .nameMismatch)
        #expect(both.differences == [.host, .certificateKey] && both.refusalReason == "host_not_pinned")
        #expect(CoordinatorServerPin.Report(both.differences) == .hostAndCertificateDiffer)
    }

    @Test func concludeRecordsTheOutcomeAndTheReport() {
        let outcomes = CoordinatorServerPin.Outcomes()
        let report = CoordinatorServerPin.ConnectionReport()
        let logger = ProviderLogger(subsystem: "test", category: "pin", sink: { _, _, _ in })
        let differing = CoordinatorServerPin.Evaluation(systemAccepted: true, hostDiffers: false,
                                                        finding: .unpinnedAuthority)
        let at = Date(timeIntervalSince1970: 1_000)
        #expect(!CoordinatorServerPin.conclude(differing, host: "API.darkbloom.dev.", enforcing: true, logger: logger,
                                               report: report, now: at, alreadyLogged: .init(), outcomes: outcomes))
        #expect(report.value == .certificateDiffers)
        #expect(outcomes.latest == .init(host: "api.darkbloom.dev", accepted: false, reason: "unpinned_authority",
                                         enforced: true, at: 1_000))
        #expect(CoordinatorServerPin.conclude(differing, host: "api.darkbloom.dev", enforcing: false, logger: logger,
                                              now: at, alreadyLogged: .init(), outcomes: outcomes))
        #expect(outcomes.latest?.accepted == true && outcomes.latest?.reason == "unpinned_authority")
    }

    /// A connection names an authenticated coordinator host, which App Attest
    /// signs as the coordinator peer, only after its TLS handshake is
    /// accepted: never for a refused handshake, and never before one, as on a
    /// connection without TLS.
    @Test func onlyAnAcceptedHandshakeAuthenticatesTheCoordinatorHost() {
        let logger = ProviderLogger(subsystem: "test", category: "pin", sink: { _, _, _ in })
        let report = CoordinatorServerPin.ConnectionReport()
        #expect(report.authenticatedHost == nil)
        let refused = CoordinatorServerPin.Evaluation(systemAccepted: false, hostDiffers: false, finding: nil)
        #expect(!CoordinatorServerPin.conclude(refused, host: "api.darkbloom.dev", enforcing: true, logger: logger,
                                               report: report, alreadyLogged: .init(), outcomes: .init()))
        #expect(report.authenticatedHost == nil)
        let matching = CoordinatorServerPin.Evaluation(systemAccepted: true, hostDiffers: false, finding: nil)
        #expect(CoordinatorServerPin.conclude(matching, host: "API.darkbloom.dev.", enforcing: true, logger: logger,
                                              report: report, alreadyLogged: .init(), outcomes: .init()))
        #expect(report.authenticatedHost == "api.darkbloom.dev")
        let differing = CoordinatorServerPin.Evaluation(systemAccepted: true, hostDiffers: true, finding: .unpinnedAuthority)
        #expect(!CoordinatorServerPin.conclude(differing, host: "other.example", enforcing: true, logger: logger,
                                               report: report, alreadyLogged: .init(), outcomes: .init()))
        #expect(report.authenticatedHost == nil, "a refused handshake replaces the earlier host")
    }

    /// A build that does not enforce its pin still connects to another host or
    /// over another authority, but names no authenticated coordinator host
    /// for it, so App Attest never signs that host as the coordinator peer.
    @Test func anUnpinnedHandshakeAuthenticatesNoCoordinatorHostEvenWhenAccepted() {
        let logger = ProviderLogger(subsystem: "test", category: "pin", sink: { _, _, _ in })
        let report = CoordinatorServerPin.ConnectionReport()
        let otherHost = CoordinatorServerPin.Evaluation(systemAccepted: true, hostDiffers: true, finding: nil)
        #expect(CoordinatorServerPin.conclude(otherHost, host: "relay.example", enforcing: false, logger: logger,
                                              report: report, alreadyLogged: .init(), outcomes: .init()))
        #expect(report.authenticatedHost == nil)
        let otherAuthority = CoordinatorServerPin.Evaluation(systemAccepted: true, hostDiffers: false, finding: .unpinnedAuthority)
        #expect(CoordinatorServerPin.conclude(otherAuthority, host: "api.darkbloom.dev", enforcing: false, logger: logger,
                                              report: report, alreadyLogged: .init(), outcomes: .init()))
        #expect(report.authenticatedHost == nil)
        let matching = CoordinatorServerPin.Evaluation(systemAccepted: true, hostDiffers: false, finding: nil)
        #expect(CoordinatorServerPin.conclude(matching, host: "api.darkbloom.dev", enforcing: false, logger: logger,
                                              report: report, alreadyLogged: .init(), outcomes: .init()))
        #expect(report.authenticatedHost == "api.darkbloom.dev")
    }

    /// Each kind of difference is one public warning and one private line with
    /// the host and reason, once per process: a reconnect does not repeat it.
    @Test func eachDifferenceIsLoggedOnce() {
        let lines = LockedLines()
        let logger = ProviderLogger(subsystem: "test", category: "pin", sink: { level, visibility, message in
            lines.append("\(level)|\(visibility)|\(message)")
        })
        let logged = CoordinatorServerPin.LoggedDifferences()
        CoordinatorServerPin.log([], host: "relay.example", enforcing: true, reason: nil, logger: logger,
                                 alreadyLogged: logged)
        #expect(lines.snapshot().isEmpty)
        CoordinatorServerPin.log([.host], host: "relay.example", enforcing: false, reason: "host_not_pinned",
                                 logger: logger, alreadyLogged: logged)
        for _ in 0..<2 {
            CoordinatorServerPin.log([.host, .certificateKey], host: "relay.example", enforcing: true,
                                     reason: "host_not_pinned", logger: logger, alreadyLogged: logged)
        }
        #expect(lines.snapshot() == [
            "warning|public|\(ProviderOperationalMessage.coordinatorHostNotPinned.text)",
            "warning|private|coordinator connection to relay.example: host differs from the build's pin (host_not_pinned)",
            "warning|public|\(ProviderOperationalMessage.coordinatorCertificateRefused.text)",
            "warning|private|coordinator connection to relay.example: certificateKey differs from the build's pin (host_not_pinned)",
        ])
    }

    /// Only a server-trust challenge from the build's coordinator host goes to
    /// the pin; anything else gets the system's usual handling.
    @Test func otherChallengesKeepTheSystemsHandling() {
        for (host, method) in [("api.darkbloom.dev", NSURLAuthenticationMethodHTTPBasic),
                               ("models.example", NSURLAuthenticationMethodServerTrust)] {
            let space = URLProtectionSpace(host: host, port: 443, protocol: "https", realm: nil,
                                           authenticationMethod: method)
            let challenge = URLAuthenticationChallenge(protectionSpace: space, proposedCredential: nil,
                                                       previousFailureCount: 0, failureResponse: nil, error: nil,
                                                       sender: NoSender())
            #expect(CoordinatorServerPin.handle(challenge, enforcing: true, environment: .prod).0
                    == .performDefaultHandling)
        }
    }
}

/// Fixed certificates made for these tests with `openssl` (P-256, valid from
/// 2026-12-04 for a century): a test root used as the only pinned key, and
/// what it and the authorities under it sign.
@Suite struct CoordinatorCertificatePathTests {
    static func der(_ base64: String) -> Data { Data(base64Encoded: base64)! }

    enum Fixture {
        static let root = der("MIIBdjCCARygAwIBAgIULFTT6TJVVzSGGwPRz3pcvVbmTfowCgYIKoZIzj0EAwIwGDEWMBQGA1UEAwwNUGluIFRlc3QgUm9vdDAg" +
            "Fw0yNjEyMDQwNDM2MDFaGA8yMTI2MTExMDA0MzYwMVowGDEWMBQGA1UEAwwNUGluIFRlc3QgUm9vdDBZMBMGByqGSM49AgEGCCqG" +
            "SM49AwEHA0IABOVWx8eBl0AkrYxVnATmBHLFOaVfvMfhysDh0ZacVMbQLlVD2i3FNyKy9TyYZB5HfwrVSEM3LvtEBKjRt+Qb2v+j" +
            "QjBAMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgEGMB0GA1UdDgQWBBS3aqNwEJ7IGuzVlPV1CeTrNIKkHjAKBggqhkjO" +
            "PQQDAgNIADBFAiAbeukINE5oHxpSVJJe7V8moIL38lyFEM0Mgw4YPBa79AIhAKBXaLjCKJNZRR0+OSFg5cAB5E2e67KTADmsxa9G" +
            "LVyi")
        static let inter = der("MIIBoDCCAUWgAwIBAgIUHUzE2zegXMh5UwqzE/zH7Q1kYRcwCgYIKoZIzj0EAwIwGDEWMBQGA1UEAwwNUGluIFRlc3QgUm9vdDAg" +
            "Fw0yNjEyMDQwNDM2MDFaGA8yMTI2MTExMDA0MzYwMVowIDEeMBwGA1UEAwwVUGluIFRlc3QgSW50ZXJtZWRpYXRlMFkwEwYHKoZI" +
            "zj0CAQYIKoZIzj0DAQcDQgAEvWLDRkVyLB70ywE87U9czVIXlQKu1B19mMdJfcFyi4a0d7QuqgQMiXdRqAYI7RRaaAsN2vFPOjZb" +
            "PqptWlmliaNjMGEwDwYDVR0TAQH/BAUwAwEB/zAOBgNVHQ8BAf8EBAMCAQYwHQYDVR0OBBYEFHB3OKKs8OCnw8xIMbFJbF/vt5Q2" +
            "MB8GA1UdIwQYMBaAFLdqo3AQnsga7NWU9XUJ5Os0gqQeMAoGCCqGSM49BAMCA0kAMEYCIQCoPzxBMXrTk+kd+ik6AFHHRBafYvjY" +
            "PO2SS9skuA2/ywIhAI1Dk2A1Mp6uG6mHbtm84sXvMOeCKSxOutoquUBsj9+C")
        static let leaf = der("MIIB1TCCAXugAwIBAgIUdEAv+nJSxeXhxdla6MCp/4rfdjEwCgYIKoZIzj0EAwIwIDEeMBwGA1UEAwwVUGluIFRlc3QgSW50ZXJt" +
            "ZWRpYXRlMCAXDTI2MTIwNDA0MzYwMVoYDzIxMjYxMTEwMDQzNjAxWjAcMRowGAYDVQQDDBFhcGkuZGFya2Jsb29tLmRldjBZMBMG" +
            "ByqGSM49AgEGCCqGSM49AwEHA0IABJcpCV6aRPnTcQSjxVJmX/key65Yp7DaL2Wv0pGJKLV9teUmclxa0TWO+6IkpYy1nm7zrvKa" +
            "UFIrXgF+ZXjl7k+jgZQwgZEwDAYDVR0TAQH/BAIwADAOBgNVHQ8BAf8EBAMCB4AwEwYDVR0lBAwwCgYIKwYBBQUHAwEwHAYDVR0R" +
            "BBUwE4IRYXBpLmRhcmtibG9vbS5kZXYwHQYDVR0OBBYEFEo61818HoQcDr+UP9NYO836+iIbMB8GA1UdIwQYMBaAFHB3OKKs8OCn" +
            "w8xIMbFJbF/vt5Q2MAoGCCqGSM49BAMCA0gAMEUCIQDkxTE0qoKRwsXQgIIJPc8ZYsCmeDGqUCHNyP5Fljia/wIgCTPDhsQZD1YD" +
            "OzhL/BOylhn8cJHl5C7r1oHiGb3FKQ0=")
        static let wild = der("MIIBojCCAUmgAwIBAgIUdEAv+nJSxeXhxdla6MCp/4rfdjIwCgYIKoZIzj0EAwIwIDEeMBwGA1UEAwwVUGluIFRlc3QgSW50ZXJt" +
            "ZWRpYXRlMCAXDTI2MTIwNDA0MzYwMVoYDzIxMjYxMTEwMDQzNjAxWjATMREwDwYDVQQDDAh3aWxkY2FyZDBZMBMGByqGSM49AgEG" +
            "CCqGSM49AwEHA0IABEmq3zGhO5WPDgCeuA0L5oJhV9hNNsPdX42ARWFrx1+IcOuAoKa8FmzFoo1gvrbz2Wt5d82AS4K3oPeUMFc1" +
            "vkijbDBqMAwGA1UdEwEB/wQCMAAwGgYDVR0RBBMwEYIPKi5kYXJrYmxvb20uZGV2MB0GA1UdDgQWBBSxn8Zyg9+U9Uh3qHRPn7rp" +
            "BvlraTAfBgNVHSMEGDAWgBRwdziirPDgp8PMSDGxSWxf77eUNjAKBggqhkjOPQQDAgNHADBEAiAOlLNILDPU8xNgsTuurr+R1N1I" +
            "7I1PD7HHHCrXojrMiwIgQpupM2RRCwxKqr0uWCtrkJz/DePuDeBVF83jvMqK5mg=")
        static let ee = der("MIIBnzCCAUSgAwIBAgIUHUzE2zegXMh5UwqzE/zH7Q1kYRgwCgYIKoZIzj0EAwIwGDEWMBQGA1UEAwwNUGluIFRlc3QgUm9vdDAg" +
            "Fw0yNjEyMDQwNDM2MDFaGA8yMTI2MTExMDA0MzYwMVowGDEWMBQGA1UEAwwNb3RoZXIuZXhhbXBsZTBZMBMGByqGSM49AgEGCCqG" +
            "SM49AwEHA0IABDJTh6NIWJCsUdeROwfBHeGdoqi/zVLZiK4FGbJNDrcKNh5RUuWI7ouMv45qJ9F3yqrnDS/HbB9puS3olz5fRqSj" +
            "ajBoMAwGA1UdEwEB/wQCMAAwGAYDVR0RBBEwD4INb3RoZXIuZXhhbXBsZTAdBgNVHQ4EFgQUpQNn1FfDbTbJ1nrjVJnAI6kJE+Ew" +
            "HwYDVR0jBBgwFoAUt2qjcBCeyBrs1ZT1dQnk6zSCpB4wCgYIKoZIzj0EAwIDSQAwRgIhAPxi4K6mY4Hbh8ka2Tu8ExyNvwj1DW1+" +
            "la0Ve3H8BozbAiEApBlBMbM1M49LmUmHWtxclZQpC4ypPhhQWnlrHvIrxjg=")
        static let forged = der("MIIBzTCCAXOgAwIBAgIUDXAyyWVvMyYHhvR4rgRa35OC9bEwCgYIKoZIzj0EAwIwGDEWMBQGA1UEAwwNb3RoZXIuZXhhbXBsZTAg" +
            "Fw0yNjEyMDQwNDM2MDFaGA8yMTI2MTExMDA0MzYwMVowHDEaMBgGA1UEAwwRYXBpLmRhcmtibG9vbS5kZXYwWTATBgcqhkjOPQIB" +
            "BggqhkjOPQMBBwNCAAS1TiekYr9z5a94fr9S4AO9/yPldfi0eqkCGUl2EZBWDpXKqKSwX/VwgEslxrpvucWLV+jsJbaxoQdDHikv" +
            "ecb6o4GUMIGRMAwGA1UdEwEB/wQCMAAwDgYDVR0PAQH/BAQDAgeAMBMGA1UdJQQMMAoGCCsGAQUFBwMBMBwGA1UdEQQVMBOCEWFw" +
            "aS5kYXJrYmxvb20uZGV2MB0GA1UdDgQWBBR84gphFY/xHIJyGfm7NXUh215yeDAfBgNVHSMEGDAWgBSlA2fUV8NtNsnWeuNUmcAj" +
            "qQkT4TAKBggqhkjOPQQDAgNIADBFAiBVXNbpOUVQDO903fy5kSfn7zHpTawTeyw502RSErkHRQIhAOpOXTYW7mlDss2yQy+ZoFUs" +
            "/ltmDVBvbYGiGpXFQBQi")
        static let nc = der("MIIBtzCCAVygAwIBAgIUHUzE2zegXMh5UwqzE/zH7Q1kYRkwCgYIKoZIzj0EAwIwGDEWMBQGA1UEAwwNUGluIFRlc3QgUm9vdDAg" +
            "Fw0yNjEyMDQwNDM2MDFaGA8yMTI2MTExMDA0MzYwMVowFjEUMBIGA1UEAwwLQ29uc3RyYWluZWQwWTATBgcqhkjOPQIBBggqhkjO" +
            "PQMBBwNCAARJfMl+GjLzofuFXG+OBS4Ph2SfEKL/U1z2sHruNWja1Jx569+bh9mUGiDHqQiA1733Mc6YSl1g2nMPkUfUKMDYo4GD" +
            "MIGAMA8GA1UdEwEB/wQFMAMBAf8wDgYDVR0PAQH/BAQDAgIEMB0GA1UdHgEB/wQTMBGgDzANggtleGFtcGxlLm9yZzAdBgNVHQ4E" +
            "FgQUlzBQRKGzP0/3b/O9cgNswtbwRsIwHwYDVR0jBBgwFoAUt2qjcBCeyBrs1ZT1dQnk6zSCpB4wCgYIKoZIzj0EAwIDSQAwRgIh" +
            "AIkLrEvZCJ6tt4M9KOuaCvEuap3BMOTSiiFjbzddIo7QAiEAuo2NGtUE7en5bEPsWd38TQIzMJrb2ui5B2uhIydEdYg=")
        static let ncleaf = der("MIIBzDCCAXGgAwIBAgIUJ7bxfwcouB1KblfB9pnpVWjPpqYwCgYIKoZIzj0EAwIwFjEUMBIGA1UEAwwLQ29uc3RyYWluZWQwIBcN" +
            "MjYxMjA0MDQzNjAxWhgPMjEyNjExMTAwNDM2MDFaMBwxGjAYBgNVBAMMEWFwaS5kYXJrYmxvb20uZGV2MFkwEwYHKoZIzj0CAQYI" +
            "KoZIzj0DAQcDQgAEb59dJouYSlCsAa5tIBdIX6rVQ04v3vWEr2yqW/bs3EOjbsoAymsSR3QLvF0tNJ64BXFqJGh6zjzOEll9e4HZ" +
            "WqOBlDCBkTAMBgNVHRMBAf8EAjAAMA4GA1UdDwEB/wQEAwIHgDATBgNVHSUEDDAKBggrBgEFBQcDATAcBgNVHREEFTATghFhcGku" +
            "ZGFya2Jsb29tLmRldjAdBgNVHQ4EFgQUqchMOIYkNn+PgIUg9k6ddd7AzwcwHwYDVR0jBBgwFoAUlzBQRKGzP0/3b/O9cgNswtbw" +
            "RsIwCgYIKoZIzj0EAwIDSQAwRgIhAOrnQ7ZYR8Xp/SyI/eDkFj1gUBWQaL04IliChGZXZ2YeAiEAwMotAicZVAkkAQ+TgediZAPW" +
            "zqGMJfecDOcyrLhoaSw=")
    }

    static let at = ISO8601DateFormatter().date(from: "2027-06-01T00:00:00Z")!
    static let authorities = [X509Certificate(der: Fixture.root)!.publicKey]

    static func check(_ chain: [Data], host: String = "api.darkbloom.dev") -> CoordinatorCertificatePath.Finding? {
        CoordinatorCertificatePath.check(certificates: chain, peerKey: X509Certificate(der: chain[0])!.publicKey.bits,
                                         host: host, authorities: authorities, at: at)
    }

    @Test func aLeafUnderAPinnedRootPasses() {
        #expect(Self.check([Fixture.leaf, Fixture.inter]) == nil)
        #expect(Self.check([Fixture.leaf, Fixture.root, Fixture.inter]) == nil)
        #expect(Self.check([Fixture.leaf]) == .unpinnedAuthority)
    }

    @Test func aWildcardCoversOneLabel() throws {
        let leaf = try TestCertificate(key: 3, issuer: 1, extensions: TestCertificate.leafExtensions("*.darkbloom.dev"))
        #expect(leaf.check() == nil)
        #expect(leaf.check(host: "a.api.darkbloom.dev") == .nameMismatch)
        #expect(leaf.check(host: "darkbloom.dev") == .nameMismatch)
        #expect(Self.check([Fixture.wild, Fixture.inter]) == .constraintViolation)
    }

    @Test func leafRequiresDigitalSignatureAndServerAuth() throws {
        let leaf = TestCertificate.leafExtensions()
        for extensions in [
            [leaf[0], leaf[2]],
            [leaf[0], TestCertificate.keyUsage(0x04, unused: 2), leaf[2]],
            Array(leaf.dropLast()),
            Array(leaf.dropLast()) + [TestCertificate.eku(0x02)],
            Array(leaf.dropLast()) + [TestCertificate.anyEKU],
            leaf + [TestCertificate.ca()],
        ] {
            #expect(try TestCertificate(key: 3, issuer: 1, extensions: extensions).check() == .constraintViolation)
        }
    }

    @Test func issuerRequiresKeyCertSignAndPermitsServerAuth() throws {
        let leaf = try TestCertificate(key: 3, issuer: 2, extensions: TestCertificate.leafExtensions())
        let usage = TestCertificate.keyUsage(0x04, unused: 2)
        let valid = try TestCertificate(key: 2, issuer: 1, extensions: [TestCertificate.ca(), usage])
        let any = try TestCertificate(key: 2, issuer: 1, extensions: [TestCertificate.ca(), usage, TestCertificate.anyEKU])
        #expect(leaf.check([valid]) == nil)
        #expect(leaf.check([any]) == nil)
        for extensions in [
            [TestCertificate.ca()],
            [TestCertificate.ca(), TestCertificate.keyUsage(0x80, unused: 7)],
            [TestCertificate.ca(), usage, TestCertificate.eku(0x02)],
        ] {
            let invalid = try TestCertificate(key: 2, issuer: 1, extensions: extensions)
            #expect(leaf.check([invalid]) == .constraintViolation)
            #expect(leaf.check([invalid, valid]) == nil)
        }
    }

    @Test func pathLengthCountsOnlyIntermediateCAsBelowTheIssuer() throws {
        let issuer = try TestCertificate(key: 2, issuer: 1,
            extensions: [TestCertificate.ca(pathLen: 0), TestCertificate.keyUsage(0x04, unused: 2)])
        let subCA = try TestCertificate(key: 3, issuer: 2,
            extensions: [TestCertificate.ca(), TestCertificate.keyUsage(0x04, unused: 2)])
        let extensions = TestCertificate.leafExtensions()
        let direct = try TestCertificate(key: 4, issuer: 2, extensions: extensions)
        let indirect = try TestCertificate(key: 4, issuer: 3, extensions: extensions)
        #expect(direct.check([issuer]) == nil)
        #expect(indirect.check([subCA, issuer]) == .constraintViolation)
    }

    @Test func unknownCriticalExtensionsIncludingCertificatePoliciesAreRefused() throws {
        for oid: UInt8 in [0x20, 0x1E] {
            for critical in [false, true] {
                let extra = TestCertificate.extensionField(oid, Data([0x30, 0]), critical: critical ? Data([0xFF]) : nil)
                let leaf = try TestCertificate(key: 3, issuer: 1, extensions: TestCertificate.leafExtensions() + [extra])
                #expect(leaf.check() == (critical ? .unreadCriticalExtension : nil))
            }
        }
    }

    @Test func malformedExtensionEncodingsAreUnreadable() throws {
        let leaf = TestCertificate.leafExtensions()
        let seq = { TestCertificate.der(0x30, $0) }
        let field = TestCertificate.extensionField
        let caTrue = Data([0x01, 0x01, 0xFF])
        let malformed: [[Data]] = [
            leaf + [leaf[0]],
            leaf + [field(0x20, seq(Data()), Data([0x01]))],
            leaf + [field(0x20, seq(Data()), Data([0xFF, 0x00]))],
            leaf + [field(0x13, seq(Data([0x01, 0x01, 0x01])), nil)],
            leaf + [field(0x13, seq(Data([0x02, 0x01, 0x00])), nil)],
            leaf + [field(0x13, seq(caTrue + Data([0x02, 0x01, 0xFF])), nil)],
            leaf + [field(0x13, seq(caTrue + Data([0x02, 0x02, 0x00, 0x00])), nil)],
            leaf + [field(0x13, seq(caTrue + Data([0x02, 0x09, 0x01]) + Data(repeating: 0, count: 8)), nil)],
            leaf + [field(0x13, seq(caTrue) + Data([0x00]), nil)],
            Array(leaf.dropFirst()) + [field(0x11, seq(Data()) + Data([0x00]), nil)],
            Array(leaf.dropFirst()) + [field(0x11, seq(Data([0x82, 0x02, 0x61])), nil)],
            [leaf[0], field(0x0F, Data([0x03, 0x00]), nil), leaf[2]],
            [leaf[0], field(0x0F, Data([0x03, 0x01, 0x01]), nil), leaf[2]],
            [leaf[0], TestCertificate.keyUsage(0x80, unused: 8), leaf[2]],
            [leaf[0], TestCertificate.keyUsage(0x81, unused: 7), leaf[2]],
            Array(leaf.dropLast()) + [field(0x25, seq(Data([0x06, 0x00])), nil)],
            Array(leaf.dropLast()) + [field(0x25, seq(Data([0x02, 0x01, 0x00])), nil)],
            leaf + [field(0x13, Data([0x30, 0x81, 0x05]) + caTrue + Data([0x05, 0x00]), nil)],
        ]
        for (index, extensions) in malformed.enumerated() {
            let invalid = try TestCertificate(key: 3, issuer: 1, extensions: extensions)
            #expect(invalid.check() == .unreadable, "extension case \(index)")
        }
    }

    @Test func derLengthUsesTheShortestForm() {
        for bytes in [Data([0x04, 0x81, 0x05]) + Data(repeating: 0, count: 5),
                      Data([0x04, 0x82, 0x00, 0x80]) + Data(repeating: 0, count: 128)] {
            var reader = DERReader(bytes)
            #expect(reader.nextAny() == nil)
        }
        var canonical = DERReader(Data([0x04, 0x81, 0x80]) + Data(repeating: 0, count: 128))
        #expect(canonical.nextAny()?.content.count == 128)
        #expect(canonical.isAtEnd)
    }

    /// Fixed P-256 keys and validity, with independently configurable extension DER.
    private struct TestCertificate {
        let bytes: Data
        let peerKey: Data

        init(key: UInt8, issuer: UInt8, extensions: [Data]) throws {
            func name(_ owner: UInt8) -> Data {
                let commonName = Self.der(0x06, Data([0x55, 0x04, 0x03]))
                    + Self.der(0x0C, Data("Fixture \(owner)".utf8))
                return Self.der(0x30, Self.der(0x31, Self.der(0x30, commonName)))
            }
            let algorithm = Self.der(0x30, Self.der(0x06, Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02])))
            let validity = Self.der(0x30, Self.der(0x17, Data("260101000000Z".utf8))
                + Self.der(0x17, Data("280101000000Z".utf8)))
            let subject = try Self.privateKey(key).publicKey
            peerKey = subject.x963Representation
            let tbs = Self.der(0x30, Data([0xA0, 3, 2, 1, 2, 2, 1, key]) + algorithm + name(issuer) + validity + name(key)
                + subject.derRepresentation + Self.der(0xA3, Self.der(0x30, extensions.reduce(Data(), +))))
            let signature = try Self.privateKey(issuer).signature(for: tbs).derRepresentation
            bytes = Self.der(0x30, tbs + algorithm + Self.der(0x03, Data([0]) + signature))
        }

        private static func privateKey(_ scalar: UInt8) throws -> P256.Signing.PrivateKey {
            try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0, count: 31) + Data([scalar]))
        }

        func check(_ issuers: [Self] = [], host: String = "api.darkbloom.dev") -> CoordinatorCertificatePath.Finding? {
            let root = SubjectPublicKey(element: try! Self.privateKey(1).publicKey.derRepresentation)!
            return CoordinatorCertificatePath.check(certificates: [bytes] + issuers.map(\.bytes), peerKey: peerKey,
                host: host, authorities: [root], at: CoordinatorCertificatePathTests.at)
        }

        static func der(_ tag: UInt8, _ content: Data) -> Data {
            let count = content.count
            let length: [UInt8] = switch count {
            case 0..<128: [UInt8(count)]
            case 128..<256: [0x81, UInt8(count)]
            default: [0x82, UInt8(count >> 8), UInt8(truncatingIfNeeded: count)]
            }
            return Data([tag] + length) + content
        }

        static func extensionField(_ oid: UInt8, _ value: Data, critical: Data? = nil) -> Data {
            der(0x30, der(0x06, Data([0x55, 0x1D, oid])) + (critical.map { der(0x01, $0) } ?? Data())
                + der(0x04, value))
        }

        static func ca(pathLen: UInt8? = nil) -> Data {
            extensionField(0x13, der(0x30, der(0x01, Data([0xFF])) + (pathLen.map { der(0x02, Data([$0])) } ?? Data())))
        }

        static func keyUsage(_ bits: UInt8, unused: UInt8) -> Data {
            extensionField(0x0F, der(0x03, Data([unused, bits])))
        }

        static func eku(_ purpose: UInt8) -> Data {
            extensionField(0x25, der(0x30, der(0x06, Data([0x2B, 6, 1, 5, 5, 7, 3, purpose]))))
        }

        static let anyEKU = extensionField(0x25, der(0x30, der(0x06, Data([0x55, 0x1D, 0x25, 0x00]))))

        static func leafExtensions(_ host: String = "api.darkbloom.dev") -> [Data] {
            [extensionField(0x11, der(0x30, der(0x82, Data(host.utf8)))), keyUsage(0x80, unused: 7), eku(0x01)]
        }
    }

    /// A certificate the pinned authority issued to someone else cannot issue
    /// the coordinator's: it is not a certificate authority.
    @Test func anEndEntityCannotIssue() {
        #expect(X509Certificate(der: Fixture.ee)!.publicKey.verifies(X509Certificate(der: Fixture.forged)!))
        #expect(Self.check([Fixture.forged, Fixture.ee]) == .unpinnedAuthority)
    }

    /// An authority restricted by a critical extension this check does not
    /// read (here nameConstraints) is not followed.
    @Test func anUnreadCriticalExtensionStopsThePath() {
        #expect(X509Certificate(der: Fixture.nc)!.hasUnreadCriticalExtension)
        #expect(Self.check([Fixture.ncleaf, Fixture.nc]) == .unreadCriticalExtension)
    }

    @Test(arguments: [
        ("api.darkbloom.dev", "api.darkbloom.dev", true), ("API.Darkbloom.dev.", "api.darkbloom.dev", true),
        ("*.darkbloom.dev", "api.darkbloom.dev", true), ("*.darkbloom.dev", "darkbloom.dev", false),
        ("*.darkbloom.dev", "a.b.darkbloom.dev", false), ("*.dev", "darkbloom.dev", false),
        ("a*.darkbloom.dev", "api.darkbloom.dev", false), ("api.darkbloom.dev", "", false),
        ("api.darkbloom.dev", "api.darkbloom.dev.evil.example", false),
    ])
    func nameMatching(pattern: String, host: String, matches: Bool) {
        #expect(CoordinatorCertificatePath.name(pattern, covers: host) == matches)
    }
}

private final class NoSender: NSObject, URLAuthenticationChallengeSender {
    func use(_ credential: URLCredential, for challenge: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for challenge: URLAuthenticationChallenge) {}
    func cancel(_ challenge: URLAuthenticationChallenge) {}
}

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    func snapshot() -> [String] { lock.withLock { lines } }
}
