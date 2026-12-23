import Darwin
import Foundation
import Testing
@testable import ProviderCore

@Test func sipStatusParserRecognizesEnabledDisabledAndCustomOutput() {
    #expect(SIPStatusParser.parse("System Integrity Protection status: enabled.\n") == .enabled)
    #expect(SIPStatusParser.parse("System Integrity Protection status: disabled.\n") == .disabled)

    let custom = """
    System Integrity Protection status: enabled (Custom Configuration).

    Configuration:
        Kext Signing: disabled
        Filesystem Protections: enabled
        Debugging Restrictions: disabled
    """

    #expect(
        SIPStatusParser.parse(custom) == .enabledWithCustomConfiguration(
            disabledProtections: ["Kext Signing", "Debugging Restrictions"]
        )
    )
}

@Test func sipStatusCheckerUsesInjectedRunner() {
    let checker = SIPStatusChecker(
        runner: SecurityCommandRunner { executablePath, arguments in
            #expect(executablePath == "/usr/bin/csrutil")
            #expect(arguments == ["status"])
            return SecurityCommandResult(
                terminationStatus: 0,
                stdout: "System Integrity Protection status: enabled.\n"
            )
        }
    )

    #expect(checker.status() == .enabled)
    #expect(checker.isFullyEnabled())
}

@Test func sipStatusParserReportsUnavailableOnCommandFailure() {
    let status = SIPStatusParser.parse(
        SecurityCommandResult(
            terminationStatus: 1,
            stdout: "",
            stderr: "csrutil: failed"
        )
    )

    #expect(status == .unavailable(reason: "csrutil: failed"))
}

@Test func checkSIPEnabledReflectsInjectedRunner() {
    func sip(_ stdout: String) -> SecurityCommandRunner {
        SecurityCommandRunner { path, args in
            #expect(path == "/usr/bin/csrutil")
            #expect(args == ["status"])
            return SecurityCommandResult(terminationStatus: 0, stdout: stdout)
        }
    }
    // Without the kernel's value (configuration: nil) csrutil decides; a
    // custom configuration is not the default, so it never reports enabled.
    #expect(checkSIPEnabled(runner: sip("System Integrity Protection status: enabled.\n"), configuration: nil))
    #expect(!checkSIPEnabled(runner: sip("System Integrity Protection status: disabled.\n"), configuration: nil))
    #expect(!checkSIPEnabled(runner: sip(
        """
        System Integrity Protection status: enabled (Custom Configuration).

        Configuration:
        \tKext Signing: disabled
        """
    ), configuration: nil))
}

@Test func authenticatedRootFeedsTheSecureBootCompatibilityProxy() {
    let enabled = authenticatedRootRunner(csrutil: "Authenticated Root status: enabled\n")
    let disabled = authenticatedRootRunner(csrutil: "Authenticated Root status: disabled\n")
    #expect(checkAuthenticatedRootEnabled(runner: enabled))
    #expect(checkSecureBootEnabled(runner: enabled))
    #expect(!checkAuthenticatedRootEnabled(runner: disabled))
    #expect(!checkSecureBootEnabled(runner: disabled))

    #expect(checkAuthenticatedRootEnabled(runner: authenticatedRootRunner(
        diskutil: "   Sealed: Yes\n")))
    for value in ["No", "Broken"] {
        #expect(!checkAuthenticatedRootEnabled(runner: authenticatedRootRunner(
            diskutil: "   Sealed: \(value)\n")))
    }
    #expect(!checkAuthenticatedRootEnabled(runner: SecurityCommandRunner { _, _ in
        SecurityCommandResult(terminationStatus: 1, stderr: "unreadable")
    }))
}

@Test func binarySHA256HasherHashesDataAndFiles() throws {
    let hasher = BinarySHA256Hasher(chunkSize: 2)
    #expect(
        hasher.hashData(Data("abc".utf8))
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    )

    let tempDir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fileURL = tempDir.appendingPathComponent("payload.bin")
    try Data("abc".utf8).write(to: fileURL)
    #expect(try hasher.hashFile(at: fileURL) == hasher.hashData(Data("abc".utf8)))
}

