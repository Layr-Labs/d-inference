import ArgumentParser
import CryptoKit
import Foundation
import ProviderCore
import Testing

@testable import darkbloom

/// What `darkbloom sandbox setup` runs: only the app of an add-on release it
/// verified itself, never a script the service serves.
@Suite("darkbloom sandbox setup verifies the release it runs")
struct SandboxSetupTrustTests {
    /// A script that names every installer option, as an installer does, and
    /// leaves a mark when it runs.
    static let servedScript = """
        #!/bin/sh
        # Takes --json-progress, --plan and --disk.
        touch "$DARKBLOOM_SANDBOX_ROOT.script-ran"
        exit 1
        """

    @Test("no setup path downloads or runs a script the service serves: first setup, repair, rerun with its plan")
    func neverRunsAServedScript() async throws {
        for state in ["fresh", "repair", "rerun"] {
            let result = try await #require(processExitsWith: .success, observing: [\.standardOutputContent]) {
                [state = state as String] in
                let sandbox = try CLICommandSandbox.enter(autoRestart: false)
                defer { sandbox.remove() }
                switch state {
                case "repair":
                    try FakeSandboxAddon.install(.current(status: SandboxFixtures.error), at: sandbox.sandboxAddonRoot)
                case "rerun":
                    try FakeSandboxAddon.install(.current(status: SandboxFixtures.ready(linux: 1, macOS: 0)),
                                                 at: sandbox.sandboxAddonRoot)
                default:
                    break
                }
                CoordinatorStub.install(["/install.sh": .init(status: 200, body: Data(Self.servedScript.utf8))])
                do {
                    try await SandboxSetupFlow(options: SandboxSetupOptions(server: "https://sandbox.invalid"),
                                               confirmed: true, addon: .live(), interactiveInput: false,
                                               terminal: false, color: false,
                                               probe: { _ in .mac(cores: 16, memoryGiB: 128) },
                                               waitlist: .approved).run()
                } catch {}
                let mark = sandbox.sandboxAddonRoot.path + ".script-ran"
                let asked = CoordinatorStub.requests.contains { $0.url?.path == "/install.sh" }
                print("== \(state): ran \(FileManager.default.fileExists(atPath: mark)), requested \(asked)")
            }
            let output = decodedText(result.standardOutputContent)
            #expect(output.contains("== \(state): ran false, requested false\n"), "\(state)")
        }
    }

    // MARK: - The signed manifest

    @Test("the add-on's contract fixture verifies under its key, and setup reads it as the add-on does")
    func contractFixture() throws {
        let fixture = FakeSandboxRelease.ContractFixture.self
        let key = try Curve25519.Signing.PublicKey(
            rawRepresentation: #require(SandboxRelease.lowercaseHex(fixture.publicKey)))
        let release = try SandboxRelease.verify(Data(fixture.envelope.utf8), keys: [fixture.keyID: key])
        #expect(release.version.description == "1.4.0")
        #expect(release.minimumMacOS.description == "27.0")
        #expect(release.archive == .init(sha256: "5f70bf18a086007016e948b04aed3b82103a36bea41755b6cddfaf10ace3c6ef",
                                         bytes: 52_428_800))
        #expect(release.agentCodeDirectorySHA256 == "cf4ca5f1767eb04965bf799e8a290de5d93bcacdf0594c52714f41da50817b2a")
        #expect(release.keyID == "prod-addon-release-1")
        // The secret key the tests sign with is the fixture's.
        #expect(FakeSandboxRelease.signer.publicKey.rawRepresentation == key.rawRepresentation)
    }

    @Test("a manifest whose signature does not verify under a pinned key is refused")
    func untrusted() throws {
        let fixture = FakeSandboxRelease.ContractFixture.envelope
        let keys = FakeSandboxRelease.keys
        let payload = try #require(fixture.firstRange(of: #""payload":"eyJ2"#))
        let signature = try #require(fixture.firstRange(of: #""signature":"Wy"#))
        let changed = [
            // One payload byte.
            fixture.replacingCharacters(in: payload, with: #""payload":"eyJ3"#),
            fixture.replacingCharacters(in: signature, with: #""signature":"Wz"#),
        ]
        for envelope in changed {
            #expect(throws: SandboxRelease.Failure.untrusted) {
                try SandboxRelease.verify(Data(envelope.utf8), keys: keys)
            }
        }
        let other = Curve25519.Signing.PrivateKey().publicKey
        for keys in [[FakeSandboxRelease.keyID: other], ["prod-addon-release-2": FakeSandboxRelease.signer.publicKey],
                     [:]] {
            #expect(throws: SandboxRelease.Failure.untrusted) {
                try SandboxRelease.verify(Data(fixture.utf8), keys: keys)
            }
        }
    }

    @Test("a signed manifest of another kind, shape or app is refused")
    func malformed() throws {
        let archive = Data("zip".utf8)
        let payload = FakeSandboxRelease.payload(archive: archive)
        let keys = FakeSandboxRelease.keys
        #expect(try SandboxRelease.verify(FakeSandboxRelease.envelope(payload), keys: keys).version.description
            == FakeSandboxRelease.version)
        func signed(_ payload: Data) -> Data { FakeSandboxRelease.envelope(payload) }
        func edited(_ from: String, _ to: String) -> Data {
            Data(String(decoding: signed(payload), as: UTF8.self).replacingOccurrences(of: from, with: to).utf8)
        }
        let refused: [(Data, SandboxRelease.Failure)] = [
            (FakeSandboxRelease.envelope(payload, kind: "addon_install"), .malformed),
            (signed(FakeSandboxRelease.payload(archive: archive, extra: #","script":"x""#)), .malformed),
            (signed(FakeSandboxRelease.payload(version: "1.04.0", archive: archive)), .malformed),
            (signed(FakeSandboxRelease.payload(archive: archive, archiveBytes: 0)), .malformed),
            (signed(FakeSandboxRelease.payload(archive: archive, agentHash: "c0de")), .malformed),
            (signed(FakeSandboxRelease.payload(archive: archive, teamID: "ABCDE12345")), .otherApp),
            (edited(#""version":1,"#, #""version":1,"extra":true,"#), .malformed),
            (edited(#""version":1,"#, #""version":true,"#), .malformed),
            (Data(repeating: 0x20, count: SandboxRelease.maxEnvelopeBytes + 1), .malformed),
        ]
        for (envelope, failure) in refused {
            #expect(throws: failure) { try SandboxRelease.verify(envelope, keys: keys) }
        }
    }

    // MARK: - Setup against a served release

    /// Setup with `--yes` against what `scenario` serves (`FakeSandboxRelease.scenario`), on a Mac in `state` (`new`,
    /// `repair`: its add-on reports an error, `set up`: it runs), with the add-on app at `installed`, if any. Prints
    /// setup's exit, the paths it requested, whether it checked an unpacked app and what of the release ran.
    private static func setup(_ scenario: String, state: String = "new", installed: String? = nil,
                              agentHash: String = FakeSandboxRelease.agentHash) async throws
        -> (output: String, errors: String)
    {
        let result = try await #require(
            processExitsWith: .success, observing: [\.standardOutputContent, \.standardErrorContent]
        ) { [scenario = scenario as String, state = state as String, installed = installed as String?,
             agentHash = agentHash as String] in
            let sandbox = try CLICommandSandbox.enter(autoRestart: false)
            defer { sandbox.remove() }
            let root = sandbox.sandboxAddonRoot
            switch state {
            case "repair":
                try FakeSandboxAddon.install(.current(status: SandboxFixtures.error), at: root)
            case "set up":
                try FakeSandboxAddon.install(.current(status: SandboxFixtures.ready(linux: 1, macOS: 0)), at: root)
            default:
                break
            }
            if let installed { try FakeSandboxRelease.installApp(version: installed, at: root) }
            CoordinatorStub.install(try FakeSandboxRelease.scenario(scenario))
            let checks = root.appendingPathExtension("checks")
            print("== OUTPUT")
            do {
                try await SandboxSetupFlow(options: SandboxSetupOptions(server: "https://sandbox.invalid"),
                                           confirmed: true, addon: .live(), interactiveInput: false,
                                           terminal: false, color: false,
                                           probe: { _ in .mac(cores: 16, memoryGiB: 128) }, waitlist: .approved,
                                           bootstrap: FakeSandboxRelease.bootstrap(checks: checks, agentHash: agentHash),
                                           describeMac: FakeSandboxRelease.describeMac).run()
                print("== exit 0")
            } catch let code as ExitCode {
                print("== exit \(code.rawValue)")
            }
            print("requests \(CoordinatorStub.requests.compactMap { $0.url?.path })")
            print("checked app \(FileManager.default.fileExists(atPath: checks.path))")
            for file in ["bootstrap-arguments", "manifest-seen", "plan-arguments", "installer-arguments"] {
                let url = root.appendingPathComponent(file)
                print("\(file): " + ((try? String(contentsOf: url, encoding: .utf8))?
                    .replacingOccurrences(of: "\n", with: " ") ?? "none"))
            }
        }
        return (decodedText(result.standardOutputContent), decodedText(result.standardErrorContent))
    }

    private static let ranNothing = """
        checked app false
        bootstrap-arguments: none
        manifest-seen: none
        plan-arguments: none
        installer-arguments: none

        """

    @Test("a verified release: setup runs its app's installer with the manifest it verified, for the plan and the install")
    func verifiedRelease() async throws {
        let (output, _) = try await Self.setup("valid")
        #expect(output.contains("""
            == exit 0
            requests ["/v1/addon/install", "/v1/addon/releases/1.4.0/DarkbloomSandbox.zip"]
            checked app true
            bootstrap-arguments: install --manifest --server https://sandbox.invalid \("")
            manifest-seen: {"version":1,"kind":"addon_release","key_id":"prod-addon-release-1","payload":"
            """))
        #expect(output.hasSuffix("""
            plan-arguments: --plan --json-progress \("")
            installer-arguments: --json-progress --yes \("")

            """))
        #expect(output.contains("""
              ✓ Verifying release
                \(FakeSandboxRelease.verified(server: "https://sandbox.invalid"))
            """))
    }

    @Test("a release signed with a key this CLI does not pin runs nothing: not its plan, install or rerun")
    func forgedRelease() async throws {
        let refusal = "The add-on release from https://sandbox.invalid/v1/addon/install is not signed with a "
            + "Darkbloom Sandbox release key this CLI pins, so setup ran nothing from it."
        for state in ["new", "repair"] {
            let (output, errors) = try await Self.setup("forged", state: state)
            #expect(errors.contains(refusal + " Nothing changed."), "\(state)")
            #expect(output.hasSuffix("== exit 1\nrequests [\"/v1/addon/install\"]\n" + Self.ranNothing), "\(state)")
        }
        // On a Mac that is set up, setup only reports, and says why it could not check the plan.
        let (output, _) = try await Self.setup("forged", state: "set up")
        #expect(output.hasSuffix("Could not check whether this Mac now fits other slot counts: \(refusal)\n"
            + "== exit 0\nrequests [\"/v1/addon/install\"]\n" + Self.ranNothing))
    }

    @Test("an archive that does not match its signed manifest, or runs past its signed size, is never unpacked or run")
    func tamperedArchive() async throws {
        for scenario in ["tampered archive", "longer archive"] {
            let (output, errors) = try await Self.setup(scenario)
            #expect(errors.contains("The downloaded add-on archive does not match its signed release manifest, so "
                + "setup did not unpack it. Nothing changed."), "\(scenario)")
            #expect(output.hasSuffix("== exit 1\nrequests [\"/v1/addon/install\", "
                + "\"/v1/addon/releases/1.4.0/DarkbloomSandbox.zip\"]\n" + Self.ranNothing), "\(scenario)")
        }
    }

    @Test("an archive longer than its signed size stops while it streams, or at its announced length")
    func archiveSizeCap() async throws {
        let result = try await #require(processExitsWith: .success, observing: [\.standardOutputContent]) {
            _ = try CLICommandSandbox.enter(autoRestart: false)
            let url = try #require(URL(string: "https://sandbox.invalid/v1/addon/releases/1.4.0/DarkbloomSandbox.zip"))
            let signed = Data(repeating: 0x41, count: 1_000)
            let expected = SandboxRelease.Archive(sha256: SHA256.hash(data: signed).hexString, bytes: 1_000)
            let longer = signed + Data(repeating: 0x42, count: 1 << 20)
            for (body, announced) in [(longer, false), (longer, true), (signed, false)] {
                CoordinatorStub.install([url.path: .init(status: 200, body: body, announcesLength: announced)])
                let directory = try SandboxBootstrap.privateDirectory()
                defer { try? FileManager.default.removeItem(at: directory) }
                let file = directory.appendingPathComponent("DarkbloomSandbox.zip")
                let label = "\(body.count) bytes, length \(announced ? "announced" : "unannounced")"
                do {
                    try await SandboxBootstrap.download(url, to: file, expected: expected)
                    print("\(label): accepted")
                } catch {
                    let kept = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int ?? -1
                    print("\(label): \(error) Kept at most the signed size: \(kept <= 1_000).")
                }
            }
        }
        let refusal = "The downloaded add-on archive does not match its signed release manifest, so setup did not "
            + "unpack it. Kept at most the signed size: true."
        #expect(decodedText(result.standardOutputContent).hasSuffix("""
            1049576 bytes, length unannounced: \(refusal)
            1049576 bytes, length announced: \(refusal)
            1000 bytes, length unannounced: accepted

            """))
    }

    @Test("an unpacked app that is not the manifest's agent build runs nothing")
    func otherBuild() async throws {
        let (output, errors) = try await Self.setup("valid", agentHash: String(repeating: "ba", count: 32))
        #expect(errors.contains("The downloaded app is not the signed release's: its code directory hash is not the "
            + "release's agent build. Setup ran nothing from it. Nothing changed."))
        #expect(output.hasSuffix("""
            == exit 1
            requests ["/v1/addon/install", "/v1/addon/releases/1.4.0/DarkbloomSandbox.zip"]
            checked app true
            bootstrap-arguments: none
            manifest-seen: none
            plan-arguments: none
            installer-arguments: none

            """))
    }

    @Test("setup never installs a release older than the add-on here, nor one below the oldest it installs")
    func downgrade() async throws {
        let (older, olderErrors) = try await Self.setup("older than installed", installed: "1.5.0")
        #expect(olderErrors.contains("This Mac runs add-on 1.5.0, newer than 1.4.0, the release the Darkbloom "
            + "Sandbox service offers; setup does not install an older release. Nothing changed."))
        #expect(older.hasSuffix("== exit 1\nrequests [\"/v1/addon/install\", \"/v1/addon/release\"]\n"
            + Self.ranNothing))
        // The newest release, when it is the one installed here, installs again (a repair).
        let (newest, _) = try await Self.setup("newest installed", installed: "1.5.0")
        #expect(newest.contains("== exit 0\nrequests [\"/v1/addon/install\", \"/v1/addon/release\", "
            + "\"/v1/addon/releases/1.5.0/DarkbloomSandbox.zip\"]\nchecked app true\n"))
        let (old, oldErrors) = try await Self.setup("below minimum")
        #expect(oldErrors.contains("The Darkbloom Sandbox service offers add-on 1.3.7, older than 1.3.8, the oldest "
            + "this CLI installs; setup ran nothing from it. Nothing changed."))
        #expect(old.hasSuffix("== exit 1\nrequests [\"/v1/addon/install\"]\n" + Self.ranNothing))
    }

    @Test("held releases (409) stop setup; a release for a newer macOS exits 2 before its archive is fetched")
    func heldOrTooNew() async throws {
        let (held, heldErrors) = try await Self.setup("held")
        #expect(heldErrors.contains("The Darkbloom Sandbox service holds add-on releases for now: new Macs install "
            + "once it names one. Try again later. Nothing changed."))
        #expect(held.hasSuffix("== exit 1\nrequests [\"/v1/addon/install\"]\n" + Self.ranNothing))
        let (newer, newerErrors) = try await Self.setup("newer macOS")
        #expect(newerErrors.contains("Darkbloom Sandbox 1.4.0 needs macOS 99.0 or later. Nothing changed."))
        #expect(newer.hasSuffix("== exit 2\nrequests [\"/v1/addon/install\"]\n" + Self.ranNothing))
    }

    @Test("without a pinned release key setup refuses before it requests anything")
    func noPinnedKey() async throws {
        let result = try await #require(processExitsWith: .failure, observing: [\.standardErrorContent]) {
            _ = try CLICommandSandbox.enter(autoRestart: false)
            CoordinatorStub.install(try FakeSandboxRelease.scenario("valid"))
            await exitWithCommandStatus {
                defer { FileHandle.standardError.write(Data("requests \(CoordinatorStub.requests.count)\n".utf8)) }
                let unpinned = SandboxBootstrap(keys: {
                    try SandboxReleaseKeys.pinned(for: .prod, production: "{}", development: "{}")
                }, inspectApp: FakeSandboxRelease.bootstrap().inspectApp)
                try await SandboxSetupFlow(options: SandboxSetupOptions(server: "https://sandbox.invalid"),
                                           confirmed: true, addon: .live(), interactiveInput: false,
                                           terminal: false, color: false,
                                           probe: { _ in .mac(cores: 16, memoryGiB: 128) }, waitlist: .approved,
                                           bootstrap: unpinned, describeMac: FakeSandboxRelease.describeMac).run()
            }
        }
        let errors = decodedText(result.standardErrorContent)
        #expect(errors.contains(SandboxReleaseKeys.Failure.noPinnedKey.description + " Nothing changed.\n"))
        #expect(errors.hasSuffix("requests 0\n"))
    }

    // MARK: - The app's signature

    @Test("an unsigned app, or one signed by another developer, fails the add-on's signature check")
    func appSignature() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("unsigned-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = directory.appendingPathComponent("DarkbloomSandbox.app", isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: macOS.appendingPathComponent("darkbloom-sandbox"))
        #expect(throws: SandboxBootstrap.Failure.self) { try SandboxAppSignature.check(app) }
        let apple = URL(fileURLWithPath: "/System/Applications/Calculator.app", isDirectory: true)
        if FileManager.default.fileExists(atPath: apple.path) {
            #expect(throws: SandboxBootstrap.Failure.self) { try SandboxAppSignature.check(apple) }
        }
    }
}

/// The add-on release keys this build pins, and the rules for its lists.
@Suite("darkbloom sandbox setup's pinned add-on release keys")
struct SandboxReleaseKeysTests {
    /// Every key the tests sign with or name: a key anyone with this
    /// repository can sign with.
    static var testKeys: Set<String> {
        SandboxReleaseKeys.publishedTestKeys.union([
            FakeSandboxRelease.ContractFixture.publicKey, FakeSandboxRelease.signer.publicKey.rawRepresentation.hexString,
            testKey.publicKey.rawRepresentation.hexString,
        ])
    }

    /// The release gate: a build whose production list is still empty, or
    /// names a key the tests sign with or a published test key, cannot verify
    /// a production release, so it must not ship.
    @Test("production's add-on release keys are pinned")
    func productionPinned() throws {
        let keys = try SandboxReleaseKeys.pinned(for: .prod)
        #expect(!keys.isEmpty)
        #expect(keys.keys.allSatisfy { SandboxReleaseKeys.admits($0, prefixes: SandboxReleaseKeys.productionPrefixes) })
        #expect(try SandboxReleaseKeys.parse(Data(SandboxReleaseKeys.production.utf8)).count == keys.count)
        for (keyID, key) in keys {
            #expect(!Self.testKeys.contains(key.rawRepresentation.hexString), "\(keyID) is a test key")
        }
        for key in Self.testKeys {
            #expect(!SandboxReleaseKeys.production.lowercased().contains(key), "\(key)")
        }
    }

    /// A key no test vector publishes, derived here so no list in this file
    /// can be pasted as production's.
    static let testKey = try! Curve25519.Signing.PrivateKey(
        rawRepresentation: Data(SHA256.hash(data: Data("darkbloom sandbox release keys tests".utf8))))

    static func list(_ keyID: String, _ key: Curve25519.Signing.PublicKey = testKey.publicKey) -> String {
        #"{"\#(keyID)":"\#(key.rawRepresentation.hexString)"}"#
    }

    @Test("a key list parses as the add-on's release-keys.json does; anything else is refused")
    func parsing() throws {
        let keys = try SandboxReleaseKeys.parse(Data(Self.list("prod-addon-release-1").utf8))
        #expect(keys["prod-addon-release-1"]?.rawRepresentation == Self.testKey.publicKey.rawRepresentation)
        let key = Self.testKey.publicKey.rawRepresentation.hexString
        let seventeen = "{" + (1...17).map { #""prod-addon-release-\#($0)":"\#(key)""# }.joined(separator: ",") + "}"
        for refused in ["{}", "[]", "", seventeen, #"{"prod-addon-release-1":"\#(key.uppercased())"}"#,
                        #"{"prod-addon-release-1":"\#(key.dropLast(2))"}"#, #"{"prod-addon-release-1":1}"#,
                        #"{"prod addon":"\#(key)"}"#] {
            #expect(throws: SandboxReleaseKeys.Failure.malformed, "\(refused)") {
                try SandboxReleaseKeys.parse(Data(refused.utf8))
            }
        }
        #expect(try SandboxReleaseKeys.admitted(" {} ", prefixes: SandboxReleaseKeys.productionPrefixes).isEmpty)
    }

    @Test("a build takes only its environments' key IDs: production's in every build, development's in dev and staging")
    func environments() throws {
        let prefixes = SandboxReleaseKeys.productionPrefixes
        for admitted in ["prod-addon-release-1", "prod-k8s-addon-release-2", "prod-addon-release-123456789"] {
            #expect(SandboxReleaseKeys.admits(admitted, prefixes: prefixes), "\(admitted)")
        }
        for refused in ["prod-addon-release-0", "prod-addon-release-01", "prod-addon-release-1234567890",
                        "prod-addon-release-", "prod-addon-release-1a", "dev-addon-release-1", "addon-release-1"] {
            #expect(!SandboxReleaseKeys.admits(refused, prefixes: prefixes), "\(refused)")
        }
        let production = Self.list("prod-addon-release-1")
        let development = Self.list("dev-k8s-addon-release-1")
        // A development key in production's list is not admitted.
        #expect(throws: SandboxReleaseKeys.Failure.noPinnedKey) {
            try SandboxReleaseKeys.pinned(for: .prod, production: development, development: "{}")
        }
        for environment in [BuildEnvironment.prod, .pentest] {
            #expect(throws: SandboxReleaseKeys.Failure.noPinnedKey) {
                try SandboxReleaseKeys.pinned(for: environment, production: "{}", development: development)
            }
            #expect(try SandboxReleaseKeys.pinned(for: environment, production: production,
                                                  development: development).keys.sorted() == ["prod-addon-release-1"])
        }
        for environment in [BuildEnvironment.dev, .staging] {
            #expect(try SandboxReleaseKeys.pinned(for: environment, production: production,
                                                  development: development).keys.sorted()
                == ["dev-k8s-addon-release-1", "prod-addon-release-1"])
        }
        #expect(throws: SandboxReleaseKeys.Failure.malformed) {
            try SandboxReleaseKeys.pinned(for: .dev, production: "{", development: "{}")
        }
    }

    @Test("a list that names a published test key pins nothing; each listed key is the RFC 8032 vector's")
    func publishedTestKeys() throws {
        // RFC 8032, section 7.1: TEST 1, 2, 3, 1024 and SHA(abc), secret keys.
        let secrets = [
            "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
            "4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
            "c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7",
            "f5e5767cf153319517630f226876b86c8160cc583bc013744c6bf255f5cc0ee5",
            "833fe62409237b9d62ec77587520911e9a759cec1d19755b7da901b96dca3d42",
        ]
        let derived = try secrets.map {
            try Curve25519.Signing.PrivateKey(rawRepresentation: #require(SandboxRelease.lowercaseHex($0)))
                .publicKey.rawRepresentation.hexString
        }
        #expect(Set(derived) == SandboxReleaseKeys.publishedTestKeys)
        #expect(SandboxReleaseKeys.publishedTestKeys.contains(FakeSandboxRelease.ContractFixture.publicKey))
        for key in SandboxReleaseKeys.publishedTestKeys {
            let named = #"{"prod-addon-release-1":"\#(Self.testKey.publicKey.rawRepresentation.hexString)","#
                + #""prod-addon-release-2":"\#(key)"}"#
            for environment in BuildEnvironment.allCases {
                #expect(throws: SandboxReleaseKeys.Failure.publishedTestKey) {
                    try SandboxReleaseKeys.pinned(for: environment, production: named, development: "{}")
                }
            }
            // Development's list too, in the builds that read it.
            #expect(throws: SandboxReleaseKeys.Failure.publishedTestKey) {
                try SandboxReleaseKeys.pinned(for: .dev, production: Self.list("prod-addon-release-1"),
                                              development: #"{"dev-addon-release-1":"\#(key)"}"#)
            }
        }
    }

    @Test("setup's default verification uses this build's pinned keys and the real signature check")
    func defaultWiring() throws {
        let flow = SandboxSetupFlow(options: SandboxSetupOptions(), confirmed: false, addon: .live(),
                                    interactiveInput: false, terminal: false, color: false)
        func pinned(_ keys: () throws -> [String: Curve25519.Signing.PublicKey]) -> String {
            do {
                return try keys().mapValues { $0.rawRepresentation.hexString }.sorted { $0.key < $1.key }.description
            } catch {
                return "\(error)"
            }
        }
        #expect(pinned(flow.bootstrap.keys) == pinned { try SandboxReleaseKeys.pinned(for: BuildEnvironment.current) })
        #expect(pinned(SandboxBootstrap().keys) == pinned(flow.bootstrap.keys))
        // An app the fake check passes (its command is executable), the real one refuses: it is unsigned.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("unsigned-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = directory.appendingPathComponent("DarkbloomSandbox.app", isDirectory: true)
        let command = SandboxBootstrap.command(in: app)
        try FileManager.default.createDirectory(at: command.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data("#!/bin/sh\n".utf8).write(to: command)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
        #expect(try FakeSandboxRelease.bootstrap().inspectApp(app) == FakeSandboxRelease.agentHash)
        #expect(throws: SandboxBootstrap.Failure.self) { try flow.bootstrap.inspectApp(app) }
        #expect(throws: SandboxBootstrap.Failure.self) { try SandboxBootstrap().inspectApp(app) }
    }
}
