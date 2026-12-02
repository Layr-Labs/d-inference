import Foundation
import ProviderCore

/// Why a downloaded build that is not in the current catalog gets no work, for `models catalog`'s "Local only" list.
/// The coordinator routes only catalog builds whose weight hash matches, and a public alias resolves to its desired
/// build only, so a cached build an alias names as its previous or retired build (an older or other variant) is
/// never eligible for that alias. The catalog's own alias table says so; nothing is guessed from the build's name.
enum ModelsLocalOnlyHint {
    /// The line printed under a local-only build: the alias it was a build of and the build that alias serves now,
    /// with the download command when that build is in the catalog. nil when no alias names the build.
    static func line(forLocalBuild id: String, aliases: [CatalogAlias], catalogIDs: Set<String>, cliName: String)
        -> String?
    {
        guard let alias = aliases.sorted(by: { $0.id < $1.id }).first(where: { alias in
            alias.desiredBuild != id && ([alias.previousBuild].compactMap { $0 } + (alias.retiredBuilds ?? [])).contains(id)
        }) else { return nil }
        let role = alias.previousBuild == id ? "the previous build" : "a retired build"
        let current = alias.desiredBuild
        let next = catalogIDs.contains(current)
            ? "download it: \(cliName) models download \(current)"
            : "it is not in this Mac's catalog view"
        return "\(role) of \(alias.displayName) [\(alias.id)]; the network serves \(current) for it now; \(next)"
    }
}
