import Foundation
import Testing
@testable import ProviderCore

@Suite("Update archive size cap")
struct UpdateArchiveLimitTests {
    private func file(bytes: Int) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("update-archive-limit-\(UUID().uuidString).download")
        try Data(repeating: 0x1F, count: bytes).write(to: url)
        return url
    }

    @Test func anArchiveAboveTheCapIsRefused() throws {
        let over = try file(bytes: 101)
        defer { try? FileManager.default.removeItem(at: over) }
        #expect(!UpdateArchiveLimit.fits(over, maximumBytes: 100))
    }

    @Test func anArchiveAtOrBelowTheCapIsAccepted() throws {
        let at = try file(bytes: 100)
        let below = try file(bytes: 1)
        defer {
            try? FileManager.default.removeItem(at: at)
            try? FileManager.default.removeItem(at: below)
        }
        #expect(UpdateArchiveLimit.fits(at, maximumBytes: 100))
        #expect(UpdateArchiveLimit.fits(below, maximumBytes: 100))
        #expect(UpdateArchiveLimit.fits(at))
    }

    /// Real release archives are about 450 MB; the cap must never stop one.
    @Test func theCapIsFarAboveARealRelease() {
        #expect(UpdateArchiveLimit.maximumBytes >= 4 * 1024 * 1024 * 1024)
    }

    /// A size the system cannot read is refused: the cap fails closed.
    @Test func aFileWhoseSizeCannotBeReadIsRefused() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("update-archive-limit-missing-\(UUID().uuidString)")
        #expect(!UpdateArchiveLimit.fits(missing))
        #expect(!UpdateArchiveLimit.fits(missing, maximumBytes: .max))
    }

    /// A declared length above the cap is refused before the download.
    @Test func aDeclaredLengthAboveTheCapIsRefused() {
        #expect(!UpdateArchiveLimit.allows(declaredLength: 101, maximumBytes: 100))
        #expect(!UpdateArchiveLimit.allows(declaredLength: UpdateArchiveLimit.maximumBytes + 1))
    }

    /// A declared length at or below the cap is accepted, and an unknown one
    /// (`-1`) is left to the size check after the download.
    @Test func aDeclaredLengthAtOrBelowTheCapOrUnknownIsAccepted() {
        #expect(UpdateArchiveLimit.allows(declaredLength: 100, maximumBytes: 100))
        #expect(UpdateArchiveLimit.allows(declaredLength: 0, maximumBytes: 100))
        #expect(UpdateArchiveLimit.allows(declaredLength: -1, maximumBytes: 100))
        #expect(UpdateArchiveLimit.allows(declaredLength: 450 * 1024 * 1024))
    }
}

extension UpdateArchiveLimitTests {
    @Test func metadataRejectsOversizeDeclaredAndStreamedBodies() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReleaseMetadataFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        for path in ["declared", "streamed"] {
            let url = URL(string: "https://update.invalid/" + path)!
            await #expect(throws: UpdateArchiveLimit.TooLarge(maximumBytes: 8)) {
                _ = try await UpdateArchiveLimit.fetchReleaseMetadata(URLRequest(url: url), session: session,
                                                                      maximumBytes: 8)
            }
        }
        let url = URL(string: "https://update.invalid/fits")!
        let result = try await UpdateArchiveLimit.fetchReleaseMetadata(URLRequest(url: url), session: session,
                                                                       maximumBytes: 8)
        #expect(result.data == Data(repeating: 1, count: 8))
    }

    @Test func archiveChecksSizeEntryCountAndDiskHeadroomBeforeExtraction() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("input", isDirectory: true)
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 8).write(to: input.appendingPathComponent("a"))
        try Data(repeating: 2, count: 6).write(to: input.appendingPathComponent("b"))
        let archive = directory.appendingPathComponent("release.tar.gz")
        try run("/usr/bin/tar", ["--no-mac-metadata", "-czf", archive.path, "-C", input.path, "a", "b"])
        let budget = UpdateArchiveLimit.ExtractionBudget(
            maximumExpandedBytes: 14, maximumEntries: 2, minimumFreeDiskHeadroomBytes: 10)
        let inspection = try UpdateArchiveLimit.inspectGzipTarArchive(at: archive, budget: budget)
        #expect(inspection.entries == 2 && inspection.expandedBytes == 14)
        try UpdateArchiveLimit.checkDiskHeadroom(at: directory, requiredBytes: 14, budget: budget) { _ in 24 }
        #expect(throws: UpdateArchiveLimit.ExtractionLimitError.insufficientDiskHeadroom) {
            try UpdateArchiveLimit.checkDiskHeadroom(at: directory, requiredBytes: 14, budget: budget) { _ in 23 }
        }
        try UpdateArchiveLimit.verifyExtractedTree(at: input, budget: budget)

        var smaller = budget
        smaller.maximumExpandedBytes = 13
        #expect(throws: UpdateArchiveLimit.ExtractionLimitError.expandedSizeExceeded) {
            _ = try UpdateArchiveLimit.inspectGzipTarArchive(at: archive, budget: smaller)
        }
        #expect(throws: UpdateArchiveLimit.ExtractionLimitError.expandedSizeExceeded) {
            try UpdateArchiveLimit.verifyExtractedTree(at: input, budget: smaller)
        }
        smaller = budget
        smaller.maximumEntries = 1
        #expect(throws: UpdateArchiveLimit.ExtractionLimitError.entryCountExceeded) {
            _ = try UpdateArchiveLimit.inspectGzipTarArchive(at: archive, budget: smaller)
        }
    }

    @Test func tarPaddingStillCountsAgainstTheInflatedStreamBudget() throws {
        let raw = try file(bytes: 0)
        let archive = raw.appendingPathExtension("gz")
        defer {
            try? FileManager.default.removeItem(at: raw)
            try? FileManager.default.removeItem(at: archive)
        }
        try Data(repeating: 0, count: 72 * 1024).write(to: raw)
        try run("/usr/bin/gzip", ["-k", raw.path])
        let budget = UpdateArchiveLimit.ExtractionBudget(
            maximumExpandedBytes: 0, maximumEntries: 0, minimumFreeDiskHeadroomBytes: 0)
        #expect(throws: UpdateArchiveLimit.ExtractionLimitError.expandedSizeExceeded) {
            _ = try UpdateArchiveLimit.inspectGzipTarArchive(at: archive, budget: budget)
        }
    }

    private func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }
}

private final class ReleaseMetadataFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let headers = url.lastPathComponent == "declared" ? ["Content-Length": "9"] : nil
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 1, count: 4))
        client?.urlProtocol(self, didLoad: Data(repeating: 1, count: 4))
        if url.lastPathComponent != "fits" {
            client?.urlProtocol(self, didLoad: Data([1]))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
