import Foundation
import Testing

@testable import darkbloom

@Suite("Explicit provider log report")
struct ReportCommandTests {
    @Test("report remains a registered user-invoked command")
    func commandIsRegistered() throws {
        let command = try Darkbloom.parseAsRoot([
            "report", "--last", "6h", "--dry-run",
        ])
        let report = try #require(command as? Report)

        #expect(report.last == "6h")
        #expect(report.dryRun)
    }

    @Test("collector is scoped to provider unified logs without debug output")
    func collectorScopeIsBounded() {
        let arguments = Report.logShowArguments(last: "24h")

        #expect(arguments == [
            "show",
            "--predicate", #"subsystem == "dev.darkbloom.provider""#,
            "--style", "ndjson",
            "--info",
            "--last", "24h",
        ])
        #expect(!arguments.contains("--debug"))
    }

    @Test func releaseUploadWithATokenRequiresHTTPS() {
        #expect(throws: NSError.self) {
            try Report.buildUploadRequest(coordinatorURL: "ws://api.darkbloom.dev/ws/provider", logData: Data(),
                token: "test-token", tokenIssuerURL: nil, requireHTTPS: true)
        }
    }

    @Test(arguments: ["https://API.Darkbloom.dev.:443/v1/device/token", "https://other.example",
                      "https://api.darkbloom.dev:444", "http://api.darkbloom.dev", nil] as [String?])
    func tokenIsBoundToItsNormalizedIssuer(issuer: String?) throws {
        let (request, _) = try Report.buildUploadRequest(
            coordinatorURL: "wss://api.darkbloom.dev/ws/provider?ignored=1#ignored", logData: Data(),
            token: "test-token", tokenIssuerURL: issuer, requireHTTPS: true)
        #expect(request.url?.absoluteString == "https://api.darkbloom.dev/v1/provider/log-report")
        let matching = issuer == "https://API.Darkbloom.dev.:443/v1/device/token"
        #expect(request.value(forHTTPHeaderField: "Authorization") == (matching ? "Bearer test-token" : nil))
    }

    @Test(arguments: ["https://user@api.darkbloom.dev", "ftp://api.darkbloom.dev", "https://api.darkbloom.dev:65536",
                      "https://api.darkbloom.dev:123456789012345678901"])
    func invalidCoordinatorURLIsRefused(coordinator: String) {
        #expect(throws: URLError.self) {
            try Report.buildUploadRequest(coordinatorURL: coordinator, logData: Data(), token: nil, tokenIssuerURL: nil)
        }
    }

    @Test(arguments: ["", "/"])
    func uploadURLStripsOnlyTheProviderSuffix(trailingSlash: String) throws {
        let (request, _) = try Report.buildUploadRequest(
            coordinatorURL: "wss://ws/provider/ws/provider\(trailingSlash)?query=gone#fragment", logData: Data(),
            token: nil, tokenIssuerURL: nil)
        #expect(request.url?.absoluteString == "https://ws/provider/v1/provider/log-report")
    }

    @Test func redirectsStayOnTheUploadOrigin() throws {
        let (_, origin) = try Report.buildUploadRequest(coordinatorURL: "wss://api.darkbloom.dev/ws/provider",
            logData: Data(), token: nil, tokenIssuerURL: nil)
        for (destination, allowed) in [
            ("https://API.Darkbloom.dev:443/reports", true), ("https://other.example/reports", false),
            ("https://api.darkbloom.dev:444/reports", false), ("http://api.darkbloom.dev/reports", false),
        ] {
            let url = try #require(URL(string: destination))
            #expect(ReportRedirectDelegate.allowsRedirect(from: origin, to: url, requireHTTPS: true) == allowed)
            #expect(ReportRedirectDelegate.allowsRedirect(from: origin, to: url, requireHTTPS: false) == allowed)
        }
    }

    @Test("upload response returns a support ID without a serial")
    func uploadResponseUsesReportID() throws {
        let data = Data(#"{"status":"stored","report_id":42,"size_bytes":128}"#.utf8)
        #expect(try Report.decodeUploadReportID(data) == 42)
    }
}
