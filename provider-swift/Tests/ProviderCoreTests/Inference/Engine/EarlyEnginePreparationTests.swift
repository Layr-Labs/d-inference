// Copyright © 2026 Eigen Labs.

import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

/// Engine steps started while a load reads its weights: the same results as
/// at the end of the load, and only for exactly what the build asks for.
@Suite(.serialized) struct EarlyEnginePreparationTests {
    init() {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
    }

    /// A child that writes a line for each launch.
    private struct Child {
        let directory: URL
        var executable: URL { directory.appendingPathComponent("darkbloom") }
        private var launches: URL { directory.appendingPathComponent("launches") }

        /// The first launch exits with `first`, every later one with 0.
        init(first: Int = 0) throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("early-preparation-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("""
                #!/bin/bash
                echo run >> "\(launches.path)"
                [ "$(wc -l < "\(launches.path)")" -gt 1 ] || exit \(first)
                """.utf8).write(to: executable)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }

        var count: Int {
            ((try? String(contentsOf: launches, encoding: .utf8)) ?? "").split(separator: "\n").count
        }
        func remove() { try? FileManager.default.removeItem(at: directory) }
    }

    private func kind(kvHeads: Int = 8) -> CBv2LayerKind {
        CBv2LayerKind(attention: .full, hasSinks: true, headDim: 64, kvHeads: kvHeads, queryHeads: 64)
    }

    @Test func theBuildUsesTheEarlyKernelTestOnce() throws {
        let child = try Child()
        defer { child.remove() }
        PagedKernelPreflight.startEarly(layerKinds: [kind()], executableURL: child.executable)
        PagedKernelPreflight.waitForEarly()
        #expect(child.count == 1)
        try PagedKernelPreflight.run(layerKinds: [kind()], executableURL: child.executable)
        #expect(child.count == 1)
        try PagedKernelPreflight.run(layerKinds: [kind()], executableURL: child.executable)
        #expect(child.count == 2)
    }

    @Test func anotherTestOrExecutableIsRunInFull() throws {
        let child = try Child(), other = try Child()
        defer {
            child.remove()
            other.remove()
        }
        PagedKernelPreflight.startEarly(layerKinds: [kind()], executableURL: child.executable)
        PagedKernelPreflight.waitForEarly()
        try PagedKernelPreflight.run(layerKinds: [kind(kvHeads: 4)], executableURL: child.executable)
        #expect(child.count == 2)
        PagedKernelPreflight.startEarly(layerKinds: [kind()], executableURL: child.executable)
        PagedKernelPreflight.waitForEarly()
        try PagedKernelPreflight.run(layerKinds: [kind()], executableURL: other.executable)
        #expect(child.count == 3 && other.count == 1)
    }

    @Test func aTestThatFailedEarlyIsRunAgain() throws {
        let child = try Child(first: 7)
        defer { child.remove() }
        PagedKernelPreflight.startEarly(layerKinds: [kind()], executableURL: child.executable)
        try PagedKernelPreflight.run(layerKinds: [kind()], executableURL: child.executable)
        #expect(child.count == 2)
    }

    @Test func aLoadThatEndsLeavesNoTestBehind() throws {
        let child = try Child()
        defer { child.remove() }
        PagedKernelPreflight.startEarly(layerKinds: [kind()], executableURL: child.executable)
        PagedKernelPreflight.waitForEarly()
        PagedKernelPreflight.dropEarly()
        try PagedKernelPreflight.run(layerKinds: [kind()], executableURL: child.executable)
        #expect(child.count == 2)
    }

    @Test func thePreparedVocabularyIsTheOneBuiltOnDemand() async throws {
        let checkpoint = try TinyModelCheckpoint(seed: 53)
        defer { checkpoint.remove() }
        let directory = checkpoint.snapshotsDirectory.appendingPathComponent(checkpoint.revision)
        func vocabulary(prepared: Bool) async throws -> ByteLevelDetokenizationVocabulary {
            var loader = LocalTokenizerLoader(environment: [:])
            loader.preparesByteVocabulary = prepared
            let tokenizer = try #require(
                try await loader.load(from: directory) as? any ByteLevelDetokenizationProviding)
            let first = try #require(tokenizer.byteLevelDetokenizationVocabulary())
            let second = try #require(tokenizer.byteLevelDetokenizationVocabulary())
            #expect(String(reflecting: first) == String(reflecting: second))
            return first
        }
        let (early, onDemand) = (try await vocabulary(prepared: true), try await vocabulary(prepared: false))
        #expect(early.singleByteTokenIDs == onDemand.singleByteTokenIDs)
        #expect(String(reflecting: early) == String(reflecting: onDemand))
    }

    @Test func onlyZeroTurnsItOff() {
        let key = "DARKBLOOM_EARLY_ENGINE_PREPARATION"
        #expect(!EarlyEnginePreparation.isEnabled(environment: [key: "0"]))
        #expect(EarlyEnginePreparation.isEnabled(environment: [key: "1"]))
        #expect(EarlyEnginePreparation.isEnabled(environment: [:]))
    }
}
