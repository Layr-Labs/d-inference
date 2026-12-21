import CryptoKit
import Foundation
import ProviderCore
import Security

/// Fetches the add-on release the Darkbloom Sandbox service offers this Mac
/// and verifies it natively before anything from it runs:
///
/// 1. The signed manifest: `GET <server>/v1/addon/install` (the release new
///    Macs install), or `GET <server>/v1/addon/release` (the newest) when the
///    service names none (404); 409 (releases held) stops. Its signature must
///    verify under a key this build pins (`SandboxReleaseKeys`), and it must
///    name Darkbloom Sandbox's app and team.
/// 2. The version: not below `minimumVersion`, nor below the add-on installed
///    here (only the newest release, when it is exactly the installed one, may
///    replace an install pointer older than it).
/// 3. The archive: `DarkbloomSandbox.zip`, downloaded over HTTPS (redirects
///    only to HTTPS), of exactly the manifest's size and SHA-256 before it is
///    unpacked (`ditto`) into a new owner-only directory.
/// 4. The app: a Developer ID signature of the add-on's identity
///    (`AddonPeerPolicy.sandbox`), validated strictly with its nested code,
///    whose code directory hash is the manifest's agent build.
///
/// The CLI then runs only that app's own installer (`SandboxInstaller`),
/// which verifies the manifest again under the keys the app pins.
struct SandboxBootstrap: Sendable {
    /// The oldest add-on release the CLI installs: the oldest the Darkbloom
    /// Sandbox service places work on. Every release from it takes
    /// `--manifest`, `--json-progress`, `--plan` and `--disk`.
    static let minimumVersion = SandboxReleaseVersion("1.3.8")!
    static let downloadTimeout: TimeInterval = 30
    static let archiveName = "DarkbloomSandbox.zip"
    static let appName = "DarkbloomSandbox.app"

    /// The add-on's command in `app`: the installer setup runs, and the main
    /// executable the app's signature must name (`SandboxAppSignature`).
    static func command(in app: URL) -> URL { app.appendingPathComponent("Contents/MacOS/darkbloom-sandbox") }

    /// The keys manifests must be signed with.
    var keys: @Sendable () throws -> [String: Curve25519.Signing.PublicKey] = {
        try SandboxReleaseKeys.pinned(for: BuildEnvironment.current)
    }
    /// Checks the unpacked app's signature and returns its full SHA-256 code
    /// directory hash (lowercase hex).
    var inspectApp: @Sendable (URL) throws -> String = SandboxAppSignature.check

    /// A verified release, unpacked in `directory` (owner-only); `remove()`
    /// deletes it.
    struct Prepared: Sendable {
        let release: SandboxRelease
        /// The service, as the app's installer gets it (`--server`).
        let server: String
        let directory: URL
        /// The manifest's exact bytes, which the app's installer verifies again.
        let manifest: URL
        let app: URL
        /// The app's own command, the add-on's installer.
        var installer: URL { SandboxBootstrap.command(in: app) }

        func remove() { SandboxBootstrap.removeTree(directory) }
    }

    enum Failure: Error, Equatable, CustomStringConvertible {
        case keys(SandboxReleaseKeys.Failure)
        case download(URL, String)
        /// The service holds add-on releases (409) and names none for new Macs.
        case held
        case untrusted(URL)
        case malformed(URL)
        case otherApp(URL)
        case belowMinimum(offered: String, minimum: String)
        /// The release is older than the add-on installed here.
        case olderThanInstalled(installed: String, offered: String)
        case macOSTooOld(version: String, required: String)
        case archiveMismatch
        /// This Mac could not hold the download (a temporary file or directory).
        case localFiles(String)
        case unpack(String)
        case app(String)

