import Foundation
import Testing
@testable import ProviderCore

/// `system_profiler` prints the Secure Boot value in the Mac's primary language. Every language Apple ships reads as
/// the policy it names, by exact match only; a downgrade stays a downgrade; anything else stays unknown (the hold);
/// and the registration carries only the policy word, never the printed value.
@Suite("Secure Boot labels: Apple's translations, exact match only")
struct SecureBootLabelsTests {
    private static let keys: [(String, SecureBootPolicy)] = [
        ("Full Security", .full), ("Reduced Security", .reduced), ("Medium Security", .reduced),
        ("Permissive Security", .permissive), ("No Security", .permissive),
    ]

    private static func report(_ value: String) -> Data {
        Data(#"{"SPiBridgeDataType":[{"ibridge_sb_sip":"Enabled","ibridge_secure_boot":"\#(value)"}]}"#.utf8)
    }

    /// The policy before this fix: Apple's English labels only.
    private static func englishOnly(_ value: String) -> SecureBootPolicy? {
        SecureBootLabels.english[value.trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    /// Every value no two policies share, from `tables`, with the policy it names.
    private static func unambiguous(_ tables: [String: [String: String]]) -> [(language: String, value: String, policy: SecureBootPolicy)] {
        var named: [String: Set<SecureBootPolicy>] = [:]
        for translations in tables.values {
            for (key, policy) in keys { if let value = translations[key] { named[value, default: []].insert(policy) } }
        }
        var rows: [(language: String, value: String, policy: SecureBootPolicy)] = []
        for (language, translations) in tables.sorted(by: { $0.key < $1.key }) {
            for (key, policy) in keys {
                guard let value = translations[key], named[value]?.count == 1 else { continue }
                rows.append((language: language, value: value, policy: policy))
            }
        }
        return rows
    }

    @Test("Full Security as a Mac printed it in English, Traditional Chinese, Japanese and German reads as Full; before this fix only English did")
    func reportedBytes() {
        // system_profiler's exact UTF-8 output on a macOS 27.2 Mac, its first language switched for each read.
        let reported: [(String, [UInt8])] = [
            ("en", [0x46, 0x75, 0x6C, 0x6C, 0x20, 0x53, 0x65, 0x63, 0x75, 0x72, 0x69, 0x74, 0x79]),
            ("zh-Hant", [0xE5, 0xAE, 0x8C, 0xE6, 0x95, 0xB4, 0xE5, 0xAE, 0x89, 0xE5, 0x85, 0xA8, 0xE6, 0x80, 0xA7]),
            ("ja", [0xE5, 0xAE, 0x8C, 0xE5, 0x85, 0xA8, 0xE3, 0x81, 0xAA, 0xE3, 0x82, 0xBB, 0xE3, 0x82, 0xAD, 0xE3, 0x83, 0xA5,
                    0xE3, 0x83, 0xAA, 0xE3, 0x83, 0x86, 0xE3, 0x82, 0xA3]),
            ("de", [0x56, 0x6F, 0x6C, 0x6C, 0x65, 0x20, 0x53, 0x69, 0x63, 0x68, 0x65, 0x72, 0x68, 0x65, 0x69, 0x74]),
        ]
        for (language, bytes) in reported {
            var json = Data(#"{"SPiBridgeDataType":[{"ibridge_secure_boot":""#.utf8)
            json.append(contentsOf: bytes)
            json.append(contentsOf: Array(#""}]}"#.utf8))
            #expect(SecureBootPolicy.classify(systemProfilerJSON: json) == SecureBootReading(policy: .full), "\(language)")
            let value = String(decoding: bytes, as: UTF8.self)
            #expect((Self.englishOnly(value) == .full) == (language == "en"), "\(language)")
        }
        for (value, policy) in [("完全なセキュリティ", SecureBootPolicy.full), ("Volle Sicherheit", .full),
                                ("Sécurité maximale", .full), ("완전 보안", .full), ("完整保安", .full)] {
            #expect(SecureBootPolicy.classify(systemProfilerJSON: Self.report(value)).policy == policy, "\(value)")
            #expect(Self.englishOnly(value) == nil, "\(value)")
        }
    }

    @Test("every language in the embedded table reads as the policy it names, and Full only from Full")
    func embeddedTable() {
        #expect(SecureBootLabels.embedded.count == 41)
        for language in ["zh_TW", "zh_CN", "zh_HK", "ja", "ko", "de", "fr", "es", "ru", "ar", "he", "th"] {
            #expect(SecureBootLabels.embedded[language]?.count == 5, "\(language)")
        }
        let rows = Self.unambiguous(SecureBootLabels.embedded)
        #expect(rows.count >= 41 * 5 - 2)
        for row in rows {
            let reading = SecureBootPolicy.classify(systemProfilerJSON: Self.report(row.value))
            #expect(reading == SecureBootReading(policy: row.policy), "\(row.language) \(row.value)")
            #expect(SecureBootLabels.policy(forLabel: row.value, tables: [SecureBootLabels.embedded]) == row.policy)
            #expect(SecureBootLabels.policy(forLabel: " \(row.value)\n", tables: [SecureBootLabels.embedded]) == row.policy)
        }
    }

    @Test("a localized downgrade is refused like the English one, never read as Full")
    func localizedDowngrades() throws {
        for language in ["zh_TW", "ja", "de", "fr", "ko", "ru"] {
            let translations = try #require(SecureBootLabels.embedded[language])
            for (key, policy) in Self.keys where policy != .full {
                let value = try #require(translations[key])
                let snapshot = BootSecuritySnapshot(
                    macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0),
                    secureBoot: SecureBootPolicy.classify(systemProfilerJSON: Self.report(value)).policy,
                    authenticatedRoot: true, refusesUnread: true)
                #expect(snapshot.secureBoot == policy, "\(language) \(key)")
                #expect(snapshot.secureBoot.isDowngraded)
                #expect(snapshot.servingRefusals.map(\.kind) == [.secureBoot], "\(language) \(key)")
            }
        }
    }

    @Test("a value two policies share, a near miss, garbage or nothing stays unknown")
    func unknownValues() {
        // Norwegian prints "Middels sikkerhet" for both Medium and Permissive Security.
        #expect(SecureBootLabels.embedded["no"]?["Medium Security"] == "Middels sikkerhet")
        #expect(SecureBootLabels.embedded["no"]?["Permissive Security"] == "Middels sikkerhet")
        #expect(SecureBootLabels.policy(forLabel: "Middels sikkerhet") == nil)
        for value in ["", " ", "\n\t", "完整", "完整安全性性", "完整安全性 Reduced", "Full", "full security", "FULL SECURITY",
                      "Full Security.", "Sécurité", "Volle", "Security", "garbage", "完整安全性\u{0}"] {
            #expect(SecureBootLabels.policy(forLabel: value) == nil, "\(value.debugDescription)")
            #expect(SecureBootPolicy.classify(systemProfilerJSON: Self.report(value)).policy == .unknown, "\(value.debugDescription)")
        }
        // Any table where a value names two policies: it names none.
        let clash = ["xx": ["Full Security": "Same", "Reduced Security": "Same"]]
        #expect(SecureBootLabels.policy(forLabel: "Same", tables: [clash]) == nil)
        #expect(SecureBootLabels.policy(forLabel: "Same", tables: [["xx": ["Full Security": "Same"]],
                                                                   ["yy": ["No Security": "Same"]]]) == nil)
        // A localized Full beside a localized downgrade: the downgrade decides.
        let mixed = Data(#"{"SPiBridgeDataType":[{"ibridge_secure_boot":"完整安全性"},{"ibridge_secure_boot":"Volle Sicherheit"}]}"#.utf8)
        #expect(SecureBootPolicy.classify(systemProfilerJSON: mixed).policy == .full)
        let downgrade = Data(#"{"SPiBridgeDataType":[{"ibridge_secure_boot":"完整安全性"},{"ibridge_secure_boot":"\#(SecureBootLabels.embedded["zh_TW"]?["Reduced Security"] ?? "")"}]}"#.utf8)
        #expect(SecureBootPolicy.classify(systemProfilerJSON: downgrade).policy == .reduced)
    }

    @Test("the registration carries the policy word: 'full' for a localized Full, 'unknown' for garbage, never the printed value")
    func wireValue() {
        let capabilities = PrivacyCapabilities(textBackendInprocess: true, textProxyDisabled: true, sipEnabled: true,
                                               antiDebugEnabled: true, coreDumpsDisabled: true, envScrubbed: true)
        func sent(_ value: String) -> (String?, BootSecuritySnapshot) {
            let reading = SecureBootPolicy.classify(systemProfilerJSON: Self.report(value))
            let snapshot = BootSecuritySnapshot(
                macOSMajorVersion: 27, sip: .enabled, sipConfiguration: SIPConfiguration(rawValue: 0),
                secureBoot: reading.policy, secureBootReadFailure: reading.failure,
                secureBootReadAttempts: reading.failure == nil ? 0 : 1,
                authenticatedRoot: true, refusesUnread: true)
            return (capabilities.reportingBootSecurity(snapshot).secureBoot, snapshot)
        }
        let (full, fullSnapshot) = sent("完整安全性")
        #expect(full == "full")
        #expect(fullSnapshot.servingRefusals.isEmpty)
        let (garbage, garbageSnapshot) = sent("完整")
        #expect(garbage == "unknown")
        #expect(garbageSnapshot.servingRefusals.map(\.kind) == [.secureBootUnread])
        let (reduced, _) = sent(SecureBootLabels.embedded["ja"]?["Reduced Security"] ?? "")
        #expect(reduced == "reduced")
        for policy in [SecureBootPolicy.full, .reduced, .permissive, .unknown] {
            #expect(["full", "reduced", "permissive", "unknown"].contains(policy.rawValue))
        }
    }

    @Test("host probe: Apple's table on this Mac, where it can be read, agrees with this provider for every language")
    func appleTableOnThisMac() {
        let apple = SecureBootLabels.loadTables(atPath: SecureBootLabels.appleTablePath)
        #expect(SecureBootLabels.appleTables == apple)
        guard !apple.isEmpty else { return }
        for row in Self.unambiguous(apple) {
            #expect(SecureBootLabels.policy(forLabel: row.value) == row.policy, "\(row.language) \(row.value)")
            #expect(SecureBootPolicy.classify(systemProfilerJSON: Self.report(row.value)).policy == row.policy)
        }
        #expect(SecureBootLabels.loadTables(atPath: "/nonexistent/Localizable.loctable").isEmpty)
        #expect(SecureBootLabels.loadTables(atPath: "/System").isEmpty)
    }

    @Test("a table that isn't a regular plist file, or a symbolic link to Apple's, reads as empty")
    func tableFileRules() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("secure-boot-labels-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let plist = directory.appendingPathComponent("table.loctable")
        try PropertyListSerialization.data(fromPropertyList: ["xx": ["Full Security": "Plein", "Other": "x"]],
                                           format: .binary, options: 0).write(to: plist)
        #expect(SecureBootLabels.loadTables(atPath: plist.path) == ["xx": ["Full Security": "Plein"]])
        let link = directory.appendingPathComponent("link.loctable")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: plist)
        #expect(SecureBootLabels.loadTables(atPath: link.path).isEmpty)
        let garbage = directory.appendingPathComponent("garbage.loctable")
        try Data("not a plist".utf8).write(to: garbage)
        #expect(SecureBootLabels.loadTables(atPath: garbage.path).isEmpty)
    }
}
