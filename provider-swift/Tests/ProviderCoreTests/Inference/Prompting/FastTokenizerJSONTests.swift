// Copyright © 2026 Eigen Labs.

import Darwin
import Foundation
import Hub
import MLXLMCommon
import ProviderCoreFoundation
import Testing

@testable import ProviderCore

/// `FastTokenizerJSON` gives what `Config(CapturedTokenizerJSON.object(_:))` gives, or hands the file over to it.
@Suite("Fast tokenizer JSON", .serialized)
struct FastTokenizerJSONTests {
    private static let small = """
        {"version": "1.0", "added_tokens": [{"id": 10, "content": "<\\ufeff>", "special": true, "lstrip": false}],
         "model": {"type": "BPE", "vocab": {"<unk>": 0, "#": 1, "\u{FEFF}#": 2, "\u{FEFF}": 3, "\u{E9}": 4, "e\u{301}": 5,
         "x": 6, "\\\\ufeff": 7, "\\u0000": 8, "\u{FEFF}\u{FEFF}": 9}, "merges": [["\u{FEFF}", "#"], ["\\ufeff", "\\uFEFF"]],
         "unk_token": "<unk>", "dropout": null}, "decoder": {"type": "Fuse"}, "n": -12, "none": [], "empty": {}}
        """
    private static let ordinary = [
        small, "{}", #"{"": 0}"#, #"{"a": "\ud83d\ude00", "x\u0000y": 1}"#, #"{"a": 9223372036854775807, "b": -9223372036854775808}"#,
        nested(63),
    ]
    private static let awkward = [
        "", "[1]", "5", #"{"a": 1"#, #"{"a": 1,}"#, #"{"a": NaN}"#, #"{"a": 1, "a": 2}"#, #"{"a": 1, "\u0061": 2}"#,
        #"{"a": "\ud800"}"#, "{\"a\": \"\u{1}\"}", #"{"a": 9223372036854775808}"#, #"{"a": -9223372036854775809}"#,
        #"{"a": 1000000000000000019884624838656}"#, #"{"a": 1.0}"#, #"{"a": 0.1}"#, #"{"a": 1e2}"#, #"{"a": 1e400}"#,
        #"{"a": 01}"#, #"{"a": 1} x"#, #"{"a": 1/**/}"#, "\u{FEFF}{\"a\": 1}", nested(64), nested(600),
    ].map { Data($0.utf8) } + [Data("{\"a\": \"".utf8) + [0xFF] + Data("\"}".utf8), #"{"a": 1}"#.data(using: .utf16)!]

    @Test("Ordinary files give the same value, kind by kind")
    func ordinaryFiles() throws {
        for text in Self.ordinary {
            let data = Data(text.utf8)
            var reasons: [FastTokenizerJSON.HandOver] = []
            let fast = try #require(try Self.on { try FastTokenizerJSON.config(data) { reasons.append($0) } }, "\(text.prefix(60))")
            let other = try #require(try CapturedTokenizerJSON.object(data).map { Config($0) })
            #expect(Self.difference(other, fast) == nil, "\(text.prefix(60))")
            #expect(reasons.isEmpty && data == Data(text.utf8))
        }
    }

    @Test("Every other file is handed over, and says so once")
    func handedOver() throws {
        let small = Data(Self.small.utf8)
        for data in Self.awkward + (0 ..< small.count).map({ Data(small.prefix($0)) }) {
            var reasons: [FastTokenizerJSON.HandOver] = []
            let fast = try Self.on { try FastTokenizerJSON.config(data) { reasons.append($0) } }
            #expect(fast == nil && reasons.count == 1, "\(String(decoding: data.prefix(60), as: UTF8.self))")
        }
        for (text, reason) in [
            ("[1]", .rootIsNoObject), (#"{"a": 1.0}"#, .number), (#"{"a": {"b": 1, "b": 1}}"#, .repeatedName), (Self.nested(64), .tooDeep),
        ] as [(String, FastTokenizerJSON.HandOver)] {
            _ = try Self.on { try FastTokenizerJSON.config(Data(text.utf8)) { #expect($0 == reason) } }
        }
    }

    @Test("yyjson's working memory is given back on every way out")
    func workingMemory() async throws {
        let ordinary = Self.ordinary.map { Data($0.utf8) }
        for data in ordinary + Self.awkward + [ordinary[0].dropLast()].map({ Data($0) }) {
            _ = try Self.on { try FastTokenizerJSON.config(data) { _ in } }
        }
        // Another suite may be reading a tokenizer: its mapping goes, one that was forgotten stays.
        var left = Self.mappings()
        for _ in 0 ..< 3_000 where left > 0 {
            try await Task.sleep(for: .milliseconds(10))
            left = Self.mappings()
        }
        #expect(left == 0)
        // And one that stays is seen.
        let tag = Int32(bitPattern: FastTokenizerJSON.mappingTag << 24)
        let forgotten = try #require(mmap(nil, 16_384, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, tag, 0))
        #expect(forgotten != MAP_FAILED && Self.mappings() > 0)
        munmap(forgotten, 16_384)
    }

    @Test("Off by default, and then the file isn't asked for")
    func off() throws {
        #expect(ProcessInfo.processInfo.environment[FastTokenizerJSON.environmentKey] != nil || !FastTokenizerJSON.enabled)
        try FastTokenizerJSON.$override.withValue(false) {
            let read = try FastTokenizerJSON.config(Self.notAsked()) { _ in Issue.record("handed over") }
            #expect(read == nil)
        }
    }

    /// `Config`'s own `==` takes 1 for "1" and for `true`.
    @Test("The comparison tells kinds, values, names, order and length apart")
    func comparison() throws {
        func config(_ text: String) throws -> Config { Config(try #require(try CapturedTokenizerJSON.object(Data(text.utf8)))) }
        let one = try config(#"{"t": "x", "n": 5, "l": [1, 2], "o": {"a": 1, "b": null}}"#)
        #expect(Self.difference(one, one) == nil)
        for other in [
            #"{"t": "x", "n": "5", "l": [1, 2], "o": {"a": 1, "b": null}}"#, #"{"t": "y", "n": 5, "l": [1, 2], "o": {"a": 1, "b": null}}"#,
            #"{"t": "x", "n": 6, "l": [1, 2], "o": {"a": 1, "b": null}}"#, #"{"t": "x", "n": 5, "l": [2, 1], "o": {"a": 1, "b": null}}"#,
            #"{"t": "x", "n": 5, "l": [1], "o": {"a": 1, "b": null}}"#, #"{"t": "x", "n": 5, "l": [1, 2], "o": {"a": 1}}"#,
            #"{"t": "x", "n": 5, "l": [1, 2], "o": {"a": 1, "b": 0}}"#, #"{"t": "x", "n": 5, "l": [1, 2], "o": {"a": 1, "c": null}}"#,
        ] { #expect(Self.difference(one, try config(other)) != nil, "\(other)") }
        #expect(Self.difference(Config(1), Config(true)) != nil)
    }

    /// The template of `chat_template.json` and the oversized number are in `tokenizer_config.json`, which stays with the
    /// other reader. The second `tokenizer.json` is handed over for its `0.0`.
    @Test("A tokenizer loads the same with it, taken or handed over")
    func loading() async throws {
        for file in [Self.small, Self.small.replacingOccurrences(of: "\"n\": -12", with: "\"n\": 0.0")] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("fast-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            for (name, text) in [
                ("config.json", #"{"model_type": "gemma4"}"#),
                ("tokenizer_config.json", #"""
                    {"tokenizer_class": "GemmaTokenizer", "unk_token": "<unk>", "model_max_length": 1000000000000000019884624838656}
                    """#),
                ("chat_template.json", ##"{"chat_template": "{% for m in messages %}#{{ m.content }}{% endfor %}"}"##),
                ("tokenizer.json", file),
            ] { try Data(text.utf8).write(to: directory.appendingPathComponent(name)) }
            let captured = try VerifiedModelArtifacts.capture(from: directory)
            let loader = LocalTokenizerLoader(verifiedArtifacts: captured, requireVerifiedArtifacts: true)
            let other = try await FastTokenizerJSON.$override.withValue(false) { try await loader.load(from: directory) }
            let fast = try await FastTokenizerJSON.$override.withValue(true) { try await loader.load(from: directory) }
            for id in 0 ..< 11 {
                #expect(fast.convertIdToToken(id).map { Array($0.utf8) } == other.convertIdToToken(id).map { Array($0.utf8) }, "id \(id)")
            }
            #expect(fast.convertIdToToken(2).map { Array($0.utf8) } == Array("\u{FEFF}#".utf8))
            for text in ["x#", "\u{FEFF}#", "\u{FEFF}\u{FEFF}x", "\u{E9}e\u{301}", "\\ufeff"] {
                #expect(fast.encode(text: text, addSpecialTokens: false) == other.encode(text: text, addSpecialTokens: false),
                        "\(text.debugDescription)")
            }
            let messages: [[String: any Sendable]] = [["role": "user", "content": "x"]]
            let prompt = try fast.applyChatTemplate(messages: messages, tools: nil, additionalContext: nil)
            #expect(prompt == [1, 6])
            #expect(try prompt == other.applyChatTemplate(messages: messages, tools: nil, additionalContext: nil))
        }
    }

    /// Real tokenizers: `DARKBLOOM_TEST_TOKENIZER_DIRS=<folder>[:<folder>…]`. A served file that is handed over fails.
    @Test("Real tokenizers are taken and give the same value", .enabled(if: !Self.folders.isEmpty))
    func realFiles() throws {
        for folder in Self.folders {
            let data = try Data(contentsOf: folder.appendingPathComponent("tokenizer.json"))
            let fast = try #require(
                try Self.on { try FastTokenizerJSON.config(data) { Issue.record("\(folder.path): handed over, \($0)") } }, "\(folder.path)")
            let other = try #require(try CapturedTokenizerJSON.object(data).map { Config($0) })
            #expect(Self.difference(other, fast) == nil, "\(folder.path)")
            print("FAST TOKENIZER \(folder.lastPathComponent): taken")
        }
    }

    private static let folders = (ProcessInfo.processInfo.environment["DARKBLOOM_TEST_TOKENIZER_DIRS"] ?? "")
        .split(separator: ":").map { URL(fileURLWithPath: String($0), isDirectory: true) }

    private static func on<T>(_ body: () throws -> T) rethrows -> T { try FastTokenizerJSON.$override.withValue(true, operation: body) }

    /// This process's mappings with the reader's tag, as macOS lists them.
    private static func mappings() -> Int {
        var found = 0
        var address: vm_address_t = 0
        var size: vm_size_t = 0
        var depth: natural_t = 0
        while true {
            var info = vm_region_submap_short_info_data_64_t()
            var count = mach_msg_type_number_t(
                MemoryLayout<vm_region_submap_short_info_data_64_t>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(count)) {
                    vm_region_recurse_64(mach_task_self_, &address, &size, &depth, $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { return found }
            if info.is_submap != 0 {
                depth += 1
            } else {
                if info.user_tag == FastTokenizerJSON.mappingTag { found += 1 }
                address += size
            }
        }
    }

    private static func notAsked() throws -> Data {
        Issue.record("asked for the file")
        return Data()
    }

    private static func nested(_ lists: Int) -> String {
        #"{"a": "# + String(repeating: "[", count: lists) + String(repeating: "]", count: lists) + "}"
    }

    /// Where two values differ, in kind first.
    private static func difference(_ a: Config, _ b: Config, _ path: String = "") -> String? {
        if a.isNull() || b.isNull() { return a.isNull() == b.isNull() ? nil : path + ": null" }
        if a.string() != nil || b.string() != nil {
            return a.binaryDistinctString()?.value == b.binaryDistinctString()?.value ? nil : path + ": text"
        }
        if a.integer() != nil || b.integer() != nil { return a.integer() == b.integer() ? nil : path + ": integer" }
        if a.floating() != nil || b.floating() != nil { return a.floating() == b.floating() ? nil : path + ": number" }
        if a.boolean() != nil || b.boolean() != nil { return a.boolean() == b.boolean() ? nil : path + ": truth" }
        if let one = a.array(), let other = b.array() {
            guard one.count == other.count else { return path + ": length" }
            for (index, pair) in zip(one, other).enumerated() {
                if let found = difference(pair.0, pair.1, "\(path)[\(index)]") { return found }
            }
            return nil
        }
        guard let one = a.dictionary(), let other = b.dictionary(), one.count == other.count else { return path + ": names" }
        for (name, value) in one {
            guard let match = other[name] else { return path + ": a name" }
            if let found = difference(value, match, path + "." + name.string) { return found }
        }
        return nil
    }
}
