import CryptoKit
import Foundation
import Testing

@testable import darkbloom

/// Add-on releases as the stubbed Darkbloom Sandbox service offers them:
/// `DarkbloomSandbox.app`, whose command is a fake installer script,
/// zipped, with its manifest signed as the add-on publisher signs one.
enum FakeSandboxRelease {
    /// The add-on's contract fixture `addon-release-v1.json`: a release
    /// manifest as the add-on publisher writes it, signed with the RFC 8032
    /// TEST 1 key under `prod-addon-release-1`.
    enum ContractFixture {
        static let keyID = "prod-addon-release-1"
        static let publicKey = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"
        static let envelope = #"{"version":1,"kind":"addon_release","key_id":"prod-addon-release-1","payload":"eyJ2ZXJzaW9uIjoiMS40LjAiLCJidW5kbGVfaWQiOiJpby5kYXJrYmxvb20uc2FuZGJveCIsInRlYW1faWQiOiJTTERRMkdKNlRMIiwibWluaW11bV9tYWNvcyI6IjI3LjAiLCJhcmNoaXZlIjp7InNoYTI1NiI6IjVmNzBiZjE4YTA4NjAwNzAxNmU5NDhiMDRhZWQzYjgyMTAzYTM2YmVhNDE3NTViNmNkZGZhZjEwYWNlM2M2ZWYiLCJieXRlcyI6NTI0Mjg4MDB9LCJhZ2VudCI6eyJjb2RlX2RpcmVjdG9yeV9zaGEyNTYiOiJjZjRjYTVmMTc2N2ViMDQ5NjViZjc5OWU4YTI5MGRlNWQ5M2JjYWNkZjA1OTRjNTI3MTRmNDFkYTUwODE3YjJhIn0sIndvcmtlcnMiOnsibGludXhfYXJtNjQiOnsiY29kZV9kaXJlY3Rvcnlfc2hhMjU2IjoiYmE0YjJlMTI5Mjk2NDFkMDk5ZGJjMjY0MTRmOTFmZjgyNTEyOTk3YmZkZGE5NjRkYzk2NzI1NmM1ZjE5NmRhOSIsInJ1bnRpbWVfZGlnZXN0IjoiOTczYTIzZGE5NDdhODIzZmYyNGI0ZWJjYzJlOWYwMzZlMWFmYWMwZTQwZjhmODVhNmRlZTUzMzk5NWNkN2U3OSJ9LCJtYWNvc19hcm02NCI6eyJjb2RlX2RpcmVjdG9yeV9zaGEyNTYiOiJkYWZlMDcxOGE1Mjk2ZWJmN2M3ODQzMDIzMmUzYjJlMzY4ODM5NDhmYmM5NGQ0MjhhZDIyYzFmZDU4NGQyZWU5IiwicnVudGltZV9kaWdlc3QiOiI2NTZlYjI1MjJmNDE3ZTcxY2MxNzFhMTZhODBiZDVkNWNiYWQ3YjUxMDBkYjQxNWI2NjkzMTY4MTZlNTBmYjhmIn19fQ==","signature":"WyGBhrkA4CZdYDUkk6T9MxSkIhjq2lQC4WJlJDl1bwl9XfYwleAjv6hpNptlVuvZlOC9HieiezWhQFW4EtysCg=="}"#
        /// RFC 8032 section 7.1, TEST 1: the secret key of `publicKey`.
        static let secretKey = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"
    }

    /// The fixture's key, which signs the releases the tests serve.
    static let signer = try! Curve25519.Signing.PrivateKey(
        rawRepresentation: SandboxRelease.lowercaseHex(ContractFixture.secretKey)!)
    static let keyID = ContractFixture.keyID
    static var keys: [String: Curve25519.Signing.PublicKey] { [keyID: signer.publicKey] }
    /// Stage 1's line for the Mac the tests describe.
    static let mac = "Apple M4 Max, 16 cores, 128 GB memory, macOS 27.0.1; logged in as ada"
    static let describeMac: @Sendable () -> String = { mac }

    /// Stage 2's line once setup verified `version` from `server`.
    static func verified(server: String, version: String = version) -> String {
        "Downloaded \(version) from \(server): its manifest is signed with \(keyID), the archive matches it, and "
            + "the app is that build, signed by Darkbloom (Developer ID team SLDQ2GJ6TL)"
    }

    /// The agent build the served releases name, and the fake signature check reports.
    static let agentHash = String(repeating: "c0de", count: 16)
    static let version = "1.4.0"