        var description: String {
            switch self {
            case .keys(let failure):
                return failure.description
            case .download(let url, let reason):
                return "Could not download \(url.absoluteString): \(reason)."
            case .held:
                return "The Darkbloom Sandbox service holds add-on releases for now: new Macs install once it names "
                    + "one. Try again later."
            case .untrusted(let url):
                return "The add-on release from \(url.absoluteString) is not signed with a Darkbloom Sandbox release "
                    + "key this CLI pins, so setup ran nothing from it."
            case .malformed(let url):
                return "The add-on release manifest from \(url.absoluteString) is unreadable, so setup ran nothing "
                    + "from it."
            case .otherApp(let url):
                return "The add-on release from \(url.absoluteString) is not Darkbloom Sandbox's "
                    + "(\(SandboxRelease.bundleID), team \(SandboxRelease.teamID)), so setup ran nothing from it."
            case .belowMinimum(let offered, let minimum):
                return "The Darkbloom Sandbox service offers add-on \(offered), older than \(minimum), the oldest "
                    + "this CLI installs; setup ran nothing from it."
            case .olderThanInstalled(let installed, let offered):
                return "This Mac runs add-on \(installed), newer than \(offered), the release the Darkbloom Sandbox "
                    + "service offers; setup does not install an older release."
            case .macOSTooOld(let version, let required):
                return "Darkbloom Sandbox \(version) needs macOS \(required) or later."
            case .archiveMismatch:
                return "The downloaded add-on archive does not match its signed release manifest, so setup did not "
                    + "unpack it."
            case .localFiles(let reason):
                return "Could not keep the add-on release in a temporary directory: \(reason)."
            case .unpack(let reason):
                return "Could not unpack the add-on archive: \(reason)."
            case .app(let reason):
                return "The downloaded app is not the signed release's: \(reason). Setup ran nothing from it."
            }
        }

        /// The exit status: 2 when this Mac cannot run the release, as the
        /// add-on's installer says; otherwise 1.
        var exitStatus: Int32 {
            if case .macOSTooOld = self { return 2 }
            return 1
        }

        /// A network failure, which a later run may not meet.
        var isDownload: Bool {
            if case .download = self { return true }
            return false
        }
    }

    /// `server` as the base of the service's URLs: an https URL with a host
    /// and no query, fragment or credentials, without trailing slashes.
    static func serviceURL(server: String) -> URL? {
        guard var components = URLComponents(string: server), components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty, components.query == nil, components.fragment == nil,
              components.user == nil, components.password == nil else { return nil }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path
        return components.url
    }

    /// The release to install for an add-on at `installed` (nil: none), from
    /// the service at `base` (`serviceURL`), verified and unpacked. The caller
    /// removes it.
    func prepare(server base: URL, installed: SandboxReleaseVersion?,
                 macOS: SandboxReleaseVersion = Self.runningMacOS()) async throws -> Prepared {
        let keys: [String: Curve25519.Signing.PublicKey]
        do { keys = try self.keys() } catch let failure as SandboxReleaseKeys.Failure { throw Failure.keys(failure) }
        let (release, envelope) = try await offeredRelease(base, installed: installed, keys: keys)
        guard release.version >= Self.minimumVersion else {
            throw Failure.belowMinimum(offered: release.version.description, minimum: Self.minimumVersion.description)
        }
        guard macOS >= release.minimumMacOS else {
            throw Failure.macOSTooOld(version: release.version.description, required: release.minimumMacOS.description)
        }
        let directory: URL
        do { directory = try Self.privateDirectory() } catch {
            throw Failure.localFiles(error.localizedDescription)
        }
        do {
            let manifest = directory.appendingPathComponent("manifest.json")
            try Self.writePrivate(envelope, to: manifest)
            let archive = directory.appendingPathComponent(Self.archiveName)
            try await Self.download(Self.archiveURL(base, version: release.version), to: archive,
                                    expected: release.archive)
            let app = try Self.unpack(archive, into: directory.appendingPathComponent("download", isDirectory: true))
            let hash: String
            do { hash = try inspectApp(app) } catch let failure as Failure { throw failure } catch {
                throw Failure.app(String(describing: error))
            }
            guard hash == release.agentCodeDirectorySHA256 else {
                throw Failure.app("its code directory hash is not the release's agent build")
            }
            return Prepared(release: release, server: base.absoluteString, directory: directory, manifest: manifest,
                            app: app)
        } catch {
            Self.removeTree(directory)
            throw error
        }
    }

    // MARK: - Manifest

    /// The release the service names for new Macs (else the newest), and its
    /// envelope's bytes. An installed add-on newer than it keeps its version:
    /// only the newest release, when it is the installed one, replaces it.
    private func offeredRelease(_ base: URL, installed: SandboxReleaseVersion?,
                                keys: [String: Curve25519.Signing.PublicKey]) async throws
        -> (SandboxRelease, Data)
    {
        let install = base.appendingPathComponent("v1/addon/install")
        let newest = base.appendingPathComponent("v1/addon/release")
        func newestRelease() async throws -> (release: SandboxRelease, envelope: Data) {
            let envelope = try await Self.requireDocument(newest)
            return (try Self.verify(envelope, from: newest, keys: keys), envelope)
        }
        var offered: (release: SandboxRelease, envelope: Data)
        var offeredIsNewest = false
        switch try await Self.fetchDocument(install) {
        case .document(let envelope):
            offered = (try Self.verify(envelope, from: install, keys: keys), envelope)
        case .status(404):
            offered = try await newestRelease()
            offeredIsNewest = true
        case .status(409):
            throw Failure.held
        case .status(let status):
            throw Failure.download(install, "HTTP \(status)")
        }
        if let installed, installed > offered.release.version {
            let named = offered.release.version
            if !offeredIsNewest { offered = try await newestRelease() }
            guard offered.release.version == installed else {
                throw Failure.olderThanInstalled(installed: installed.description, offered: named.description)
            }
        }
        return (offered.release, offered.envelope)
    }

