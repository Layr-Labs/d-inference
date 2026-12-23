// Copyright © 2026 Eigen Labs.

import CoreGraphics
import CoreImage
import Foundation
import MLXLMCommon
import Testing

@testable import ProviderCore

@Suite("Image resize warm-up")
struct ImageResizeWarmupTests {
    @Test("16 photos in four sizes, two colour spaces and two orientations decode and are resized both ways")
    func photosAreResized() throws {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        let photos = ImageResizeWarmup.photos()
        #expect(photos.count == 16 && Set(photos).count == 16)
        var sizes: [String: Int] = [:]
        for photo in photos {
            let image = try MediaIngest.decodeImageData(photo).asCIImage()
            sizes["\(Int(image.extent.width))x\(Int(image.extent.height))", default: 0] += 1
        }
        #expect(sizes == [
            "768x768": 4, "804x600": 2, "600x804": 2, "1360x1024": 2, "1024x1360": 2,
            "2304x1536": 2, "1536x2304": 2,
        ])
        #expect(ImageResizeWarmup.resize(photos) == 32)
        #expect(ImageResizeWarmup.resize([Data("no image".utf8)]) == 0)
    }

    @Test("A load can wait for the photos, also when it started none", .timeLimit(.minutes(1)))
    func loadWaitsForPhotos() throws {
        _ = LiveInferenceFixtures.ensureMetallibColocated()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("resize-warmup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = directory.appendingPathComponent("config.json")
        for (json, selection) in [
            (#"{"model_type": "qwen3"}"#, ModelContainerLoading.FactorySelection.text),
            (#"{"model_type": "gemma4", "vision_config": {}}"#, .vision),
        ] {
            try Data(json.utf8).write(to: config)
            #expect(ModelContainerLoading.factorySelection(at: directory, modelID: "test") == selection)
            ImageResizeWarmup.start(modelID: "test", directory: directory)
            ImageResizeWarmup.waitUntilResized()
        }
    }

    @Test("DARKBLOOM_IMAGE_RESIZE_WARMUP is on unless exactly 0, and reaches the provider job")
    func switchIsForwarded() {
        let key = ImageResizeWarmup.environmentKey
        #expect(key == "DARKBLOOM_IMAGE_RESIZE_WARMUP")
        #expect(ImageResizeWarmup.isEnabled(environment: [:]))
        #expect(ImageResizeWarmup.isEnabled(environment: [key: "1"]))
        #expect(!ImageResizeWarmup.isEnabled(environment: [key: "0"]))
        #expect(LaunchAgent.passthroughEnvironment(from: [key: "0"]) == [key: "0"])
    }
}
