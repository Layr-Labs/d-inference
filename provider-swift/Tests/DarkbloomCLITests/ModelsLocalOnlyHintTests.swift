import Foundation
import Testing

@testable import ProviderCore
@testable import darkbloom

/// A cached build the catalog no longer lists gets no work. When the catalog's alias table names it as an alias's
/// previous or retired build, `models catalog` says which build that alias serves now, from the alias table only.
@Suite("models catalog: what a local-only build was")
struct ModelsLocalOnlyHintTests {
    private let gemma = CatalogAlias(
        id: "gemma-4-26b", displayName: "Gemma 4 26B", desiredBuild: "gemma-4-26b-qat-4bit",
        previousBuild: "gemma-4-26b-8bit", retiredBuilds: ["gemma-4-26b-bf16-legacy"], primaryBuild: nil)
    private let other = CatalogAlias(
        id: "acme", displayName: "Acme", desiredBuild: "acme/v2", previousBuild: nil, retiredBuilds: nil,
        primaryBuild: nil)

    private func hint(_ id: String, catalog: Set<String> = ["gemma-4-26b-qat-4bit", "acme/v2"]) -> String? {
        ModelsLocalOnlyHint.line(forLocalBuild: id, aliases: [other, gemma], catalogIDs: catalog, cliName: "darkbloom")
    }

    @Test func aRetiredVariantNamesTheAliasAndTheBuildItServesNow() {
        #expect(hint("gemma-4-26b-bf16-legacy")
            == "a retired build of Gemma 4 26B [gemma-4-26b]; the network serves gemma-4-26b-qat-4bit for it now; "
            + "download it: darkbloom models download gemma-4-26b-qat-4bit")
    }

    @Test func thePreviousBuildIsNamedAsSuch() {
        #expect(hint("gemma-4-26b-8bit")?.hasPrefix("the previous build of Gemma 4 26B [gemma-4-26b]") == true)
    }

    @Test func aCurrentBuildAnUnknownBuildOrAnAliasIDGetNoLine() {
        #expect(hint("gemma-4-26b-qat-4bit") == nil)
        #expect(hint("mlx-community/some-local-build") == nil)
        #expect(hint("gemma-4-26b") == nil)
        #expect(ModelsLocalOnlyHint.line(forLocalBuild: "gemma-4-26b-8bit", aliases: [], catalogIDs: [],
                                         cliName: "darkbloom") == nil)
    }

    @Test func noDownloadCommandWhenTheCurrentBuildIsOutsideThisCatalogView() {
        let line = hint("gemma-4-26b-8bit", catalog: [])
        #expect(line?.contains("models download") == false)
        #expect(line?.hasSuffix("it is not in this Mac's catalog view") == true)
    }
}