    private static func verify(_ envelope: Data, from url: URL, keys: [String: Curve25519.Signing.PublicKey]) throws
        -> SandboxRelease
    {
        do {
            return try SandboxRelease.verify(envelope, keys: keys)
        } catch SandboxRelease.Failure.untrusted {
            throw Failure.untrusted(url)
        } catch SandboxRelease.Failure.otherApp {
            throw Failure.otherApp(url)
        } catch {
            throw Failure.malformed(url)
        }
    }

    enum Answer: Equatable {
        case document(Data)
        case status(Int)
    }

    /// A 200's body of at most `SandboxRelease.maxEnvelopeBytes`, or another
    /// status without its body.
    static func fetchDocument(_ url: URL) async throws -> Answer {
        var data = Data()
        let response: URLResponse
        do {
            let (bytes, received) = try await httpsBytes(url)
            response = received
            if (received as? HTTPURLResponse)?.statusCode == 200 {
                let tooLarge = Failure.download(url, "the response is too large")
                guard received.expectedContentLength <= SandboxRelease.maxEnvelopeBytes else { throw tooLarge }
                for try await byte in bytes {
                    data.append(byte)
                    if data.count > SandboxRelease.maxEnvelopeBytes { throw tooLarge }
                }
            }
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.download(url, error.localizedDescription)
        }
        let status = try validate(response, from: url)
        return status == 200 ? .document(data) : .status(status)
    }

    private static func requireDocument(_ url: URL) async throws -> Data {
        switch try await fetchDocument(url) {
        case .document(let data): return data
        case .status(let status): throw Failure.download(url, "HTTP \(status)")
        }
    }

    /// The status of a response that came over https after any redirects.
    static func validate(_ response: URLResponse, from url: URL) throws -> Int {
        guard let http = response as? HTTPURLResponse else { throw Failure.download(url, "no HTTP response") }
        if (300..<400).contains(http.statusCode) {
            throw Failure.download(url, "it redirected to a location that is not https")
        }
        guard http.url?.scheme?.lowercased() == "https" else {
            throw Failure.download(url, "the response did not come over https")
        }
        return http.statusCode
    }

    // MARK: - Archive

    static func archiveURL(_ base: URL, version: SandboxReleaseVersion) -> URL {
        base.appendingPathComponent("v1/addon/releases/\(version)/\(archiveName)")
    }