@Test func runtimeHashReporterBuildsCoordinatorReadyReport() throws {
    let tempDir = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let binaryURL = tempDir.appendingPathComponent("darkbloom")
    let templateDir = tempDir.appendingPathComponent("templates")
    try FileManager.default.createDirectory(at: templateDir, withIntermediateDirectories: true)

    try Data("binary".utf8).write(to: binaryURL)
    try Data("template".utf8).write(to: templateDir.appendingPathComponent("chatml.jinja"))
    try Data("not a template".utf8).write(to: templateDir.appendingPathComponent("README.txt"))

    let reporter = RuntimeHashReporter()
    let report = try reporter.report(
        binaryURL: binaryURL,
        templateDirectory: templateDir
    )

    let expectedBinaryHash = try BinarySHA256Hasher().hashFile(at: binaryURL)
    #expect(report.binaryHash == expectedBinaryHash)
    #expect(report.templateHashes.keys.sorted() == ["chatml"])
    #expect(report.coordinatorRuntimeHashes.templateHashes == report.templateHashes)
}

@Test func statusCanonicalMatchesCoordinatorGoldenBytes() throws {
    let data = try StatusCanonical.build(StatusCanonicalInput(
        nonce: "test-nonce",
        timestamp: "2026-04-16T12:00:00Z",
        rdmaDisabled: true,
        sipEnabled: true,
        secureBootEnabled: true,
        binaryHash: "binhash",
        activeModelHash: "activemodel",
        templateHashes: [
            "chatml": "tmplhash1",
            "gemma": "tmplhash2",
        ],
        modelHashes: [
            "qwen": "modelhash1",
            "trinity": "modelhash2",
        ]
    ))
    let expected = #"{"active_model_hash":"activemodel","binary_hash":"binhash","model_hashes":{"qwen":"modelhash1","trinity":"modelhash2"},"nonce":"test-nonce","rdma_disabled":true,"secure_boot_enabled":true,"sip_enabled":true,"template_hashes":{"chatml":"tmplhash1","gemma":"tmplhash2"},"timestamp":"2026-04-16T12:00:00Z"}"#
    #expect(String(data: data, encoding: .utf8) == expected)
}

/// The coordinator's golden for the model artifact digests
/// (swiftModelArtifactStatusGolden in darkbloom-platform
/// coordinator/tests/attestation/status_canonical_test.go): a nested object
/// with sorted keys at both levels, omitted when empty.
@Test func statusCanonicalWithModelArtifactsMatchesCoordinatorGoldenBytes() throws {
    let input = StatusCanonicalInput(
        nonce: "n",
        timestamp: "t",
        modelHashes: ["gemma": "g", "Qwen3.5-9B": "q"],
        modelArtifactHashes: [
            "gemma": ["config.json": "g0"],
            "Qwen3.5-9B": [
                "tokenizer_config.json": "c3", "tokenizer.json": "c2", "config.json": "c0",
                "chat_template.json": "c4", "chat_template.jinja": "c1",
            ],
        ]
    )
    let data = try StatusCanonical.build(input)
    let expected = #"{"model_artifact_hashes":{"Qwen3.5-9B":{"chat_template.jinja":"c1","chat_template.json":"c4","config.json":"c0","tokenizer.json":"c2","tokenizer_config.json":"c3"},"gemma":{"config.json":"g0"}},"model_hashes":{"Qwen3.5-9B":"q","gemma":"g"},"nonce":"n","timestamp":"t"}"#
    #expect(String(data: data, encoding: .utf8) == expected)

    var without = input
    without.modelArtifactHashes = [:]
    #expect(String(data: try StatusCanonical.build(without), encoding: .utf8)
        == #"{"model_hashes":{"Qwen3.5-9B":"q","gemma":"g"},"nonce":"n","timestamp":"t"}"#)
}

