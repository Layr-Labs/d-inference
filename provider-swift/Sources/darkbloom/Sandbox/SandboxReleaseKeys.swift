import CryptoKit
import Foundation
import ProviderCore

/// The Darkbloom Sandbox add-on release keys this build of the CLI trusts.
///
/// Each list has the format the add-on pins its own release keys in
/// (`DarkbloomSandbox.app/Contents/Resources/release-keys.json`): a JSON
/// object of key ID to the 64-hex raw Ed25519 public key, 1 to 16 entries, so
/// an operator pastes an add-on release's list in unchanged. A key is listed
/// here before the first release signed with it is published, and stays
/// listed while a release it signed can still be installed.
///
/// A build takes only key IDs of the add-on environments it installs from,
/// by prefix as the add-on admits them (`<prefix><n>`, `n` from 1, at most 9
/// digits, no leading zero). Every build installs production's add-on (the
/// default server, `~/DarkbloomSandbox`); dev and staging builds also take
/// development's, for a development server given with `--server`.
///
/// An empty list (`{}`) pins nothing: setup then verifies no release and
/// installs nothing. `SandboxReleaseKeysTests` fails while production's list
/// is empty, so no build ships without it.
enum SandboxReleaseKeys {
    /// Production's release keys (`prod-addon-release-<n>`,
    /// `prod-k8s-addon-release-<n>`).
    ///
    /// PLACEHOLDER: the public half of the production add-on release key is
    /// not filled in yet. Replace `{}` with the add-on's `release-keys.json`
    /// list, such as `{"prod-addon-release-1":"<64 hex>"}`.
    static let production = #"{}"#

    /// Development's release keys (`dev-addon-release-<n>`,
    /// `dev-k8s-addon-release-<n>`, `dev-vm-addon-release-<n>`). None is
    /// pinned: a dev or staging build installs production's releases only.
    static let development = #"{}"#

    static let productionPrefixes = ["prod-addon-release-", "prod-k8s-addon-release-"]
    static let developmentPrefixes = ["dev-addon-release-", "dev-k8s-addon-release-", "dev-vm-addon-release-"]

    enum Failure: Error, Equatable, CustomStringConvertible {
        /// The build's lists admit no key.
        case noPinnedKey
        /// A list is not a rotation list of Ed25519 keys.
        case malformed

        var description: String {
            switch self {
            case .noPinnedKey:
                return "This build of \(Sandbox.cli) has no pinned add-on release key, so it cannot verify a "
                    + "Darkbloom Sandbox release; setup installs and runs nothing. Update \(Sandbox.cli) to a release "
                    + "that pins one."
            case .malformed:
                return "This build of \(Sandbox.cli) has an unreadable add-on release key list; setup installs and "
                    + "runs nothing."
            }
        }
    }

    /// The keys a build of `environment` verifies add-on releases with, from
    /// this build's lists. Throws `noPinnedKey` when they admit none.
    static func pinned(for environment: BuildEnvironment, production: String = production,
                       development: String = development) throws -> [String: Curve25519.Signing.PublicKey] {
        var keys = try admitted(production, prefixes: productionPrefixes)
        switch environment {
        case .prod, .pentest:
            break
        case .dev, .staging:
            keys.merge(try admitted(development, prefixes: developmentPrefixes)) { first, _ in first }
        }
        guard !keys.isEmpty else { throw Failure.noPinnedKey }
        return keys
    }

    /// The keys of `list` whose IDs carry one of `prefixes`. The empty list
    /// is no key; any other list must parse.
    static func admitted(_ list: String, prefixes: [String]) throws -> [String: Curve25519.Signing.PublicKey] {
        guard list.trimmingCharacters(in: .whitespacesAndNewlines) != "{}" else { return [:] }
        return try parse(Data(list.utf8)).filter { admits($0.key, prefixes: prefixes) }
    }

    /// A rotation list: a JSON object of 1 to 16 key IDs (1 to 128 of
    /// `A-Z a-z 0-9 . _ : -`) to lowercase 64-hex Ed25519 public keys.
    static func parse(_ data: Data) throws -> [String: Curve25519.Signing.PublicKey] {
        guard data.count <= 16_384, let object = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              (1...16).contains(object.count) else { throw Failure.malformed }
        return try object.reduce(into: [:]) { keys, entry in
            guard SandboxRelease.isIdentifier(entry.key), let bytes = SandboxRelease.lowercaseHex(entry.value),
                  bytes.count == 32, let key = try? Curve25519.Signing.PublicKey(rawRepresentation: bytes) else {
                throw Failure.malformed
            }
            keys[entry.key] = key
        }
    }

    /// `<prefix><n>`: `n` of 1 to 9 digits without a leading zero.
    static func admits(_ keyID: String, prefixes: [String]) -> Bool {
        prefixes.contains { prefix in
            guard keyID.hasPrefix(prefix) else { return false }
            let number = keyID.dropFirst(prefix.count)
            return (1...9).contains(number.count) && number.first != "0"
                && number.utf8.allSatisfy { (48...57).contains($0) }
        }
    }
}
