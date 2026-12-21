import Foundation
import Testing
@testable import ProviderCore

struct ReleaseMirrorTests {
    @Test func onlyProductionArtifactsUseMirrorAndRetryWithOriginalHash() async {
        let hash = String(repeating: "a", count: 64)
        let url = "https://models.darkbloom.ai/releases/v0.11.0/artifacts/\(hash)/darkbloom-bundle-macos-arm64.tar.gz"
        for (source, enabled, expected) in [(url, true, [true, false]), (url, false, [false]),
                                             (url + "?test", true, [false])] {
            let release = ReleaseInfo(version: "0.11.0", platform: "macos-arm64", url: source, bundleHash: hash)
            var attempts: [Bool] = []
            _ = await SelfUpdater.withReleaseMirror(release, enabled: enabled) { candidate, mirror in
                attempts.append(mirror)
                #expect(candidate.bundleHash == hash)
                if !mirror { #expect(candidate.url == source) }
                return .failure(.hashMismatch(expected: hash, got: "wrong"))
            }
            #expect(attempts == expected)
        }
    }
}