/// A loaded model with captured artifacts, answered for a coordinator that does
/// not ask: the signed bytes are the golden both sides pinned before the
/// digests existed (swiftStatusCanonicalGolden in darkbloom-platform
/// coordinator/tests/attestation/status_canonical_test.go).
@Test func statusCanonicalWithoutTheDigestsIsTheEarlierGoldenBytes() throws {
    func input(_ artifacts: [String: [String: String]]) -> StatusCanonicalInput {
        StatusCanonicalInput(
            nonce: "test-nonce", timestamp: "2026-04-16T12:00:00Z", rdmaDisabled: true, sipEnabled: true,
            secureBootEnabled: true, binaryHash: "binhash", activeModelHash: "activemodel",
            templateHashes: ["chatml": "tmplhash1", "gemma": "tmplhash2"],
            modelHashes: ["qwen": "modelhash1", "trinity": "modelhash2"], modelArtifactHashes: artifacts)
    }
    let golden = #"{"active_model_hash":"activemodel","binary_hash":"binhash","model_hashes":{"qwen":"modelhash1","trinity":"modelhash2"},"nonce":"test-nonce","rdma_disabled":true,"secure_boot_enabled":true,"sip_enabled":true,"template_hashes":{"chatml":"tmplhash1","gemma":"tmplhash2"},"timestamp":"2026-04-16T12:00:00Z"}"#
    #expect(String(decoding: try StatusCanonical.build(input([:])), as: UTF8.self) == golden)
    #expect(String(decoding: try StatusCanonical.build(input(["qwen": ["config.json": "c"]])), as: UTF8.self)
        == golden.replacingOccurrences(of: #""model_hashes""#, with: #""model_artifact_hashes":{"qwen":{"config.json":"c"}},"model_hashes""#))
}

@Test func registrationAttestationBlobJSONOmitsHypervisorKeys() throws {
    // The registration attestation blob is signed over its exact serialized
    // bytes (sorted keys, ISO-8601 dates -- the same encoder settings
    // AttestationBuilder.buildAttestation uses). The hypervisor concept was
    // removed from the provider: pin that NO hypervisor key appears in the
    // signed blob JSON.
    let blob = AttestationBlob(
        authenticatedRootEnabled: true,
        binaryHash: "binhash",
        chipFamily: "M5",
        chipName: "Apple M4 Max",
        encryptionPublicKey: "ZW5jcnlwdGlvbi1rZXk=",
        hardwareModel: "Mac16,5",
        metallibHash: "metallibhash",
        osVersion: "15.3.0",
        publicKey: "cHVibGljLWtleQ==",
        rdmaDisabled: true,
        runtimeCapabilities: [.appleM5, .mlxNAX],
        secureBootEnabled: true,
        secureEnclaveAvailable: true,
        serialNumber: "C02TESTSERIAL",
        sipEnabled: true,
        systemVolumeHash: "svhash",
        timestamp: Date(timeIntervalSince1970: 1_766_000_000)
    )
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = .sortedKeys
    let data = try encoder.encode(blob)

    let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object["hypervisorActive"] == nil)
    #expect(object["hypervisor_active"] == nil)
    // Sanity: the blob still carries its real posture fields.
    #expect(object["sipEnabled"] as? Bool == true)
    #expect(object["rdmaDisabled"] as? Bool == true)
    #expect(object["chipFamily"] as? String == "M5")
    #expect(object["metallibHash"] as? String == "metallibhash")
    #expect(object["runtimeCapabilities"] as? [String] == ["apple_m5", "mlx_nax"])
}

@Test func statusCanonicalOmitsEmptyFieldsAndSerializesFalse() throws {
    let minimal = try StatusCanonical.build(StatusCanonicalInput(nonce: "n", timestamp: "t"))
    #expect(String(data: minimal, encoding: .utf8) == #"{"nonce":"n","timestamp":"t"}"#)

    let explicitFalse = try StatusCanonical.build(StatusCanonicalInput(
        nonce: "n",
        timestamp: "t",
        sipEnabled: false
    ))
    #expect(String(data: explicitFalse, encoding: .utf8) == #"{"nonce":"n","sip_enabled":false,"timestamp":"t"}"#)
}