    /// Streams `url` into `file` (owner-only), stopping past `expected.bytes`;
    /// throws `archiveMismatch` unless size and SHA-256 are the manifest's.
    static func download(_ url: URL, to file: URL, expected: SandboxRelease.Archive) async throws {
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let handle = try? FileHandle(forWritingTo: file) else {
            throw Failure.localFiles("could not write \(file.path)")
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        var written: Int64 = 0
        do {
            let (bytes, response) = try await httpsBytes(url)
            let status = try validate(response, from: url)
            guard status == 200 else { throw Failure.download(url, "HTTP \(status)") }
            guard response.expectedContentLength <= expected.bytes else { throw Failure.archiveMismatch }
            var buffer: [UInt8] = []
            buffer.reserveCapacity(1 << 16)
            func flush() throws {
                hasher.update(data: buffer)
                try handle.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
            for try await byte in bytes {
                written += 1
                guard written <= expected.bytes else { throw Failure.archiveMismatch }
                buffer.append(byte)
                if buffer.count == 1 << 16 { try flush() }
            }
            try flush()
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.download(url, error.localizedDescription)
        }
        let digest = hasher.finalize().hexString
        guard written == expected.bytes, digest == expected.sha256 else { throw Failure.archiveMismatch }
    }

    /// Unpacks `archive` (verified) with `ditto` into `destination`; returns
    /// the app it holds.
    private static func unpack(_ archive: URL, into destination: URL) throws -> URL {
        let result: SecurityCommandResult
        do {
            result = try SecurityCommandRunner.bounded(timeout: 300, outputLimit: 1 << 16)
                .run("/usr/bin/ditto", ["-x", "-k", archive.path, destination.path])
        } catch {
            throw Failure.unpack(String(describing: error))
        }
        guard result.terminationStatus == 0 else {
            throw Failure.unpack("ditto exited with status \(result.terminationStatus)")
        }
        let app = destination.appendingPathComponent(appName, isDirectory: true)
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: app.path, isDirectory: &directory), directory.boolValue else {
            throw Failure.unpack("the archive holds no \(appName)")
        }
        return app
    }

    // MARK: - Files

    static func runningMacOS() -> SandboxReleaseVersion {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return SandboxReleaseVersion("\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
            ?? SandboxReleaseVersion("0")!
    }

    /// A new directory only this user can enter, under the per-user temporary
    /// directory: `mkdtemp(3)` creates it with mode 0700 in one step.
    static func privateDirectory() throws -> URL {
        let template = FileManager.default.temporaryDirectory
            .appendingPathComponent("darkbloom-sandbox-setup-XXXXXXXX").path
        var name = Array(template.utf8CString)
        guard mkdtemp(&name) != nil else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return URL(fileURLWithPath: String(cString: name), isDirectory: true)
    }

    private static func writePrivate(_ data: Data, to file: URL) throws {
        guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
        else { throw Failure.localFiles("could not write \(file.path)") }
    }

    /// Removes `directory`, also when the unpacked archive locked or
    /// restricted some of its files.
    private static func removeTree(_ directory: URL) {
        guard (try? FileManager.default.removeItem(at: directory)) == nil,
              FileManager.default.fileExists(atPath: directory.path) else { return }
        let runner = SecurityCommandRunner.bounded(timeout: 30)
        _ = try? runner.run("/usr/bin/chflags", ["-R", "nouchg,nouappnd", directory.path])
        _ = try? runner.run("/bin/chmod", ["-R", "-N", directory.path])
        _ = try? runner.run("/bin/chmod", ["-R", "u+rwX", directory.path])
        try? FileManager.default.removeItem(at: directory)
    }

    /// Requests `url` uncached, as this CLI, following redirects only to
    /// https; every request setup makes goes through here.
    private static func httpsBytes(_ url: URL) async throws -> (URLSession.AsyncBytes, URLResponse) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: downloadTimeout)
        request.setValue("\(BuildEnvironment.current.cliName)/\(ProviderCore.version)",
                         forHTTPHeaderField: "User-Agent")
        return try await URLSession.shared.bytes(for: request, delegate: HTTPSRedirectsOnly())
    }

    /// Follows a redirect only to another https URL.
    private final class HTTPSRedirectsOnly: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            request.url?.scheme?.lowercased() == "https" ? request : nil
        }
    }
}

/// The add-on app's code signature, checked as the add-on checks a release
/// it installs: a Developer ID application of `AddonPeerPolicy.sandbox`,
/// validated strictly in every architecture with its nested code, whose main
/// executable is the add-on's command.
enum SandboxAppSignature {
    /// `kSecCodeInfoCdHashesFull` (a private header's key) and
    /// `kSecCodeSignatureHashSHA256`.
    private static let cdHashesFull = "cdhashes-full"
    private static let sha256DigestType = 2

    /// The app's full SHA-256 code directory hash (lowercase hex).
    static func check(_ app: URL) throws -> String {
        let identity = AddonPeerPolicy.sandbox
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(identity.requirement as CFString, [], &requirement) == errSecSuccess,
              let requirement else { throw SandboxBootstrap.Failure.app("it is not signed code") }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        var errors: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &errors)
        guard status == errSecSuccess else {
            let reason = errors?.takeRetainedValue().localizedDescription ?? "OSStatus \(status)"
            throw SandboxBootstrap.Failure.app("its code signature fails (\(reason))")
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let values = information as? [String: Any],
              values[kSecCodeInfoTeamIdentifier as String] as? String == identity.teamID,
              values[kSecCodeInfoIdentifier as String] as? String == identity.identifier else {
            throw SandboxBootstrap.Failure.app("it is not signed as \(identity.identifier) by team \(identity.teamID)")
        }
        let executable = SandboxBootstrap.command(in: app).resolvingSymlinksInPath()
        guard (values[kSecCodeInfoMainExecutable as String] as? URL)?.resolvingSymlinksInPath() == executable else {
            throw SandboxBootstrap.Failure.app("its main executable is not darkbloom-sandbox")
        }
        guard let hashes = values[cdHashesFull] as? [Int: Data], let hash = hashes[sha256DigestType], hash.count == 32
        else { throw SandboxBootstrap.Failure.app("it has no SHA-256 code directory") }
        return hash.hexString
    }
}
