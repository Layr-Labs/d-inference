// Copyright © 2026 Eigen Labs.

import CryptoKit
import Foundation
import Testing

@testable import ProviderCore

/// An old list costs Qwen4 and Gemma 4 only loading time. Inkling 2 also leaves
/// out her practice texts where she has one, so with an old list the first
/// customer waits for every kernel the code asks for now.
@Suite struct Inkling2KernelListAgeTests {
    static let repository = (0..<6).reduce(URL(fileURLWithPath: #filePath)) { url, _ in url.deletingLastPathComponent() }
    /// Written with the recording: the digest this test names when it fails.
    static let recorded = repository.appendingPathComponent(
        "provider-swift/Tests/ProviderCoreTests/Fixtures/inkling2-kernel-lists.txt")
    static let gpus = [("Apple M5 Ultra", "applegpu_g17d"), ("Apple M3 Ultra", "applegpu_g15d")]

    /// Everything a kernel's text, constants or choice can come from: the
    /// library, MLX and Inkling 2's settings on both chips.
    static func digest(of roots: [URL], settings: [String]) throws -> String {
        var hash = SHA256()
        for root in roots {
            let names = try FileManager.default.subpathsOfDirectory(atPath: root.path).filter {
                ["swift", "metal", "cpp", "h", "mm", "c"].contains(($0 as NSString).pathExtension)
            }
            try #require(!names.isEmpty, "\(root.path) holds no sources")
            for name in names.sorted() {
                let content = SHA256.hash(data: try Data(contentsOf: root.appendingPathComponent(name)))
                hash.update(data: Data("\(name)\0".utf8) + Data(content))
            }
        }
        hash.update(data: Data(settings.joined(separator: "\n").utf8))
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// What each list was recorded with: an M3 Ultra's is older than the two settings every chip
    /// before an M5 starts with, and is used only where the operator takes the first one back.
    static func settings() -> [String] {
        gpus.flatMap { chip, _ in
            SDKFeatureDefaults.plan(
                onByDefault: SDKFeatureDefaults.chipScopedOnByDefault(chipName: chip),
                environment: Dictionary(uniqueKeysWithValues: SDKFeatureDefaults.inklingBeforeM5.map { ($0, "0") })
            ).set.filter { $0.key.contains("INKLING") }.map { "\(chip) \($0.key)=\($0.value)" }.sorted()
        }
    }

    @Test func inkling2sListsAreAsNewAsTheCode() throws {
        let lists = Self.gpus.compactMap { _, gpu in
            KernelWarmup.list(modelType: "inkling2_loop", architecture: gpu, environment: [:])
        }
        guard !lists.isEmpty else { return }
        let now = try Self.digest(
            of: [
                Self.repository.appendingPathComponent("libs/mlx-swift-lm/Libraries"),
                Self.repository.appendingPathComponent("libs/mlx-swift/Source/Cmlx/mlx/mlx"),
                // The kernel texts MLX compiles at run time.
                Self.repository.appendingPathComponent("libs/mlx-swift/Source/Cmlx/mlx-generated"),
            ], settings: Self.settings())
        let then = try String(contentsOf: Self.recorded, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(now == then, "record Inkling 2's kernel lists again, then write this digest: \(now)")
    }

    @Test func aChangedAddedOrRenamedSourceOrSettingChangesTheDigest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kernel-age-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("a"), withIntermediateDirectories: true)
        func write(_ name: String, _ text: String) throws {
            try Data(text.utf8).write(to: root.appendingPathComponent(name))
        }
        func digest(_ settings: [String] = ["K=1"]) throws -> String {
            try Self.digest(of: [root], settings: settings)
        }
        try write("a/one.swift", "1")
        try write("two.metal", "2")
        var seen = [try digest()]
        try write("README.md", "not a source")
        #expect(try digest() == seen[0])
        seen.append(try digest(["K=2"]))
        try write("a/one.swift", "1 ")
        seen.append(try digest())
        try write("three.h", "")
        seen.append(try digest())
        try FileManager.default.moveItem(
            at: root.appendingPathComponent("two.metal"), to: root.appendingPathComponent("a/two.metal"))
        seen.append(try digest())
        #expect(Set(seen).count == 5)
    }

    @Test func inkling2sSettingsOnBothChipsAreInTheDigest() {
        for (chip, _) in Self.gpus { #expect(Self.settings().contains { $0.hasPrefix(chip) }, "\(chip)") }
    }
}