private func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("ProviderCoreSecurityTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func authenticatedRootRunner(
    csrutil: String? = nil,
    diskutil: String? = nil
) -> SecurityCommandRunner {
    SecurityCommandRunner { path, args in
        switch (path, args) {
        case ("/usr/bin/csrutil", ["authenticated-root", "status"]):
            guard let csrutil else {
                return SecurityCommandResult(terminationStatus: 1, stderr: "no authenticated-root fixture")
            }
            return SecurityCommandResult(terminationStatus: 0, stdout: csrutil)
        case ("/usr/sbin/diskutil", ["info", "/"]):
            guard let diskutil else {
                return SecurityCommandResult(terminationStatus: 1, stderr: "no diskutil fixture")
            }
            return SecurityCommandResult(terminationStatus: 0, stdout: diskutil)
        default:
            return SecurityCommandResult(terminationStatus: 127, stderr: "unexpected probe: \(path) \(args)")
        }
    }
}

/// A bundle `codesign` could not check is not a valid one: the release serving
/// refusal (`SecurityPosture.servingRefusals`) must see it as invalid.
@Test func bundleSignatureUncheckedIsInvalid() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("bundle-signature-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let macOS = root.appendingPathComponent("Fake.app/Contents/MacOS")
    try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
    let executable = macOS.appendingPathComponent("fake").path
    #expect(FileManager.default.createFile(atPath: executable, contents: Data()))

    let missing = root.appendingPathComponent("no-codesign").path
    #expect(throws: SecurityError.self) {
        try verifyBundleSignature(executable: executable, codesign: missing)
    }
    // An unsigned bundle fails the real check too.
    #expect(throws: SecurityError.self) {
        try verifyBundleSignature(executable: executable, codesign: "/usr/bin/codesign")
    }
    let loose = root.appendingPathComponent("loose").path
    try verifyBundleSignature(executable: loose, codesign: missing, requireAppBundle: false)
    try verifyBundleSignature(executable: nil, codesign: missing, requireAppBundle: false)
    for path in [nil, loose, root.appendingPathComponent("Missing.app/Contents/MacOS/darkbloom").path] {
        #expect(throws: SecurityError.self) {
            try verifyBundleSignature(executable: path, codesign: missing, requireAppBundle: true)
        }
    }
}

@Test func panicHookCanUpgradeToCrashSuppressionAndStaysThere() async {
    await #expect(processExitsWith: .exitCode(128 + SIGQUIT)) {
        #expect(PanicHook.install().signalsInstalled)
        #expect(PanicHook.install(suppressCrashReports: true).signalsInstalled)
        #expect(PanicHook.install().signalsInstalled)
        raise(SIGQUIT)
        Issue.record("fatal signal handler returned")
        exit(EXIT_FAILURE)
    }
}

/// A bundle signed ad-hoc (or by any other identity) is not a Darkbloom
/// release: the serving gate requires the pinned Developer ID requirement.
@Test func bundleSignatureRequiresDarkbloomDesignatedRequirement() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("bundle-requirement-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let app = root.appendingPathComponent("Fake.app")
    let macOS = app.appendingPathComponent("Contents/MacOS")
    try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
    let executable = macOS.appendingPathComponent("fake").path
    try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: executable)
    let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>io.darkbloom.provider</string>
        <key>CFBundleExecutable</key><string>fake</string>
        <key>CFBundlePackageType</key><string>APPL</string>
        <key>CFBundleVersion</key><string>1</string>
        </dict></plist>
        """
    try Data(plist.utf8).write(to: app.appendingPathComponent("Contents/Info.plist"))

    let sign = Process()
    sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    sign.arguments = ["--force", "--sign", "-", app.path]
    sign.standardOutput = FileHandle.nullDevice
    sign.standardError = FileHandle.nullDevice
    try sign.run()
    sign.waitUntilExit()
    #expect(sign.terminationStatus == 0)

    #expect(throws: SecurityError.self) {
        try verifyBundleSignature(executable: executable, codesign: "/usr/bin/codesign")
    }
}
