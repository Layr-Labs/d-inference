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
/// installs nothing. A list that names a published test key
/// (`publishedTestKeys`) is refused the same way. `SandboxReleaseKeysTests`
/// fails while production's list pins no admitted key, or pins a test key,
/// so no build ships without Darkbloom's keys.
enum SandboxReleaseKeys {
    /// Production's release keys (`prod-addon-release-<n>`,
    /// `prod-k8s-addon-release-<n>`).
    ///
    /// PLACEHOLDER: production's add-on release keys are not filled in yet.
    /// An operator fills this list by the procedure in
    /// `docs/operations/provider-release.md`, "Darkbloom Sandbox add-on release
    /// keys", from the production add-on's own pinned list.
    static let production = #"{}"#

    /// Development's release keys (`dev-addon-release-<n>`,
    /// `dev-k8s-addon-release-<n>`, `dev-vm-addon-release-<n>`). None is
    /// pinned: a dev or staging build installs production's releases only.
    static let development = #"{}"#

    static let productionPrefixes = ["prod-addon-release-", "prod-k8s-addon-release-"]
    static let developmentPrefixes = ["dev-addon-release-", "dev-k8s-addon-release-", "dev-vm-addon-release-"]

    /// Ed25519 public keys whose secret keys are published (RFC 8032, section
    /// 7.1: TEST 1, TEST 2, TEST 3, TEST 1024 and TEST SHA(abc)). Anyone can
    /// sign with them, so a list that names one pins nothing.
    static let publishedTestKeys: Set<String> = [
        "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a",
        "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c",
        "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025",
        "278117fc144c72340f67d0f2316e8386ceffbf2b2428c9c51fef7c597f1d426e",
        "ec172b93ad5e563bf4932c70e1245034c35467ef2efd4d64ebf819683467e2bf",
    ]

    enum Failure: Error, Equatable, CustomStringConvertible {
        /// The build's lists admit no key.
        case noPinnedKey
        /// A list is not a rotation list of Ed25519 keys.
        case malformed
        /// A list names a key whose secret key is published.
        case publishedTestKey

        var description: String {
            switch self {
            case .noPinnedKey:
                return "This build of \(Sandbox.cli) has no pinned add-on release key, so it cannot verify a "
                    + "Darkbloom Sandbox release; setup installs and runs nothing. Update \(Sandbox.cli) to a release "
                    + "that pins one."
            case .malformed:
                return "This build of \(Sandbox.cli) has an unreadable add-on release key list; setup installs and "
                    + "runs nothing."
            case .publishedTestKey:
                return "This build of \(Sandbox.cli) pins a published test key as an add-on release key, so it cannot "
                    + "verify a Darkbloom Sandbox release; setup installs and runs nothing. Update \(Sandbox.cli) to a "
                    + "release that pins Darkbloom's keys."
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
    /// is no key; any other list must parse and name no published test key.
    static func admitted(_ list: String, prefixes: [String]) throws -> [String: Curve25519.Signing.PublicKey] {
        guard list.trimmingCharacters(in: .whitespacesAndNewlines) != "{}" else { return [:] }
        let keys = try parse(Data(list.utf8))
        guard keys.values.allSatisfy({ !publishedTestKeys.contains($0.rawRepresentation.hexString) }) else {
            throw Failure.publishedTestKey
        }
        return keys.filter { admits($0.key, prefixes: prefixes) }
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