    /// A payload as the publisher writes it; `extra` adds members.
    static func payload(version: String = version, archive: Data, archiveBytes: Int64? = nil,
                        agentHash: String = agentHash, minimumMacOS: String = "26.0",
                        teamID: String = SandboxRelease.teamID, extra: String = "") -> Data {
        let digest = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        let worker = #"{"code_directory_sha256":"\#(String(repeating: "ab", count: 32))","#
            + #""runtime_digest":"\#(String(repeating: "cd", count: 32))"}"#
        return Data((#"{"version":"\#(version)","bundle_id":"io.darkbloom.sandbox","team_id":"\#(teamID)","#
            + #""minimum_macos":"\#(minimumMacOS)","archive":{"sha256":"\#(digest)","#
            + #""bytes":\#(archiveBytes ?? Int64(archive.count))},"agent":{"code_directory_sha256":"\#(agentHash)"},"#
            + #""workers":{"linux_arm64":\#(worker),"macos_arm64":\#(worker)}\#(extra)}"#).utf8)
    }

    /// `payload` in a signed envelope, as the publisher writes it.
    static func envelope(_ payload: Data, keyID: String = keyID, signer: Curve25519.Signing.PrivateKey = signer,
                         kind: String = "addon_release") -> Data {
        var message = Data("darkbloom.sandbox.v1\0\(kind)\0\(keyID)\0".utf8)
        message.append(payload)
        let signature = try! signer.signature(for: message)
        return Data((#"{"version":1,"kind":"\#(kind)","key_id":"\#(keyID)","#
            + #""payload":"\#(payload.base64EncodedString())","signature":"\#(signature.base64EncodedString())"}"#).utf8)
    }

    /// `DarkbloomSandbox.app` with `command` as `Contents/MacOS/darkbloom-sandbox`, zipped as the publisher zips it.
    static func archive(command: String) throws -> Data {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("fake-release-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = directory.appendingPathComponent("DarkbloomSandbox.app", isDirectory: true)
        let macOS = app.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let executable = macOS.appendingPathComponent("darkbloom-sandbox")
        try Data(command.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let zip = directory.appendingPathComponent("DarkbloomSandbox.zip")
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-c", "-k", "--keepParent", app.path, zip.path]
        try ditto.run()
        ditto.waitUntilExit()
        guard ditto.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        return try Data(contentsOf: zip)
    }

    /// The stub's routes for a release whose command is `command`: its
    /// manifest at `/v1/addon/install` and its archive.
    static func routes(command: String, version: String = version,
                       envelope: ((Data) -> Data)? = nil) throws -> [String: CoordinatorStub.Reply] {
        let archive = try archive(command: command)
        let signed = envelope?(archive) ?? Self.envelope(payload(version: version, archive: archive))
        return [
            "/v1/addon/install": .init(status: 200, body: signed),
            "/v1/addon/releases/\(version)/DarkbloomSandbox.zip": .init(status: 200, body: archive),
        ]
    }

    /// Serves a release whose command is the fake installer `script`.
    static func serve(_ script: String, version: String = version) throws {
        CoordinatorStub.install(try routes(command: script, version: version))
    }

    /// What the stubbed service serves in each of `SandboxSetupTrustTests`'
    /// scenarios; the app's installer reports a plan.
    static func scenario(_ name: String) throws -> [String: CoordinatorStub.Reply] {
        let command = FakeSandboxInstaller.script(plan: [FakeSandboxInstaller.plan()])
        let archivePath = "/v1/addon/releases/\(version)/DarkbloomSandbox.zip"
        var served = try routes(command: command)
        switch name {
        case "valid":
            break
        case "forged":
            let forger = Curve25519.Signing.PrivateKey()
            served = try routes(command: command) { envelope(payload(archive: $0), signer: forger) }
        case "tampered archive":
            // The same size as the signed archive, one byte changed.
            var archive = try #require(served[archivePath]).body
            archive[archive.count / 2] ^= 0xFF
            served[archivePath] = .init(status: 200, body: archive)
        case "longer archive":
            // The signed archive, then more bytes, without a length to stop at.
            let archive = try #require(served[archivePath]).body
            served[archivePath] = .init(status: 200, body: archive + Data(repeating: 0, count: 1 << 16),
                                        announcesLength: false)
        case "older than installed":
            served["/v1/addon/release"] = served["/v1/addon/install"]
        case "newest installed":
            let older = served["/v1/addon/install"]
            served = try routes(command: command, version: "1.5.0")
            served["/v1/addon/release"] = served["/v1/addon/install"]
            served["/v1/addon/install"] = older
        case "below minimum":
            served = try routes(command: command, version: "1.3.7")
        case "held":
            served["/v1/addon/release"] = served["/v1/addon/install"]
            served["/v1/addon/install"] = .init(status: 409, body: Data())
        case "newer macOS":
            served = try routes(command: command) { envelope(payload(archive: $0, minimumMacOS: "99.0")) }
        default:
            throw CocoaError(.featureUnsupported)
        }
        return served
    }

    /// An installed add-on app of `version` under the add-on's `root`.
    static func installApp(version: String, at root: URL) throws {
        let contents = root.appendingPathComponent("app/DarkbloomSandbox.app/Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleShortVersionString": version], format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
    }

    /// Verifies as setup does, with the fixture key pinned and the app's
    /// signature check replaced: an unpacked app with the add-on's command
    /// reports `agentHash`. A check creates `checks`, when given.
    static func bootstrap(checks: URL? = nil, agentHash: String = agentHash) -> SandboxBootstrap {
        SandboxBootstrap(keys: { keys }, inspectApp: { app in
            if let checks { try? Data((app.path + "\n").utf8).write(to: checks) }
            let command = app.appendingPathComponent("Contents/MacOS/darkbloom-sandbox")
            guard FileManager.default.isExecutableFile(atPath: command.path) else {
                throw SandboxBootstrap.Failure.app("its main executable is not darkbloom-sandbox")
            }
            return agentHash
        })
    }
}
